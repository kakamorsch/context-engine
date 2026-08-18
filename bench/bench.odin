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
	fmt.printfln("(sink anti-otimização: %d)", bench_sink)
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
