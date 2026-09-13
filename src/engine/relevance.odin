package engine

import "core:math"
import "core:mem"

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
// A ordenação usa radix sort LSD local: slice.sort (smoothsort) tem uma
// chamada indireta por comparação, ~4x mais lento para u32 neste volume.
term_stats_build :: proc(tokens: []u32, allocator: mem.Allocator) -> Term_Stats {
	if len(tokens) == 0 {
		return {}
	}
	sorted := make([]u32, len(tokens), allocator)
	copy(sorted, tokens)
	scratch := make([]u32, len(tokens), allocator)
	radix_sort_u32(sorted, scratch)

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

// IDF de Robertson (não-negativo): ln(1 + (N - df + 0.5) / (df + 0.5)).
bm25_idf :: proc(n_docs, df: int) -> f32 {
	return math.ln(1 + (f32(n_docs) - f32(df) + 0.5) / (f32(df) + 0.5))
}

// Recalcula statistical_score e recency_weight de todas as mensagens para a
// query do turno (os termos de term_stats[query_index]). Custo por turno:
// |termos únicos da query| × N buscas binárias — os TF por mensagem já estão
// cacheados desde a entrada de cada mensagem.
rank_messages :: proc(ctx: ^Chat_Context, query_index: int, allocator: mem.Allocator,
	alpha := RECENCY_ALPHA, lambda := RECENCY_LAMBDA, tool_lambda := RECENCY_LAMBDA) {
	n := len(ctx.messages)
	if n == 0 {
		return
	}
	query := &ctx.term_stats[query_index]

	// df de cada termo da query sobre o corpus inteiro.
	dfs := make([]u32, len(query.ids), allocator)
	avgdl: f32 = 0
	for i in 0 ..< n {
		avgdl += f32(ctx.term_stats[i].total)
	}
	avgdl /= f32(n)
	for qid, qi in query.ids {
		df: u32 = 0
		for i in 0 ..< n {
			if term_stats_tf(&ctx.term_stats[i], qid) > 0 {
				df += 1
			}
		}
		dfs[qi] = df
	}

	raw := make([]f32, n, allocator)
	max_score: f32 = 0
	for i in 0 ..< n {
		ts := &ctx.term_stats[i]
		dl := f32(ts.total)
		s: f32 = 0
		for qid, qi in query.ids {
			tf := f32(term_stats_tf(ts, qid))
			if tf == 0 {
				continue
			}
			idf := bm25_idf(n, int(dfs[qi]))
			s += idf * (tf * (BM25_K1 + 1)) /
				(tf + BM25_K1 * (1 - BM25_B + BM25_B * dl / avgdl))
		}
		raw[i] = s
		if s > max_score {
			max_score = s
		}
	}

	for i in 0 ..< n {
		norm: f32 = 0
		if max_score > 0 {
			norm = raw[i] / max_score
		}
		dt := f32(n - 1 - i)
		eff_lambda := (ctx.messages[i].role == "tool") ? tool_lambda : lambda
		ctx.scores[i].statistical_score = norm
		ctx.scores[i].recency_weight = math.exp(-eff_lambda * dt)
	}
}

// Score_final = (1-α)·BM25_norm + α·recency. Soma ponderada (não produto):
// não zera mensagens antigas com definições cruciais quando a query não
// repete os termos exatos.
final_score :: proc(s: Message_Score, alpha := RECENCY_ALPHA) -> f32 {
	return (1 - alpha) * s.statistical_score + alpha * s.recency_weight
}

// Radix sort LSD de 4 passes (8 bits/pass) para []u32, in-place em `data`.
// Estável, O(4n), sem comparador indireto. `scratch` deve ter len >= len(data).
@(private)
radix_sort_u32 :: proc(data, scratch: []u32) {
	src, dst := data, scratch
	for pass in 0 ..< 4 {
		shift := u32(pass * 8)
		count: [256]u32
		for v in src {
			count[(v >> shift) & 0xFF] += 1
		}
		sum: u32 = 0
		for i in 0 ..< 256 {
			c := count[i]
			count[i] = sum
			sum += c
		}
		for v in src {
			digit := (v >> shift) & 0xFF
			dst[count[digit]] = v
			count[digit] += 1
		}
		src, dst = dst, src
	}
	// 4 passes (par): o resultado termina em `data`.
}
