package engine

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"

// Servidor TCP mínimo para testes do cliente HTTP: aceita UMA conexão,
// consome o request e responde com bytes enlatados (chunked ou não).
Test_Server :: struct {
	listener:     net.TCP_Socket,
	port:         int,
	response:     string,
	captured_for: rawptr, // se não-nil, ^[dynamic]u8 que recebe o request cru
}

test_server_run :: proc(data: rawptr) {
	srv := cast(^Test_Server)data
	client, _, err := net.accept_tcp(srv.listener)
	if err != nil {
		return
	}
	defer net.close(client)

	// Consome o request (headers + body pequeno de teste, um recv basta).
	buf: [8192]u8
	net.recv_tcp(client, buf[:])
	net.send_tcp(client, transmute([]u8)srv.response)
}

// Variante que captura o request cru em srv.captured_for antes de responder.
test_server_capture_run :: proc(data: rawptr) {
	srv := cast(^Test_Server)data
	client, _, err := net.accept_tcp(srv.listener)
	if err != nil {
		return
	}
	defer net.close(client)

	buf: [8192]u8
	n, _ := net.recv_tcp(client, buf[:])
	captured := cast(^[dynamic]u8)srv.captured_for
	append(captured, ..buf[:n])
	net.send_tcp(client, transmute([]u8)srv.response)
}

// Sobe o servidor numa thread com porta efêmera. Retorna a thread pronta
// para join após o cliente terminar.
test_server_start :: proc(t: ^testing.T, response: string) -> (^thread.Thread, ^Test_Server) {
	srv := new(Test_Server, context.temp_allocator)
	srv.response = response
	listener, err := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	testing.expect(t, err == nil, "listen_tcp falhou")
	srv.listener = listener
	ep, ep_err := net.bound_endpoint(listener)
	testing.expect(t, ep_err == nil, "bound_endpoint falhou")
	srv.port = ep.port
	return thread.create_and_start_with_data(srv, test_server_run), srv
}

// Coletor de chunks do cliente.
Chunk_Collector :: struct {
	body:  [dynamic]u8,
	calls: int,
}

chunk_collect_cb :: proc(user: rawptr, chunk: []u8) {
	c := cast(^Chunk_Collector)user
	append(&c.body, ..chunk)
	c.calls += 1
}

@(test)
test_http_post_stream_chunked :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	sse_body := "data: {\"choices\":[{\"delta\":{\"content\":\"Hel\"}}]}\n\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\"lo\"}}]}\n\n" +
		"data: [DONE]\n\n"
	// Resposta chunked com o SSE partido em 3 chunks de propósito.
	n := len(sse_body)
	response := fmt.tprintf(
		"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" +
		"%x\r\n%s\r\n%x\r\n%s\r\n0\r\n\r\n",
		5, sse_body[:5], n - 5, sse_body[5:],
	)
	thr, srv := test_server_start(t, response)
	defer net.close(srv.listener)

	c := Chunk_Collector{body = make([dynamic]u8, alloc)}
	url := fmt.tprintf("http://127.0.0.1:%d/v1/chat/completions", srv.port)
	status, ok := http_post_stream(alloc, url, {"Content-Type: application/json"}, `{"stream":true}`, chunk_collect_cb, &c)

	thread.join(thr)
	thread.destroy(thr)

	testing.expect(t, ok, "http_post_stream falhou")
	testing.expect_value(t, status, 200)
	testing.expect_value(t, c.calls, 2)
	testing.expect(t, string(c.body[:]) == sse_body, "corpo de-chunked diverge do SSE enviado")
}

@(test)
test_http_post_stream_content_length :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	body := "resposta fixa sem chunking"
	response := fmt.tprintf(
		"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: %d\r\n\r\n%s",
		len(body), body,
	)
	thr, srv := test_server_start(t, response)
	defer net.close(srv.listener)

	c := Chunk_Collector{body = make([dynamic]u8, alloc)}
	url := fmt.tprintf("http://127.0.0.1:%d/", srv.port)
	status, ok := http_post_stream(alloc, url, nil, "x", chunk_collect_cb, &c)

	thread.join(thr)
	thread.destroy(thr)

	testing.expect(t, ok, "http_post_stream falhou")
	testing.expect_value(t, status, 200)
	testing.expect(t, string(c.body[:]) == body, "corpo content-length diverge")
}

