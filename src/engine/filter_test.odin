package engine

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"

@(test)
test_filter_strip_ansi_and_cr :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	// Fast-path zero-copy quando limpo
	clean := "hello plain text\nsecond line"
	out_clean, mod_clean := strip_ansi_and_cr(clean, alloc)
	testing.expect(t, !mod_clean, "texto limpo nao deve ser modificado")
	testing.expect_value(t, out_clean, clean)

	// ANSI CSI + progress bar com '\r'
	dirty := "\x1b[1;32mDownloading\x1b[0m\n[===       ] 30%\r[======    ] 60%\r[==========] 100%\n\x1b[31mError: failed\x1b[0m"
	out, mod := strip_ansi_and_cr(dirty, alloc)
	testing.expect(t, mod, "texto com ANSI/CR deve ser modificado")
	testing.expect(t, !strings.contains(out, "\x1b"), "sequencias ANSI devem ser removidas")
	testing.expect(t, !strings.contains(out, "30%"), "progresso intermediario sobrescrito por CR deve sumir")
	testing.expect(t, !strings.contains(out, "60%"), "progresso intermediario 60% deve sumir")
	testing.expect(t, strings.contains(out, "[==========] 100%"), "estado final da barra deve permanecer")
	testing.expect(t, strings.contains(out, "Error: failed"), "mensagem de erro sem ANSI deve permanecer")
}

@(test)
test_filter_minify_json_lossless :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	pretty := `{
    "status": "ok",
    "message": "keep   spaces  inside \"string\"",
    "items": [
        {
            "id": 1,
            "name": "alpha"
        },
        {
            "id": 2,
            "name": "beta"
        }
    ]
}`
	res := filter_tool_output(pretty, filter_options_default(), alloc)
	testing.expect_value(t, res.kind_applied, Filter_Kind.Json_Data)
	testing.expect(t, res.was_modified, "JSON identado deve ser minificado")
	testing.expect(t, len(res.content) < len(pretty), "JSON minificado deve ser menor")
	testing.expect(t, strings.contains(res.content, `"keep   spaces  inside \"string\""`), "espacos dentro de string preservados")
	testing.expect(t, !strings.contains(res.content, "\n"), "quebras de linha estruturais removidas")

	// JSON malformado nao deve ser corrompido
	broken := "{\n  \"a\": [1, 2\n"
	out_broken, ok_broken := minify_json_lossless(broken, alloc)
	testing.expect(t, !ok_broken, "JSON desbalanceado nao deve minificar")
	testing.expect_value(t, out_broken, broken)
}

@(test)
test_filter_test_runner_output :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load("data/test_vocab.bpe")
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	b := strings.builder_make(alloc)
	for i in 0 ..< 40 {
		fmt.sbprintf(&b, "   Compiling dep_%d v0.1.0\n", i)
	}
	for i in 0 ..< 50 {
		fmt.sbprintf(&b, "test module::case_%d ... ok\n", i)
	}
	strings.write_string(&b, "test module::broken_case ... FAILED\n")
	strings.write_string(&b, "thread 'module::broken_case' panicked at src/lib.rs:42:5:\n")
	strings.write_string(&b, "assertion left == right failed\n")
	strings.write_string(&b, "test result: FAILED. 50 passed; 1 failed; 0 ignored\n")

	raw := strings.to_string(b)
	res := filter_tool_output(raw, filter_options_default("cargo test"), alloc)

	testing.expect_value(t, res.kind_applied, Filter_Kind.Test_Log)
	testing.expect(t, res.was_modified, "test log deve ser filtrado")
	testing.expect(t, res.lines_dropped >= 80, "linhas de compiling e passing devem ser descartadas")
	testing.expect(t, strings.contains(res.content, "broken_case ... FAILED"), "falha deve ser preservada")
	testing.expect(t, strings.contains(res.content, "panicked at src/lib.rs:42:5"), "panic deve ser preservado")
	testing.expect(t, strings.contains(res.content, "test result: FAILED"), "sumario deve ser preservado")

	orig_tok := count_tokens(&tok, raw)
	filt_tok := count_tokens(&tok, res.content)
	testing.expect(t, filt_tok * 4 < orig_tok, "reducao de tokens BPE deve ser > 75%")
}

