// Benchmark do pipeline da Fase 1 (Context Engine):
// arena init -> push de N mensagens (~2KB cada) -> tokenização BPE completa
// -> soma de tokens -> destroy da arena.
//
// Dois cenários:
//   - "típico" (16 msgs, 32KB): request comum; meta do documento: < 1ms.
//   - "pesado" (100 msgs, 200KB): contexto inteiro reprocessado de uma vez;
//     mede o throughput bruto do tokenizador (pior caso).
//
// Nota arquitetural: em produção o histórico já chega tokenizado de turnos
// anteriores e só a mensagem nova passa pelo BPE — o cenário "pesado" é o
// limite inferior artificial, não o fluxo normal.
//
// Uso (a partir da raiz do projeto):
//   odin run bench -o:speed
package main

import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:thread"
import "core:time"

import engine "../src/engine"

MSG_BYTES :: 2048
NUM_ITERATIONS :: 1000
VOCAB_PATH :: "data/vocab.bpe"

// Texto ~2KB gerado deterministicamente (sem alocação por iteração).
make_message_text :: proc(buf: []u8) -> string {
	seed :: "O Context Engine intercepta, avalia, compacta e estrutura o fluxo de dados enviados para LLMs, reduzindo latencia e custo. "
	i := 0
	for i + len(seed) <= len(buf) {
		copy(buf[i:], seed)
		i += len(seed)
	}
	for i < len(buf) {
		buf[i] = ' '
		i += 1
	}
	return string(buf)
}

main :: proc() {
	tok, ok := engine.tokenizer_load(VOCAB_PATH)
	if !ok {
		fmt.eprintfln("falha ao carregar vocab: %s", VOCAB_PATH)
		return
	}
	defer engine.tokenizer_destroy(&tok)

	// Buffers de texto das mensagens vivem fora da arena (entrada da "rede").
	msg_buf := make([]u8, MSG_BYTES)
	defer delete(msg_buf)
	text := make_message_text(msg_buf)

	typical := measure(&tok, text, 16, NUM_ITERATIONS)
	heavy := measure(&tok, text, 100, NUM_ITERATIONS)

	fmt.printfln("mensagem: %d bytes | iterações: %d", len(text), NUM_ITERATIONS)
	report("típico ", 16, typical)
	report("pesado  ", 100, heavy)

	fmt.print("META < 1ms/ciclo: típico ")
	fmt.print(typical.p99 < 1.0 ? "OK" : "FALHOU")
	fmt.print(" | pesado ")
	fmt.println(heavy.p99 < 1.0 ? "OK" : "FALHOU")

	compare_serializers(&tok, text, "conteúdo longo")
	short_text := text[:64]
	compare_serializers(&tok, short_text, "chat curto realista")

	bench_sse_parser(text)
	bench_incremental(&tok, text)
	bench_ttft()
	bench_tool_filter(&tok)
	bench_code_and_niah(&tok)
	bench_incremental_cache(&tok, text)
	bench_phase12_eval_and_finops(&tok)

	fmt.printfln("(sink anti-otimização: %d)", bench_sink)
}

// ===================== Fase 7: filtro determinístico (RTK-inspired) =====================

