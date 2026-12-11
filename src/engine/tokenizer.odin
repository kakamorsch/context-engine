package engine

import "core:encoding/base64"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// Tokenizer BPE (Byte-Pair Encoding) enxuto, byte-level com greedy
// longest-match. O vocabulário é compilado UMA única vez no setup do processo
// em uma trie de arrays planos (localidade de cache, sem nós encadeados) —
// nunca na arena de requisição. O encode de cada requisição produz slices
// []u32 na arena.
//
// Por que trie e não map[string]u32: o longest-match via mapa refaz o hash
// de substrings para cada comprimento candidato em cada posição do texto
// (O(max_token_len^2) por byte — medido: ~236ms para 200KB). A trie consome
// um passo por byte do candidato (O(token_len) por posição).
Tokenizer :: struct {
	nodes:      []Trie_Node, // nó 0 é a raiz
	// SoA para arestas: `edge_bytes` compacto (1 byte/aresta -> cabe em L2/L1)
	// separado de `edge_children` (só lido quando o byte casa).
	edge_bytes:    []u8,
	edge_children: []u32,
	// Primeiro nível da trie em tabela direta indexada por byte: elimina a
	// busca binária mais larga (raiz tem ~256 arestas) de todo match.
	// 0 = sem aresta (válido porque a raiz é o nó 0 e filhos são >= 1).
	root_next:  [256]u32,
	// token_id de profundidade 1 em L1 (1KB): evita acesso aleatório a `nodes`
	// na inicialização de `best_id` em cada token.
	root_token: [256]i32,
	// Segundo nível direto (256KB): indexado por u32(b0)<<8 | b1.
	// Bit 31 == 1: nó FOLHA (edge_count == 0) com token válido — os bits 0..30
	// contêm diretamente o `token_id`, retornando em O(1) sem tocar em `nodes`!
	// Bit 31 == 0: índice do nó em `nodes` (0 = sem aresta).
	root2_next: []u32,
}

ROOT2_LEAF_FLAG :: u32(0x80000000)
ROOT2_ID_MASK   :: u32(0x7FFFFFFF)

Trie_Node :: struct {
	edge_start: u32, // início do range de arestas em `edge_bytes`/`edge_children`
	edge_count: u32, // quantidade de arestas do nó
	token_id:   i32, // id do token que termina neste nó, -1 se nenhum
}

NO_TOKEN :: i32(-1)

// Carrega um arquivo de ranks estilo tiktoken: uma linha por token,
// `<base64 do token> <rank>`. Retorna false se o arquivo não puder ser lido.
tokenizer_load :: proc(path: string) -> (Tokenizer, bool) {
	data, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil {
		return {}, false
	}
	defer delete(data, context.allocator)

	// Fase 1 do load: constrói a trie em um mapa temporário (node, byte) -> child.
	Edge_Key :: struct {
		node: u32,
		byte: u8,
	}
	children := make(map[Edge_Key]u32)
	defer delete(children)
	node_token := make([dynamic]i32)
	defer delete(node_token)
	append(&node_token, NO_TOKEN) // nó 0 = raiz

	rest := string(data)
	for line in strings.split_lines_iterator(&rest) {
		if len(line) == 0 {
			continue
		}
		space := strings.index_byte(line, ' ')
		if space <= 0 {
			continue
		}
		token_bytes, dec_err := base64.decode(line[:space])
		if dec_err != nil {
			continue
		}
		rank, ok := strconv.parse_uint(line[space + 1:])
		if !ok {
			delete(token_bytes)
			continue
		}

		node: u32 = 0
		for b in token_bytes {
			key := Edge_Key{node, b}
			if child, exists := children[key]; exists {
				node = child
			} else {
				node = u32(len(node_token))
				append(&node_token, NO_TOKEN)
				children[key] = node
			}
		}
		node_token[node] = i32(rank)
		delete(token_bytes)
	}

	// Fase 2: achata o mapa em arrays planos SoA ordenados por byte.
	Flat_Edge :: struct {
		node:  u32,
		byte:  u8,
		child: u32,
	}
	flat := make([dynamic]Flat_Edge, 0, len(children))
	defer delete(flat)
	for k, child in children {
		append(&flat, Flat_Edge{node = k.node, byte = k.byte, child = child})
	}
	slice.sort_by(flat[:], proc(a, b: Flat_Edge) -> bool {
		if a.node != b.node {
			return a.node < b.node
		}
		return a.byte < b.byte
	})

	t: Tokenizer
	t.nodes = make([]Trie_Node, len(node_token))
	t.edge_bytes = make([]u8, len(flat))
	t.edge_children = make([]u32, len(flat))
	t.root2_next = make([]u32, 65536)
	for i in 0 ..< 256 {
		t.root_token[i] = NO_TOKEN
	}
	for i in 0 ..< len(node_token) {
		t.nodes[i] = Trie_Node{token_id = node_token[i]}
	}
	for f, i in flat {
		t.edge_bytes[i] = f.byte
		t.edge_children[i] = f.child
		n := &t.nodes[f.node]
		if n.edge_count == 0 {
			n.edge_start = u32(i)
		}
		n.edge_count += 1
		if f.node == 0 {
			t.root_next[f.byte] = f.child
			t.root_token[f.byte] = t.nodes[f.child].token_id
		}
	}
	// Preenche a tabela de segundo nível a partir das arestas da raiz.
	// Se o nó filho de profundidade 2 for folha (edge_count == 0) e tiver
	// token válido, empacota direto `ROOT2_LEAF_FLAG | token_id`.
	{
		root := t.nodes[0]
		for ei in root.edge_start ..< root.edge_start + root.edge_count {
			b0 := t.edge_bytes[ei]
			mid := t.nodes[t.edge_children[ei]]
			for ej in mid.edge_start ..< mid.edge_start + mid.edge_count {
				b1 := t.edge_bytes[ej]
				child2 := t.edge_children[ej]
				n2 := t.nodes[child2]
				pair := u32(b0) << 8 | u32(b1)
				if n2.edge_count == 0 && n2.token_id != NO_TOKEN {
					t.root2_next[pair] = ROOT2_LEAF_FLAG | u32(n2.token_id)
				} else {
					t.root2_next[pair] = child2
				}
			}
		}
	}
	return t, true
}

