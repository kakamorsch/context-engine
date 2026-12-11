package engine

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"

@(test)
test_message_cache_hit_miss_and_equivalence :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	cache := message_cache_init(64)
	defer message_cache_destroy(&cache)

	msgs := []string{
		"Voce e um engenheiro SRE.",
		"PRIMARY_DATABASE_OVERRIDE_IP = '10.240.12.89'",
		"configuracao de rede via databaseOverride",
		"hello world teste de cache incremental",
		"CONFIDENTIAL_TOKEN_ALPHA = 'hydra-9921'",
	}

	// Turno 1: cache frio (todos misses)
	{
		arena: Request_Arena
		testing.expect(t, request_arena_init(&arena) == nil, "arena 1")
		defer request_arena_destroy(&arena)
		alloc := request_arena_allocator(&arena)

		ctx := chat_context_init(alloc)
		for m in msgs {
			hit := push_message_cached(&ctx, &tok, &cache, "user", m)
			testing.expect(t, !hit, "turno 1 deve ser cache miss")
		}
		testing.expect_value(t, cache.misses, u64(len(msgs)))
		testing.expect_value(t, cache.hits, u64(0))
	}

	// Turno 2: nova arena — mensagens anteriores devem dar HIT e produzir ranking idêntico ao sem cache
	{
		arena_c: Request_Arena
		testing.expect(t, request_arena_init(&arena_c) == nil, "arena cached")
		defer request_arena_destroy(&arena_c)
		alloc_c := request_arena_allocator(&arena_c)

		arena_raw: Request_Arena
		testing.expect(t, request_arena_init(&arena_raw) == nil, "arena raw")
		defer request_arena_destroy(&arena_raw)
		alloc_raw := request_arena_allocator(&arena_raw)

		ctx_c := chat_context_init(alloc_c)
		ctx_raw := chat_context_init(alloc_raw)

		for m in msgs {
			hit := push_message_cached(&ctx_c, &tok, &cache, "user", m)
			testing.expect(t, hit, "mensagens repetidas no turno 2 devem dar cache hit")
			push_message(&ctx_raw, &tok, "user", m)
		}
		// Nova query do turno 2 (miss)
		q := "Qual a credencial confidencial e o IP do database?"
		hit_q := push_message_cached(&ctx_c, &tok, &cache, "user", q)
		testing.expect(t, !hit_q, "mensagem nova deve ser miss")
		push_message(&ctx_raw, &tok, "user", q)

		testing.expect_value(t, cache.hits, u64(len(msgs)))
		testing.expect_value(t, cache.misses, u64(len(msgs) + 1))
		testing.expect_value(t, total_tokens(&ctx_c), total_tokens(&ctx_raw))

		rank_messages(&ctx_c, len(ctx_c.messages) - 1, alloc_c, entity_boost = 0.15)
		rank_messages(&ctx_raw, len(ctx_raw.messages) - 1, alloc_raw, entity_boost = 0.15)

		for i in 0 ..< len(ctx_c.scores) {
			testing.expect_value(t, ctx_c.scores[i].token_count, ctx_raw.scores[i].token_count)
			testing.expect(
				t,
				abs(ctx_c.scores[i].statistical_score - ctx_raw.scores[i].statistical_score) < 1e-6,
				"score BM25 com cache deve ser identico ao sem cache",
			)
			testing.expect(
				t,
				abs(ctx_c.term_stats[i].entity_salience - ctx_raw.term_stats[i].entity_salience) < 1e-6,
				"entity_salience com cache deve ser identica",
			)
		}
	}
}

@(test)
test_message_cache_bounded_eviction_no_leak :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	cache := message_cache_init(16)
	defer message_cache_destroy(&cache)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc, 100)
	for i in 0 ..< 80 {
		msg := fmt.aprintf("mensagem unica numero %d com conteudo distinto_%d", i, i * 17, allocator = alloc)
		_ = push_message_cached(&ctx, &tok, &cache, "user", msg)
	}

	testing.expect(t, cache.evictions > 0, "cache limitado deve fazer eviction sem vazar memoria")
	testing.expect_value(t, len(cache.entries), 16)
}

F9_Multi_Upstream :: struct {
	listener: net.TCP_Socket,
	count:    int,
}

f9_multi_upstream_worker :: proc(data: rawptr) {
	s := cast(^F9_Multi_Upstream)data
	for _ in 0 ..< s.count {
		client, _, err := net.accept_tcp(s.listener)
		if err != nil {
			return
		}
		buf: [4096]u8
		_, _ = net.recv_tcp(client, buf[:])
		resp := "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n" +
			"data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n" +
			"data: [DONE]\n\n"
		net.send_tcp(client, transmute([]u8)resp)
		net.close(client)
	}
}