bench_tool_filter :: proc(tok: ^engine.Tokenizer) {
	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	// Gera um log realista de cargo test (~30KB com ANSI + compiling + 250 passing + 1 erro)
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 80 {
		fmt.sbprintf(&sb, "\x1b[32m   Compiling\x1b[0m crate_dep_%d v1.2.%d\n", i, i % 10)
	}
	for i in 0 ..< 250 {
		fmt.sbprintf(&sb, "test engine::suite::test_case_%03d ... \x1b[32mok\x1b[0m\n", i)
	}
	for i in 0 ..< 40 {
		fmt.sbprintf(&sb, "2026-09-15T12:00:%02dZ WARN retrying connection to pool shard-02\n", i % 60)
	}
	strings.write_string(&sb, "test engine::suite::test_critical_failure ... \x1b[31mFAILED\x1b[0m\n")
	strings.write_string(&sb, "panicked at src/engine/window.odin:142: assertion failed\n")
	strings.write_string(&sb, "test result: FAILED. 250 passed; 1 failed; 0 ignored\n")
	raw := strings.to_string(sb)

	orig_tokens := engine.count_tokens(tok, raw)
	opts := engine.filter_options_default("cargo test")

	// Medição de redução + latência em 500 iterações
	ITERS :: 500
	durations := make([]time.Duration, ITERS)
	defer delete(durations)

	final_bytes := 0
	final_tokens: u32 = 0
	for i in 0 ..< ITERS {
		engine.request_arena_reset(&arena)
		t0 := time.tick_now()
		res := engine.filter_tool_output(raw, opts, alloc)
		durations[i] = time.tick_since(t0)
		bench_sink += u32(len(res.content))
		if i == 0 {
			final_bytes = len(res.content)
			final_tokens = engine.count_tokens(tok, res.content)
		}
	}
	slice.sort(durations)
	p50_us := f64(durations[ITERS / 2]) / 1e3
	p99_us := f64(durations[ITERS * 99 / 100]) / 1e3
	pct := 100.0 * (1.0 - f64(final_tokens) / f64(orig_tokens))

	fmt.printfln("\nFase 7 — filtro determinístico (log de teste %dKB): %d -> %d tok (-%.1f%%) | %d -> %d B | p50 %.1f µs | p99 %.1f µs",
		len(raw) / 1024, orig_tokens, final_tokens, pct, len(raw), final_bytes, p50_us, p99_us)
}

// ===================== Fase 8: filtro de código + retenção NIaH =====================

bench_code_and_niah :: proc(tok: ^engine.Tokenizer) {
	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	// 1. Filtro de assinaturas de código sobre um arquivo real do próprio projeto (server.odin)
	if raw_code, rerr := os.read_entire_file_from_path("src/engine/server.odin", context.allocator); rerr == nil {
		defer delete(raw_code)
		code_str := string(raw_code)
		orig_tok := engine.count_tokens(tok, code_str)
		opts := engine.filter_options_default("src/engine/server.odin")
		opts.kind = .Code_Data

		ITERS :: 200
		durs := make([]time.Duration, ITERS)
		defer delete(durs)
		final_tok: u32 = 0
		final_bytes := 0
		for i in 0 ..< ITERS {
			engine.request_arena_reset(&arena)
			t0 := time.tick_now()
			res := engine.filter_tool_output(code_str, opts, alloc)
			durs[i] = time.tick_since(t0)
			bench_sink += u32(len(res.content))
			if i == 0 {
				final_bytes = len(res.content)
				final_tok = engine.count_tokens(tok, res.content)
			}
		}
		slice.sort(durs)
		p50_us := f64(durs[ITERS / 2]) / 1e3
		pct := 100.0 * (1.0 - f64(final_tok) / f64(orig_tok))
		fmt.printfln("Fase 8 — filtro de código (server.odin %dKB): %d -> %d tok (-%.1f%%) | %d -> %d B | p50 %.1f µs",
			len(code_str) / 1024, orig_tok, final_tok, pct, len(code_str), final_bytes, p50_us)
	}
}

// ===================== Fase 9: cache incremental de tokenização =====================