// Libera os arrays da trie (apenas no shutdown do processo; nunca por requisição).
tokenizer_destroy :: proc(t: ^Tokenizer) {
	delete(t.nodes)
	delete(t.edge_bytes)
	delete(t.edge_children)
	delete(t.root2_next)
}

// Converte texto em fatia de ids de token, alocada no allocator dado
// (a arena da requisição). Pré-aloca buffer exato para evitar realocações
// de array dinâmico no caminho quente.
encode :: proc(t: ^Tokenizer, text: string, allocator: mem.Allocator) -> []u32 {
	n := len(text)
	if n == 0 {
		return nil
	}
	// Pior caso é 1 token/byte; em textos <= 32KB alocamos `n` direto na arena
	// (bump-pointer O(1), zero crescimento dinâmico). Para textos maiores usamos
	// array dinâmico com hint conservador.
	if n <= 32 * 1024 {
		out := make([]u32, n, allocator)
		count := 0
		i := 0
		for i < n {
			id, width := match_token(t, text[i:])
			out[count] = id
			count += 1
			i += width
		}
		return out[:count]
	}

	tokens := make([dynamic]u32, 0, n / 3 + 16, allocator)
	i := 0
	for i < n {
		id, width := match_token(t, text[i:])
		append(&tokens, id)
		i += width
	}
	return tokens[:]
}

// Contagem exata de tokens pós-BPE, sem alocar a fatia de ids.
count_tokens :: proc(t: ^Tokenizer, text: string) -> u32 {
	count: u32 = 0
	i := 0
	n := len(text)
	for i < n {
		_, width := match_token(t, text[i:])
		count += 1
		i += width
	}
	return count
}

// Casa o maior token no início de `s` descendo a trie.
// Retorna o id e a largura consumida.
@(private)
match_token :: proc(t: ^Tokenizer, s: string) -> (id: u32, width: int) {
	b0 := s[0]
	slen := len(s)

	// Fast-path de nível 2: checa tabela direta antes mesmo de tocar em `nodes`.
	if slen >= 2 {
		r2 := t.root2_next[u32(b0) << 8 | u32(s[1])]
		if r2 != 0 {
			// Folha em profundidade 2: retorno imediato em O(1) sem tocar em `nodes`!
			if (r2 & ROOT2_LEAF_FLAG) != 0 {
				return r2 & ROOT2_ID_MASK, 2
			}
			// Preserva melhor match de profundidade 1 (em L1) caso nível 2 seja NO_TOKEN.
			best_id := t.root_token[b0]
			best_len := 1
			n := t.nodes[r2]
			if n.token_id != NO_TOKEN {
				best_id = n.token_id
				best_len = 2
			}
			#no_bounds_check for i := 2; i < slen; i += 1 {
				count := n.edge_count
				if count == 0 {
					break
				}
				b := s[i]
				start := n.edge_start
				next: u32 = 0
				found := false
				if count <= 16 {
					end := start + count
					for idx := start; idx < end; idx += 1 {
						eb := t.edge_bytes[idx]
						if eb == b {
							next = t.edge_children[idx]
							found = true
							break
						}
						if eb > b {
							break
						}
					}
				} else {
					lo := start
					hi := start + count
					for lo < hi {
						mid := lo + (hi - lo) >> 1
						mid_byte := t.edge_bytes[mid]
						if b == mid_byte {
							next = t.edge_children[mid]
							found = true
							break
						} else if b < mid_byte {
							hi = mid
						} else {
							lo = mid + 1
						}
					}
				}
				if !found {
					break
				}
				n = t.nodes[next]
				if n.token_id != NO_TOKEN {
					best_id = n.token_id
					best_len = i + 1
				}
			}
			if best_id != NO_TOKEN {
				return u32(best_id), best_len
			}
			return u32(b0), 1
		}
	}

	// Sem aresta de nível 2: tenta token de 1 byte direto em L1 (`root_token`).
	if tid := t.root_token[b0]; tid != NO_TOKEN {
		return u32(tid), 1
	}
	// Caso especial: trie construída manualmente em teste pode ter root_next sem root_token.
	if node := t.root_next[b0]; node != 0 {
		if tid := t.nodes[node].token_id; tid != NO_TOKEN {
			return u32(tid), 1
		}
	}
	// Fallback: byte único com id = valor do byte.
	return u32(b0), 1
}
