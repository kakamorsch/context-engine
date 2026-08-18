package engine

import "core:testing"

@(test)
test_term_stats_build_rle :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	// "hello hello" -> tokens [0, 1, 0] (hello, espaço, hello)
	tokens := encode(&tok, "hello hello", alloc)
	ts := term_stats_build(tokens, alloc)

	testing.expect_value(t, ts.total, 3)
	testing.expect_value(t, len(ts.ids), 2) // ids únicos: 0 e 1
	testing.expect_value(t, term_stats_tf(&ts, 0), 2) // hello x2
	testing.expect_value(t, term_stats_tf(&ts, 1), 1) // espaço x1
	testing.expect_value(t, term_stats_tf(&ts, 999), 0) // ausente
}

@(test)
test_push_message_cacheia_term_stats :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello world")

	testing.expect_value(t, len(ctx.term_stats), 1)
	testing.expect_value(t, ctx.term_stats[0].total, 3)
	testing.expect_value(t, ctx.scores[0].token_count, 3)
}

@(test)
test_rank_messages_bm25 :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello world")
	push_message(&ctx, &tok, "user", "hello hello")

	rank_messages(&ctx, 1, alloc)

	// BM25 normalizado: m1 (mais ocorrências do termo da query) vence m0.
	testing.expect(t, ctx.scores[1].statistical_score > ctx.scores[0].statistical_score,
		"mensagem com mais TF da query deveria pontuar mais")
	testing.expect_value(t, ctx.scores[1].statistical_score, 1.0)
	testing.expect(t, abs(ctx.scores[0].statistical_score - 0.8421) < 0.01,
		"BM25_norm de m0 fora do esperado (0.8421)")
}

@(test)
test_rank_messages_recency :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello world")
	push_message(&ctx, &tok, "user", "hello hello")

	rank_messages(&ctx, 1, alloc)

	// Δt=0 -> e^0 = 1; Δt=1 -> e^-0.15 ≈ 0.8607.
	testing.expect_value(t, ctx.scores[1].recency_weight, 1.0)
	testing.expect(t, abs(ctx.scores[0].recency_weight - 0.8607) < 0.001,
		"recency_weight de m0 fora do esperado (e^-0.15)")

	// Combinação por soma ponderada.
	s := final_score(ctx.scores[0])
	expected := (1 - RECENCY_ALPHA) * ctx.scores[0].statistical_score +
		RECENCY_ALPHA * ctx.scores[0].recency_weight
	testing.expect(t, abs(s - expected) < 1e-6, "final_score diverge da fórmula")
}
