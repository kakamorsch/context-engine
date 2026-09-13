package engine

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

// Trunca o conteúdo de uma saída de ferramenta se exceder max_tokens,
// preservando o início (head) e o final (tail) com marcador central explicativo.
truncate_tool_output :: proc(
	content: string,
	max_tokens: int,
	tok: ^Tokenizer,
	allocator: mem.Allocator,
) -> string {
	if max_tokens <= 0 {
		return content
	}
	t_count := int(count_tokens(tok, content))
	if t_count <= max_tokens {
		return content
	}

	marker_str := fmt.tprintf("\n\n[... %d tokens truncados ...]\n\n", t_count - max_tokens)
	marker_tokens := int(count_tokens(tok, marker_str))

	available := max_tokens - marker_tokens
	if available <= 4 {
		short_marker := " [...] "
		short_tokens := int(count_tokens(tok, short_marker))
		available = max_tokens - short_tokens
		if available <= 0 {
			bytes := 0
			seen := 0
			for bytes < len(content) && seen < max_tokens {
				_, width := match_token(tok, content[bytes:])
				bytes += width
				seen += 1
			}
			return strings.clone(content[:bytes], allocator)
		}
		marker_str = short_marker
	}

	head_target := available / 2
	tail_target := available - head_target

	head_bytes := 0
	tokens_seen := 0
	for head_bytes < len(content) && tokens_seen < head_target {
		_, width := match_token(tok, content[head_bytes:])
		head_bytes += width
		tokens_seen += 1
	}

	skip_tokens := t_count - tail_target
	tail_bytes := 0
	tokens_seen = 0
	for tail_bytes < len(content) && tokens_seen < skip_tokens {
		_, width := match_token(tok, content[tail_bytes:])
		tail_bytes += width
		tokens_seen += 1
	}

	b := strings.builder_make(allocator)
	strings.write_string(&b, content[:head_bytes])
	strings.write_string(&b, marker_str)
	if tail_bytes < len(content) {
		strings.write_string(&b, content[tail_bytes:])
	}

	return strings.to_string(b)
}

// Garante total_tokens <= token_budget podando as mensagens de menor score
// final. Âncoras (nunca podadas): messages[0] se role == "system", e a
// última mensagem (prompt atual do usuário). Preserva a ordem cronológica
// das sobreviventes.
//
// atomic_tool_pairing (Fase 6): se verdadeiro, mensagens de assistente contendo
// tool_calls e as respostas correspondentes de role == "tool" são agrupadas
// atomicamente: ou todas são mantidas ou todas são podadas juntas, impedindo
// erros 400 por orfandade de IDs. Se qualquer membro for âncora, o grupo inteiro
// é protegido como âncora.
window_enforce :: proc(
	ctx: ^Chat_Context,
	token_budget: u32,
	allocator: mem.Allocator,
	alpha := RECENCY_ALPHA,
	atomic_tool_pairing := false,
) -> (pruned: int) {
	n := len(ctx.messages)
	total := total_tokens(ctx)
	if n == 0 || total <= token_budget {
		return 0
	}

	is_anchor := make([]bool, n, allocator)
	if ctx.messages[0].role == "system" {
		is_anchor[0] = true
	}
	is_anchor[n - 1] = true

	group_id := make([]int, n, allocator)
	for i in 0 ..< n {
		group_id[i] = i
	}

	if atomic_tool_pairing {
		call_to_asst := make(map[string]int, allocator)
		for i in 0 ..< n {
			m := ctx.messages[i]
			if m.role == "assistant" && len(m.tool_calls) > 0 {
				for tc in m.tool_calls {
					if len(tc.id) > 0 {
						call_to_asst[tc.id] = i
					}
				}
			} else if m.role == "tool" && len(m.tool_call_id) > 0 {
				if asst_idx, found := call_to_asst[m.tool_call_id]; found {
					group_id[i] = group_id[asst_idx]
				}
			}
		}

		// Se qualquer membro do grupo for âncora, o grupo inteiro vira âncora
		for i in 0 ..< n {
			if is_anchor[i] {
				gid := group_id[i]
				for j in 0 ..< n {
					if group_id[j] == gid {
						is_anchor[j] = true
					}
				}
			}
		}
	}

	// Agrupa candidatos para poda
	Group_Info :: struct {
		gid:       int,
		score:     f32,
		is_anchor: bool,
	}

	seen_groups := make(map[int]int, allocator)
	groups := make([dynamic]Group_Info, 0, n, allocator)

	for i in 0 ..< n {
		gid := group_id[i]
		s := final_score(ctx.scores[i], alpha)
		if g_idx, exists := seen_groups[gid]; exists {
			g := &groups[g_idx]
			if s < g.score {
				g.score = s
			}
			if is_anchor[i] {
				g.is_anchor = true
			}
		} else {
			seen_groups[gid] = len(groups)
			append(&groups, Group_Info{
				gid       = gid,
				score     = s,
				is_anchor = is_anchor[i],
			})
		}
	}

	slice.sort_by(groups[:], proc(a, b: Group_Info) -> bool { return a.score < b.score })

	remove := make([]bool, n, allocator)
	for g in groups {
		if total <= token_budget {
			break
		}
		if g.is_anchor {
			continue
		}
		for i in 0 ..< n {
			if group_id[i] == g.gid {
				remove[i] = true
				total -= ctx.scores[i].token_count
				pruned += 1
			}
		}
	}

	if pruned == 0 {
		return 0
	}

	// Compactação in-place preservando ordem cronológica
	w := 0
	for i in 0 ..< n {
		if remove[i] {
			continue
		}
		ctx.messages[w] = ctx.messages[i]
		ctx.scores[w] = ctx.scores[i]
		ctx.term_stats[w] = ctx.term_stats[i]
		w += 1
	}
	resize(&ctx.messages, w)
	resize(&ctx.scores, w)
	resize(&ctx.term_stats, w)
	for i in 0 ..< w {
		ctx.scores[i].msg_index = i
	}
	return
}
