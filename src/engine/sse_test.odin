package engine

import "core:mem"
import "core:testing"

// Coletor de texto para os testes do parser SSE: acumula todos os deltas
// despachados pelo callback e conta invocações.
SSE_Collector :: struct {
	text:  [dynamic]u8,
	calls: int,
	alloc: mem.Allocator,
}

sse_collector_init :: proc(alloc: mem.Allocator) -> SSE_Collector {
	return SSE_Collector{text = make([dynamic]u8, alloc), alloc = alloc}
}

sse_collect_cb :: proc(user: rawptr, text: string) {
	c := cast(^SSE_Collector)user
	append(&c.text, ..transmute([]u8)text)
	c.calls += 1
}

sse_collector_text :: proc(c: ^SSE_Collector) -> string {
	return string(c.text[:])
}

@(test)
test_sse_evento_unico :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	p := sse_parser_init(alloc)
	c := sse_collector_init(alloc)

	chunk := "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\n"
	done := sse_parser_feed(&p, transmute([]u8)chunk, sse_collect_cb, &c)

	testing.expect(t, !done, "não deveria sinalizar done")
	testing.expect_value(t, c.calls, 1)
	testing.expect(t, sse_collector_text(&c) == "Hello", "content extraído incorreto")
}

@(test)
test_sse_multiplos_eventos_um_chunk :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	p := sse_parser_init(alloc)
	c := sse_collector_init(alloc)

	chunk := "data: {\"choices\":[{\"delta\":{\"content\":\"Hello\"}}]}\n\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\", world\"}}]}\n\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\"!\"}}]}\n\n"
	done := sse_parser_feed(&p, transmute([]u8)chunk, sse_collect_cb, &c)

	testing.expect(t, !done, "não deveria sinalizar done")
	testing.expect_value(t, c.calls, 3)
	testing.expect(t, sse_collector_text(&c) == "Hello, world!", "concatenação dos deltas incorreta")
	// Eventos completos dentro do chunk: carry deve ficar vazio (zero cópia).
	testing.expect_value(t, len(p.carry), 0)
}

@(test)
test_sse_byte_a_byte :: proc(t: ^testing.T) {
	// Pior caso de fragmentação TCP: um byte por feed, incluindo UTF-8
	// multi-byte partido no meio ("é" = 0xC3 0xA9).
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	p := sse_parser_init(alloc)
	c := sse_collector_init(alloc)

	stream := "data: {\"choices\":[{\"delta\":{\"content\":\"café\"}}]}\n\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\" ☕\"}}]}\n\n" +
		"data: [DONE]\n\n"
	bytes := transmute([]u8)stream

	done := false
	for i in 0 ..< len(bytes) {
		if sse_parser_feed(&p, bytes[i:i+1], sse_collect_cb, &c) {
			done = true
		}
	}

	testing.expect(t, done, "[DONE] não detectado")
	testing.expect_value(t, c.calls, 2)
	testing.expect(t, sse_collector_text(&c) == "café ☕", "UTF-8 corrompido na fragmentação byte-a-byte")
}

@(test)
test_sse_eventos_sem_content :: proc(t: ^testing.T) {
	// Chunks de role, delta vazio e finish_reason não despacham texto.
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	p := sse_parser_init(alloc)
	c := sse_collector_init(alloc)

	stream := "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\"\"}}]}\n\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n" +
		"data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" +
		"data: [DONE]\n\n"

	done := sse_parser_feed(&p, transmute([]u8)stream, sse_collect_cb, &c)

	testing.expect(t, done, "[DONE] não detectado")
	testing.expect_value(t, c.calls, 1) // só o delta "ok" (vazio não despacha)
	testing.expect(t, sse_collector_text(&c) == "ok", "texto incorreto")
}

@(test)
test_sse_unescape_json :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	p := sse_parser_init(alloc)
	c := sse_collector_init(alloc)

	// \" \\ \n \t \/ + é (\u00e9) + surrogate pair U+1F600 (😀)
	stream := `data: {"choices":[{"delta":{"content":"a\"b\\c\nd\te\/fé😀"}}]}` + "\n\n"
	done := sse_parser_feed(&p, transmute([]u8)stream, sse_collect_cb, &c)

	testing.expect(t, !done, "não deveria sinalizar done")
	expected := "a\"b\\c\nd\te/fé😀"
	testing.expect(t, sse_collector_text(&c) == expected, "unescape JSON incorreto")
}

@(test)
test_sse_done_partido_entre_chunks :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	p := sse_parser_init(alloc)
	c := sse_collector_init(alloc)

	d1 := sse_parser_feed(&p, transmute([]u8)string("data: [DO"), sse_collect_cb, &c)
	d2 := sse_parser_feed(&p, transmute([]u8)string("NE]\n\n"), sse_collect_cb, &c)

	testing.expect(t, !d1, "done prematuro no chunk parcial")
	testing.expect(t, d2, "[DONE] partido entre chunks não detectado")
	testing.expect_value(t, c.calls, 0)
}

@(test)
test_sse_crlf :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	p := sse_parser_init(alloc)
	c := sse_collector_init(alloc)

	stream := "data: {\"choices\":[{\"delta\":{\"content\":\"oi\"}}]}\r\n\r\n" +
		"data: [DONE]\r\n\r\n"
	done := sse_parser_feed(&p, transmute([]u8)stream, sse_collect_cb, &c)

	testing.expect(t, done, "[DONE] com CRLF não detectado")
	testing.expect(t, sse_collector_text(&c) == "oi", "content com CRLF incorreto")
}

@(test)
test_sse_carry_nao_acumula :: proc(t: ^testing.T) {
	// Após muitos eventos completos, o carry não pode crescer sem bound
	// (vazamento por chunk dentro da arena).
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	p := sse_parser_init(alloc)
	c := sse_collector_init(alloc)

	event := "data: {\"choices\":[{\"delta\":{\"content\":\"x\"}}]}\n\n"
	for _ in 0 ..< 1000 {
		sse_parser_feed(&p, transmute([]u8)event, sse_collect_cb, &c)
	}

	testing.expect_value(t, c.calls, 1000)
	testing.expect_value(t, len(p.carry), 0)
}
