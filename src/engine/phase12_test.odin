package engine

import "core:fmt"
import "core:net"
import "core:strings"
import "core:testing"
import "core:thread"

@(test)
test_tool_filter_cache_hit_miss_and_determinism :: proc(t: ^testing.T) {
	tfc := tool_filter_cache_init(16)
	defer tool_filter_cache_destroy(&tfc)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	raw := "test a ... ok\ntest b ... ok\ntest c ... FAILED\ntest result: FAILED"
	_, _, _, _, hit0 := tool_filter_cache_lookup(&tfc, raw, "cargo test", 1024, alloc)
	testing.expect(t, !hit0, "primeira consulta deve ser miss")

	tool_filter_cache_store(&tfc, raw, "cargo test", 1024, 50, "test c ... FAILED\ntest result: FAILED", true, false)

	rt, filt, wf, wt, hit1 := tool_filter_cache_lookup(&tfc, raw, "cargo test", 1024, alloc)
	testing.expect(t, hit1, "segunda consulta deve ser hit")
	testing.expect_value(t, rt, u32(50))
	testing.expect_value(t, filt, "test c ... FAILED\ntest result: FAILED")
	testing.expect_value(t, wf, true)
	testing.expect_value(t, wt, false)

	// Evicção em cache limitado sem leaks
	for i in 0 ..< 40 {
		k := fmt.aprintf("tool dump numero %d distinto", i, allocator = alloc)
		tool_filter_cache_store(&tfc, k, "bash", 512, u32(i + 1), "filtered", true, false)
	}
	hits, misses, evictions := tool_filter_cache_stats(&tfc)
	testing.expect_value(t, hits, u64(1))
	testing.expect_value(t, misses, u64(1))
	testing.expect(t, evictions > 0, "eviccao deve ocorrer sem vazar memoria")
}

@(test)
test_prefix_cache_native_below_budget_preserves_100pct_prefix :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	pc := prefix_cache_init(16)
	defer prefix_cache_destroy(&pc)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	prev_tokens: u32 = 0
	// 4 turnos abaixo do orçamento: prefixo anterior deve ser 100% estável em cada turno
	for turn in 1 ..= 4 {
		request_arena_reset(&arena)
		ctx := chat_context_init(alloc, 12)
		push_message(&ctx, &tok, "system", "voce e um assistente")
		for k in 1 ..= turn {
			push_message(&ctx, &tok, "user", fmt.aprintf("pergunta turno %d hello", k, allocator = alloc))
		}
		res := build_cache_friendly_messages(&ctx, &tok, &pc, 4096, alloc)
		testing.expect(t, !res.checkpoint_created && !res.checkpoint_reused, "abaixo do budget nao cria checkpoint")
		if turn > 1 {
			testing.expect_value(t, res.prefix_stable_tokens, prev_tokens)
		}
		prev_tokens = res.tokens_sent
	}
}

@(test)
test_prefix_cache_batch_checkpoint_reused_across_turns :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	pc := prefix_cache_init(16)
	defer prefix_cache_destroy(&pc)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	// Cresce até estourar o budget de 650 tokens (~6x um turno) -> cria 1 checkpoint em lote
	// (~55% do budget) e nos turnos seguintes reutiliza o checkpoint congelado byte-a-byte!
	created_count := 0
	reused_count := 0
	for turn in 1 ..= 14 {
		request_arena_reset(&arena)
		ctx := chat_context_init(alloc, 32)
		push_message(&ctx, &tok, "system", "system anchor")
		for k in 1 ..= turn {
			push_message(&ctx, &tok, "user", fmt.aprintf("mensagem do usuario turno %d com texto tecnico repetido %d", k, k, allocator = alloc))
			push_message(&ctx, &tok, "assistant", fmt.aprintf("resposta tecnica detalhada do turno %d ok", k, allocator = alloc))
		}

		res := build_cache_friendly_messages(&ctx, &tok, &pc, 650, alloc, is_agent_mode = true, compact_ratio = 0.55)
		if res.checkpoint_created {
			created_count += 1
		}
		if res.checkpoint_reused {
			reused_count += 1
			// Quando reutiliza o checkpoint, prefix_stable_tokens deve cobrir system + checkpoint + cauda anterior!
			testing.expect(t, res.prefix_stable_tokens > 0, "reuso de checkpoint deve gerar prefix_stable_tokens > 0")
		}
	}

	testing.expect(t, created_count >= 1, "deve criar ao menos 1 checkpoint em lote ao estourar budget")
	testing.expect(t, reused_count >= 2, "deve reutilizar o checkpoint congelado nos turnos subsequentes")
	reuses, creates := prefix_cache_stats(&pc)
	testing.expect_value(t, reuses, u64(reused_count))
	testing.expect_value(t, creates, u64(created_count))
}

