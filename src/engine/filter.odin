package engine

import "core:fmt"
import "core:mem"
import "core:strings"

// ============================================================================
// Fase 7 — Compressor Determinístico de Saídas de Ferramentas (RTK-inspired)
// 4 estratégias em DOD (zero regex, zero deps, alocação estrita na arena):
//   1. Noise Stripping (ANSI CSI/OSC, progress bars com '\r', linhas vazias/decorativas)
//   2. Content/Command-Aware Filtering (JSON lossless, test/build logs, git status/diff)
//   3. Line Deduplication (consecutiva + alta frequência com normalização de timestamp)
//   4. Smart Signal-Preserving Truncation (integra com window.odin)
// ============================================================================

Filter_Kind :: enum {
	Auto,
	Generic,
	Test_Log,
	Git_Output,
	Json_Data,
	Code_Data,
	Infra_Log,
	Linter_Log,
	Raw,
}

Filter_Options :: struct {
	kind:          Filter_Kind,
	command_hint:  string,
	preserve_ansi: bool,
	dedup_lines:   bool,
	minify_json:   bool,
	rules:         ^Rule_Set, // opcional: regras declarativas externas (Fase 10)
}

Filter_Result :: struct {
	content:        string,
	kind_applied:   Filter_Kind,
	original_bytes: int,
	filtered_bytes: int,
	lines_dropped:  int,
	lines_deduped:  int,
	was_modified:   bool,
}

filter_options_default :: proc(command_hint: string = "") -> Filter_Options {
	return Filter_Options{
		kind          = .Auto,
		command_hint  = command_hint,
		preserve_ansi = false,
		dedup_lines   = true,
		minify_json   = true,
	}
}

// Respeita intenção explícita de verbosidade (salvaguarda inspirada no RTK).
detect_verbose_intent :: proc(cmd_hint: string) -> bool {
	if len(cmd_hint) == 0 {
		return false
	}
	return strings.contains(cmd_hint, "--nocapture") ||
		strings.contains(cmd_hint, "--verbose") ||
		strings.contains(cmd_hint, " -vv") ||
		strings.contains(cmd_hint, "--raw") ||
		strings.contains(cmd_hint, "--no-filter")
}

// FNV-1a 64-bit hash para linhas sem alocação.
@(private)
fnv1a_64 :: proc(s: string) -> u64 {
	h: u64 = 14695981039346656037
	for i in 0 ..< len(s) {
		h ~= u64(s[i])
		h *= 1099511628211
	}
	return h
}

// Verifica substring ASCII case-insensitive sem alocação.
@(private)
contains_ascii_fold :: proc(haystack, needle: string) -> bool {
	if len(needle) == 0 {
		return true
	}
	if len(needle) > len(haystack) {
		return false
	}
	limit := len(haystack) - len(needle)
	for i := 0; i <= limit; i += 1 {
		match := true
		for j in 0 ..< len(needle) {
			a := haystack[i + j]
			b := needle[j]
			if a >= 'A' && a <= 'Z' {
				a += 32
			}
			if b >= 'A' && b <= 'Z' {
				b += 32
			}
			if a != b {
				match = false
				break
			}
		}
		if match {
			return true
		}
	}
	return false
}

// Remove sequências de escape ANSI (CSI/OSC/ESC) e colapsa sobrescritas de
// progress bar com '\r' (mantendo apenas o estado final da linha).
// Fast-path zero-copy: se não houver '\x1b' nem '\r', retorna a slice original.
strip_ansi_and_cr :: proc(input: string, allocator: mem.Allocator) -> (out: string, modified: bool) {
	has_special := false
	for i in 0 ..< len(input) {
		c := input[i]
		if c == 0x1B || c == '\r' {
			has_special = true
			break
		}
	}
	if !has_special {
		return input, false
	}

	buf := make([dynamic]u8, 0, len(input), allocator)
	line_start := 0
	i := 0
	n := len(input)

	for i < n {
		c := input[i]
		if c == 0x1B {
			// ANSI escape sequence
			if i + 1 < n && input[i + 1] == '[' {
				// CSI: ESC [ params intermediates final(0x40..0x7E)
				i += 2
				for i < n {
					b := input[i]
					i += 1
					if b >= 0x40 && b <= 0x7E {
						break
					}
				}
				continue
			} else if i + 1 < n && input[i + 1] == ']' {
				// OSC: ESC ] ... (BEL ou ESC \)
				i += 2
				for i < n {
					if input[i] == 0x07 {
						i += 1
						break
					}
					if input[i] == 0x1B && i + 1 < n && input[i + 1] == '\\' {
						i += 2
						break
					}
					i += 1
				}
				continue
			} else if i + 1 < n {
				i += 2
				continue
			} else {
				i += 1
				continue
			}
		}

		if c == '\r' {
			if i + 1 < n && input[i + 1] == '\n' {
				// CRLF normal -> LF
				append(&buf, '\n')
				line_start = len(buf)
				i += 2
				continue
			}
			// Standalone '\r' (barra de progresso / spinner): descarta conteúdo
			// anterior desta linha apenas se houver conteúdo novo antes do '\n'.
			next_idx := i + 1
			if next_idx < n && input[next_idx] != '\n' {
				resize(&buf, line_start)
			}
			i += 1
			continue
		}

		append(&buf, c)
		if c == '\n' {
			line_start = len(buf)
		}
		i += 1
	}

	return string(buf[:]), true
}

