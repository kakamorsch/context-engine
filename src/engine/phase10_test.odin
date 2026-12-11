package engine

import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"

@(test)
test_custom_rules_parse_apply_and_keep_override :: proc(t: ^testing.T) {
	rules_src := `
# Regras customizadas para deploy
[deploy-noise]
match_cmd = ["deploy-cli", "helmfile"]
drop_prefix = DEBUG:, TRACE:
drop_contains = heartbeat, Uploading chunk
keep_contains = Deployed, CRITICAL
max_lines = 10
`
	rs := rule_set_parse(rules_src)
	defer rule_set_destroy(&rs)

	testing.expect_value(t, len(rs.rules), 1)
	testing.expect_value(t, rs.rules[0].name, "deploy-noise")
	testing.expect_value(t, rs.rules[0].max_lines, 10)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	raw := "DEBUG: init handshake\n" +
		"TRACE: socket ready\n" +
		"INFO: Uploading chunk 1/20\n" +
		"INFO: heartbeat ok\n" +
		"DEBUG: CRITICAL alert must survive drop_prefix\n" +
		"ERROR: failed to reach canary node\n" +
		"INFO: Deployed revision 42\n"

	opts := filter_options_default("deploy-cli push")
	opts.rules = &rs
	res := filter_tool_output(raw, opts, alloc)

	testing.expect(t, res.was_modified, "regra customizada deve filtrar linhas")
	testing.expect(t, !strings.contains(res.content, "init handshake"), "DEBUG: filtrado")
	testing.expect(t, !strings.contains(res.content, "Uploading chunk"), "drop_contains filtrado")
	testing.expect(t, strings.contains(res.content, "CRITICAL alert"), "keep_contains sobrepoe drop_prefix")
	testing.expect(t, strings.contains(res.content, "ERROR: failed"), "linha de erro sempre preservada")
	testing.expect(t, strings.contains(res.content, "Deployed revision 42"), "keep_contains preservado")

	// Comando que nao casa match_cmd nao deve aplicar a regra
	opts_other := filter_options_default("ls -la")
	opts_other.rules = &rs
	out_other, drop_other, mod_other := apply_custom_rules(raw, "ls -la", &rs, alloc)
	testing.expect(t, !mod_other && drop_other == 0, "regra nao deve rodar em comando diferente")
	testing.expect_value(t, out_other, raw)
}

@(test)
test_custom_rules_load_from_file :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tmp_dir, derr := os.make_directory_temp("", "ce_rules_*", alloc)
	testing.expect(t, derr == nil, "temp dir")
	defer os.remove_all(tmp_dir)

	rpath := fmt.aprintf("%s/rules.conf", tmp_dir, allocator = alloc)
	content := "[mytool]\nmatch_cmd = mytool\ndrop_contains = NOISE\n"
	testing.expect(t, os.write_entire_file(rpath, content) == nil, "write rules")

	rs, ok := rule_set_load(rpath)
	testing.expect(t, ok, "rule_set_load deve carregar arquivo")
	defer rule_set_destroy(&rs)

	opts := filter_options_default("mytool run")
	opts.rules = &rs
	res := filter_tool_output("line 1\nNOISE line 2\nline 3", opts, alloc)
	testing.expect(t, !strings.contains(res.content, "NOISE"), "linha NOISE removida via arquivo")
	testing.expect(t, strings.contains(res.content, "line 1"), "linha 1 mantida")
}

Stress_Worker_Data :: struct {
	tok:       ^Tokenizer,
	cache:     ^Message_Cache,
	telemetry: ^Telemetry_Store,
	worker_id: int,
}

