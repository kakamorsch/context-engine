package engine

import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"

@(test)
test_http_parse_request_head :: proc(t: ^testing.T) {
	raw_req := "POST /v1/chat/completions HTTP/1.1\r\n" +
		"Host: localhost:8080\r\n" +
		"Content-Type: application/json\r\n" +
		"Authorization: Bearer sk-secret-token\r\n" +
		"X-Context-Budget: 2048\r\n" +
		"Content-Length: 128\r\n" +
		"\r\n"

	head, ok := http_parse_request_head(raw_req)
	testing.expect(t, ok, "falha ao fazer parse do request head")
	testing.expect_value(t, head.method, HTTP_Method.POST)
	testing.expect_value(t, head.path, "/v1/chat/completions")
	testing.expect_value(t, head.version, "HTTP/1.1")
	testing.expect_value(t, head.host, "localhost:8080")
	testing.expect_value(t, head.content_type, "application/json")
	testing.expect_value(t, head.authorization, "Bearer sk-secret-token")
	testing.expect_value(t, head.budget_header, 2048)
	testing.expect_value(t, head.content_length, 128)
	testing.expect_value(t, head.is_chunked, false)

	// Teste de GET /health
	raw_health := "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
	health_head, h_ok := http_parse_request_head(raw_health)
	testing.expect(t, h_ok, "falha ao fazer parse do health head")
	testing.expect_value(t, health_head.method, HTTP_Method.GET)
	testing.expect_value(t, health_head.path, "/health")
	testing.expect_value(t, health_head.content_length, -1)
	testing.expect_value(t, health_head.budget_header, -1)
}

@(test)
test_parse_chat_completion_request :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "falha ao inicializar arena")
	defer request_arena_destroy(&arena)

	alloc := request_arena_allocator(&arena)

	json_body := `{"model":"llama3","stream":true,"messages":[{"role":"system","content":"Voce e um assistente"},{"role":"user","content":"Ola mundo"}]}`

	req, ok := parse_chat_completion_request(transmute([]u8)json_body, alloc)
	testing.expect(t, ok, "falha no parse_chat_completion_request")
	testing.expect_value(t, req.model, "llama3")
	testing.expect_value(t, req.stream, true)
	testing.expect_value(t, len(req.messages), 2)
	testing.expect_value(t, req.messages[0].role, "system")
	testing.expect_value(t, req.messages[0].content, "Voce e um assistente")
	testing.expect_value(t, req.messages[1].role, "user")
	testing.expect_value(t, req.messages[1].content, "Ola mundo")
}

Test_Server_State :: struct {
	listener: net.TCP_Socket,
	cfg:      Server_Config,
	count:    int,
}

test_server_worker :: proc(data: rawptr) {
	s := cast(^Test_Server_State)data
	for _ in 0 ..< s.count {
		client, _, err := net.accept_tcp(s.listener)
		if err != nil {
			return
		}
		server_handle_connection(client, &s.cfg)
	}
}

@(test)
test_server_endpoints_loopback :: proc(t: ^testing.T) {
	listener, err := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	testing.expect(t, err == nil, "falha ao criar listener loopback")
	defer net.close(listener)

	ep, _ := net.bound_endpoint(listener)

	state := Test_Server_State{
		listener = listener,
		count    = 3,
	}
	thr := thread.create_and_start_with_data(&state, test_server_worker)
	defer {
		thread.join(thr)
		thread.destroy(thr)
	}

	addr := fmt.tprintf("127.0.0.1:%d", ep.port)

	// 1. GET /health
	{
		client, derr := net.dial_tcp(addr)
		testing.expect(t, derr == nil, "falha ao conectar no servidor loopback")
		req_str := "GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
		net.send_tcp(client, transmute([]u8)req_str)

		buf: [1024]u8
		n, rerr := net.recv_tcp(client, buf[:])
		testing.expect(t, rerr == nil && n > 0, "falha ao ler resposta de /health")
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, "200 OK"), "esperado status 200 OK em /health")
		testing.expect(t, strings.contains(resp, "context-engine"), "esperado context-engine no corpo de /health")
		net.close(client)
	}

	// 2. GET /rota_inexistente -> 404 Not Found
	{
		client, derr := net.dial_tcp(addr)
		testing.expect(t, derr == nil, "falha ao conectar no servidor loopback")
		req_str := "GET /rota_inexistente HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
		net.send_tcp(client, transmute([]u8)req_str)

		buf: [1024]u8
		n, rerr := net.recv_tcp(client, buf[:])
		testing.expect(t, rerr == nil && n > 0, "falha ao ler resposta de rota inexistente")
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, "404 Not Found"), "esperado status 404 Not Found")
		net.close(client)
	}

	// 3. OPTIONS /v1/chat/completions -> 204 No Content
	{
		client, derr := net.dial_tcp(addr)
		testing.expect(t, derr == nil, "falha ao conectar no servidor loopback")
		req_str := "OPTIONS /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
		net.send_tcp(client, transmute([]u8)req_str)

		buf: [1024]u8
		n, rerr := net.recv_tcp(client, buf[:])
		testing.expect(t, rerr == nil && n > 0, "falha ao ler resposta OPTIONS")
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, "204 No Content"), "esperado status 204 No Content")
		net.close(client)
	}
}

// Mock de upstream que responde um stream SSE padrão
Mock_Upstream_State :: struct {
	listener: net.TCP_Socket,
	count:    int,
}