// Minificação lossless de JSON identado: remove espaços/quebras de linha fora
// de strings em passagem única. Só retorna ok=true se o JSON tiver delimitadores
// balanceados e redução efetiva de bytes.
minify_json_lossless :: proc(input: string, allocator: mem.Allocator) -> (out: string, ok: bool) {
	trimmed := strings.trim_space(input)
	if len(trimmed) < 16 {
		return input, false
	}
	first := trimmed[0]
	last := trimmed[len(trimmed) - 1]
	if !((first == '{' && last == '}') || (first == '[' && last == ']')) {
		return input, false
	}

	// Fast check: só compensa minificar se houver quebra de linha ou espaços duplos
	has_ws_bloat := false
	for i in 0 ..< len(trimmed) {
		c := trimmed[i]
		if c == '\n' || c == '\t' || (c == ' ' && i + 1 < len(trimmed) && trimmed[i + 1] == ' ') {
			has_ws_bloat = true
			break
		}
	}
	if !has_ws_bloat {
		return input, false
	}

	buf := make([dynamic]u8, 0, len(trimmed), allocator)
	in_string := false
	escaped := false
	depth := 0

	for i in 0 ..< len(trimmed) {
		c := trimmed[i]
		if in_string {
			append(&buf, c)
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				in_string = false
			}
			continue
		}

		switch c {
		case ' ', '\t', '\n', '\r':
			continue
		case '"':
			in_string = true
			append(&buf, c)
		case '{', '[':
			depth += 1
			append(&buf, c)
		case '}', ']':
			depth -= 1
			if depth < 0 {
				return input, false
			}
			append(&buf, c)
		case:
			append(&buf, c)
		}
	}

	if in_string || depth != 0 || len(buf) >= len(input) {
		return input, false
	}
	return string(buf[:]), true
}

// Divide `input` em slices de linha zero-copy (sem o '\n' final).
@(private)
split_lines_zero_copy :: proc(input: string, allocator: mem.Allocator) -> [dynamic]string {
	lines := make([dynamic]string, 0, 64, allocator)
	start := 0
	for i in 0 ..< len(input) {
		if input[i] == '\n' {
			append(&lines, input[start:i])
			start = i + 1
		}
	}
	if start < len(input) {
		append(&lines, input[start:])
	}
	return lines
}

// Detecta linhas de erro/falha de alto sinal que nunca devem ser descartadas.
is_high_signal_error_line :: proc(line: string) -> bool {
	if len(line) == 0 {
		return false
	}
	return strings.contains(line, "FAIL") ||
		strings.contains(line, "ERROR") ||
		strings.contains(line, "FATAL") ||
		strings.contains(line, "Traceback") ||
		strings.contains(line, "Exception") ||
		strings.contains(line, "AssertionError") ||
		strings.contains(line, "panicked at") ||
		strings.contains(line, "error[E") ||
		strings.contains(line, "Error:") ||
		strings.contains(line, "error:") ||
		strings.contains(line, "SEGFAULT") ||
		strings.contains(line, "segmentation fault") ||
		contains_ascii_fold(line, "failed:")
}

// Detecta linhas de sumário de suítes de teste ou builds.
@(private)
is_test_summary_line :: proc(line: string) -> bool {
	return strings.contains(line, "test result:") ||
		strings.contains(line, "Finished ") ||
		strings.contains(line, "Test Suites:") ||
		strings.contains(line, "Tests:") ||
		strings.contains(line, " passed") ||
		strings.contains(line, " failed") ||
		strings.contains(line, "Ran ") ||
		strings.contains(line, "All tests were successful") ||
		strings.has_prefix(line, "ok  \t") ||
		strings.has_prefix(line, "FAIL\t") ||
		strings.contains(line, "=== SUMMARY")
}

// Detecta linhas ruidosas de testes aprovados ou compilação de dependências.
// Dispatch rápido pelo primeiro byte: padrões inequívocos retornam imediatamente
// sem varreduras redundantes de erro/sumário.
@(private)
is_test_passing_noise :: proc(line: string) -> bool {
	trimmed := strings.trim_left_space(line)
	if len(trimmed) < 4 {
		return false
	}
	switch trimmed[0] {
	case 't':
		if strings.has_prefix(trimmed, "test ") && strings.has_suffix(trimmed, "... ok") {
			return true
		}
	case 'P':
		if strings.has_prefix(trimmed, "PASS ") {
			return true
		}
	case '-':
		if strings.has_prefix(trimmed, "--- PASS:") {
			return true
		}
	case '=':
		if strings.has_prefix(trimmed, "=== RUN ") {
			return true
		}
	case 'C':
		if strings.has_prefix(trimmed, "Compiling ") ||
			strings.has_prefix(trimmed, "Checking ") ||
			strings.has_prefix(trimmed, "Collecting ") {
			return true
		}
	case 'D':
		if strings.has_prefix(trimmed, "Downloading ") ||
			strings.has_prefix(trimmed, "Downloaded ") {
			return true
		}
	case 'F':
		if strings.has_prefix(trimmed, "Fresh ") {
			return true
		}
	case 'U':
		if strings.has_prefix(trimmed, "Using cached ") {
			return true
		}
	case 0xE2:
		if strings.has_prefix(trimmed, "✓ ") || strings.has_prefix(trimmed, "✔ ") {
			return true
		}
	}
	if strings.has_suffix(trimmed, " PASSED") || strings.contains(trimmed, " PASSED [") {
		return !is_high_signal_error_line(trimmed) && !is_test_summary_line(trimmed)
	}
	return false
}

