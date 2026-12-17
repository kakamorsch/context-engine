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

@(private)
P12_Capture_Upstream :: struct {
	listener:   net.TCP_Socket,
	count:      int,
	last_buf:   [8192]u8,
	last_len:   int,
}

@(private)
p12_capture_upstream_worker :: proc(data: rawptr) {
	st := cast(^P12_Capture_Upstream)data
	for _ in 0 ..< st.count {
		client, _, err := net.accept_tcp(st.listener)
		if err != nil {
			break
		}
		n, _ := net.recv_tcp(client, st.last_buf[:])
		st.last_len = n
		resp := "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\ndata: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\ndata: [DONE]\n\n"
		net.send_tcp(client, transmute([]u8)resp)
		net.close(client)
	}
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

	up_state := P12_Capture_Upstream{listener = up_listener, count = 2}
	up_thr := thread.create_and_start_with_data(&up_state, p12_capture_upstream_worker)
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
		body := `{"model":"m","stream":false,"stream_options":{"include_usage":true},"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hello"},{"role":"tool","tool_call_id":"c1","name":"bash","content":"test a ... ok\ntest b ... ok\ntest result: ok"}]}`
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
		body := `{"model":"m","stream":false,"stream_options":{"include_usage":true},"messages":[{"role":"system","content":"sys"},{"role":"user","content":"hello"},{"role":"tool","tool_call_id":"c1","name":"bash","content":"test a ... ok\ntest b ... ok\ntest result: ok"},{"role":"user","content":"world"}]}`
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

	// Verifica que o upstream recebeu o conteúdo não-vazio da tool (regressão: cache miss não pode zerar content) e stream_options
	{
		captured := string(up_state.last_buf[:up_state.last_len])
		testing.expect(t, strings.contains(captured, "test result: ok"), "upstream deve receber output da tool preservado apos miss no Tool_Filter_Cache")
		testing.expect(t, strings.contains(captured, `"stream_options":{"include_usage":true}`), "upstream deve receber stream_options encaminhado")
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

@(test)
test_filter_structured_info_log_template_dedup :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	b := strings.builder_make(alloc)
	for i in 0 ..< 60 {
		if i == 30 {
			strings.write_string(&b, "2026-12-16T15:42:09.104Z ERROR redis.sentinel node=redis-session-03 state=SDOWN reason=READONLY_QUORUM_LOST\n")
		}
		fmt.sbprintf(&b, "2026-12-16T15:%02d:%02d.%03dZ INFO  redis.sentinel req_id=req_%04d status=200 latency_ms=%d region=sa-east-1 ok=true\n",
			i % 60, (i * 7) % 60, i, i, 11 + (i % 19))
	}
	raw := strings.to_string(b)

	res := filter_tool_output(raw, filter_options_default("cat /var/log/redis-sentinel.log"), alloc)
	testing.expect(t, res.was_modified, "deve colapsar linhas INFO por template")
	testing.expect(t, len(res.content) * 10 < len(raw), "deve reduzir mais de 90% do log estruturado repetitivo")
	testing.expect(t, strings.contains(res.content, "redis-session-03"), "nunca pode perder linha ERROR")
	testing.expect(t, strings.contains(res.content, "READONLY_QUORUM_LOST"), "deve manter motivo do erro intacto")
}

@(test)
test_prefix_cache_checkpoint_preserves_first_user_and_assistant_conclusions :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	pc := prefix_cache_init(16)
	defer prefix_cache_destroy(&pc)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc, 32)
	push_message(&ctx, &tok, "system", "System prompt for incident workflow.")
	push_message(&ctx, &tok, "user", "INC-8472: CAB approval code KESTREL-914, failover cluster aurora-dr-sa-east-1.")
	push_message(&ctx, &tok, "assistant", "Acknowledged INC-8472 with KESTREL-914.")

	// Vários turnos antigos com outputs volumosos de tool + conclusões concisas do assistente
	bulky_tool := strings.repeat("noisy passing line ok=true status=200\n", 18, alloc)
	push_message(&ctx, &tok, "user", "Check canary log.")
	push_message(&ctx, &tok, "tool", bulky_tool, "c1", "run_shell")
	push_message(&ctx, &tok, "assistant", "Canary release checkout-api-v4.12.3 error_rate=14.8%.")

	push_message(&ctx, &tok, "user", "Check clippy output.")
	push_message(&ctx, &tok, "tool", bulky_tool, "c2", "run_shell")
	push_message(&ctx, &tok, "assistant", "Blocking error E0382 on session_key.")

	// Cauda ativa do turno atual
	push_message(&ctx, &tok, "user", "Inspect redis log.")
	push_message(&ctx, &tok, "tool", "ERROR redis-session-03 SDOWN", "c3", "run_shell")
	push_message(&ctx, &tok, "user", "Give final handoff summary.")

	// Budget apertado força checkpoint: destilação semântica deve descartar os `bulky_tool` antigos
	// preservando 100% do 1º user (KESTREL-914) e das conclusões do assistente (checkout-api-v4.12.3)!
	res := build_cache_friendly_messages(&ctx, &tok, &pc, 850, alloc, is_agent_mode = true, atomic_pairing = true, compact_ratio = 0.60)
	testing.expect(t, res.checkpoint_created, "deve criar checkpoint ao estourar budget")

	joined := strings.builder_make(alloc)
	for m in res.out_messages {
		strings.write_string(&joined, m.content)
		strings.write_byte(&joined, '\n')
	}
	all := strings.to_string(joined)
	testing.expect(t, strings.contains(all, "KESTREL-914"), "checkpoint deve ancorar o 1o user da sessao")
	testing.expect(t, strings.contains(all, "aurora-dr-sa-east-1"), "checkpoint deve preservar cluster do 1o user")
	testing.expect(t, strings.contains(all, "checkout-api-v4.12.3"), "checkpoint deve preservar conclusao intermediaria do assistente")
	testing.expect(t, strings.contains(all, "redis-session-03"), "cauda ativa deve permanecer intacta")
}

