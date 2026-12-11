package engine

import "core:testing"

TEST_VOCAB_PATH :: "data/test_vocab.bpe" // relativo ao cwd de onde `odin test` é invocado

@(test)
test_push_message_preserva_ordem_e_conteudo :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello")
	push_message(&ctx, &tok, "assistant", "world")

	testing.expect_value(t, len(ctx.messages), 2)
	testing.expect(t, ctx.messages[0].role == "user")
	testing.expect(t, ctx.messages[0].content == "hello")
	testing.expect(t, ctx.messages[1].role == "assistant")
	testing.expect(t, ctx.messages[1].content == "world")
	testing.expect_value(t, ctx.scores[0].msg_index, 0)
	testing.expect_value(t, ctx.scores[1].msg_index, 1)
}

@(test)
test_push_message_eh_zero_copy :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	// Buffer original que vive na arena; push_message não pode copiá-lo.
	buf := make([]u8, 5, alloc)
	copy(buf, "hello")
	original := string(buf)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", original)

	msg := ctx.messages[0]
	testing.expect(t, raw_data(msg.content) == raw_data(original),
		"content foi copiado; esperado slice zero-copy do buffer original")
}

@(test)
test_tokenizer_longest_match :: proc(t: ^testing.T) {
	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)

	// "hello world" -> [hello, ' ', world] = [0, 1, 2]
	ids := encode(&tok, "hello world", request_arena_allocator(&arena))
	testing.expect_value(t, len(ids), 3)
	testing.expect_value(t, ids[0], 0)
	testing.expect_value(t, ids[1], 1)
	testing.expect_value(t, ids[2], 2)

	// Longest-match: "ab" (id 5) vence "a" (id 3) + "b" (id 4).
	ids2 := encode(&tok, "ab", request_arena_allocator(&arena))
	testing.expect_value(t, len(ids2), 1)
	testing.expect_value(t, ids2[0], 5)
}

@(test)
test_tokenizer_fallback_byte_unico :: proc(t: ^testing.T) {
	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)

	// "abc": casa "ab" (id 5); 'c' não existe no vocab -> fallback id = u32('c') = 99.
	ids := encode(&tok, "abc", request_arena_allocator(&arena))
	testing.expect_value(t, len(ids), 2)
	testing.expect_value(t, ids[0], 5)
	testing.expect_value(t, ids[1], 99)
}

@(test)
test_total_tokens :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello world") // 3 tokens
	push_message(&ctx, &tok, "assistant", "hello")   // 1 token

	testing.expect_value(t, ctx.scores[0].token_count, 3)
	testing.expect_value(t, ctx.scores[1].token_count, 1)
	testing.expect_value(t, total_tokens(&ctx), 4)
}

@(test)
test_arena_reset_permite_reuso :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)

	// Dois ciclos de requisição na mesma arena: aloca, reseta, aloca de novo.
	for _ in 0 ..< 2 {
		alloc := request_arena_allocator(&arena)
		buf := make([]u8, 1024, alloc)
		testing.expect(t, len(buf) == 1024, "alocação na arena falhou")
		request_arena_reset(&arena)
	}
}

@(test)
test_term_stats_histogram_small_and_large_paths :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	// 1. Caminho pequeno (L1 stack fast-path, n <= 1024) incluindo id == 0 e ids > 16 bits
	small := []u32{90000, 0, 5, 90000, 0, 0, 70000, 5}
	ts_small := term_stats_build(small, alloc)
	testing.expect_value(t, ts_small.total, u32(len(small)))
	testing.expect_value(t, len(ts_small.ids), 4)
	testing.expect_value(t, ts_small.ids[0], u32(0))
	testing.expect_value(t, ts_small.counts[0], u32(3))
	testing.expect_value(t, ts_small.ids[1], u32(5))
	testing.expect_value(t, ts_small.counts[1], u32(2))
	testing.expect_value(t, ts_small.ids[2], u32(70000))
	testing.expect_value(t, ts_small.counts[2], u32(1))
	testing.expect_value(t, ts_small.ids[3], u32(90000))
	testing.expect_value(t, ts_small.counts[3], u32(2))

	// 2. Caminho grande (radix adaptativo na arena, n > 1024) com 3 e 4 passes
	large := make([]u32, 1500, alloc)
	for i in 0 ..< 1500 {
		switch i % 3 {
		case 0:
			large[i] = 100
		case 1:
			large[i] = 95000
		case 2:
			large[i] = 0x80012345 // força 4 passes (bit 31 ativo como stem hash)
		}
	}
	ts_large := term_stats_build(large, alloc)
	testing.expect_value(t, ts_large.total, u32(1500))
	testing.expect_value(t, len(ts_large.ids), 3)
	testing.expect_value(t, ts_large.ids[0], u32(100))
	testing.expect_value(t, ts_large.counts[0], u32(500))
	testing.expect_value(t, ts_large.ids[1], u32(95000))
	testing.expect_value(t, ts_large.counts[1], u32(500))
	testing.expect_value(t, ts_large.ids[2], u32(0x80012345))
	testing.expect_value(t, ts_large.counts[2], u32(500))
}