// Filtra saídas de test runners e builds preservando falhas (+ contexto ±2 linhas)
// e linhas de sumário, eliminando spam de testes aprovados/compilação.
filter_test_output :: proc(input: string, allocator: mem.Allocator) -> (out: string, dropped: int, modified: bool) {
	lines := split_lines_zero_copy(input, allocator)
	n := len(lines)
	if n < 4 {
		return input, 0, false
	}

	keep := make([]bool, n, allocator)
	is_err := make([]bool, n, allocator)
	noise_count := 0

	for i in 0 ..< n {
		if is_test_passing_noise(lines[i]) {
			noise_count += 1
		} else {
			keep[i] = true
			if is_high_signal_error_line(lines[i]) {
				is_err[i] = true
			}
		}
	}

	if noise_count == 0 {
		return input, 0, false
	}

	// Garante janela de ±2 linhas ao redor de qualquer linha de erro
	for i in 0 ..< n {
		if is_err[i] {
			lo := max(0, i - 2)
			hi := min(n - 1, i + 2)
			for j in lo ..= hi {
				keep[j] = true
			}
		}
	}

	b := strings.builder_make(allocator)
	for i in 0 ..< n {
		if !keep[i] {
			dropped += 1
			continue
		}
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, lines[i])
	}

	if dropped == 0 {
		return input, 0, false
	}

	if strings.builder_len(b) > 0 {
		strings.write_byte(&b, '\n')
	}
	fmt.sbprintf(&b, "[filtered %d passing/build lines]", dropped)
	return strings.to_string(b), dropped, true
}

// Filtra saídas de `git status` (remove dicas verbosas "(use \"git ...\")")
// e `git diff` (colapsa blocos longos de linhas de contexto inalteradas).
filter_git_output :: proc(input: string, cmd_hint: string, allocator: mem.Allocator) -> (out: string, dropped: int, modified: bool) {
	lines := split_lines_zero_copy(input, allocator)
	n := len(lines)
	if n == 0 {
		return input, 0, false
	}

	is_diff := strings.contains(cmd_hint, "diff") || strings.contains(input, "diff --git ")
	b := strings.builder_make(allocator)

	if is_diff {
		ctx_run_start := -1
		flush_ctx := proc(b: ^strings.Builder, lines: []string, start, end: int, dropped: ^int) {
			run_len := end - start
			if run_len <= 6 {
				for k in start ..< end {
					if strings.builder_len(b^) > 0 {
						strings.write_byte(b, '\n')
					}
					strings.write_string(b, lines[k])
				}
			} else {
				// Mantém 2 primeiras + marcador + 2 últimas
				for k in start ..< start + 2 {
					if strings.builder_len(b^) > 0 {
						strings.write_byte(b, '\n')
					}
					strings.write_string(b, lines[k])
				}
				skipped := run_len - 4
				dropped^ += skipped
				fmt.sbprintf(b, "\n  [... %d unchanged context lines ...]", skipped)
				for k in end - 2 ..< end {
					strings.write_byte(b, '\n')
					strings.write_string(b, lines[k])
				}
			}
		}

		for i in 0 ..< n {
			line := lines[i]
			is_ctx := len(line) > 0 && line[0] == ' '
			if is_ctx {
				if ctx_run_start < 0 {
					ctx_run_start = i
				}
				continue
			}
			if ctx_run_start >= 0 {
				flush_ctx(&b, lines[:], ctx_run_start, i, &dropped)
				ctx_run_start = -1
			}
			if strings.builder_len(b) > 0 {
				strings.write_byte(&b, '\n')
			}
			strings.write_string(&b, line)
		}
		if ctx_run_start >= 0 {
			flush_ctx(&b, lines[:], ctx_run_start, n, &dropped)
		}
	} else {
		// git status / git log noise stripping
		for i in 0 ..< n {
			line := lines[i]
			trimmed := strings.trim_left_space(line)
			if strings.has_prefix(trimmed, `(use "git `) && strings.has_suffix(trimmed, ")") {
				dropped += 1
				continue
			}
			if strings.builder_len(b) > 0 {
				strings.write_byte(&b, '\n')
			}
			strings.write_string(&b, line)
		}
	}

	if dropped == 0 {
		return input, 0, false
	}
	return strings.to_string(b), dropped, true
}

