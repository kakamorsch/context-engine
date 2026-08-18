package engine

import "core:mem"
import "core:testing"

// Helper local: monta um contexto com system + 3 intermediárias + última,
// com scores controlados diretamente (window_enforce consome scores prontos).
make_window_ctx :: proc(alloc: mem.Allocator, tok: ^Tokenizer) -> Chat_Context {
	ctx := chat_context_init(alloc)
	push_message(&ctx, tok, "system", "hello")    // âncora (1 token)
	push_message(&ctx, tok, "user", "hello")      // m1 (1 token)
	push_message(&ctx, tok, "assistant", "world") // m2 (1 token)
	push_message(&ctx, tok, "user", "hello")      // m3 (1 token)
	push_message(&ctx, tok, "user", "hello")      // última: âncora (1 token)
	return ctx
}

@(test)
test_window_preserva_ancoras_e_ordem :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := make_window_ctx(alloc, &tok)
	pruned := window_enforce(&ctx, 2, alloc) // só cabem as 2 âncoras

	testing.expect_value(t, pruned, 3)
	testing.expect_value(t, len(ctx.messages), 2)
	testing.expect(t, ctx.messages[0].role == "system", "âncora system perdida")
	testing.expect_value(t, total_tokens(&ctx), 2)
	// msg_index renumerado.
	testing.expect_value(t, ctx.scores[0].msg_index, 0)
	testing.expect_value(t, ctx.scores[1].msg_index, 1)
	// term_stats compactado junto.
	testing.expect_value(t, len(ctx.term_stats), 2)
}

@(test)
test_window_poda_pior_score_primeiro :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := make_window_ctx(alloc, &tok)
	// m1 relevante, m2 irrelevante, m3 mediano (stat e recency altos/baixos).
	ctx.scores[1].statistical_score = 0.9
	ctx.scores[1].recency_weight = 0.9
	ctx.scores[2].statistical_score = 0.0
	ctx.scores[2].recency_weight = 0.0
	ctx.scores[3].statistical_score = 0.5
	ctx.scores[3].recency_weight = 0.5

	pruned := window_enforce(&ctx, 4, alloc) // remove apenas 1 (total 5 -> 4)

	testing.expect_value(t, pruned, 1)
	testing.expect_value(t, len(ctx.messages), 4)
	// m2 (assistant, "world") era o pior: removido; m1 e m3 permanecem em ordem.
	testing.expect(t, ctx.messages[1].role == "user")
	testing.expect(t, ctx.messages[2].role == "user")
	testing.expect(t, ctx.messages[3].role == "user")
	testing.expect_value(t, total_tokens(&ctx), 4)
}

@(test)
test_window_sem_poda_quando_cabe :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := make_window_ctx(alloc, &tok)
	pruned := window_enforce(&ctx, 100, alloc)

	testing.expect_value(t, pruned, 0)
	testing.expect_value(t, len(ctx.messages), 5)
}