bench_incremental_cache :: proc(tok: ^engine.Tokenizer, base_text: string) {
	// Simula o cenário "pesado" (100 msgs, ~200KB) em um loop ReAct:
	// 99 mensagens históricas já presentes no Message_Cache + 1 mensagem nova por turno.
	NUM_MSGS :: 100
	ITERS :: 500

	msgs := make([]string, NUM_MSGS)
	defer {
		for m in msgs {
			delete(m)
		}
		delete(msgs)
	}
	for i in 0 ..< NUM_MSGS {
		msgs[i] = fmt.aprintf("[msg #%03d] %s", i, base_text[:len(base_text) - 11])
	}

	cache := engine.message_cache_init(2048)
	defer engine.message_cache_destroy(&cache)

	// Warmup: popula as 99 mensagens históricas no cache
	{
		arena: engine.Request_Arena
		_ = engine.request_arena_init(&arena)
		alloc := engine.request_arena_allocator(&arena)
		ctx := engine.chat_context_init(alloc, NUM_MSGS)
		for i in 0 ..< NUM_MSGS - 1 {
			_ = engine.push_message_cached(&ctx, tok, &cache, "user", msgs[i])
		}
		engine.request_arena_destroy(&arena)
	}

	durations := make([]time.Duration, ITERS)
	defer delete(durations)

	for iter in 0 ..< ITERS {
		arena: engine.Request_Arena
		if engine.request_arena_init(&arena) != nil {
			continue
		}
		alloc := engine.request_arena_allocator(&arena)
		// Mensagem nova única a cada iteração (garante 99 hits + 1 miss real)
		fresh := fmt.aprintf("[turn #%d] %s", iter, base_text[:len(base_text) - 16], allocator = alloc)

		t0 := time.tick_now()
		ctx := engine.chat_context_init(alloc, NUM_MSGS)
		for i in 0 ..< NUM_MSGS - 1 {
			_ = engine.push_message_cached(&ctx, tok, &cache, "user", msgs[i])
		}
		_ = engine.push_message_cached(&ctx, tok, &cache, "user", fresh)
		engine.rank_messages(&ctx, len(ctx.messages) - 1, alloc)
		bench_sink += u32(engine.window_enforce(&ctx, 1_000_000, alloc))
		bench_sink += engine.total_tokens(&ctx)
		durations[iter] = time.tick_since(t0)

		engine.request_arena_destroy(&arena)
	}

	slice.sort(durations)
	p50_ms := time.duration_milliseconds(durations[ITERS / 2])
	p99_ms := time.duration_milliseconds(durations[ITERS * 99 / 100])
	fmt.printfln("Fase 9 — pesado incremental (100 msgs, 200KB, 99%% cache hit): p50 %.4f ms | p99 %.4f ms | META < 1ms: %s",
		p50_ms, p99_ms, p99_ms < 1.0 ? "OK" : "FALHOU")
}

// ===================== Fase 12: Retenção (Acerto × Corte) & FinOps KV Cache =====================

bench_phase12_eval_and_finops :: proc(tok: ^engine.Tokenizer) {
	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	// 1. Suíte de 12 tarefas: Taxa de retenção do sinal crítico × Redução de tokens BPE
	results, passed, total := engine.run_task_retention_eval(tok, alloc)
	fmt.printfln("\nFase 12 — Avaliação de Retenção × Corte de Tokens (%d/%d tarefas OK = %.1f%%):",
		passed, total, f64(passed) / f64(total) * 100.0)
	fmt.println("  Tarefa                                 | Orig   -> Final  | Corte  | Sinal")
	fmt.println("  ---------------------------------------|------------------|--------|------")
	sum_orig: u64 = 0
	sum_final: u64 = 0
	for r in results {
		sum_orig += u64(r.tokens_orig)
		sum_final += u64(r.tokens_final)
		fmt.printfln("  %-38s | %-6d -> %-6d | %-5.1f%% | %s",
			r.name, r.tokens_orig, r.tokens_final, r.saved_pct, r.signal_retained ? "OK" : "FALHOU")
	}
	avg_cut := (sum_orig > 0) ? (f64(sum_orig - sum_final) / f64(sum_orig) * 100.0) : 0.0
	fmt.printfln("  TOTAL AGREGADO                         | %-6d -> %-6d | %-5.1f%% | %d/%d",
		sum_orig, sum_final, avg_cut, passed, total)

	// 2. Comparativo FinOps com KV Prompt Caching LIGADO (30 turnos ReAct, budget 4096)
	finops := engine.simulate_finops_kv_cache(tok, 30, 4096, alloc)
	fmt.println("\nFase 12 — FinOps com KV Prompt Caching LIGADO (30 turnos ReAct, budget 4096):")
	fmt.println("  Estratégia                            | Enviados | KV Read% | Pico/T | Anthropic($)     | OpenAI($)")
	fmt.println("  --------------------------------------|----------|----------|--------|------------------|----------")
	base_anth := finops[0].anthropic_usd
	for s in finops {
		kv_pct: f64 = (s.total_sent_tokens > 0) ? (f64(s.total_cache_read_tok) / f64(s.total_sent_tokens) * 100.0) : 0.0
		delta_pct: f64 = (base_anth > 0) ? ((s.anthropic_usd / base_anth - 1.0) * 100.0) : 0.0
		fmt.printfln("  %s | %-8d | %-6.1f%%  | %-6d | $%.4f (%+5.1f%%) | $%.4f",
			s.name, s.total_sent_tokens, kv_pct, s.max_turn_tokens, s.anthropic_usd, delta_pct, s.openai_usd)
	}
}