// Verifica se a linha é apenas separador decorativo (ex: "========", "--------").
@(private)
is_decorative_separator :: proc(line: string) -> bool {
	trimmed := strings.trim_space(line)
	if len(trimmed) < 8 {
		return false
	}
	ch := trimmed[0]
	if ch != '=' && ch != '-' && ch != '*' && ch != '#' && ch != '_' && ch != '~' {
		return false
	}
	for i in 1 ..< len(trimmed) {
		if trimmed[i] != ch {
			return false
		}
	}
	return true
}

// Normaliza prefixo de timestamp comum (ISO-8601 / syslog / HH:MM:SS) apenas para
// fins de deduplicação de linhas de log repetidas, sem alocar.
@(private)
strip_leading_timestamp :: proc(line: string) -> string {
	s := strings.trim_left_space(line)
	// ISO-8601: 2026-09-15T12:34:56... ou 2026-09-15 12:34:56...
	if len(s) >= 19 &&
		s[4] == '-' && s[7] == '-' &&
		(s[10] == 'T' || s[10] == ' ') &&
		s[13] == ':' && s[16] == ':' {
		idx := 19
		for idx < len(s) && s[idx] != ' ' && s[idx] != '\t' {
			idx += 1
		}
		return strings.trim_left_space(s[idx:])
	}
	// Bracketed timestamp: [2026-...] ou [12:34:56]
	if len(s) >= 10 && s[0] == '[' && s[1] >= '0' && s[1] <= '9' {
		if close := strings.index_byte(s[:min(len(s), 40)], ']'); close > 0 {
			return strings.trim_left_space(s[close + 1:])
		}
	}
	// Time only: HH:MM:SS...
	if len(s) >= 8 && s[2] == ':' && s[5] == ':' &&
		s[0] >= '0' && s[0] <= '2' && s[1] >= '0' && s[1] <= '9' {
		idx := 8
		for idx < len(s) && s[idx] != ' ' && s[idx] != '\t' {
			idx += 1
		}
		return strings.trim_left_space(s[idx:])
	}
	return s
}

// Detecta linhas rotineiras de log (INFO/DEBUG/TRACE/NOTICE) sem sinal de erro,
// elegíveis para deduplicação por template (normalizando dígitos e IDs variáveis).
@(private)
is_routine_log_line :: proc(norm: string) -> bool {
	if is_high_signal_error_line(norm) {
		return false
	}
	return strings.has_prefix(norm, "INFO") ||
		strings.has_prefix(norm, "DEBUG") ||
		strings.has_prefix(norm, "TRACE") ||
		strings.has_prefix(norm, "NOTICE") ||
		strings.contains(norm, " INFO ") ||
		strings.contains(norm, " DEBUG ") ||
		strings.contains(norm, " TRACE ")
}

// Hash FNV-1a de template em registradores (zero alocação) para linhas INFO/DEBUG:
// colapsa sequências de dígitos e valores de `req_id=`/`request_id=`/`trace_id=`/`span_id=`.
@(private)
fnv1a_log_template_64 :: proc(norm: string) -> u64 {
	h: u64 = 14695981039346656037
	n := len(norm)
	i := 0
	in_digits := false
	for i < n {
		c := norm[i]
		// Após `=` em chaves de ID/tempo (`req_id=...`, `latency_ms=...`), normaliza o valor
		if c == '=' && i > 0 {
			h = (h ~ u64('=')) * 1099511628211
			in_digits = false
			// Checa se é chave variável comum (termina em _id, id, ms, depth, count, seq, port)
			is_var_key := (i >= 2 && norm[i - 2:i] == "id") ||
				(i >= 3 && norm[i - 3:i] == "_ms") ||
				(i >= 5 && norm[i - 5:i] == "depth") ||
				(i >= 5 && norm[i - 5:i] == "conns") ||
				(i >= 5 && norm[i - 5:i] == "count")
			i += 1
			if is_var_key {
				h = (h ~ u64('#')) * 1099511628211
				for i < n && norm[i] != ' ' && norm[i] != '\t' && norm[i] != ',' && norm[i] != ';' {
					i += 1
				}
			}
			continue
		}
		if c >= '0' && c <= '9' {
			if !in_digits {
				h = (h ~ u64('#')) * 1099511628211
				in_digits = true
			}
			i += 1
			continue
		}
		in_digits = false
		h = (h ~ u64(c)) * 1099511628211
		i += 1
	}
	return h
}