@(test)
test_server_cache_friendly_headers_and_stats :: proc(t: ^testing.T) {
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

	mcache := message_cache_init(64)
	defer message_cache_destroy(&mcache)
	tfcache := tool_filter_cache_init(64)
	defer tool_filter_cache_destroy(&tfcache)
	pcache := prefix_cache_init(16)
	defer prefix_cache_destroy(&pcache)
	tstore := Telemetry_Store{}

	px_state := Test_Server_State{
		listener = px_listener,
		count    = 3, // Turno 1 POST + Turno 2 POST + GET /stats
		cfg = Server_Config{
			port              = px_ep.port,
			upstream_url      = fmt.tprintf("http://127.0.0.1:%d/v1/chat/completions", up_ep.port),
			default_budget    = 4096,
			tokenizer         = &tok,
			mode              = "agent",
			telemetry         = &tstore,
			cache             = &mcache,
			tool_filter_cache = &tfcache,
			prefix_cache      = &pcache,
			cache_friendly    = true,
		},
	}
	px_thr := thread.create_and_start_with_data(&px_state, test_server_worker)
	defer {
		thread.join(px_thr)
		thread.destroy(px_thr)
	}

	px_addr := fmt.tprintf("127.0.0.1:%d", px_ep.port)

	// Turno 1
	{
		body := `{"model":"m","stream":false,"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hello"},{"role":"tool","tool_call_id":"c1","name":"bash","content":"test a ... ok\ntest b ... ok\ntest result: ok"}]}`
		c, derr := net.dial_tcp(px_addr)
		testing.expect(t, derr == nil, "dial turn 1")
		req := fmt.tprintf("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
		net.send_tcp(c, transmute([]u8)req)
		buf: [4096]u8
		n, _ := net.recv_tcp(c, buf[:])
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, "X-Prefix-Stable-Tokens: 0"), "turno 1 tem 0 tokens estaveis previos")
		testing.expect(t, strings.contains(resp, "X-Prefix-Checkpoint: none"), "abaixo do budget sem checkpoint")
		net.close(c)
	}

	// Turno 2 (mesmo prefixo + 1 msg nova -> prefixo estável > 0 + tool_filter_cache hit!)
	{
		body := `{"model":"m","stream":false,"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hello"},{"role":"tool","tool_call_id":"c1","name":"bash","content":"test a ... ok\ntest b ... ok\ntest result: ok"},{"role":"user","content":"world"}]}`
		c, derr := net.dial_tcp(px_addr)
		testing.expect(t, derr == nil, "dial turn 2")
		req := fmt.tprintf("POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: %d\r\n\r\n%s", len(body), body)
		net.send_tcp(c, transmute([]u8)req)
		buf: [4096]u8
		n, _ := net.recv_tcp(c, buf[:])
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, "X-Prefix-Stable-Tokens:") && !strings.contains(resp, "X-Prefix-Stable-Tokens: 0\r\n"), "turno 2 deve preservar prefixo estavel > 0")
		net.close(c)
	}

	// GET /stats deve expor prefix_stable_tokens e tool_filter_cache_hits
	{
		c, derr := net.dial_tcp(px_addr)
		testing.expect(t, derr == nil, "dial /stats")
		net.send_tcp(c, transmute([]u8)string("GET /stats HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
		buf: [2048]u8
		n, _ := net.recv_tcp(c, buf[:])
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, `"prefix_stable_tokens":`), "/stats expoe prefix_stable_tokens")
		testing.expect(t, strings.contains(resp, `"tool_filter_cache_hits":1`), "/stats expoe tool_filter_cache_hits:1")
		net.close(c)
	}
}

@(test)
test_eval_suite_12_tasks_accuracy_and_finops_kv_cache :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	// 1. Todas as 12 tarefas de retenção de sinal crítico devem passar (100% recall)
	results, passed, total := run_task_retention_eval(&tok, alloc)
	testing.expect_value(t, total, 12)
	for r in results {
		testing.expect(t, r.signal_retained, fmt.tprintf("falha de retencao na tarefa: %s", r.name))
	}
	testing.expect_value(t, passed, 12)

	// 2. Simulação FinOps com KV Prompt Caching (Anthropic 0,1x read / 1,25x write):
	// Fase 12 Cache-Friendly DEVE vencer tanto o Raw+Cache quanto o Proxy Clássico em USD!
	finops := simulate_finops_kv_cache(&tok, 20, 1500, alloc)
	raw_usd := finops[0].anthropic_usd
	naive_usd := finops[1].anthropic_usd
	cf_usd := finops[3].anthropic_usd

	testing.expect(t, cf_usd < raw_usd, "Fase 12 cache-friendly deve custar menos que Raw + KV Cache na Anthropic")
	testing.expect(t, cf_usd < naive_usd, "Fase 12 cache-friendly deve custar menos que Proxy Classico (TOON todo turno) na Anthropic")
	testing.expect(t, finops[3].total_cache_read_tok > finops[1].total_cache_read_tok, "Fase 12 deve ter muito mais KV cache reads que Proxy Classico")
}