// ===================== Fase 4: streaming & IO =====================

SSE_BENCH_EVENTS :: 2500 // ~300KB de stream sintético
SSE_BENCH_ITERS :: 200
TTFT_ITERS :: 200

// Estado do callback de parser no bench: conta bytes e deltas.
SSE_Bench_State :: struct {
	bytes: int,
	calls: int,
}

sse_bench_cb :: proc(user: rawptr, text: string) {
	s := cast(^SSE_Bench_State)user
	s.bytes += len(text)
	s.calls += 1
}

// Monta um stream SSE sintético de chat-completions com `n` deltas de 64B
// (payload ASCII sem escapes → fast path zero-copy do parser).
make_sse_stream :: proc(n: int, payload64: string, allocator: mem.Allocator) -> []u8 {
	b := strings.builder_make(allocator)
	for _ in 0 ..< n {
		strings.write_string(&b, `data: {"choices":[{"delta":{"content":"`)
		strings.write_string(&b, payload64[:64])
		strings.write_string(&b, `"}}]}`)
		strings.write_string(&b, "\n\n")
	}
	strings.write_string(&b, "data: [DONE]\n\n")
	return transmute([]u8)strings.to_string(b)
}

// Alimenta o parser com o stream em chunks de 4KB (simula segmentos TCP).
sse_feed_all :: proc(p: ^engine.SSE_Parser, stream: []u8, s: ^SSE_Bench_State) {
	CHUNK :: 4096
	for off := 0; off < len(stream); off += CHUNK {
		end := min(off + CHUNK, len(stream))
		engine.sse_parser_feed(p, stream[off:end], sse_bench_cb, s)
	}
}

// Throughput do parser SSE: stream alimentado em chunks de 4KB (simulando
// segmentos TCP). Meta: ordem de GB/s — parsing nunca pode ser o gargalo.
bench_sse_parser :: proc(text: string) {
	stream := make_sse_stream(SSE_BENCH_EVENTS, text, context.allocator)
	defer delete(stream)

	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	state := SSE_Bench_State{}

	// warmup
	for _ in 0 ..< 10 {
		engine.request_arena_reset(&arena)
		p := engine.sse_parser_init(alloc)
		sse_feed_all(&p, stream, &state)
	}

	durations := make([]time.Duration, SSE_BENCH_ITERS)
	defer delete(durations)
	for i in 0 ..< SSE_BENCH_ITERS {
		engine.request_arena_reset(&arena)
		start := time.tick_now()
		p := engine.sse_parser_init(alloc)
		sse_feed_all(&p, stream, &state)
		durations[i] = time.tick_since(start)
	}
	slice.sort(durations)
	p50 := time.duration_microseconds(durations[SSE_BENCH_ITERS / 2])
	mbps := f64(len(stream)) / time.duration_seconds(durations[SSE_BENCH_ITERS / 2]) / 1e6
	fmt.printfln("\nFase 4 — parser SSE: %dKB em %d chunks de 4KB | p50 %.1f µs | %.0f MB/s",
		len(stream) / 1024, (len(stream) + 4095) / 4096, p50, mbps)
}

// Atualização incremental pós-[DONE]: push_message (BPE + Term_Stats) sobre
// uma resposta de 2KB. Meta: < 20 µs.
bench_incremental :: proc(tok: ^engine.Tokenizer, text: string) {
	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	durations := make([]time.Duration, NUM_ITERATIONS)
	defer delete(durations)
	for i in 0 ..< NUM_ITERATIONS {
		engine.request_arena_reset(&arena)
		ctx := engine.chat_context_init(alloc)
		engine.push_message(&ctx, tok, "user", "pergunta")
		start := time.tick_now()
		engine.push_message(&ctx, tok, "assistant", text)
		durations[i] = time.tick_since(start)
		bench_sink += engine.total_tokens(&ctx)
	}
	slice.sort(durations)
	p50 := time.duration_microseconds(durations[NUM_ITERATIONS / 2])
	p99 := time.duration_microseconds(durations[NUM_ITERATIONS * 99 / 100])
	fmt.printfln("Fase 4 — incremental pós-[DONE] (2KB): p50 %.1f µs | p99 %.1f µs (meta < 20 µs)", p50, p99)
}