// Deduplica linhas consecutivas idênticas (ou equivalentes após normalizar timestamp),
// colapsa linhas repetidas de alta frequência (>= 3x em logs intercalados) incluindo
// templates rotineiros de INFO/DEBUG sem nunca ocultar linhas de erro/alerta, e remove
// excesso de linhas vazias / separadores decorativos.
dedup_log_lines :: proc(input: string, allocator: mem.Allocator) -> (out: string, deduped: int, modified: bool) {
	lines := split_lines_zero_copy(input, allocator)
	n := len(lines)
	if n < 3 {
		return input, 0, false
	}

	// Passagem 1: contagem de frequência por hash normalizado (linhas >= 12 bytes)
	freq := make(map[u64]int, allocator)
	hashes := make([]u64, n, allocator)
	for i in 0 ..< n {
		norm := strip_leading_timestamp(lines[i])
		if len(norm) >= 12 {
			if is_high_signal_error_line(lines[i]) {
				// Erros críticos nunca são colapsados em alta frequência
				hashes[i] = 0
				continue
			}
			h := is_routine_log_line(norm) ? fnv1a_log_template_64(norm) : fnv1a_64(norm)
			hashes[i] = h
			freq[h] = freq[h] + 1
		}
	}

	emitted_high_freq := make(map[u64]bool, allocator)
	b := strings.builder_make(allocator)

	blank_run := 0
	i := 0
	for i < n {
		line := lines[i]
		trimmed := strings.trim_space(line)

		// Linhas vazias consecutivas: no máximo 1
		if len(trimmed) == 0 {
			blank_run += 1
			if blank_run > 1 {
				deduped += 1
				i += 1
				continue
			}
			if strings.builder_len(b) > 0 {
				strings.write_byte(&b, '\n')
			}
			i += 1
			continue
		}
		blank_run = 0

		// Separadores decorativos repetidos ("========")
		if is_decorative_separator(line) {
			deduped += 1
			i += 1
			continue
		}

		// Run consecutivo idêntico (ou equivalente sem timestamp)
		norm_cur := strip_leading_timestamp(line)
		run_end := i + 1
		for run_end < n {
			next_norm := strip_leading_timestamp(lines[run_end])
			if next_norm == norm_cur && len(norm_cur) > 0 {
				run_end += 1
			} else {
				break
			}
		}
		run_len := run_end - i

		if run_len > 1 {
			if strings.builder_len(b) > 0 {
				strings.write_byte(&b, '\n')
			}
			strings.write_string(&b, line)
			fmt.sbprintf(&b, " [x%d]", run_len)
			deduped += run_len - 1
			// Marca hash como já contabilizado se era alta frequência
			if hashes[i] != 0 && freq[hashes[i]] == run_len {
				emitted_high_freq[hashes[i]] = true
			}
			i = run_end
			continue
		}

		// Deduplicação não-consecutiva para linhas repetitivas (>= 3 ocorrências)
		h := hashes[i]
		if h != 0 && freq[h] >= 3 {
			if emitted_high_freq[h] {
				deduped += 1
				i += 1
				continue
			}
			emitted_high_freq[h] = true
			if strings.builder_len(b) > 0 {
				strings.write_byte(&b, '\n')
			}
			strings.write_string(&b, line)
			fmt.sbprintf(&b, " [repeated x%d total]", freq[h])
			i += 1
			continue
		}

		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, line)
		i += 1
	}

	if deduped == 0 {
		return input, 0, false
	}
	return strings.to_string(b), deduped, true
}

// ============================================================================
// Fase 8 — Filtros de Código (assinaturas), Infra (docker/k8s/tf) & Linter
// ============================================================================

@(private)
line_indent :: proc(line: string) -> int {
	n := 0
	for i in 0 ..< len(line) {
		if line[i] == ' ' {
			n += 1
		} else if line[i] == '\t' {
			n += 4
		} else {
			break
		}
	}
	return n
}

@(private)
is_type_block_decl :: proc(trimmed: string) -> bool {
	return strings.contains(trimmed, "struct") ||
		strings.contains(trimmed, "enum") ||
		strings.contains(trimmed, "union") ||
		strings.contains(trimmed, "interface") ||
		strings.contains(trimmed, "trait ")
}

@(private)
is_container_block_decl :: proc(trimmed: string) -> bool {
	return strings.has_prefix(trimmed, "impl ") ||
		strings.has_prefix(trimmed, "impl<") ||
		strings.has_prefix(trimmed, "class ") ||
		strings.has_prefix(trimmed, "export class ") ||
		strings.has_prefix(trimmed, "namespace ") ||
		strings.has_prefix(trimmed, "mod ")
}

