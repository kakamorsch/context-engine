package engine

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"

// ============================================================================
// Fase 7 — Telemetria Persistente & Analytics (`gain` / `GET /stats`)
// Zero dependências externas (sem SQLite): log append-only TSV de custo O(1)
// por requisição + agregador em memória para observabilidade em tempo real.
// ============================================================================

Telemetry_Record :: struct {
	timestamp_unix:       i64,
	mode:                 string, // "proxy", "agent", "filter", "chat"
	label:                string, // nome do modelo ou comando
	tokens_original:      u64,
	tokens_after_filter:  u64,
	tokens_after_prune:   u64,
	tokens_final:         u64,
	elapsed_us:           u64,
	prefix_stable_tokens: u64, // Fase 12: tokens iniciais idênticos ao turno anterior (KV cache hit)
}

Telemetry_Summary :: struct {
	total_requests:       u64,
	tokens_original:      u64,
	tokens_saved_filter:  u64,
	tokens_saved_prune:   u64,
	tokens_saved_toon:    u64,
	tokens_final:         u64,
	tokens_saved_total:   u64,
	total_elapsed_us:     u64,
	prefix_stable_tokens: u64,
}

Telemetry_Store :: struct {
	mu:           sync.Mutex, // thread-safe para proxy concorrente (Fase 10)
	metrics_path: string,
	summary:      Telemetry_Summary,
}

telemetry_snapshot :: proc(store: ^Telemetry_Store) -> Telemetry_Summary {
	if store == nil {
		return {}
	}
	sync.mutex_guard(&store.mu)
	return store.summary
}

@(private)
sanitize_tsv_field :: proc(s: string, allocator: mem.Allocator) -> string {
	if len(s) == 0 {
		return "-"
	}
	needs_clean := false
	for i in 0 ..< len(s) {
		if s[i] == '\t' || s[i] == '\n' || s[i] == '\r' {
			needs_clean = true
			break
		}
	}
	if !needs_clean {
		return s
	}
	buf := make([]u8, len(s), allocator)
	for i in 0 ..< len(s) {
		c := s[i]
		buf[i] = (c == '\t' || c == '\n' || c == '\r') ? ' ' : c
	}
	return string(buf)
}

@(private)
parent_dir :: proc(path: string) -> string {
	idx := strings.last_index_byte(path, '/')
	if idx <= 0 {
		return ""
	}
	return path[:idx]
}

telemetry_accumulate_record :: proc(s: ^Telemetry_Summary, rec: Telemetry_Record) {
	s.total_requests += 1
	s.tokens_original += rec.tokens_original
	s.tokens_final += rec.tokens_final
	s.total_elapsed_us += rec.elapsed_us
	s.prefix_stable_tokens += rec.prefix_stable_tokens

	if rec.tokens_original > rec.tokens_after_filter {
		s.tokens_saved_filter += rec.tokens_original - rec.tokens_after_filter
	}
	if rec.tokens_after_filter > rec.tokens_after_prune {
		s.tokens_saved_prune += rec.tokens_after_filter - rec.tokens_after_prune
	}
	if rec.tokens_after_prune > rec.tokens_final {
		s.tokens_saved_toon += rec.tokens_after_prune - rec.tokens_final
	}
	if rec.tokens_original > rec.tokens_final {
		s.tokens_saved_total += rec.tokens_original - rec.tokens_final
	}
}

// Registra um evento no agregador em memória e (se metrics_path != "") faz append
// no arquivo TSV de métricas. Thread-safe via mutex.
telemetry_record_event :: proc(store: ^Telemetry_Store, rec: Telemetry_Record, allocator: mem.Allocator) {
	if store == nil {
		return
	}
	sync.mutex_guard(&store.mu)
	telemetry_accumulate_record(&store.summary, rec)

	if len(store.metrics_path) == 0 {
		return
	}

	if pdir := parent_dir(store.metrics_path); len(pdir) > 0 {
		_ = os.make_directory_all(pdir)
	}

	f, err := os.open(store.metrics_path, os.O_WRONLY | os.O_CREATE | os.O_APPEND)
	if err != nil {
		return
	}
	defer os.close(f)

	mode_clean := sanitize_tsv_field(rec.mode, allocator)
	label_clean := sanitize_tsv_field(rec.label, allocator)

	line := fmt.aprintf(
		"%d\t%s\t%s\t%d\t%d\t%d\t%d\t%d\t%d\n",
		rec.timestamp_unix,
		mode_clean,
		label_clean,
		rec.tokens_original,
		rec.tokens_after_filter,
		rec.tokens_after_prune,
		rec.tokens_final,
		rec.elapsed_us,
		rec.prefix_stable_tokens,
		allocator = allocator,
	)
	_, _ = os.write_string(f, line)
}