@(test)
test_http_status_de_erro :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	response := "HTTP/1.1 500 Internal Server Error\r\nContent-Length: 4\r\n\r\noops"
	thr, srv := test_server_start(t, response)
	defer net.close(srv.listener)

	c := Chunk_Collector{body = make([dynamic]u8, alloc)}
	url := fmt.tprintf("http://127.0.0.1:%d/", srv.port)
	status, ok := http_post_stream(alloc, url, nil, "x", chunk_collect_cb, &c)

	thread.join(thr)
	thread.destroy(thr)

	// Transporte ok, mas o status HTTP reflete o erro do servidor.
	testing.expect(t, ok, "transporte deveria ter sucesso")
	testing.expect_value(t, status, 500)
	testing.expect(t, string(c.body[:]) == "oops", "corpo de erro não encaminhado")
}

@(test)
test_http_conexao_recusada :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	c := Chunk_Collector{body = make([dynamic]u8, alloc)}
	// Porta 1: sem listener, conexão recusada.
	status, ok := http_post_stream(alloc, "http://127.0.0.1:1/", nil, "x", chunk_collect_cb, &c)

	testing.expect(t, !ok, "deveria falhar com conexão recusada")
	testing.expect_value(t, status, 0)
	testing.expect_value(t, c.calls, 0)
}

@(test)
test_http_request_bem_formado :: proc(t: ^testing.T) {
	// O servidor captura o request cru e validamos método, path, Host e body.
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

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

	c := Chunk_Collector{body = make([dynamic]u8, alloc)}
	url := fmt.tprintf("http://127.0.0.1:%d/v1/chat/completions", srv.port)
	_, ok := http_post_stream(alloc, url, {"Authorization: Bearer k"}, `{"m":1}`, chunk_collect_cb, &c)

	thread.join(thr)
	thread.destroy(thr)

	testing.expect(t, ok, "http_post_stream falhou")
	req := string(captured[:])
	testing.expect(t, strings.has_prefix(req, "POST /v1/chat/completions HTTP/1.1\r\n"), "request line incorreta")
	testing.expect(t, strings.contains(req, "\r\nHost: 127.0.0.1:"), "header Host ausente")
	testing.expect(t, strings.contains(req, "\r\nAuthorization: Bearer k\r\n"), "header custom ausente")
	testing.expect(t, strings.contains(req, "\r\nContent-Length: 7\r\n"), "Content-Length do body ausente")
	testing.expect(t, strings.has_suffix(req, "\r\n\r\n{\"m\":1}"), "body ausente no request")
}

@(test)
test_https_conexao_recusada :: proc(t: ^testing.T) {
	// Porta fechada: o caminho vendor:curl deve falhar limpo (ok=false,
	// status 0), sem panic nem vazamento fora da arena.
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	c := Chunk_Collector{body = make([dynamic]u8, alloc)}
	status, ok := http_post_stream(alloc, "https://127.0.0.1:1/", nil, "x", chunk_collect_cb, &c)

	testing.expect(t, !ok, "https em porta fechada deveria falhar")
	testing.expect_value(t, status, 0)
}

@(test)
test_https_integracao_real :: proc(t: ^testing.T) {
	// Integração opcional contra endpoint TLS real. Gated: só roda com
	// CE_TEST_HTTPS=1 e CE_TEST_URL apontando para um endpoint que responda
	// qualquer corpo (ex.: https://postman-echo.com/post).
	url, has_url := os.lookup_env("CE_TEST_URL", context.temp_allocator)
	enabled, _ := os.lookup_env("CE_TEST_HTTPS", context.temp_allocator)
	if enabled != "1" || !has_url {
		return // pulado por padrão: CI/dev sem rede externa não quebra
	}

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	c := Chunk_Collector{body = make([dynamic]u8, alloc)}
	status, ok := http_post_stream(alloc, url, {"Content-Type: application/json"}, "{}", chunk_collect_cb, &c)

	testing.expect(t, ok, "https real falhou")
	testing.expect(t, status >= 200 && status < 300, "status inesperado no endpoint real")
	testing.expect(t, len(c.body) > 0, "corpo vazio do endpoint real")
}