// Extrai apenas assinaturas, tipos (struct/enum/interface/trait), imports e
// comentários de documentação de arquivos-fonte, omitindo corpos de funções.
// Equivalente ao `rtk read -l aggressive` para Odin, Rust, Go, TS/JS e Python.
filter_code_signatures :: proc(input: string, cmd_hint: string, allocator: mem.Allocator) -> (out: string, dropped: int, modified: bool) {
	lines := split_lines_zero_copy(input, allocator)
	n := len(lines)
	if n < 6 {
		return input, 0, false
	}

	is_python := strings.contains(cmd_hint, ".py")
	if !is_python {
		py_hits := 0
		for i in 0 ..< min(n, 40) {
			t := strings.trim_left_space(lines[i])
			if (strings.has_prefix(t, "def ") || strings.has_prefix(t, "async def ") || strings.has_prefix(t, "class ")) &&
				strings.has_suffix(strings.trim_right_space(t), ":") {
				py_hits += 1
			}
		}
		is_python = py_hits >= 1 && !strings.contains(input, "proc(") && !strings.contains(input, "fn ")
	}

	b := strings.builder_make(allocator)

	if is_python {
		skipping := false
		def_indent := 0
		omitted := 0
		for i in 0 ..< n {
			line := lines[i]
			trimmed := strings.trim_space(line)
			if len(trimmed) == 0 {
				if !skipping && strings.builder_len(b) > 0 {
					strings.write_byte(&b, '\n')
				}
				continue
			}
			ind := line_indent(line)
			if skipping {
				if ind > def_indent {
					omitted += 1
					continue
				}
				// Fim do corpo da função Python
				if omitted > 0 {
					dropped += omitted
					for _ in 0 ..< def_indent + 4 {
						strings.write_byte(&b, ' ')
					}
					fmt.sbprintf(&b, "# ... %d lines omitted ...\n", omitted)
					omitted = 0
				}
				skipping = false
			}

			if strings.builder_len(b) > 0 && b.buf[len(b.buf) - 1] != '\n' {
				strings.write_byte(&b, '\n')
			}
			strings.write_string(&b, line)
			strings.write_byte(&b, '\n')

			if strings.has_prefix(trimmed, "def ") || strings.has_prefix(trimmed, "async def ") {
				if strings.has_suffix(trimmed, ":") {
					skipping = true
					def_indent = ind
					omitted = 0
				}
			}
		}
		if skipping && omitted > 0 {
			dropped += omitted
			for _ in 0 ..< def_indent + 4 {
				strings.write_byte(&b, ' ')
			}
			fmt.sbprintf(&b, "# ... %d lines omitted ...", omitted)
		}
	} else {
		// Linguagens delimitadas por chaves: Odin, Rust, Go, TS/JS, C/C++
		depth := 0
		skip_until_depth := -1
		omitted := 0
		in_container := false

		for i in 0 ..< n {
			line := lines[i]
			trimmed := strings.trim_space(line)

			// Conta delta de chaves ignorando strings e comentários de linha
			delta := 0
			has_open := false
			in_str := false
			str_ch: u8 = 0
			esc := false
			for j := 0; j < len(trimmed); j += 1 {
				c := trimmed[j]
				if in_str {
					if esc {
						esc = false
					} else if c == '\\' {
						esc = true
					} else if c == str_ch {
						in_str = false
					}
					continue
				}
				if c == '/' && j + 1 < len(trimmed) && trimmed[j + 1] == '/' {
					break
				}
				if c == '"' || c == '\'' || c == '`' {
					in_str = true
					str_ch = c
					continue
				}
				if c == '{' {
					delta += 1
					has_open = true
				} else if c == '}' {
					delta -= 1
				}
			}

			prev_depth := depth
			depth += delta
			if depth < 0 {
				depth = 0
			}

			if skip_until_depth >= 0 {
				if depth <= skip_until_depth {
					// Fechou o corpo da função omitida
					if omitted > 0 {
						dropped += omitted
						fmt.sbprintf(&b, " /* ... %d lines omitted ... */ }", omitted)
					} else {
						strings.write_string(&b, " }")
					}
					skip_until_depth = -1
					omitted = 0
					if depth == 0 {
						in_container = false
					}
				} else {
					omitted += 1
				}
				continue
			}

			if prev_depth == 0 && is_container_block_decl(trimmed) && has_open && depth > 0 {
				in_container = true
			}
			if depth == 0 {
				in_container = false
			}

			// Decide se esta linha abre um corpo de função/método a omitir
			target_fn_depth := in_container ? 1 : 0
			opens_fn_body := has_open &&
				prev_depth == target_fn_depth &&
				depth > target_fn_depth &&
				!is_type_block_decl(trimmed) &&
				!is_container_block_decl(trimmed) &&
				(strings.contains(trimmed, "proc") ||
					strings.has_prefix(trimmed, "fn ") ||
					strings.has_prefix(trimmed, "pub fn ") ||
					strings.has_prefix(trimmed, "pub async fn ") ||
					strings.has_prefix(trimmed, "async fn ") ||
					strings.has_prefix(trimmed, "func ") ||
					strings.contains(trimmed, "function ") ||
					strings.contains(trimmed, ") {") ||
					strings.contains(trimmed, ") -> ") ||
					strings.contains(trimmed, ") => {"))

			if strings.builder_len(b) > 0 {
				strings.write_byte(&b, '\n')
			}
			strings.write_string(&b, line)

			if opens_fn_body {
				skip_until_depth = prev_depth
				omitted = 0
			}
		}
	}

	if dropped == 0 {
		return input, 0, false
	}
	return strings.trim_right(strings.to_string(b), "\n"), dropped, true
}