// Carrega registros históricos do arquivo TSV para análise (`context-engine gain`).
telemetry_load_records :: proc(metrics_path: string, allocator: mem.Allocator) -> (records: [dynamic]Telemetry_Record, ok: bool) {
	records = make([dynamic]Telemetry_Record, 0, 64, allocator)
	if len(metrics_path) == 0 {
		return records, false
	}

	raw, err := os.read_entire_file_from_path(metrics_path, allocator)
	if err != nil {
		return records, false
	}

	text := string(raw)
	start := 0
	for i := 0; i <= len(text); i += 1 {
		if i < len(text) && text[i] != '\n' {
			continue
		}
		line := strings.trim_space(text[start:i])
		start = i + 1
		if len(line) == 0 || line[0] == '#' {
			continue
		}

		// 8 ou 9 colunas separadas por '\t' (9ª coluna opcional: prefix_stable_tokens)
		cols: [9]string
		col_idx := 0
		cstart := 0
		for j := 0; j <= len(line) && col_idx < 9; j += 1 {
			if j == len(line) || line[j] == '\t' {
				cols[col_idx] = line[cstart:j]
				col_idx += 1
				cstart = j + 1
			}
		}
		if col_idx < 8 {
			continue
		}

		ts, ts_ok := strconv.parse_i64(cols[0])
		orig, orig_ok := strconv.parse_u64(cols[3])
		af, af_ok := strconv.parse_u64(cols[4])
		ap, ap_ok := strconv.parse_u64(cols[5])
		fin, fin_ok := strconv.parse_u64(cols[6])
		el, el_ok := strconv.parse_u64(cols[7])
		if !ts_ok || !orig_ok || !af_ok || !ap_ok || !fin_ok || !el_ok {
			continue
		}
		pstab: u64 = 0
		if col_idx >= 9 {
			if ps, ps_ok := strconv.parse_u64(cols[8]); ps_ok {
				pstab = ps
			}
		}

		append(&records, Telemetry_Record{
			timestamp_unix       = ts,
			mode                 = cols[1],
			label                = cols[2],
			tokens_original      = orig,
			tokens_after_filter  = af,
			tokens_after_prune   = ap,
			tokens_final         = fin,
			elapsed_us           = el,
			prefix_stable_tokens = pstab,
		})
	}

	return records, true
}

telemetry_aggregate :: proc(records: []Telemetry_Record) -> Telemetry_Summary {
	s: Telemetry_Summary
	for rec in records {
		telemetry_accumulate_record(&s, rec)
	}
	return s
}

telemetry_saved_percent :: proc(s: Telemetry_Summary) -> f64 {
	if s.tokens_original == 0 {
		return 0.0
	}
	return f64(s.tokens_saved_total) / f64(s.tokens_original) * 100.0
}

telemetry_avg_elapsed_us :: proc(s: Telemetry_Summary) -> f64 {
	if s.total_requests == 0 {
		return 0.0
	}
	return f64(s.total_elapsed_us) / f64(s.total_requests)
}

telemetry_prefix_stable_percent :: proc(s: Telemetry_Summary) -> f64 {
	if s.tokens_final == 0 {
		return 0.0
	}
	return f64(s.prefix_stable_tokens) / f64(s.tokens_final) * 100.0
}

// Serializa o resumo em JSON compacto para o endpoint GET /stats.
telemetry_summary_json :: proc(
	s: Telemetry_Summary,
	allocator: mem.Allocator,
	cache: ^Message_Cache = nil,
	tool_cache: ^Tool_Filter_Cache = nil,
	prefix_cache: ^Prefix_Cache = nil,
) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '{')
	fmt.sbprintf(&b, `"requests":%d,`, s.total_requests)
	fmt.sbprintf(&b, `"tokens_original":%d,`, s.tokens_original)
	fmt.sbprintf(&b, `"tokens_final":%d,`, s.tokens_final)
	fmt.sbprintf(&b, `"tokens_saved_total":%d,`, s.tokens_saved_total)
	fmt.sbprintf(&b, `"tokens_saved_filter":%d,`, s.tokens_saved_filter)
	fmt.sbprintf(&b, `"tokens_saved_prune":%d,`, s.tokens_saved_prune)
	fmt.sbprintf(&b, `"tokens_saved_toon":%d,`, s.tokens_saved_toon)
	fmt.sbprintf(&b, `"saved_percent":%.2f,`, telemetry_saved_percent(s))
	fmt.sbprintf(&b, `"prefix_stable_tokens":%d,`, s.prefix_stable_tokens)
	fmt.sbprintf(&b, `"prefix_stable_percent":%.2f,`, telemetry_prefix_stable_percent(s))
	fmt.sbprintf(&b, `"avg_latency_us":%.1f`, telemetry_avg_elapsed_us(s))
	if cache != nil {
		hits, misses, evictions := message_cache_stats(cache)
		fmt.sbprintf(&b, `,"cache_hits":%d,"cache_misses":%d,"cache_evictions":%d`, hits, misses, evictions)
	}
	if tool_cache != nil {
		thits, tmisses, _ := tool_filter_cache_stats(tool_cache)
		fmt.sbprintf(&b, `,"tool_filter_cache_hits":%d,"tool_filter_cache_misses":%d`, thits, tmisses)
	}
	if prefix_cache != nil {
		reuses, creates := prefix_cache_stats(prefix_cache)
		fmt.sbprintf(&b, `,"prefix_checkpoint_reuses":%d,"prefix_checkpoint_creates":%d`, reuses, creates)
	}
	strings.write_byte(&b, '}')
	return strings.to_string(b)
}

// Caminho padrão de métricas persistentes (~/.local/share/context-engine/metrics.tsv).
telemetry_default_metrics_path :: proc(allocator: mem.Allocator) -> string {
	if env_path, ok := os.lookup_env("CE_METRICS_FILE", allocator); ok && len(env_path) > 0 {
		return env_path
	}
	if home, ok := os.lookup_env("HOME", allocator); ok && len(home) > 0 {
		return fmt.aprintf("%s/.local/share/context-engine/metrics.tsv", strings.trim_right(home, "/"), allocator = allocator)
	}
	return ".context-engine-metrics.tsv"
}