// Servidor loopback para o bench de TTFT: aceita `count` conexões, responde
// SSE enlatado (headers + 1 chunk + 0) num único send.
TTFT_Server :: struct {
	listener: net.TCP_Socket,
	response: string,
	count:    int,
}

ttft_serve :: proc(data: rawptr) {
	srv := cast(^TTFT_Server)data
	for _ in 0 ..< srv.count {
		client, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			return
		}
		buf: [4096]u8
		net.recv_tcp(client, buf[:])
		net.send_tcp(client, transmute([]u8)srv.response)
		net.close(client)
	}
}

// Rastreia a latência do primeiro chunk entregue ao consumidor.
First_Tracker :: struct {
	t0:    time.Tick,
	first: time.Duration,
	got:   bool,
}

first_chunk_cb :: proc(user: rawptr, chunk: []u8) {
	tr := cast(^First_Tracker)user
	if !tr.got {
		tr.first = time.tick_since(tr.t0)
		tr.got = true
	}
}

// Overhead de TTFT: latência do primeiro byte até o primeiro on_text no
// pipeline completo (dial + request + parse de headers + de-chunk + parser
// SSE) menos o mesmo caminho em socket cru (dial + request + 1 recv).
// Meta: < 0,1 ms de overhead.
bench_ttft :: proc() {
	event := `data: {"choices":[{"delta":{"content":"x"}}]}` + "\n\n"
	response := fmt.tprintf(
		"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n" +
		"%x\r\n%s\r\n0\r\n\r\n",
		len(event), event,
	)

	listener, err := net.listen_tcp(net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0})
	if err != nil {
		return
	}
	defer net.close(listener)
	ep, _ := net.bound_endpoint(listener)
	url := fmt.tprintf("http://127.0.0.1:%d/v1/chat/completions", ep.port)

	srv := TTFT_Server{listener = listener, response = response, count = 2 * TTFT_ITERS}
	thr := thread.create_and_start_with_data(&srv, ttft_serve)
	defer {
		thread.join(thr)
		thread.destroy(thr)
	}

	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	raw_req := "POST /v1/chat/completions HTTP/1.1\r\nHost: x\r\nContent-Length: 0\r\n\r\n"

	full_total, raw_total: time.Duration
	for _ in 0 ..< TTFT_ITERS {
		// Caminho completo: http_post_stream até o primeiro on_chunk.
		engine.request_arena_reset(&arena)
		tr := First_Tracker{}
		tr.t0 = time.tick_now()
		engine.http_post_stream(alloc, url, nil, "{}", first_chunk_cb, &tr)
		full_total += tr.first

		// Socket cru: dial + send + primeiro recv.
		t0 := time.tick_now()
		sock, derr := net.dial_tcp(fmt.tprintf("127.0.0.1:%d", ep.port))
		if derr == nil {
			net.send_tcp(sock, transmute([]u8)raw_req)
			buf: [4096]u8
			net.recv_tcp(sock, buf[:])
			raw_total += time.tick_since(t0)
			net.close(sock)
		}
	}

	full_us := f64(full_total) / TTFT_ITERS / 1e3
	raw_us := f64(raw_total) / TTFT_ITERS / 1e3
	fmt.printfln("Fase 4 — TTFT loopback: pipeline %.1f µs | socket cru %.1f µs | overhead %.1f µs (meta < 100 µs)",
		full_us, raw_us, full_us - raw_us)
}

