package engine

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"

// ============================================================================
// Fase 10 — Regras Declarativas Customizáveis de Filtro (`rules.odin`)
// Equivalente leve aos filtros TOML do RTK, com zero dependências externas.
//
// Formato (INI/TOML enxuto, strings zero-copy apontando para o buffer fonte):
//   [nome-da-regra]
//   match_cmd = deploy-cli, helmfile
//   drop_contains = heartbeat, Uploading chunk
//   drop_prefix = DEBUG:, TRACE:
//   keep_contains = ERROR, FATAL, Deployed
//   max_lines = 40
// ============================================================================

Custom_Rule :: struct {
	name:          string,
	match_cmds:    []string,
	drop_contains: []string,
	drop_prefixes: []string,
	keep_contains: []string,
	max_lines:     int,
}

Rule_Set :: struct {
	rules:       []Custom_Rule,
	raw_backing: []u8,
	allocator:   mem.Allocator,
}

@(private)
parse_csv_trimmed :: proc(val: string, allocator: mem.Allocator) -> []string {
	out := make([dynamic]string, 0, 4, allocator)
	start := 0
	for i := 0; i <= len(val); i += 1 {
		if i == len(val) || val[i] == ',' {
			item := strings.trim_space(val[start:i])
			// Remove aspas opcionais ao redor do item (compatibilidade com TOML/INI)
			if len(item) >= 2 && ((item[0] == '"' && item[len(item) - 1] == '"') ||
				(item[0] == '\'' && item[len(item) - 1] == '\'')) {
				item = item[1:len(item) - 1]
			}
			if len(item) > 0 {
				append(&out, item)
			}
			start = i + 1
		}
	}
	return out[:]
}

// Faz parse de regras a partir de uma string (clona internamente para vida independente).
rule_set_parse :: proc(src: string, allocator := context.allocator) -> Rule_Set {
	backing := make([]u8, len(src), allocator)
	copy(backing, src)
	text := string(backing)

	rules := make([dynamic]Custom_Rule, 0, 8, allocator)
	cur_idx := -1

	start := 0
	for i := 0; i <= len(text); i += 1 {
		if i < len(text) && text[i] != '\n' {
			continue
		}
		line := strings.trim_space(text[start:i])
		start = i + 1
		if len(line) == 0 || line[0] == '#' || line[0] == ';' {
			continue
		}

		// Seção: [rule-name]
		if line[0] == '[' && line[len(line) - 1] == ']' && len(line) > 2 {
			rname := strings.trim_space(line[1:len(line) - 1])
			append(&rules, Custom_Rule{name = rname})
			cur_idx = len(rules) - 1
			continue
		}

		if cur_idx < 0 {
			continue
		}

		eq := strings.index_byte(line, '=')
		if eq <= 0 {
			continue
		}
		key := strings.trim_space(line[:eq])
		val := strings.trim_space(line[eq + 1:])
		// Remove colchetes estilo array TOML se presentes: ["a", "b"]
		if len(val) >= 2 && val[0] == '[' && val[len(val) - 1] == ']' {
			val = val[1:len(val) - 1]
		}

		r := &rules[cur_idx]
		switch key {
		case "match_cmd", "match":
			r.match_cmds = parse_csv_trimmed(val, allocator)
		case "drop_contains":
			r.drop_contains = parse_csv_trimmed(val, allocator)
		case "drop_prefix", "drop_prefixes":
			r.drop_prefixes = parse_csv_trimmed(val, allocator)
		case "keep_contains":
			r.keep_contains = parse_csv_trimmed(val, allocator)
		case "max_lines":
			if n, ok := strconv.parse_int(val); ok && n > 0 {
				r.max_lines = n
			}
		}
	}

	return Rule_Set{
		rules       = rules[:],
		raw_backing = backing,
		allocator   = allocator,
	}
}

rule_set_load :: proc(path: string, allocator := context.allocator) -> (Rule_Set, bool) {
	if len(path) == 0 {
		return {}, false
	}
	data, err := os.read_entire_file_from_path(path, allocator)
	if err != nil {
		return {}, false
	}
	defer delete(data, allocator)
	return rule_set_parse(string(data), allocator), true
}

