package engine

import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"

// ============================================================================
// Fase 9 — Auditoria de Economia Perdida (`context-engine discover`)
// Inspirado no `rtk discover`: analisa históricos de shell (.zsh_history /
// .bash_history) e transcrições JSONL de sessões de agentes para identificar
// comandos e saídas pesadas que rodaram sem filtro e estimar economia perdida.
// ============================================================================

Discover_Category :: struct {
	name:             string,
	count:            u64,
	est_orig_tokens:  u64,
	est_saved_tokens: u64,
}

Discover_Report :: struct {
	files_scanned:    int,
	commands_total:   u64,
	commands_adopted: u64,
	commands_missed:  u64,
	payloads_scanned: u64,
	est_orig_tokens:  u64,
	est_saved_tokens: u64,
	categories:       [dynamic]Discover_Category,
}

discover_report_init :: proc(allocator: mem.Allocator) -> Discover_Report {
	return Discover_Report{
		categories = make([dynamic]Discover_Category, 0, 16, allocator),
	}
}

@(private)
discover_add_category :: proc(
	report: ^Discover_Report,
	name: string,
	orig_tok, saved_tok: u64,
) {
	for &cat in report.categories {
		if cat.name == name {
			cat.count += 1
			cat.est_orig_tokens += orig_tok
			cat.est_saved_tokens += saved_tok
			return
		}
	}
	append(&report.categories, Discover_Category{
		name             = name,
		count            = 1,
		est_orig_tokens  = orig_tok,
		est_saved_tokens = saved_tok,
	})
}

// Classifica um comando de shell quanto à elegibilidade de compressão e
// retorna uma estimativa conservadora de tokens (originais e economizáveis).
@(private)
classify_shell_command :: proc(cmd: string) -> (category: string, orig_tok: u64, saved_tok: u64, filterable: bool) {
	c := strings.trim_space(cmd)
	if len(c) < 3 {
		return "", 0, 0, false
	}

	// Remove prefixos comuns de env vars (ex: RUST_LOG=debug cargo test)
	for {
		sp := strings.index_byte(c, ' ')
		if sp <= 0 {
			break
		}
		tok := c[:sp]
		if strings.index_byte(tok, '=') > 0 {
			c = strings.trim_left_space(c[sp + 1:])
		} else {
			break
		}
	}

	switch {
	case strings.has_prefix(c, "cargo test") || strings.has_prefix(c, "cargo nextest"):
		return "cargo test", 2800, 2300, true
	case strings.has_prefix(c, "cargo build") || strings.has_prefix(c, "cargo check"):
		return "cargo build", 1600, 1250, true
	case strings.has_prefix(c, "cargo clippy"):
		return "cargo clippy", 1800, 1300, true
	case strings.has_prefix(c, "pytest") || strings.has_prefix(c, "python -m pytest") || strings.has_prefix(c, "python3 -m pytest"):
		return "pytest", 2600, 2100, true
	case strings.has_prefix(c, "go test"):
		return "go test", 2000, 1600, true
	case strings.has_prefix(c, "odin test") || strings.has_prefix(c, "odin check"):
		return "odin test/check", 1400, 1050, true
	case strings.has_prefix(c, "npm test") || strings.has_prefix(c, "pnpm test") || strings.has_prefix(c, "jest") || strings.has_prefix(c, "vitest"):
		return "js/ts test", 2400, 1950, true
	case strings.has_prefix(c, "git diff"):
		return "git diff", 1500, 900, true
	case strings.has_prefix(c, "git status"):
		return "git status", 350, 220, true
	case strings.has_prefix(c, "git log"):
		return "git log", 900, 550, true
	case strings.has_prefix(c, "docker build") || strings.has_prefix(c, "docker pull") || strings.has_prefix(c, "docker logs"):
		return "docker", 1800, 1350, true
	case strings.has_prefix(c, "kubectl "):
		return "kubectl", 1600, 1150, true
	case strings.has_prefix(c, "terraform plan") || strings.has_prefix(c, "terraform apply"):
		return "terraform", 2200, 1750, true
	case strings.has_prefix(c, "eslint") || strings.has_prefix(c, "tsc") || strings.has_prefix(c, "ruff"):
		return "linter", 1400, 1000, true
	}

	return "", 0, 0, false
}

