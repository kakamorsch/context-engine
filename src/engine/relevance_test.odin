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