@(test)
test_passthrough_read_tool_classification :: proc(t: ^testing.T) {
	// Leituras de documento/skill não podem ser tratadas como log ruidoso de terminal
	is_doc, is_tee := is_passthrough_read_tool("read_file", `read_file {"path":"resume.md"}`, "/tmp/ce-tee")
	testing.expect(t, is_doc && !is_tee, "read_file deve ser passthrough de documento")

	is_doc2, is_tee2 := is_passthrough_read_tool("skill_view", `skill_view {"name":"resume-engineering"}`, "/tmp/ce-tee")
	testing.expect(t, is_doc2 && !is_tee2, "skill_view deve ser passthrough de documento")

	// Leitura de arquivo salvo no tee_dir deve ser marcada como is_tee para impedir tee recursivo
	is_doc3, is_tee3 := is_passthrough_read_tool("terminal", `terminal {"cmd":"cat /tmp/ce-tee/terminal_abc.log"}`, "/tmp/ce-tee")
	testing.expect(t, is_doc3 && is_tee3, "leitura dentro do tee_dir deve ser is_tee_read")

	// Quando cliente omite `name` em `role: "tool"` (padrão OpenAI/Hermes), deve extrair do `cmd_hint`
	is_doc_empty, is_tee_empty := is_passthrough_read_tool("", `read_file {"path":"resume.md"}`, "/tmp/ce-tee")
	testing.expect(t, is_doc_empty && !is_tee_empty, "read_file com m.name vazio deve ser detectado via cmd_hint")

	is_doc_sv, is_tee_sv := is_passthrough_read_tool("", `skill_view {"name":"resume-engineering"}`, "/tmp/ce-tee")
	testing.expect(t, is_doc_sv && !is_tee_sv, "skill_view com m.name vazio deve ser detectado via cmd_hint")

	// Execução normal de terminal continua recebendo compressão RTK completa
	is_doc4, is_tee4 := is_passthrough_read_tool("terminal", `terminal {"cmd":"cargo test"}`, "/tmp/ce-tee")
	testing.expect(t, !is_doc4 && !is_tee4, "terminal normal deve passar pelo compressor RTK")
}