// Normaliza linha de histórico bash/zsh (remove cabeçalho ": timestamp:0;" do zsh).
@(private)
extract_history_command :: proc(line: string) -> string {
	s := strings.trim_space(line)
	if len(s) == 0 || s[0] == '#' {
		return ""
	}
	if strings.has_prefix(s, ": ") {
		if semi := strings.index_byte(s, ';'); semi >= 0 && semi + 1 < len(s) {
			return strings.trim_space(s[semi + 1:])
		}
	}
	return s
}

// Analisa texto de histórico de shell (bash/zsh) e acumula estatísticas no report.
discover_analyze_history :: proc(text: string, report: ^Discover_Report) {
	start := 0
	for i := 0; i <= len(text); i += 1 {
		if i < len(text) && text[i] != '\n' {
			continue
		}
		cmd := extract_history_command(text[start:i])
		start = i + 1
		if len(cmd) == 0 {
			continue
		}

		report.commands_total += 1
		if strings.contains(cmd, "context-engine filter") ||
			strings.contains(cmd, "context-engine run") ||
			strings.has_prefix(cmd, "ce-run ") ||
			strings.has_prefix(cmd, "ce-read ") {
			report.commands_adopted += 1
			continue
		}

		if cat, orig, saved, ok := classify_shell_command(cmd); ok {
			report.commands_missed += 1
			report.est_orig_tokens += orig
			report.est_saved_tokens += saved
			discover_add_category(report, cat, orig, saved)
		}
	}
}

// Extrai o primeiro valor string JSON de um campo nomeado (ex: `"content":"..."`)
// fazendo unescape mínimo na arena — evita DOM JSON completo em transcrições grandes.
@(private)
extract_json_string_value :: proc(line: string, key: string, allocator: mem.Allocator) -> (val: string, ok: bool) {
	// Procura `"key"`
	kpos := 0
	for {
		idx := strings.index(line[kpos:], key)
		if idx < 0 {
			return "", false
		}
		pos := kpos + idx
		// Confirma aspas ao redor da chave
		if pos > 0 && line[pos - 1] == '"' && pos + len(key) < len(line) && line[pos + len(key)] == '"' {
			rest := strings.trim_left_space(line[pos + len(key) + 1:])
			if len(rest) > 0 && rest[0] == ':' {
				val_part := strings.trim_left_space(rest[1:])
				if len(val_part) > 1 && val_part[0] == '"' {
					b := strings.builder_make(allocator)
					i := 1
					for i < len(val_part) {
						c := val_part[i]
						if c == '"' {
							return strings.to_string(b), true
						}
						if c == '\\' && i + 1 < len(val_part) {
							i += 1
							switch val_part[i] {
							case 'n':
								strings.write_byte(&b, '\n')
							case 'r':
								strings.write_byte(&b, '\r')
							case 't':
								strings.write_byte(&b, '\t')
							case '"':
								strings.write_byte(&b, '"')
							case '\\':
								strings.write_byte(&b, '\\')
							case:
								strings.write_byte(&b, val_part[i])
							}
						} else {
							strings.write_byte(&b, c)
						}
						i += 1
					}
					return "", false
				}
			}
		}
		kpos = pos + len(key)
	}
}

