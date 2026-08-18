package engine

import "core:mem"
import "core:slice"

// Garante total_tokens <= token_budget podando as mensagens de menor score
// final. Âncoras (nunca podadas): messages[0] se role == "system", e a
// última mensagem (prompt atual do usuário). Preserva a ordem cronológica
// das sobreviventes. Se nem as âncoras couberem no orçamento, poda todo o
// resto e retorna ainda acima do budget (decisão documentada: nunca dropar
// âncoras).
window_enforce :: proc(ctx: ^Chat_Context, token_budget: u32, allocator: mem.Allocator,
	alpha := RECENCY_ALPHA) -> (pruned: int) {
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

	// Ordena candidatos por score final crescente. Odin não tem closures:
	// o comparador ordena structs {index, score} autocontidas.
	Entry :: struct {
		index: int,
		score: f32,
	}
	entries := make([]Entry, n, allocator)
	for i in 0 ..< n {
		entries[i] = Entry{index = i, score = final_score(ctx.scores[i], alpha)}
	}
	slice.sort_by(entries, proc(a, b: Entry) -> bool { return a.score < b.score })

	remove := make([]bool, n, allocator)
	for e in entries {
		if total <= token_budget {
			break
		}
		if is_anchor[e.index] {
			continue
		}
		remove[e.index] = true
		total -= ctx.scores[e.index].token_count
		pruned += 1
	}
	if pruned == 0 {
		return 0
	}

	// Compactação in-place preservando ordem; os três arrays andam juntos.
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