// Filtra saídas de infraestrutura (docker build/pull, kubectl, terraform plan/apply)
// eliminando linhas de progresso/refresh/cache e mantendo erros, warnings e planos.
filter_infra_output :: proc(input: string, cmd_hint: string, allocator: mem.Allocator) -> (out: string, dropped: int, modified: bool) {
	lines := split_lines_zero_copy(input, allocator)
	n := len(lines)
	if n < 3 {
		return input, 0, false
	}

	b := strings.builder_make(allocator)
	for i in 0 ..< n {
		line := lines[i]
		trimmed := strings.trim_space(line)
		drop := false

		if !is_high_signal_error_line(trimmed) && !strings.contains(trimmed, "Warning") {
			// Docker build/pull noise
			if strings.contains(trimmed, "Already exists") ||
				strings.contains(trimmed, "Pulling fs layer") ||
				strings.contains(trimmed, "Verifying Checksum") ||
				strings.contains(trimmed, "Download complete") ||
				strings.contains(trimmed, "Pull complete") ||
				strings.has_suffix(trimmed, " CACHED") ||
				strings.has_prefix(trimmed, "#") && strings.contains(trimmed, " sha256:") ||
				strings.has_prefix(trimmed, "#") && strings.contains(trimmed, " transferring ") {
				drop = true
			}
			// Terraform refresh/reading noise
			if !drop &&
				(strings.contains(trimmed, ": Refreshing state...") ||
					strings.contains(trimmed, ": Reading...") ||
					strings.contains(trimmed, ": Read complete after ") ||
					strings.contains(trimmed, ": Still creating...") ||
					strings.contains(trimmed, ": Still modifying...")) {
				drop = true
			}
			// Kubectl normal lifecycle events
			if !drop && strings.has_prefix(trimmed, "Normal ") &&
				(strings.contains(trimmed, "Scheduled") ||
					strings.contains(trimmed, "Pulling") ||
					strings.contains(trimmed, "Pulled") ||
					strings.contains(trimmed, "Created") ||
					strings.contains(trimmed, "Started")) {
				drop = true
			}
		}

		if drop {
			dropped += 1
			continue
		}
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, line)
	}

	if dropped == 0 {
		return input, 0, false
	}
	fmt.sbprintf(&b, "\n[filtered %d infra noise lines]", dropped)
	return strings.to_string(b), dropped, true
}

// Agrupa warnings repetitivos de linters/compiladores (clippy, tsc, eslint, odin check, gcc),
// preservando 100% dos erros intactos e colapsando warnings idênticos após 2 ocorrências.
filter_linter_output :: proc(input: string, allocator: mem.Allocator) -> (out: string, dropped: int, modified: bool) {
	lines := split_lines_zero_copy(input, allocator)
	n := len(lines)
	if n < 4 {
		return input, 0, false
	}

	extract_warn_key :: proc(line: string) -> (key: string, is_warn: bool) {
		if idx := strings.index(line, "warning:"); idx >= 0 {
			return strings.trim_space(line[idx + len("warning:"):]), true
		}
		if idx := strings.index(line, "warning["); idx >= 0 {
			return strings.trim_space(line[idx:]), true
		}
		if idx := strings.index(line, "Warning:"); idx >= 0 {
			return strings.trim_space(line[idx + len("Warning:"):]), true
		}
		return "", false
	}

	warn_counts := make(map[u64]int, allocator)
	warn_sample := make(map[u64]string, allocator)
	warn_order := make([dynamic]u64, 0, 16, allocator)

	for i in 0 ..< n {
		if key, ok := extract_warn_key(lines[i]); ok && len(key) >= 4 {
			h := fnv1a_64(key)
			if warn_counts[h] == 0 {
				warn_sample[h] = key
				append(&warn_order, h)
			}
			warn_counts[h] += 1
		}
	}

	emitted := make(map[u64]int, allocator)
	b := strings.builder_make(allocator)

	for i in 0 ..< n {
		line := lines[i]
		if key, ok := extract_warn_key(line); ok && len(key) >= 4 {
			h := fnv1a_64(key)
			if warn_counts[h] > 2 {
				if emitted[h] >= 2 {
					dropped += 1
					continue
				}
				emitted[h] += 1
			}
		}
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '\n')
		}
		strings.write_string(&b, line)
	}

	if dropped == 0 {
		return input, 0, false
	}

	for h in warn_order {
		if warn_counts[h] > 2 {
			extra := warn_counts[h] - 2
			fmt.sbprintf(&b, "\n[+%d more identical warnings: %s]", extra, warn_sample[h])
		}
	}

	return strings.to_string(b), dropped, true
}

