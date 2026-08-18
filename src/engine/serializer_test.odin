package engine

import "core:strings"
import "core:testing"

@(test)
test_needs_quotes :: proc(t: ^testing.T) {
	testing.expect(t, !needs_quotes("hello"), "texto simples não precisa de aspas")
	testing.expect(t, needs_quotes("a,b"), "vírgula exige aspas")
	testing.expect(t, needs_quotes("a\nb"), "quebra de linha exige aspas")
	testing.expect(t, needs_quotes("a\"b"), "aspas internas exigem aspas")
}

@(test)
test_serialize_json_formato :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)
	push_message_raw(&ctx, "user", "hello")
	push_message_raw(&ctx, "assistant", "world")

	out := serialize_json(&ctx, alloc)
	expected := `{"messages":[{"role":"user","content":"hello"},{"role":"assistant","content":"world"}]}`
	testing.expect(t, out == expected, "JSON fora do formato esperado")
}

@(test)
test_serialize_json_escape :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)
	push_message_raw(&ctx, "user", "linha1\ndiz \"oi\"\te \\fim\\")

	out := serialize_json(&ctx, alloc)
	expected := `{"messages":[{"role":"user","content":"linha1\ndiz \"oi\"\te \\fim\\"}]}`
	testing.expect(t, out == expected, "escape JSON incorreto")
	testing.expect(t, strings.contains(out, `\n`), "newline deveria vir escapado")
}

@(test)
test_serialize_toon_formato :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)
	push_message_raw(&ctx, "user", "hello")
	push_message_raw(&ctx, "assistant", "world")

	out := serialize_toon(&ctx, alloc)
	expected := "messages[2]{role,content}:\n  user,hello\n  assistant,world\n"
	testing.expect(t, out == expected, "TOON fora do formato esperado")
}

@(test)
test_serialize_toon_escape_tabular :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)
	push_message_raw(&ctx, "user", "preciso otimizar tokens, urgente")

	out := serialize_toon(&ctx, alloc)
	// Conteúdo com vírgula deve vir citado e escapado.
	testing.expect(t, strings.contains(out, `user,"preciso otimizar tokens, urgente"`),
		"valor com vírgula deveria ser citado")
}

@(test)
test_serialize_preserva_ordem_pos_janela :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := make_window_ctx(alloc, &tok) // system + 3 intermediárias + última
	pruned := window_enforce(&ctx, 3, alloc) // remove 2 intermediárias
	testing.expect_value(t, pruned, 2)

	out := serialize_toon(&ctx, alloc)
	testing.expect(t, strings.contains(out, "messages[3]{role,content}:"),
		"header deveria refletir as 3 sobreviventes")
	lines := 0
	rest := out
	for _ in strings.split_lines_iterator(&rest) {
		lines += 1
	}
	testing.expect_value(t, lines, 4) // header + 3 sobreviventes
	testing.expect(t, strings.contains(out, "  system,hello"), "âncora system ausente")
}

@(test)
test_serialize_tron_formato :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)
	push_message_raw(&ctx, "user", "hello")
	push_message_raw(&ctx, "assistant", "world")

	out := serialize_tron(&ctx, alloc)
	expected := "class A: role,content\n\n{\"messages\":[A(\"user\",\"hello\"),A(\"assistant\",\"world\")]}"
	testing.expect(t, out == expected, "TRON fora do formato esperado")
}