// Analisa uma transcrição JSONL (Claude Code / OpenAI / Hermes): extrai payloads
// de saída de ferramentas (`tool_result` / `"role":"tool"` / `"output"`) e mede a
// redução real obtida pelo `filter_tool_output`.
discover_analyze_jsonl :: proc(text: string, report: ^Discover_Report, allocator: mem.Allocator) {
	scratch: Request_Arena
	if request_arena_init(&scratch) != nil {
		return
	}
	defer request_arena_destroy(&scratch)
	salloc := request_arena_allocator(&scratch)

	start := 0
	for i := 0; i <= len(text); i += 1 {
		if i < len(text) && text[i] != '\n' {
			continue
		}
		line := strings.trim_space(text[start:i])
		start = i + 1
		if len(line) < 64 {
			continue
		}

		// Interessa apenas em linhas contendo saídas de ferramentas ou resultados longos
		is_tool_line := strings.contains(line, `"tool_result"`) ||
			strings.contains(line, `"role":"tool"`) ||
			strings.contains(line, `"role": "tool"`) ||
			strings.contains(line, `"stdout"`)
		if !is_tool_line {
			continue
		}

		request_arena_reset(&scratch)

		payload := ""
		found := false
		if v, ok := extract_json_string_value(line, "content", salloc); ok && len(v) >= 120 {
			payload = v
			found = true
		} else if v2, ok2 := extract_json_string_value(line, "stdout", salloc); ok2 && len(v2) >= 120 {
			payload = v2
			found = true
		} else if v3, ok3 := extract_json_string_value(line, "output", salloc); ok3 && len(v3) >= 120 {
			payload = v3
			found = true
		}
		if !found {
			continue
		}

		report.payloads_scanned += 1
		fres := filter_tool_output(payload, filter_options_default(), salloc)
		if fres.was_modified && fres.filtered_bytes < fres.original_bytes {
			orig_tok := u64((fres.original_bytes + 3) / 4)
			filt_tok := u64((fres.filtered_bytes + 3) / 4)
			saved := (orig_tok > filt_tok) ? (orig_tok - filt_tok) : 0
			if saved > 0 {
				report.est_orig_tokens += orig_tok
				report.est_saved_tokens += saved
				cat_name := "jsonl:generic"
				switch fres.kind_applied {
				case .Test_Log:
					cat_name = "jsonl:test_log"
				case .Git_Output:
					cat_name = "jsonl:git"
				case .Json_Data:
					cat_name = "jsonl:json"
				case .Infra_Log:
					cat_name = "jsonl:infra"
				case .Linter_Log:
					cat_name = "jsonl:linter"
				case .Code_Data:
					cat_name = "jsonl:code"
				case .Generic, .Auto, .Raw:
				}
				discover_add_category(report, cat_name, orig_tok, saved)
			}
		}
	}
	_ = allocator
}

// Ordena categorias do relatório da maior para a menor economia estimada.
discover_sort_categories :: proc(report: ^Discover_Report) {
	slice.sort_by(report.categories[:], proc(a, b: Discover_Category) -> bool {
		return a.est_saved_tokens > b.est_saved_tokens
	})
}

// Escaneia um arquivo ou diretório (com profundidade até `max_depth`) e popula `report`.
discover_scan_path :: proc(
	path: string,
	report: ^Discover_Report,
	allocator: mem.Allocator,
	max_depth := 3,
) {
	if len(path) == 0 || max_depth < 0 {
		return
	}

	if os.is_dir(path) {
		entries, err := os.read_all_directory_by_path(path, allocator)
		if err != nil {
			return
		}
		for fi in entries {
			if fi.type == .Directory {
				if max_depth > 0 {
					discover_scan_path(fi.fullpath, report, allocator, max_depth - 1)
				}
			} else if fi.type == .Regular {
				if strings.has_suffix(fi.name, ".jsonl") ||
					strings.has_suffix(fi.name, "_history") {
					discover_scan_path(fi.fullpath, report, allocator, 0)
				}
			}
		}
		return
	}

	if !os.is_file(path) {
		return
	}

	raw, err := os.read_entire_file_from_path(path, allocator)
	if err != nil || len(raw) == 0 {
		return
	}

	report.files_scanned += 1
	text := string(raw)
	if strings.has_suffix(path, ".jsonl") {
		discover_analyze_jsonl(text, report, allocator)
	} else {
		discover_analyze_history(text, report)
	}
}