stress_worker_proc :: proc(data: rawptr) {
	d := cast(^Stress_Worker_Data)data
	arena: Request_Arena
	if request_arena_init(&arena) != nil {
		return
	}
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	for i in 0 ..< 40 {
		request_arena_reset(&arena)
		ctx := chat_context_init(alloc, 4)
		// Metade compartilhada entre threads (alta contenção de hit), metade única
		shared := fmt.aprintf("shared context message slot %d", i % 10, allocator = alloc)
		unique := fmt.aprintf("worker %d unique turn %d", d.worker_id, i, allocator = alloc)
		_ = push_message_cached(&ctx, d.tok, d.cache, "user", shared)
		_ = push_message_cached(&ctx, d.tok, d.cache, "user", unique)

		telemetry_record_event(d.telemetry, Telemetry_Record{
			timestamp_unix      = 1760000000,
			mode                = "agent",
			label               = "concurrent-test",
			tokens_original     = 100,
			tokens_after_filter = 80,
			tokens_after_prune  = 60,
			tokens_final        = 50,
			elapsed_us          = 10,
		}, alloc)
	}
}

@(test)
test_concurrent_message_cache_and_telemetry_stress :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	cache := message_cache_init(64)
	defer message_cache_destroy(&cache)
	tstore := Telemetry_Store{}

	WORKERS :: 8
	threads: [WORKERS]^thread.Thread
	datas: [WORKERS]Stress_Worker_Data

	for w in 0 ..< WORKERS {
		datas[w] = Stress_Worker_Data{
			tok       = &tok,
			cache     = &cache,
			telemetry = &tstore,
			worker_id = w,
		}
		threads[w] = thread.create_and_start_with_data(&datas[w], stress_worker_proc)
	}
	for w in 0 ..< WORKERS {
		thread.join(threads[w])
		thread.destroy(threads[w])
	}

	snap := telemetry_snapshot(&tstore)
	testing.expect_value(t, snap.total_requests, u64(WORKERS * 40))
	testing.expect_value(t, snap.tokens_saved_total, u64(WORKERS * 40 * 50))

	hits, misses, _ := message_cache_stats(&cache)
	testing.expect_value(t, hits + misses, u64(WORKERS * 40 * 2))
	testing.expect(t, hits > 0, "mensagens compartilhadas entre threads devem gerar cache hits")
}