@(test)
test_filter_git_status_and_diff :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	status_out := `On branch main
Changes not staged for commit:
  (use "git add <file>..." to update what will be committed)
  (use "git restore <file>..." to discard working directory changes)
	modified:   src/engine/server.odin

Untracked files:
  (use "git add <file>..." to include in what will be committed)
	src/engine/filter.odin`

	res_st := filter_tool_output(status_out, filter_options_default("git status"), alloc)
	testing.expect_value(t, res_st.kind_applied, Filter_Kind.Git_Output)
	testing.expect(t, !strings.contains(res_st.content, `use "git `), "dicas verbosas do git status devem ser removidas")
	testing.expect(t, strings.contains(res_st.content, "src/engine/server.odin"), "arquivo modificado preservado")
	testing.expect(t, strings.contains(res_st.content, "src/engine/filter.odin"), "arquivo untracked preservado")

	// git diff com bloco grande de contexto inalterado
	db := strings.builder_make(alloc)
	strings.write_string(&db, "diff --git a/foo.odin b/foo.odin\n--- a/foo.odin\n+++ b/foo.odin\n@@ -1,20 +1,21 @@\n")
	for i in 0 ..< 15 {
		fmt.sbprintf(&db, " unchanged_line_%d()\n", i)
	}
	strings.write_string(&db, "-old_call()\n+new_call()\n")
	res_diff := filter_tool_output(strings.to_string(db), filter_options_default("git diff"), alloc)
	testing.expect(t, res_diff.was_modified, "diff com contexto longo deve ser compactado")
	testing.expect(t, strings.contains(res_diff.content, "-old_call()"), "linha removida preservada")
	testing.expect(t, strings.contains(res_diff.content, "+new_call()"), "linha adicionada preservada")
	testing.expect(t, strings.contains(res_diff.content, "unchanged context lines"), "marcador de contexto colapsado presente")
}

@(test)
test_filter_dedup_lines_with_timestamps :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	b := strings.builder_make(alloc)
	strings.write_string(&b, "========================================\n")
	for i in 0 ..< 20 {
		fmt.sbprintf(&b, "2026-09-15T12:00:%02dZ WARN retrying upstream connection pool\n", i)
	}
	strings.write_string(&b, "\n\n\n")
	strings.write_string(&b, "2026-09-15T12:01:00Z INFO connection established\n")

	res := filter_tool_output(strings.to_string(b), filter_options_default("kubectl logs"), alloc)
	testing.expect(t, res.was_modified, "logs repetitivos devem ser deduplicados")
	testing.expect(t, strings.contains(res.content, "[x20]"), "20 linhas repetidas com timestamps distintos colapsadas em [x20]")
	testing.expect(t, !strings.contains(res.content, "========"), "separador decorativo removido")
	testing.expect(t, strings.contains(res.content, "connection established"), "linha unica preservada")
}

@(test)
test_filter_verbose_intent_safeguard :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	input := "\x1b[32mtest a ... ok\x1b[0m\ntest b ... ok\ntest c ... ok\ntest d ... ok\ntest result: ok"
	res := filter_tool_output(input, filter_options_default("cargo test --nocapture"), alloc)
	testing.expect_value(t, res.kind_applied, Filter_Kind.Raw)
	testing.expect(t, !strings.contains(res.content, "\x1b"), "ANSI ainda e removido com seguranca")
	testing.expect(t, strings.contains(res.content, "test a ... ok"), "modo --nocapture preserva linhas passando")
	testing.expect(t, strings.contains(res.content, "test d ... ok"), "modo --nocapture preserva todas as linhas")
}

@(test)
test_smart_truncate_preserves_middle_error :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load("data/test_vocab.bpe")
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	b := strings.builder_make(alloc)
	for i in 0 ..< 80 {
		fmt.sbprintf(&b, "info line number %d with normal payload details\n", i)
	}
	strings.write_string(&b, "FATAL: database primary socket timeout at worker 7\n")
	for i in 80 ..< 160 {
		fmt.sbprintf(&b, "trailing log line number %d with normal payload details\n", i)
	}

	raw := strings.to_string(b)
	trunc := truncate_tool_output(raw, 200, &tok, alloc)
	testing.expect(t, int(count_tokens(&tok, trunc)) <= 200, "truncamento inteligente respeita orcamento")
	testing.expect(t, strings.contains(trunc, "FATAL: database primary socket timeout"), "erro critico no meio deve ser preservado")
	testing.expect(t, strings.has_prefix(trunc, "info line number 0"), "head preservado")
}