rule_set_destroy :: proc(rs: ^Rule_Set) {
	if rs == nil {
		return
	}
	for r in rs.rules {
		if len(r.match_cmds) > 0 {
			delete(r.match_cmds, rs.allocator)
		}
		if len(r.drop_contains) > 0 {
			delete(r.drop_contains, rs.allocator)
		}
		if len(r.drop_prefixes) > 0 {
			delete(r.drop_prefixes, rs.allocator)
		}
		if len(r.keep_contains) > 0 {
			delete(r.keep_contains, rs.allocator)
		}
	}
	if len(rs.rules) > 0 {
		delete(rs.rules, rs.allocator)
	}
	if len(rs.raw_backing) > 0 {
		delete(rs.raw_backing, rs.allocator)
	}
	rs^ = {}
}

@(private)
rule_matches_cmd :: proc(r: ^Custom_Rule, cmd_hint: string) -> bool {
	if len(r.match_cmds) == 0 {
		return true
	}
	if len(cmd_hint) == 0 {
		return false
	}
	for m in r.match_cmds {
		if contains_ascii_fold(cmd_hint, m) {
			return true
		}
	}
	return false
}

// Aplica todas as regras compatíveis do Rule_Set sobre `input`, alocando na arena.
apply_custom_rules :: proc(
	input: string,
	cmd_hint: string,
	rs: ^Rule_Set,
	allocator: mem.Allocator,
) -> (out: string, dropped: int, modified: bool) {
	if rs == nil || len(rs.rules) == 0 || len(input) == 0 {
		return input, 0, false
	}

	cur := input
	for &r in rs.rules {
		if !rule_matches_cmd(&r, cmd_hint) {
			continue
		}

		lines := split_lines_zero_copy(cur, allocator)
		n := len(lines)
		if n == 0 {
			continue
		}

		kept := make([dynamic]string, 0, n, allocator)
		rule_dropped := 0

		for line in lines {
			// 1. keep_contains e linhas de erro sempre vencem
			force_keep := is_high_signal_error_line(line)
			if !force_keep {
				for kp in r.keep_contains {
					if strings.contains(line, kp) {
						force_keep = true
						break
					}
				}
			}
			if force_keep {
				append(&kept, line)
				continue
			}

			// 2. drop_prefixes / drop_contains
			should_drop := false
			trimmed := strings.trim_left_space(line)
			for dp in r.drop_prefixes {
				if strings.has_prefix(trimmed, dp) {
					should_drop = true
					break
				}
			}
			if !should_drop {
				for dc in r.drop_contains {
					if strings.contains(line, dc) {
						should_drop = true
						break
					}
				}
			}

			if should_drop {
				rule_dropped += 1
			} else {
				append(&kept, line)
			}
		}

		// 3. max_lines (preserva metade head + metade tail)
		truncated_lines := 0
		if r.max_lines > 0 && len(kept) > r.max_lines {
			head_n := r.max_lines / 2
			tail_n := r.max_lines - head_n
			truncated_lines = len(kept) - r.max_lines

			b := strings.builder_make(allocator)
			for idx in 0 ..< head_n {
				if strings.builder_len(b) > 0 {
					strings.write_byte(&b, '\n')
				}
				strings.write_string(&b, kept[idx])
			}
			fmt.sbprintf(&b, "\n[rule '%s': %d lines omitted]", r.name, truncated_lines + rule_dropped)
			for idx in len(kept) - tail_n ..< len(kept) {
				strings.write_byte(&b, '\n')
				strings.write_string(&b, kept[idx])
			}
			cur = strings.to_string(b)
			dropped += rule_dropped + truncated_lines
			modified = true
		} else if rule_dropped > 0 {
			b := strings.builder_make(allocator)
			for line in kept {
				if strings.builder_len(b) > 0 {
					strings.write_byte(&b, '\n')
				}
				strings.write_string(&b, line)
			}
			fmt.sbprintf(&b, "\n[rule '%s': filtered %d lines]", r.name, rule_dropped)
			cur = strings.to_string(b)
			dropped += rule_dropped
			modified = true
		}
	}

	return cur, dropped, modified
}
