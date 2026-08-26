package engine

import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"

// Fim-a-fim local: servidor emite SSE chunked → stream_turn → Chat_Context
// ganha a mensagem assistant tokenizada, pronta para o próximo turno.
@(test)
test_stream_turn_fim_a_fim :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "system", "Você é conciso.")
	push_message(&ctx, &tok, "user", "hello")

	sse_body := "data: {\"choices\":[{\"delta\":{\"role\":\"assistant\"}}]}\n\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\"world\"}}]}\n\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\" hello\"}}]}\n\n" +
		"data: [DONE]\n\n"
	response := fmt.tprintf(
		"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" +
		"%x\r\n%s\r\n0\r\n\r\n",
		len(sse_body), sse_body,
	)
	thr, srv := test_server_start(t, response)
	defer net.close(srv.listener)

	pass := sse_collector_init(alloc)
	url := fmt.tprintf("http://127.0.0.1:%d/v1/chat/completions", srv.port)
	status, ok := stream_turn(&ctx, &tok, url, "", "test-model", sse_collect_cb, &pass)

	thread.join(thr)
	thread.destroy(thr)

	testing.expect(t, ok, "stream_turn falhou")
	testing.expect_value(t, status, 200)
	// Passthrough recebeu exatamente o texto acumulado.
	testing.expect(t, sse_collector_text(&pass) == "world hello", "passthrough diverge")
	// Contexto atualizado: assistant ao fim, arrays paralelos consistentes.
	testing.expect_value(t, len(ctx.messages), 3)
	testing.expect_value(t, len(ctx.scores), 3)
	testing.expect_value(t, len(ctx.term_stats), 3)
	last := ctx.messages[2]
	testing.expect(t, last.role == "assistant", "role da resposta incorreto")
	testing.expect(t, last.content == "world hello", "conteúdo acumulado incorreto")
	// Tokenização incremental rodou: token_count coerente com o vocab fixture.
	testing.expect(t, ctx.scores[2].token_count > 0, "token_count não preenchido")
	testing.expect_value(t, ctx.scores[2].msg_index, 2)
}

// Erro HTTP (ex.: 401/500): ok=false e o contexto NÃO é alterado.
@(test)
test_stream_turn_erro_http :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello")

	thr, srv := test_server_start(t, "HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n")
	defer net.close(srv.listener)

	url := fmt.tprintf("http://127.0.0.1:%d/v1/chat/completions", srv.port)
	status, ok := stream_turn(&ctx, &tok, url, "bad-key", "test-model")

	thread.join(thr)
	thread.destroy(thr)

	testing.expect(t, !ok, "status 4xx deveria retornar ok=false")
	testing.expect_value(t, status, 401)
	testing.expect_value(t, len(ctx.messages), 1) // sem mensagem assistant
}

// O body do request carrega o payload TOON do contexto (formato da Fase 3).
@(test)
test_stream_turn_envia_toon :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello")

	captured := new([dynamic]u8, context.temp_allocator)
	srv := new(Test_Server, context.temp_allocator)
	srv.response = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n"
	listener, err := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	testing.expect(t, err == nil, "listen_tcp falhou")
	srv.listener = listener
	ep, _ := net.bound_endpoint(listener)
	srv.port = ep.port
	srv.captured_for = captured
	thr := thread.create_and_start_with_data(srv, test_server_capture_run)
	defer net.close(srv.listener)

	url := fmt.tprintf("http://127.0.0.1:%d/v1/chat/completions", srv.port)
	_, ok := stream_turn(&ctx, &tok, url, "", "m")

	thread.join(thr)
	thread.destroy(thr)

	testing.expect(t, ok, "stream_turn falhou")
	req := string(captured[:])
	// TOON escapado dentro do JSON: header "messages[1]{role,content}:\n".
	testing.expect(t, strings.contains(req, `messages[1]{role,content}:\n`), "payload TOON ausente no body")
	testing.expect(t, strings.contains(req, `\"stream\":true`) || strings.contains(req, `"stream":true`), "flag stream ausente")
}