@(test)
test_tee_and_telemetry_roundtrip :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tmp_dir, derr := os.make_directory_temp("", "ce_test_f7_*", alloc)
	testing.expect(t, derr == nil, "criacao de dir temporario")
	defer os.remove_all(tmp_dir)

	// 1. Tee spillover
	raw := "full raw error stacktrace line 1\nline 2\nline 3\n"
	tee_path, tok := tee_save_raw(tmp_dir, "cargo test", raw, alloc)
	testing.expect(t, tok, "tee_save_raw deve ter sucesso")
	saved_bytes, rerr := os.read_entire_file_from_path(tee_path, alloc)
	testing.expect(t, rerr == nil, "arquivo tee deve ser legivel")
	testing.expect_value(t, string(saved_bytes), raw)

	pointed := tee_append_pointer("short summary", tee_path, 450, alloc)
	testing.expect(t, strings.contains(pointed, tee_path), "ponteiro deve conter o caminho do arquivo")

	// 2. Telemetria persistente TSV + agregacao + JSON
	metrics_path := fmt.aprintf("%s/metrics.tsv", tmp_dir, allocator = alloc)
	store := Telemetry_Store{metrics_path = metrics_path}

	telemetry_record_event(&store, Telemetry_Record{
		timestamp_unix      = 1760000000,
		mode                = "agent",
		label               = "MiniMax-M3",
		tokens_original     = 10000,
		tokens_after_filter = 6000,
		tokens_after_prune  = 2500,
		tokens_final        = 2200,
		elapsed_us          = 420,
	}, alloc)
	telemetry_record_event(&store, Telemetry_Record{
		timestamp_unix      = 1760000060,
		mode                = "filter",
		label               = "cargo test",
		tokens_original     = 4000,
		tokens_after_filter = 500,
		tokens_after_prune  = 500,
		tokens_final        = 500,
		elapsed_us          = 80,
	}, alloc)

	recs, lok := telemetry_load_records(metrics_path, alloc)
	testing.expect(t, lok, "load de metricas TSV")
	testing.expect_value(t, len(recs), 2)

	agg := telemetry_aggregate(recs[:])
	testing.expect_value(t, agg.total_requests, u64(2))
	testing.expect_value(t, agg.tokens_original, u64(14000))
	testing.expect_value(t, agg.tokens_saved_filter, u64(7500))
	testing.expect_value(t, agg.tokens_saved_prune, u64(3500))
	testing.expect_value(t, agg.tokens_saved_toon, u64(300))
	testing.expect_value(t, agg.tokens_saved_total, u64(11300))

	j := telemetry_summary_json(agg, alloc)
	testing.expect(t, strings.contains(j, `"requests":2`), "JSON de stats contem requests")
	testing.expect(t, strings.contains(j, `"tokens_saved_filter":7500`), "JSON de stats contem quebra de filtro")
	testing.expect(t, strings.has_prefix(j, `{"requests":`), "JSON valido com chave simples")
}

// Mock upstream que captura a requisicao recebida para validar headers/payload.
F7_Mock_Upstream :: struct {
	listener:     net.TCP_Socket,
	captured_req: [8192]u8,
	captured_len: int,
}

f7_mock_upstream_worker :: proc(data: rawptr) {
	s := cast(^F7_Mock_Upstream)data
	client, _, err := net.accept_tcp(s.listener)
	if err != nil {
		return
	}
	defer net.close(client)

	n, _ := net.recv_tcp(client, s.captured_req[:])
	s.captured_len = n

	resp := "HTTP/1.1 200 OK\r\n" +
		"Content-Type: text/event-stream\r\n" +
		"Connection: close\r\n\r\n" +
		"data: {\"choices\":[{\"delta\":{\"content\":\"ok\"}}]}\n\n" +
		"data: [DONE]\n\n"
	net.send_tcp(client, transmute([]u8)resp)
}

