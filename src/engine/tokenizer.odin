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
	nodes:     []Trie_Node, // nó 0 é a raiz
	edges:     []Trie_Edge, // arestas agrupadas por nó, ordenadas por byte
	// Primeiro nível da trie em tabela direta indexada por byte: elimina a
	// busca binária mais larga (raiz tem ~256 arestas) de todo match.
	// 0 = sem aresta (válido porque a raiz é o nó 0 e filhos são >= 1).
	root_next: [256]u32,
	// Segundo nível também direto (256KB, heap): pula a carga do nó de
	// profundidade 1 e sua busca binária em todo match de >= 2 bytes.
	root2_next: []u32, // 65536 entradas, indexado por u32(b0)<<8 | b1
}

Trie_Node :: struct {
	edge_start: u32, // início do range de arestas em `edges`
	edge_count: u32, // quantidade de arestas do nó
	token_id:   i32, // id do token que termina neste nó, -1 se nenhum
}

Trie_Edge :: struct {
	byte:  u8,
	child: u32, // índice do nó filho em `nodes`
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

	// Fase 2: achata o mapa em arrays planos ordenados por byte.
	Flat_Edge :: struct {
		node:  u32,
		edge:  Trie_Edge,
	}
	flat := make([dynamic]Flat_Edge, 0, len(children))
	defer delete(flat)
	for k, child in children {
		append(&flat, Flat_Edge{node = k.node, edge = Trie_Edge{byte = k.byte, child = child}})
	}
	slice.sort_by(flat[:], proc(a, b: Flat_Edge) -> bool {
		if a.node != b.node {
			return a.node < b.node
		}
		return a.edge.byte < b.edge.byte
	})

	t: Tokenizer
	t.nodes = make([]Trie_Node, len(node_token))
	t.edges = make([]Trie_Edge, len(flat))
	t.root2_next = make([]u32, 65536)
	for i in 0 ..< len(node_token) {
		t.nodes[i] = Trie_Node{token_id = node_token[i]}
	}
	for f, i in flat {
		t.edges[i] = f.edge
		n := &t.nodes[f.node]
		if n.edge_count == 0 {
			n.edge_start = u32(i)
		}
		n.edge_count += 1
		if f.node == 0 {
			t.root_next[f.edge.byte] = f.edge.child
		}
	}
	// Preenche a tabela de segundo nível a partir das arestas da raiz.
	{
		root := t.nodes[0]
		for e0 in t.edges[root.edge_start:][:root.edge_count] {
			mid := t.nodes[e0.child]
			for e1 in t.edges[mid.edge_start:][:mid.edge_count] {
				t.root2_next[u32(e0.byte) << 8 | u32(e1.byte)] = e1.child
			}
		}
	}
	return t, true
}

// Libera os arrays da trie (apenas no shutdown do processo; nunca por requisição).
tokenizer_destroy :: proc(t: ^Tokenizer) {
	delete(t.nodes)
	delete(t.edges)
	delete(t.root2_next)
}

// Converte texto em fatia de ids de token, alocada no allocator dado
// (a arena da requisição). Greedy longest-match: em cada posição, desce a
// trie até onde for possível e emite o token mais longo encontrado.
// Bytes sem nenhum match viram tokens de byte único com id igual ao valor
// do byte — fallback determinístico que garante que qualquer entrada seja
// tokenizável.
encode :: proc(t: ^Tokenizer, text: string, allocator: mem.Allocator) -> []u32 {
	tokens := make([dynamic]u32, 0, len(text) / 4 + 8, allocator)
	i := 0
	for i < len(text) {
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
	for i < len(text) {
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
	// Primeiro passo via tabela direta de 1 byte.
	node := t.root_next[s[0]]
	if node == 0 {
		// Fallback: byte único com id = valor do byte.
		return u32(s[0]), 1
	}

	// Preserva o melhor match de profundidade 1 ANTES de saltar para o nível 2:
	// se o prefixo de 2 bytes existir na trie mas não for terminal (NO_TOKEN) e
	// o 3º byte falhar, não perdemos o token_id válido de 1 byte (evita emissão
	// errada do valor ASCII bruto colidindo com ranks reais do vocabulário).
	best_id := t.nodes[node].token_id
	best_len := 1
	start := 1

	if len(s) >= 2 {
		if node2 := t.root2_next[u32(s[0]) << 8 | u32(s[1])]; node2 != 0 {
			node = node2
			start = 2
			if t.nodes[node2].token_id != NO_TOKEN {
				best_id = t.nodes[node2].token_id
				best_len = 2
			}
		}
	}

	for i in start ..< len(s) {
		next, ok := trie_step(t, node, s[i])
		if !ok {
			break
		}
		node = next
		if t.nodes[node].token_id != NO_TOKEN {
			best_id = t.nodes[node].token_id
			best_len = i + 1
		}
	}
	if best_id != NO_TOKEN {
		return u32(best_id), best_len
	}
	// Fallback: byte único com id = valor do byte.
	return u32(s[0]), 1
}

// Desce um nível na trie via busca binária no range de arestas do nó.
@(private)
trie_step :: proc(t: ^Tokenizer, node: u32, b: u8) -> (child: u32, ok: bool) {
	n := t.nodes[node]
	lo := n.edge_start
	hi := n.edge_start + n.edge_count
	for lo < hi {
		mid := lo + (hi - lo) / 2
		mid_byte := t.edges[mid].byte
		if b == mid_byte {
			return t.edges[mid].child, true
		} else if b < mid_byte {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return 0, false
}
