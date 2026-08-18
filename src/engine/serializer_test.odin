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