// Detecta automaticamente o tipo de saída baseado no comando e heurísticas de conteúdo.
@(private)
detect_filter_kind :: proc(content: string, cmd_hint: string) -> Filter_Kind {
	// 1. Pista pelo comando da tool_call (ex: "git status", "cargo test", "docker build")
	if len(cmd_hint) > 0 {
		if contains_ascii_fold(cmd_hint, "git status") ||
			contains_ascii_fold(cmd_hint, "git diff") ||
			contains_ascii_fold(cmd_hint, "git log") {
			return .Git_Output
		}
		if contains_ascii_fold(cmd_hint, "docker") ||
			contains_ascii_fold(cmd_hint, "kubectl") ||
			contains_ascii_fold(cmd_hint, "terraform") ||
			contains_ascii_fold(cmd_hint, "helm ") {
			return .Infra_Log
		}
		if contains_ascii_fold(cmd_hint, "eslint") ||
			contains_ascii_fold(cmd_hint, "clippy") ||
			contains_ascii_fold(cmd_hint, "tsc") ||
			contains_ascii_fold(cmd_hint, "odin check") ||
			contains_ascii_fold(cmd_hint, "ruff") ||
			contains_ascii_fold(cmd_hint, "flake8") {
			return .Linter_Log
		}
		if contains_ascii_fold(cmd_hint, "pytest") ||
			contains_ascii_fold(cmd_hint, "cargo test") ||
			contains_ascii_fold(cmd_hint, "cargo build") ||
			contains_ascii_fold(cmd_hint, "go test") ||
			contains_ascii_fold(cmd_hint, "odin test") ||
			contains_ascii_fold(cmd_hint, "npm test") ||
			contains_ascii_fold(cmd_hint, "pnpm test") ||
			contains_ascii_fold(cmd_hint, "jest") ||
			contains_ascii_fold(cmd_hint, "vitest") {
			return .Test_Log
		}
	}

	// 2. Heurística pelo conteúdo
	trimmed := strings.trim_space(content)
	if len(trimmed) >= 16 {
		first := trimmed[0]
		last := trimmed[len(trimmed) - 1]
		if (first == '{' && last == '}') || (first == '[' && last == ']') {
			return .Json_Data
		}
	}
	if strings.contains(content, "diff --git ") ||
		(strings.contains(content, "On branch ") && strings.contains(content, `(use "git `)) {
		return .Git_Output
	}
	if strings.contains(content, ": Refreshing state...") ||
		strings.contains(content, "Pulling fs layer") ||
		strings.contains(content, "Already exists\n") ||
		strings.contains(content, " CACHED\n") {
		return .Infra_Log
	}
	if strings.contains(content, "test result:") ||
		strings.contains(content, "--- PASS:") ||
		strings.contains(content, " PASSED [") ||
		strings.contains(content, "... ok\n") {
		return .Test_Log
	}
	if strings.count(content, "warning:") >= 3 || strings.count(content, "warning[") >= 3 {
		return .Linter_Log
	}

	return .Generic
}

// Pipeline principal de filtragem determinística de saída de ferramenta.
// Executa integralmente dentro do allocator da arena da requisição.
filter_tool_output :: proc(
	input: string,
	opts: Filter_Options,
	allocator: mem.Allocator,
) -> Filter_Result {
	res := Filter_Result{
		content        = input,
		kind_applied   = opts.kind,
		original_bytes = len(input),
		filtered_bytes = len(input),
	}

	if len(input) == 0 || opts.kind == .Raw {
		res.kind_applied = .Raw
		return res
	}

	cur := input
	modified := false

	// Estágio 1: Noise stripping (ANSI + CR progress bars)
	if !opts.preserve_ansi {
		cleaned, strip_mod := strip_ansi_and_cr(cur, allocator)
		if strip_mod {
			cur = cleaned
			modified = true
		}
	}

	// Se o comando indica intenção explícita de saída verbosa, para após limpar ANSI/CR
	if detect_verbose_intent(opts.command_hint) {
		res.content = cur
		res.kind_applied = .Raw
		res.filtered_bytes = len(cur)
		res.was_modified = modified
		return res
	}

	// Estágio 1.5: Regras declarativas customizáveis (se configuradas)
	if opts.rules != nil {
		rout, rdrop, rmod := apply_custom_rules(cur, opts.command_hint, opts.rules, allocator)
		if rmod {
			cur = rout
			res.lines_dropped += rdrop
			modified = true
		}
	}

	// Determina o tipo de filtro
	kind := opts.kind
	if kind == .Auto {
		kind = detect_filter_kind(cur, opts.command_hint)
	}
	res.kind_applied = kind

	// Estágio 2: Filtro consciente do domínio/conteúdo
	switch kind {
	case .Json_Data:
		if opts.minify_json {
			mini, jok := minify_json_lossless(cur, allocator)
			if jok {
				cur = mini
				modified = true
			}
		}
	case .Git_Output:
		gout, gdrop, gmod := filter_git_output(cur, opts.command_hint, allocator)
		if gmod {
			cur = gout
			res.lines_dropped += gdrop
			modified = true
		}
	case .Test_Log:
		tout, tdrop, tmod := filter_test_output(cur, allocator)
		if tmod {
			cur = tout
			res.lines_dropped += tdrop
			modified = true
		}
	case .Code_Data:
		cout, cdrop, cmod := filter_code_signatures(cur, opts.command_hint, allocator)
		if cmod {
			cur = cout
			res.lines_dropped += cdrop
			modified = true
		}
	case .Infra_Log:
		iout, idrop, imod := filter_infra_output(cur, opts.command_hint, allocator)
		if imod {
			cur = iout
			res.lines_dropped += idrop
			modified = true
		}
	case .Linter_Log:
		lout, ldrop, lmod := filter_linter_output(cur, allocator)
		if lmod {
			cur = lout
			res.lines_dropped += ldrop
			modified = true
		}
	case .Generic, .Auto, .Raw:
	}

	// Estágio 3: Deduplicação de linhas (exceto JSON minificado e assinaturas de código)
	if opts.dedup_lines && kind != .Json_Data && kind != .Code_Data {
		dout, dcount, dmod := dedup_log_lines(cur, allocator)
		if dmod {
			cur = dout
			res.lines_deduped += dcount
			modified = true
		}
	}

	res.content = cur
	res.filtered_bytes = len(cur)
	res.was_modified = modified
	return res
}