@(test)
test_server_v1_models_and_concurrent_connections :: proc(t: ^testing.T) {
	listener, err := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	testing.expect(t, err == nil, "listen loopback")
	defer net.close(listener)
	ep, _ := net.bound_endpoint(listener)

	tstore := Telemetry_Store{}
	state := Test_Server_State{
		listener = listener,
		count    = 4,
		cfg = Server_Config{
			port          = ep.port,
			default_model = "MiniMax-M3",
			telemetry     = &tstore,
			concurrent    = true,
		},
	}

	// Worker que aceita `count` conexões e despacha concorrentemente (igual server_listen_and_serve)
	concurrent_accept :: proc(data: rawptr) {
		s := cast(^Test_Server_State)data
		for _ in 0 ..< s.count {
			client, _, aerr := net.accept_tcp(s.listener)
			if aerr != nil {
				return
			}
			thread.run_with_poly_data2(client, &s.cfg, server_handle_connection)
		}
	}

	thr := thread.create_and_start_with_data(&state, concurrent_accept)
	defer {
		thread.join(thr)
		thread.destroy(thr)
	}

	addr := fmt.tprintf("127.0.0.1:%d", ep.port)

	// 1. GET /v1/models (probing de Hermes Agent / pi.dev / OpenClaw)
	{
		c, derr := net.dial_tcp(addr)
		testing.expect(t, derr == nil, "dial /v1/models")
		net.send_tcp(c, transmute([]u8)string("GET /v1/models HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
		buf: [2048]u8
		n, rerr := net.recv_tcp(c, buf[:])
		testing.expect(t, rerr == nil && n > 0, "recv /v1/models")
		resp := string(buf[:n])
		testing.expect(t, strings.contains(resp, "200 OK"), "status 200 em /v1/models")
		testing.expect(t, strings.contains(resp, `"id":"MiniMax-M3"`), "modelo anunciado em /v1/models")
		testing.expect(t, strings.contains(resp, `"context_length":128000`), "context_length >= 64k anunciado para Hermes")
		net.close(c)
	}

	// 2. GET /models (alias)
	{
		c, derr := net.dial_tcp(addr)
		testing.expect(t, derr == nil, "dial /models")
		net.send_tcp(c, transmute([]u8)string("GET /models HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
		buf: [2048]u8
		n, _ := net.recv_tcp(c, buf[:])
		testing.expect(t, strings.contains(string(buf[:n]), `"object":"list"`), "alias /models responde lista OpenAI")
		net.close(c)
	}

	// 3 & 4. Duas requisições paralelas (/health e /stats)
	{
		c1, d1 := net.dial_tcp(addr)
		c2, d2 := net.dial_tcp(addr)
		testing.expect(t, d1 == nil && d2 == nil, "dial paralelo")
		net.send_tcp(c1, transmute([]u8)string("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
		net.send_tcp(c2, transmute([]u8)string("GET /stats HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"))
		b1, b2: [1024]u8
		n1, _ := net.recv_tcp(c1, b1[:])
		n2, _ := net.recv_tcp(c2, b2[:])
		testing.expect(t, strings.contains(string(b1[:n1]), "200 OK"), "health concorrente OK")
		testing.expect(t, strings.contains(string(b2[:n2]), `"requests":0`), "stats concorrente OK")
		net.close(c1)
		net.close(c2)
	}
}

@(test)
test_integrations_hermes_pi_openclaw_generators_and_install :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	opts := Hook_Options{
		binary_path = "/usr/local/bin/context-engine",
		tee_dir     = "/tmp/ce-tee",
		proxy_port  = 8080,
		budget      = 8192,
		model_id    = "MiniMax-M3",
	}

	// Hermes
	hermes := generate_hermes_config(opts, alloc)
	testing.expect(t, strings.contains(hermes, "OPENAI_BASE_URL=\"http://127.0.0.1:8080/v1\""), "Hermes .env")
	testing.expect(t, strings.contains(hermes, "custom_providers:"), "Hermes config.yaml")
	testing.expect(t, strings.contains(hermes, "/v1/models"), "Hermes valida /v1/models")

	// pi.dev / pidotdev
	pi_models := generate_pi_models_json(opts, alloc)
	testing.expect(t, strings.contains(pi_models, `"openai-completions"`), "pi.dev usa api openai-completions")
	testing.expect(t, strings.contains(pi_models, `"http://127.0.0.1:8080/v1"`), "pi.dev baseUrl")
	pi_ext := generate_pi_extension_ts(opts, alloc)
	testing.expect(t, strings.contains(pi_ext, `pi.on("tool:call"`), "extensao pi.dev usa tool:call")
	testing.expect(t, strings.contains(pi_ext, `context-engine`), "extensao pi.dev chama context-engine")

	// OpenClaw
	oc_cfg := generate_openclaw_config_json(opts, alloc)
	testing.expect(t, strings.contains(oc_cfg, `"mode": "merge"`), "OpenClaw models.mode merge")
	testing.expect(t, strings.contains(oc_cfg, `"context-engine/MiniMax-M3"`), "OpenClaw primary model")
	oc_hook := generate_openclaw_hook_ts(opts, alloc)
	testing.expect(t, strings.contains(oc_hook, `api.on("before_tool_call"`), "OpenClaw hook before_tool_call")

	// Instalação em diretório temporário
	tmp_home, derr := os.make_directory_temp("", "ce_int_home_*", alloc)
	testing.expect(t, derr == nil, "temp home")
	defer os.remove_all(tmp_home)

	h_path, h_ok := install_hermes_integration(tmp_home, opts, alloc)
	testing.expect(t, h_ok && os.is_file(h_path), "install hermes")

	pi_m, pi_e, pi_ok := install_pi_integration(tmp_home, opts, alloc)
	testing.expect(t, pi_ok && os.is_file(pi_m) && os.is_file(pi_e), "install pi.dev")

	oc_c, oc_h, oc_ok := install_openclaw_integration(tmp_home, opts, alloc)
	testing.expect(t, oc_ok && os.is_file(oc_c) && os.is_file(oc_h), "install openclaw")
}