mock_upstream_worker :: proc(data: rawptr) {
	s := cast(^Mock_Upstream_State)data
	for _ in 0 ..< s.count {
		client, _, err := net.accept_tcp(s.listener)
		if err != nil {
			return
		}
		// Consome headers do request
		buf: [2048]u8
		net.recv_tcp(client, buf[:])

		event := "data: {\"choices\":[{\"delta\":{\"content\":\"Resposta do modelo\"}}]}\n\n"
		done := "data: [DONE]\n\n"
		resp := fmt.tprintf(
			"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" +
			"%x\r\n%s\r\n" +
			"%x\r\n%s\r\n" +
			"0\r\n\r\n",
			len(event), event,
			len(done), done,
		)
		net.send_tcp(client, transmute([]u8)resp)
		net.close(client)
	}
}

@(test)
test_proxy_chat_completions_pipeline :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load("data/test_vocab.bpe")
	testing.expect(t, tok_ok, "falha ao carregar tokenizer de teste")
	defer tokenizer_destroy(&tok)

	// 1. Inicia Upstream Mock Server
	up_listener, uerr := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	testing.expect(t, uerr == nil, "falha ao criar mock upstream listener")
	defer net.close(up_listener)
	up_ep, _ := net.bound_endpoint(up_listener)

	up_state := Mock_Upstream_State{
		listener = up_listener,
		count    = 2, // 1 para streaming, 1 para non-streaming
	}
	up_thr := thread.create_and_start_with_data(&up_state, mock_upstream_worker)
	defer {
		thread.join(up_thr)
		thread.destroy(up_thr)
	}

	upstream_url := fmt.tprintf("http://127.0.0.1:%d/v1/chat/completions", up_ep.port)

	// 2. Inicia Proxy Server
	proxy_listener, perr := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	testing.expect(t, perr == nil, "falha ao criar proxy listener")
	defer net.close(proxy_listener)
	proxy_ep, _ := net.bound_endpoint(proxy_listener)

	proxy_state := Test_Server_State{
		listener = proxy_listener,
		cfg = Server_Config{
			upstream_url   = upstream_url,
			tokenizer      = &tok,
			default_budget = 4096,
		},
		count = 2,
	}
	proxy_thr := thread.create_and_start_with_data(&proxy_state, test_server_worker)
	defer {
		thread.join(proxy_thr)
		thread.destroy(proxy_thr)
	}

	proxy_addr := fmt.tprintf("127.0.0.1:%d", proxy_ep.port)

	// Teste A: stream = true
	{
		client, derr := net.dial_tcp(proxy_addr)
		testing.expect(t, derr == nil, "falha ao conectar no proxy")
		payload := `{"model":"test-model","stream":true,"messages":[{"role":"system","content":"hello"},{"role":"user","content":"world"}]}`
		req_str := fmt.tprintf(
			"POST /v1/chat/completions HTTP/1.1\r\n" +
			"Host: localhost\r\n" +
			"Content-Type: application/json\r\n" +
			"Content-Length: %d\r\n\r\n%s",
			len(payload), payload,
		)
		net.send_tcp(client, transmute([]u8)req_str)

		buf: [4096]u8
		total_read := 0
		for {
			n, rerr := net.recv_tcp(client, buf[total_read:])
			if rerr != nil || n == 0 {
				break
			}
			total_read += n
		}
		resp := string(buf[:total_read])
		testing.expect(t, strings.contains(resp, "200 OK"), "esperado 200 OK do proxy no stream")
		testing.expect(t, strings.contains(resp, "Transfer-Encoding: chunked"), "esperado chunked transfer")
		testing.expect(t, strings.contains(resp, "X-Tokens-Original:"), "esperado header X-Tokens-Original")
		testing.expect(t, strings.contains(resp, "X-Tokens-TOON:"), "esperado header X-Tokens-TOON")
		testing.expect(t, strings.contains(resp, "Resposta do modelo"), "esperado conteudo do mock no stream")
		net.close(client)
	}

	// Teste B: stream = false
	{
		client, derr := net.dial_tcp(proxy_addr)
		testing.expect(t, derr == nil, "falha ao conectar no proxy (non-stream)")
		payload := `{"model":"test-model","stream":false,"messages":[{"role":"system","content":"hello"},{"role":"user","content":"world"}]}`
		req_str := fmt.tprintf(
			"POST /v1/chat/completions HTTP/1.1\r\n" +
			"Host: localhost\r\n" +
			"Content-Type: application/json\r\n" +
			"Content-Length: %d\r\n\r\n%s",
			len(payload), payload,
		)
		net.send_tcp(client, transmute([]u8)req_str)

		buf: [4096]u8
		total_read := 0
		for {
			n, rerr := net.recv_tcp(client, buf[total_read:])
			if rerr != nil || n == 0 {
				break
			}
			total_read += n
		}
		resp := string(buf[:total_read])
		testing.expect(t, strings.contains(resp, "200 OK"), "esperado 200 OK do proxy em non-stream")
		testing.expect(t, strings.contains(resp, "Content-Type: application/json"), "esperado application/json")
		testing.expect(t, strings.contains(resp, "chatcmpl-ce"), "esperado json de chat completion")
		testing.expect(t, strings.contains(resp, "Resposta do modelo"), "esperado conteudo do mock em choices")
		net.close(client)
	}
}
