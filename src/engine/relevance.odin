package engine

import "core:mem"
import "core:slice"

BM25_K1 :: f32(1.2)
BM25_B :: f32(0.75)
RECENCY_ALPHA :: f32(0.35)
RECENCY_LAMBDA :: f32(0.15)

// Term_Stats é o histograma TF de uma mensagem, computado UMA vez quando ela
// entra no contexto (incrementalidade). Dois arrays paralelos ordenados por id:
// busca binária por termo, layout plano, sem hashing por consulta.
Term_Stats :: struct {
	ids:    []u32, // ids únicos de token, ordenados
	counts: []u32, // paralelo a ids
	total:  u32,   // |d| = número total de tokens da mensagem
}

// Ordena uma cópia dos tokens e faz run-length encoding.
// A cópia é o único custo extra por mensagem; vive na arena da requisição.
term_stats_build :: proc(tokens: []u32, allocator: mem.Allocator) -> Term_Stats {
	if len(tokens) == 0 {
		return {}
	}
	sorted := make([]u32, len(tokens), allocator)
	copy(sorted, tokens)
	slice.sort(sorted)

	ids := make([dynamic]u32, 0, 64, allocator)
	counts := make([dynamic]u32, 0, 64, allocator)
	run: u32 = 1
	for i in 1 ..< len(sorted) {
		if sorted[i] == sorted[i - 1] {
			run += 1
		} else {
			append(&ids, sorted[i - 1])
			append(&counts, run)
			run = 1
		}
	}
	append(&ids, sorted[len(sorted) - 1])
	append(&counts, run)
	return Term_Stats{ids = ids[:], counts = counts[:], total = u32(len(tokens))}
}

// TF de um termo via busca binária nos ids ordenados.
term_stats_tf :: proc(ts: ^Term_Stats, id: u32) -> u32 {
	lo, hi := 0, len(ts.ids)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ts.ids[mid] == id {
			return ts.counts[mid]
		} else if id < ts.ids[mid] {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return 0
}