@(test)
test_init_agy_and_kimi_integrations :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	opts := Hook_Options{
		binary_path = "/usr/local/bin/context-engine",
		tee_dir     = "/tmp/ce-tee",
		proxy_port  = 8080,
		budget      = 48000,
		model_id    = "kimi-for-coding",
	}

	agy_script := generate_agy_hook_script(opts, alloc)
	testing.expect(t, strings.contains(agy_script, `"CommandLine"`), "agy hook deve ler/sobrescrever CommandLine")
	testing.expect(t, strings.contains(agy_script, `"overwrite"`), "agy hook deve usar campo overwrite do contrato PreToolUse")
	testing.expect(t, strings.contains(agy_script, "/usr/local/bin/context-engine"), "agy hook deve embutir binary_path")
	testing.expect(t, !strings.contains(agy_script, `print("{}")`), "agy hook nao pode imprimir {} no pass-through (causa deny no PreToolUse)")

	agy_hooks := generate_agy_hooks_json("/home/u/.local/share/context-engine/integrations/agy/ce-agy-hook.sh", alloc)
	testing.expect(t, strings.contains(agy_hooks, `"PreToolUse"`), "hooks.json deve declarar PreToolUse")
	testing.expect(t, strings.contains(agy_hooks, `"matcher": "run_command"`), "hooks.json deve filtrar apenas run_command")

	kimi_cfg := generate_kimi_config(opts, alloc)
	testing.expect(t, strings.contains(kimi_cfg, "api.kimi.com/coding/v1/chat/completions"), "kimi config deve apontar upstream oficial")
	testing.expect(t, strings.contains(kimi_cfg, "KIMI_BASE_URL=\"http://127.0.0.1:8080/v1\""), "kimi config deve expor KIMI_BASE_URL")
	testing.expect(t, strings.contains(kimi_cfg, "-cache-friendly"), "kimi config deve usar modo cache-friendly")
	testing.expect(t, strings.contains(kimi_cfg, "[providers.context-engine.oauth]"), "kimi config deve documentar compartilhamento OAuth")
}

@(test)
test_parse_array_content_and_reasoning_content :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	payload := `{"model":"k3.1-pro","stream":true,"prompt_cache_key":"sess_123","thinking":{"type":"enabled","keep":"all"},"max_completion_tokens":8192,"messages":[{"role":"assistant","reasoning_content":"step 1 think","tool_calls":[{"id":"c1","type":"function","function":{"name":"Read","arguments":"{\"path\":\"README.md\"}"}}]},{"role":"tool","tool_call_id":"c1","content":[{"type":"text","text":"line1"},{"type":"text","text":"line2"}]}]}`
	req, ok := parse_chat_completion_request(transmute([]u8)payload, alloc)
	testing.expect(t, ok, "deve aceitar content em array e reasoning_content")
	testing.expect_value(t, req.prompt_cache_key, "sess_123")
	testing.expect(t, strings.contains(req.thinking_raw, `"enabled"`), "deve preservar thinking")
	testing.expect_value(t, len(req.messages), 2)
	testing.expect_value(t, req.messages[0].reasoning_content, "step 1 think")
	testing.expect_value(t, req.messages[1].content, "line1\nline2")

	// Serialização nativa deve preservar reasoning_content em mensagens assistant
	b := strings.builder_make(alloc)
	m := Message{
		role              = "assistant",
		reasoning_content = "step 1 think",
		tool_calls        = req.messages[0].tool_calls[:],
	}
	write_native_message_json(&b, &m)
	native := strings.to_string(b)
	testing.expect(t, strings.contains(native, `"reasoning_content":"step 1 think"`), "write_native_message_json deve emitir reasoning_content")
}