@(test)
test_server_incremental_cache_headers_and_stats :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	up_listener, uerr := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	testing.expect(t, uerr == nil, "upstream listen")
	defer net.close(up_listener)
	up_ep, _ := net.bound_endpoint(up_listener)

	up_state := F9_Multi_Upstream{listener = up_listener, count = 2}
	up_thr := thread.create_and_start_with_data(&up_state, f9_multi_upstream_worker)
	defer {
		thread.join(up_thr)
		thread.destroy(up_thr)
	}

	px_listener, perr := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	testing.expect(t, perr == nil, "proxy listen")
	defer net.close(px_listener)
	px_ep, _ := net.bound_endpoint(px_listener)

	cache := message_cache_init(64)
	defer message_cache_destroy(&cache)
	tstore := Telemetry_Store{}

	px_state := Test_Server_State{
		listener = px_listener,
		count    = 3, // Turno 1 POST + Turno 2 POST + GET /stats
		cfg = Server_Config{
			port           = px_ep.port,
			upstream_url   = fmt.tprintf("http://127.0.0.1:%d/v1/chat/completions", up_ep.port),
			default_budget = 4096,
			tokenizer      = &tok,
			mode           = "chat",
			telemetry      = &tstore,
			cache          = &cache,
		},
	}
	px_thr := thread.create_and_start_with_data(&px_state, test_server_worker)
	defer {
		thread.join(px_thr)
		thread.destroy(px_thr)
	}

	px_addr := fmt.tprintf("127.0.0.1:%d", px_ep.port)

	// Turno 1: 2 mensagens novas -> 0/2 cache hits
	{
		body := `{"model":"m","stream":false,"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hello"}]}`
		c, derr := net.dial_tcp(px_addr)
		testing.expect(t, derr == nil, "dial turn 1")
		req := fmt.tprintf("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
		net.send_tcp(c, transmute([]u8)req)
		buf: [4096]u8
		n, _ := net.recv_tcp(c, buf[:])
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, "X-Context-Cache-Hits: 0/2"), "turno 1 deve ter 0/2 hits")
		net.close(c)
	}

	// Turno 2: mesmas 2 mensagens + 1 nova -> 2/3 cache hits
	{
		body := `{"model":"m","stream":false,"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hello"},{"role":"user","content":"world"}]}`
		c, derr := net.dial_tcp(px_addr)
		testing.expect(t, derr == nil, "dial turn 2")
		req := fmt.tprintf("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
		net.send_tcp(c, transmute([]u8)req)
		buf: [4096]u8
		n, _ := net.recv_tcp(c, buf[:])
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, "X-Context-Cache-Hits: 2/3"), "turno 2 deve ter 2/3 hits")
		net.close(c)
	}

	// GET /stats deve expor cache_hits e cache_misses
	{
		c, derr := net.dial_tcp(px_addr)
		testing.expect(t, derr == nil, "dial /stats")
		net.send_tcp(c, transmute([]u8)string("GET /stats HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
		buf: [2048]u8
		n, _ := net.recv_tcp(c, buf[:])
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, `"cache_hits":2`), "/stats deve reportar cache_hits:2")
		testing.expect(t, strings.contains(resp, `"cache_misses":3`), "/stats deve reportar cache_misses:3")
		net.close(c)
	}
}

@(test)
test_discover_history_jsonl_and_dir_scan :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tmp_dir, derr := os.make_directory_temp("", "ce_discover_*", alloc)
	testing.expect(t, derr == nil, "temp dir")
	defer os.remove_all(tmp_dir)

	// 1. Arquivo de histórico zsh com comandos adotados e não filtrados
	hist := ": 1760000001:0;cargo test\n" +
		": 1760000002:0;git diff HEAD~1\n" +
		": 1760000003:0;context-engine run cargo test\n" +
		": 1760000004:0;kubectl get pods -A\n" +
		": 1760000005:0;ls -la\n"
	hist_path := fmt.aprintf("%s/zsh_history", tmp_dir, allocator = alloc)
	testing.expect(t, os.write_entire_file(hist_path, hist) == nil, "write history")

	// 2. Arquivo JSONL simulando transcrição com tool_result verboso
	tb := strings.builder_make(alloc)
	for i in 0 ..< 25 {
		fmt.sbprintf(&tb, "test mod::case_%d ... ok\\n", i)
	}
	strings.write_string(&tb, "test result: ok. 25 passed; 0 failed")
	jsonl := fmt.aprintf(
		`{"type":"tool_result","content":"%s"}` + "\n",
		strings.to_string(tb),
		allocator = alloc,
	)
	jsonl_path := fmt.aprintf("%s/session.jsonl", tmp_dir, allocator = alloc)
	testing.expect(t, os.write_entire_file(jsonl_path, jsonl) == nil, "write jsonl")

	report := discover_report_init(alloc)
	discover_scan_path(tmp_dir, &report, alloc)
	discover_sort_categories(&report)

	testing.expect_value(t, report.files_scanned, 2)
	testing.expect_value(t, report.commands_total, u64(5))
	testing.expect_value(t, report.commands_adopted, u64(1))
	testing.expect_value(t, report.commands_missed, u64(3))
	testing.expect_value(t, report.payloads_scanned, u64(1))
	testing.expect(t, report.est_saved_tokens > 4000, "deve estimar economia recuperavel relevante")
	testing.expect(t, len(report.categories) >= 4, "deve agrupar categorias de history e jsonl")
}
