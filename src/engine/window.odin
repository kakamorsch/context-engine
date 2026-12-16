package engine

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"

// Ajusta um índice de fim de slice para nunca cortar no meio de um caractere UTF-8.
@(private)
snap_utf8_end :: proc(s: string, pos: int) -> int {
	p := pos
	if p >= len(s) {
		return len(s)
	}
	for p > 0 && (s[p] & 0xC0) == 0x80 {
		p -= 1
	}
	return p
}

// Ajusta um índice de início de slice para nunca começar num byte de continuação UTF-8.
@(private)
snap_utf8_start :: proc(s: string, pos: int) -> int {
	p := pos
	for p < len(s) && (s[p] & 0xC0) == 0x80 {
		p += 1
	}
	return p
}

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

	marker_str := fmt.aprintf("\n\n[... %d tokens truncados ...]\n\n", t_count - max_tokens, allocator = allocator)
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
			return strings.clone(content[:snap_utf8_end(content, bytes)], allocator)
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
	head_bytes = snap_utf8_end(content, head_bytes)

	skip_tokens := t_count - tail_target
	tail_bytes := 0
	tokens_seen = 0
	for tail_bytes < len(content) && tokens_seen < skip_tokens {
		_, width := match_token(tok, content[tail_bytes:])
		tail_bytes += width
		tokens_seen += 1
	}
	tail_bytes = snap_utf8_start(content, tail_bytes)

	// Estratégia 4 (RTK-inspired): se houver linhas de erro/falha no trecho
	// intermediário descartado e orçamento suficiente (>= 80 tokens), preserva
	// um extrato de alto sinal do meio (30% head / 35% erros / 35% tail).
	if available >= 80 && tail_bytes > head_bytes {
		mid_slice := content[head_bytes:tail_bytes]
		err_b := strings.builder_make(allocator)
		err_budget := (available * 35) / 100
		err_tokens_used := 0
		has_errors := false

		line_start := 0
		for i := 0; i <= len(mid_slice); i += 1 {
			if i == len(mid_slice) || mid_slice[i] == '\n' {
				line := mid_slice[line_start:i]
				line_start = i + 1
				if is_high_signal_error_line(line) {
					lt := int(count_tokens(tok, line)) + 1
					if err_tokens_used + lt <= err_budget {
						if has_errors {
							strings.write_byte(&err_b, '\n')
						}
						strings.write_string(&err_b, line)
						err_tokens_used += lt
						has_errors = true
					}
				}
			}
		}

		if has_errors {
			err_header := "\n[... linhas de erro preservadas do trecho truncado ...]\n"
			extra_overhead := int(count_tokens(tok, err_header)) + err_tokens_used
			rem := available - extra_overhead
			if rem > 8 {
				h_target := rem / 2
				t_target := rem - h_target

				hb := 0
				ts := 0
				for hb < len(content) && ts < h_target {
					_, width := match_token(tok, content[hb:])
					hb += width
					ts += 1
				}
				hb = snap_utf8_end(content, hb)

				sk := t_count - t_target
				tb := 0
				ts = 0
				for tb < len(content) && ts < sk {
					_, width := match_token(tok, content[tb:])
					tb += width
					ts += 1
				}
				tb = snap_utf8_start(content, tb)

				b := strings.builder_make(allocator)
				strings.write_string(&b, content[:hb])
				strings.write_string(&b, err_header)
				strings.write_string(&b, strings.to_string(err_b))
				strings.write_string(&b, marker_str)
				if tb < len(content) {
					strings.write_string(&b, content[tb:])
				}
				return strings.to_string(b)
			}
		}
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
	anchor_first_user := false,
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
	if anchor_first_user {
		for i in 0 ..< n {
			if ctx.messages[i].role == "user" {
				is_anchor[i] = true
				break
			}
		}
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
