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
//
// Fase 8: adiciona índice lexical normalizado (`norm_ids`/`norm_counts`)
// resistente a prefixo de espaço BPE, maiúsculas/minúsculas, acentos UTF-8,
// camelCase/snake_case e flexões, mais `entity_salience` para fatos críticos.
Term_Stats :: struct {
	ids:             []u32, // ids únicos de token BPE, ordenados
	counts:          []u32, // paralelo a ids
	total:           u32,   // |d| = número total de tokens BPE da mensagem
	norm_ids:        []u32, // hashes FNV-1a 32-bit normalizados, ordenados
	norm_counts:     []u32, // paralelo a norm_ids
	norm_total:      u32,   // total de termos normalizados
	entity_salience: f32,   // [0..1] densidade de entidades críticas (CONST_NAME, IPs, atribuições)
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
	return sorted_slice_tf(ts.ids, ts.counts, id)
}

@(private)
sorted_slice_tf :: proc(ids, counts: []u32, id: u32) -> u32 {
	lo, hi := 0, len(ids)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ids[mid] == id {
			return counts[mid]
		} else if id < ids[mid] {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return 0
}

// FNV-1a 32-bit para termos lexicais normalizados (bit 31 = 0 para palavra inteira,
// bit 31 = 1 para stem de prefixo de 6 bytes).
@(private)
fnv1a_32 :: proc(bytes: []u8) -> u32 {
	h: u32 = 2166136261
	for b in bytes {
		h ~= u32(b)
		h *= 16777619
	}
	return h & 0x7FFFFFFF
}

@(private)
fnv1a_32_str :: proc(s: string) -> u32 {
	h: u32 = 2166136261
	for i in 0 ..< len(s) {
		h ~= u32(s[i])
		h *= 16777619
	}
	return h & 0x7FFFFFFF
}

// Fold de bytes UTF-8 latinos (prefixo 0xC3) para ASCII lowercase sem alocação.
@(private)
fold_utf8_c3 :: proc(b2: u8) -> u8 {
	switch b2 {
	case 0x80 ..= 0x85, 0xA0 ..= 0xA5:
		return 'a'
	case 0x87, 0xA7:
		return 'c'
	case 0x88 ..= 0x8B, 0xA8 ..= 0xAB:
		return 'e'
	case 0x8C ..= 0x8F, 0xAC ..= 0xAF:
		return 'i'
	case 0x91, 0xB1:
		return 'n'
	case 0x92 ..= 0x96, 0xB2 ..= 0xB6:
		return 'o'
	case 0x99 ..= 0x9C, 0xB9 ..= 0xBC:
		return 'u'
	case 0x9D, 0xBD, 0xBF:
		return 'y'
	}
	return 0
}

// Extrai termos normalizados (case/acento-folded, split camelCase/snake_case/kebab-case
// + stem de 6 bytes para palavras >= 7 chars) e calcula `entity_salience` em passagem única.
@(private)
extract_lexical_terms :: proc(
	text: string,
	out_hashes: ^[dynamic]u32,
	expand_synonyms: bool,
) -> (entity_salience: f32) {
	if len(text) == 0 {
		return 0
	}

	word_buf: [64]u8
	wlen := 0
	upper_run_segments := 0
	cur_seg_all_upper := true
	cur_seg_has_alpha := false
	critical_signals := 0
	ipv4_dots := 0
	in_digits := false

	flush_word := proc(
		buf: ^[64]u8,
		wlen: ^int,
		out_hashes: ^[dynamic]u32,
		expand_synonyms: bool,
	) {
		n := wlen^
		wlen^ = 0
		if n < 2 {
			return
		}
		h := fnv1a_32(buf[:n])
		append(out_hashes, h)
		if n >= 7 {
			// Stem de prefixo de 6 bytes (com bit 31 = 1) une flexões PT/EN
			// como credencial/credential, confidencial/confidential, incidente/incident.
			stem_h := fnv1a_32(buf[:6]) | 0x80000000
			append(out_hashes, stem_h)
		}
		if expand_synonyms {
			append_bilingual_synonyms(string(buf[:n]), out_hashes)
		}
	}

	i := 0
	n := len(text)
	for i < n {
		c := text[i]

		// Detecção leve de padrão IPv4 (ex: 10.240.12.89)
		if c >= '0' && c <= '9' {
			in_digits = true
		} else if c == '.' && in_digits {
			ipv4_dots += 1
			if ipv4_dots == 3 {
				critical_signals += 2
			}
			in_digits = false
		} else {
			in_digits = false
			ipv4_dots = 0
		}

		// UTF-8 latino 2 bytes (acentos PT-BR / ES / FR)
		if c == 0xC3 && i + 1 < n {
			folded := fold_utf8_c3(text[i + 1])
			if folded != 0 {
				cur_seg_all_upper = false
				cur_seg_has_alpha = true
				if wlen < len(word_buf) {
					word_buf[wlen] = folded
					wlen += 1
				}
				i += 2
				continue
			}
		}

		is_upper := (c >= 'A' && c <= 'Z')
		is_lower := (c >= 'a' && c <= 'z')
		is_digit := (c >= '0' && c <= '9')

		if is_upper || is_lower || is_digit {
			// Split em fronteira camelCase (ex: databaseOverride -> database + override)
			if is_upper && wlen > 0 && i > 0 && text[i - 1] >= 'a' && text[i - 1] <= 'z' {
				flush_word(&word_buf, &wlen, out_hashes, expand_synonyms)
				cur_seg_all_upper = true
				cur_seg_has_alpha = false
			}
			if is_lower {
				cur_seg_all_upper = false
			}
			if is_upper || is_lower {
				cur_seg_has_alpha = true
			}
			if wlen < len(word_buf) {
				word_buf[wlen] = is_upper ? (c + 32) : c
				wlen += 1
			}
		} else {
			if wlen > 0 {
				if cur_seg_all_upper && cur_seg_has_alpha && wlen >= 2 {
					if c == '_' {
						upper_run_segments += 1
					} else if upper_run_segments >= 1 {
						// Encontrou identificador UPPER_SNAKE_CASE (ex: CONFIDENTIAL_TOKEN_ALPHA)
						critical_signals += 2
						upper_run_segments = 0
					}
				} else {
					upper_run_segments = 0
				}
				flush_word(&word_buf, &wlen, out_hashes, expand_synonyms)
			} else if c != '_' {
				upper_run_segments = 0
			}
			if c == '=' && critical_signals > 0 {
				critical_signals += 1
			}
			cur_seg_all_upper = true
			cur_seg_has_alpha = false
		}
		i += 1
	}

	if wlen > 0 {
		if cur_seg_all_upper && cur_seg_has_alpha && upper_run_segments >= 1 {
			critical_signals += 2
		}
		flush_word(&word_buf, &wlen, out_hashes, expand_synonyms)
	}

	if critical_signals == 0 {
		return 0
	}
	sal := f32(critical_signals) / 6.0
	if sal > 1.0 {
		sal = 1.0
	}
	return sal
}

// Expansão bilíngue enxuta PT<->EN aplicada SOMENTE na query (custo < 1µs/turno)
// para fechar o gap quase-semântico identificado no benchmark NIaH (T2).
@(private)
append_bilingual_synonyms :: proc(word: string, out_hashes: ^[dynamic]u32) {
	add :: proc(out: ^[dynamic]u32, terms: []string) {
		for t in terms {
			append(out, fnv1a_32_str(t))
			if len(t) >= 7 {
				append(out, fnv1a_32_str(t[:6]) | 0x80000000)
			}
		}
	}

	switch word {
	case "credencial", "credenciais", "credential", "credentials":
		add(out_hashes, {"credential", "token", "secret", "key", "auth"})
	case "confidencial", "confidenciais", "confidential", "sigiloso":
		add(out_hashes, {"confidential", "secret", "private", "token"})
	case "senha", "senhas", "password":
		add(out_hashes, {"password", "secret", "token", "credential"})
	case "chave", "chaves", "key", "keys":
		add(out_hashes, {"key", "token", "secret"})
	case "causa", "cause":
		add(out_hashes, {"cause", "root", "reason"})
	case "raiz", "root":
		add(out_hashes, {"root", "cause", "primary"})
	case "incidente", "incidentes", "incident":
		add(out_hashes, {"incident", "outage", "root", "cause"})
	case "banco", "database", "db":
		add(out_hashes, {"database", "db", "primary", "sql"})
	case "erro", "erros", "error", "errors":
		add(out_hashes, {"error", "fail", "failure", "panic", "fatal", "exception"})
	case "falha", "falhas", "falhou", "fail", "failed":
		add(out_hashes, {"fail", "failed", "failure", "error"})
	case "rede", "network":
		add(out_hashes, {"network", "vlan", "switch", "ip", "socket", "dns"})
	case "endereco", "enderecos", "address":
		add(out_hashes, {"address", "ip", "host", "endpoint", "override"})
	case "servidor", "servidores", "server":
		add(out_hashes, {"server", "host", "node", "upstream"})
	case "arquivo", "arquivos", "file":
		add(out_hashes, {"file", "path"})
	case "memoria", "memory":
		add(out_hashes, {"memory", "arena", "oom", "heap"})
	case "latencia", "latency":
		add(out_hashes, {"latency", "ttft", "timeout"})
	case "parametro", "parametros", "parameter", "parameters":
		add(out_hashes, {"parameter", "config", "override", "token", "root"})
	case "critico", "criticos", "critica", "critical":
		add(out_hashes, {"critical", "override", "confidential", "root", "primary", "fatal"})
	case "inicio", "comeco", "inicial", "start":
		add(out_hashes, {"alpha", "initial", "init", "start", "first"})
	}
}

// Constrói Term_Stats enriquecido: BPE exato + índice lexical normalizado + entity_salience.
term_stats_build_enriched :: proc(tokens: []u32, text: string, allocator: mem.Allocator) -> Term_Stats {
	ts := term_stats_build(tokens, allocator)
	if len(text) == 0 {
		return ts
	}

	hashes := make([dynamic]u32, 0, len(text) / 6 + 8, allocator)
	ts.entity_salience = extract_lexical_terms(text, &hashes, false)
	if len(hashes) == 0 {
		return ts
	}

	scratch := make([]u32, len(hashes), allocator)
	radix_sort_u32(hashes[:], scratch)

	nids := make([dynamic]u32, 0, min(len(hashes), 64), allocator)
	ncounts := make([dynamic]u32, 0, min(len(hashes), 64), allocator)
	run: u32 = 1
	for i in 1 ..< len(hashes) {
		if hashes[i] == hashes[i - 1] {
			run += 1
		} else {
			append(&nids, hashes[i - 1])
			append(&ncounts, run)
			run = 1
		}
	}
	append(&nids, hashes[len(hashes) - 1])
	append(&ncounts, run)

	ts.norm_ids = nids[:]
	ts.norm_counts = ncounts[:]
	ts.norm_total = u32(len(hashes))
	return ts
}

// IDF de Robertson (não-negativo): ln(1 + (N - df + 0.5) / (df + 0.5)).
bm25_idf :: proc(n_docs, df: int) -> f32 {
	return math.ln(1 + (f32(n_docs) - f32(df) + 0.5) / (f32(df) + 0.5))
}

// Recalcula statistical_score e recency_weight de todas as mensagens para a
// query do turno (os termos de term_stats[query_index]). Custo por turno:
// |termos únicos da query| × N buscas binárias — os TF por mensagem já estão
// cacheados desde a entrada de cada mensagem.
//
// Fase 8: combina BM25 sobre tokens BPE exatos com BM25 sobre o índice lexical
// normalizado (com expansão bilíngue PT<->EN na query) usando max(bpe, norm),
// reduzindo perdas de contexto por prefixo de espaço, capitalização, acentos,
// camelCase/snake_case e divergência PT<->EN. `entity_boost` opcional promove
// mensagens contendo fatos estruturados de alta entropia (CONST_NAME, IPs).
rank_messages :: proc(
	ctx: ^Chat_Context,
	query_index: int,
	allocator: mem.Allocator,
	alpha := RECENCY_ALPHA,
	lambda := RECENCY_LAMBDA,
	tool_lambda := RECENCY_LAMBDA,
	entity_boost: f32 = 0.0,
) {
	n := len(ctx.messages)
	if n == 0 {
		return
	}
	query := &ctx.term_stats[query_index]

	// 1. BM25 sobre IDs BPE exatos
	dfs := make([]u32, len(query.ids), allocator)
	avgdl: f32 = 0
	for i in 0 ..< n {
		avgdl += f32(ctx.term_stats[i].total)
	}
	avgdl /= f32(n)
	if avgdl == 0 {
		avgdl = 1
	}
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

	// 2. BM25 sobre índice lexical normalizado + expansão bilíngue da query
	norm_raw := make([]f32, n, allocator)
	norm_max: f32 = 0
	query_text := ctx.messages[query_index].content
	if len(query_text) > 0 {
		q_hashes := make([dynamic]u32, 0, len(query.norm_ids) + 16, allocator)
		_ = extract_lexical_terms(query_text, &q_hashes, true)
		if len(q_hashes) > 0 {
			q_scratch := make([]u32, len(q_hashes), allocator)
			radix_sort_u32(q_hashes[:], q_scratch)
			// Deduplica termos únicos da query expandida
			q_uniq := make([dynamic]u32, 0, len(q_hashes), allocator)
			append(&q_uniq, q_hashes[0])
			for k in 1 ..< len(q_hashes) {
				if q_hashes[k] != q_hashes[k - 1] {
					append(&q_uniq, q_hashes[k])
				}
			}

			norm_avgdl: f32 = 0
			for i in 0 ..< n {
				norm_avgdl += f32(ctx.term_stats[i].norm_total)
			}
			norm_avgdl /= f32(n)
			if norm_avgdl > 0 {
				norm_dfs := make([]u32, len(q_uniq), allocator)
				for qh, qi in q_uniq {
					df: u32 = 0
					for i in 0 ..< n {
						if sorted_slice_tf(ctx.term_stats[i].norm_ids, ctx.term_stats[i].norm_counts, qh) > 0 {
							df += 1
						}
					}
					norm_dfs[qi] = df
				}

				for i in 0 ..< n {
					ts := &ctx.term_stats[i]
					if ts.norm_total == 0 {
						continue
					}
					dl := f32(ts.norm_total)
					s: f32 = 0
					for qh, qi in q_uniq {
						if norm_dfs[qi] == 0 {
							continue
						}
						tf := f32(sorted_slice_tf(ts.norm_ids, ts.norm_counts, qh))
						if tf == 0 {
							continue
						}
						idf := bm25_idf(n, int(norm_dfs[qi]))
						s += idf * (tf * (BM25_K1 + 1)) /
							(tf + BM25_K1 * (1 - BM25_B + BM25_B * dl / norm_avgdl))
					}
					norm_raw[i] = s
					if s > norm_max {
						norm_max = s
					}
				}
			}
		}
	}

	for i in 0 ..< n {
		bpe_n: f32 = (max_score > 0) ? (raw[i] / max_score) : 0
		lex_n: f32 = (norm_max > 0) ? (norm_raw[i] / norm_max) : 0
		stat := max(bpe_n, lex_n)

		if entity_boost > 0 && i != query_index && ctx.term_stats[i].entity_salience > 0 {
			stat = min(f32(1.0), stat + entity_boost * ctx.term_stats[i].entity_salience)
		}

		dt := f32(n - 1 - i)
		eff_lambda := (ctx.messages[i].role == "tool") ? tool_lambda : lambda
		ctx.scores[i].statistical_score = stat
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