// Comparativo de serialização (Fase 3): bytes, tokens exatos (BPE do engine)
// e tempo médio de serialização no cenário típico (16 msgs).
compare_serializers :: proc(tok: ^engine.Tokenizer, text: string, label: string) {
	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	Format :: struct {
		name: string,
		ser:  proc(ctx: ^engine.Chat_Context, allocator: mem.Allocator) -> string,
	}
	formats := []Format{
		{"JSON", engine.serialize_json},
		{"TOON", engine.serialize_toon},
		{"TRON", engine.serialize_tron},
	}

	fmt.printfln("\nserialização (16 msgs x %dB, %s):", len(text), label)
	ref_tokens: f64 = 0
	ref_overhead: f64 = 0
	for f in formats {
		// Medição de bytes/tokens num contexto construído uma vez.
		engine.request_arena_reset(&arena)
		ctx := engine.chat_context_init(alloc)
		for _ in 0 ..< 16 {
			engine.push_message_raw(&ctx, "user", text)
		}
		payload := f.ser(&ctx, alloc)
		tokens := engine.count_tokens(tok, payload)
		overhead := f64(len(payload) - 16 * len(text)) // bytes estruturais do formato
		if f.name == "JSON" {
			ref_tokens = f64(tokens)
			ref_overhead = overhead
		}

		// Tempo: só a chamada de serialização, com arena fresca por iteração
		// (inclui o custo real de alocação do builder na arena).
		total: time.Duration
		for _ in 0 ..< NUM_ITERATIONS {
			engine.request_arena_reset(&arena)
			ctx2 := engine.chat_context_init(alloc)
			for _ in 0 ..< 16 {
				engine.push_message_raw(&ctx2, "user", text)
			}
			start := time.tick_now()
			out := f.ser(&ctx2, alloc)
			total += time.tick_since(start)
			bench_sink += u32(out[0])
		}
		us := f64(total) / NUM_ITERATIONS / 1e3
		reduction := 100 * (1 - f64(tokens) / ref_tokens)
		ov_reduction := ref_overhead > 0 ? 100 * (1 - overhead / ref_overhead) : 0
		fmt.printfln("  %s: %6d bytes | %6d tokens | %+5.1f%% tokens vs JSON | %+5.1f%% overhead vs JSON | %6.1f µs",
			f.name, len(payload), tokens, reduction, ov_reduction, us)
	}
}

Stats :: struct {
	mean, p50, p99: f64,
	total_bytes:    int,
}

measure :: proc(tok: ^engine.Tokenizer, text: string, num_messages, iterations: int) -> Stats {
	durations := make([]time.Duration, iterations)
	defer delete(durations)

	for _ in 0 ..< 10 {
		run_cycle(tok, text, num_messages) // warmup
	}
	for i in 0 ..< iterations {
		start := time.tick_now()
		run_cycle(tok, text, num_messages)
		durations[i] = time.tick_since(start)
	}
	slice.sort(durations)

	total: f64
	for d in durations {
		total += time.duration_milliseconds(d)
	}
	return Stats{
		mean        = total / f64(iterations),
		p50         = time.duration_milliseconds(durations[iterations / 2]),
		p99         = time.duration_milliseconds(durations[iterations * 99 / 100]),
		total_bytes = num_messages * len(text),
	}
}

report :: proc(label: string, num_messages: int, s: Stats) {
	fmt.printfln("%s (%3d msgs, %3dKB): mean %.4f ms | p50 %.4f ms | p99 %.4f ms | %.0f MB/s",
		label, num_messages, s.total_bytes / 1024, s.mean, s.p50, s.p99,
		f64(s.total_bytes) / (s.p50 * 1000))
}

// Um ciclo completo de requisição da Fase 1.
run_cycle :: proc(tok: ^engine.Tokenizer, text: string, num_messages: int) {
	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		return
	}
	defer engine.request_arena_destroy(&arena)

	ctx := engine.chat_context_init(engine.request_arena_allocator(&arena))
	for _ in 0 ..< num_messages {
		engine.push_message(&ctx, tok, "user", text)
	}
	alloc := engine.request_arena_allocator(&arena)
	engine.rank_messages(&ctx, len(ctx.messages) - 1, alloc)
	bench_sink += u32(engine.window_enforce(&ctx, 1_000_000, alloc))
	bench_sink += engine.total_tokens(&ctx)
}

// Sink para impedir que o otimizador elimine o trabalho medido.
bench_sink: u32
