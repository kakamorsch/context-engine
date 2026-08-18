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
import "core:slice"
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

	fmt.printfln("(sink anti-otimização: %d)", bench_sink)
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