@(test)
test_server_phase7_filter_auth_and_stats :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load("data/test_vocab.bpe")
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	// 1. Sobe mock upstream
	up_listener, uerr := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	testing.expect(t, uerr == nil, "mock upstream listen")
	defer net.close(up_listener)
	up_ep, _ := net.bound_endpoint(up_listener)

	up_state := F7_Mock_Upstream{listener = up_listener}
	up_thr := thread.create_and_start_with_data(&up_state, f7_mock_upstream_worker)
	defer {
		thread.join(up_thr)
		thread.destroy(up_thr)
	}

	// 2. Sobe servidor proxy em modo agent com telemetria em memoria
	px_listener, perr := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	testing.expect(t, perr == nil, "proxy listen")
	defer net.close(px_listener)
	px_ep, _ := net.bound_endpoint(px_listener)

	tstore := Telemetry_Store{}
	px_state := Test_Server_State{
		listener = px_listener,
		count    = 2, // 1 POST /v1/chat/completions + 1 GET /stats
		cfg = Server_Config{
			port                   = px_ep.port,
			upstream_url           = fmt.tprintf("http://127.0.0.1:%d/v1/chat/completions", up_ep.port),
			default_budget         = 4096,
			tokenizer              = &tok,
			mode                   = "agent",
			max_tool_output_tokens = 1024,
			enable_tool_filter     = true,
			telemetry              = &tstore,
		},
	}
	px_thr := thread.create_and_start_with_data(&px_state, test_server_worker)
	defer {
		thread.join(px_thr)
		thread.destroy(px_thr)
	}

	px_addr := fmt.tprintf("127.0.0.1:%d", px_ep.port)

	// 3. Envia POST com Authorization + output ruidoso de cargo test em role=tool
	tool_out_b := strings.builder_make(context.temp_allocator)
	for i in 0 ..< 25 {
		fmt.sbprintf(&tool_out_b, "test suite::t_%d ... ok\\n", i)
	}
	strings.write_string(&tool_out_b, "test result: ok. 25 passed; 0 failed")

	body := strings.concatenate({
		`{"model":"test-m","stream":false,"messages":[`,
		`{"role":"user","content":"run tests"},`,
		`{"role":"assistant","content":"","tool_calls":[{"id":"c1","type":"function","function":{"name":"bash","arguments":"cargo test"}}]},`,
		`{"role":"tool","tool_call_id":"c1","name":"bash","content":"`,
		strings.to_string(tool_out_b),
		`"}]}`,
	}, context.temp_allocator)

	{
		client, cerr := net.dial_tcp(px_addr)
		testing.expect(t, cerr == nil, "dial proxy POST")
		req_str := fmt.tprintf(
			"POST /v1/chat/completions HTTP/1.1\r\n" +
			"Host: 127.0.0.1\r\n" +
			"Content-Type: application/json\r\n" +
			"Authorization: Bearer sk-client-key-99\r\n" +
			"Content-Length: %d\r\n\r\n%s",
			len(body),
			body,
		)
		net.send_tcp(client, transmute([]u8)req_str)
		buf: [4096]u8
		n, rerr := net.recv_tcp(client, buf[:])
		testing.expect(t, rerr == nil && n > 0, "recv proxy POST")
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, "200 OK"), "status 200 OK")
		testing.expect(t, strings.contains(resp, "X-Tokens-Filtered:"), "header X-Tokens-Filtered presente")
		testing.expect(t, strings.contains(resp, "X-Context-Engine-Us:"), "header X-Context-Engine-Us presente")
		net.close(client)
	}

	// Verifica que o upstream recebeu Authorization corretamente formatado e sem o spam dos 25 testes ok
	captured := string(up_state.captured_req[:up_state.captured_len])
	testing.expect(t, strings.contains(captured, "Authorization: Bearer sk-client-key-99"), "Authorization deve incluir prefixo Authorization:")
	testing.expect(t, !strings.contains(captured, "suite::t_10 ... ok"), "linhas passing devem ter sido filtradas antes do upstream")
	testing.expect(t, strings.contains(captured, "25 passed"), "sumario de testes preservado")

	// 4. Consulta GET /stats
	{
		client, cerr := net.dial_tcp(px_addr)
		testing.expect(t, cerr == nil, "dial proxy GET /stats")
		net.send_tcp(client, transmute([]u8)string("GET /stats HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
		buf: [2048]u8
		n, rerr := net.recv_tcp(client, buf[:])
		testing.expect(t, rerr == nil && n > 0, "recv /stats")
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, "200 OK"), "status 200 OK em /stats")
		testing.expect(t, strings.contains(resp, `"requests":1`), "/stats deve reportar 1 requisicao")
		testing.expect(t, tstore.summary.tokens_saved_filter > 0, "tokens_saved_filter deve ser > 0")
		net.close(client)
	}
}
