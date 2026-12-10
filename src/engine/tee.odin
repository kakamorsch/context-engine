package engine

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

// ============================================================================
// Fase 7 — Failure Recovery / Tee Spillover (RTK-inspired)
// Quando um output de ferramenta é comprimido/truncado agressivamente, salva o
// conteúdo bruto integral em disco e anexa um ponteiro de 1 linha ao texto
// compactado, permitindo que o agente faça lazy-load sob demanda sem perder
// informação crítica (ex: stack trace completo).
// ============================================================================

@(private)
sanitize_tee_label :: proc(label: string, allocator: mem.Allocator) -> string {
	if len(label) == 0 {
		return "tool"
	}
	max_len := min(len(label), 32)
	buf := make([dynamic]u8, 0, max_len, allocator)
	for i in 0 ..< max_len {
		c := label[i]
		is_alnum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if is_alnum || c == '-' || c == '_' {
			append(&buf, c)
		} else {
			append(&buf, '_')
		}
	}
	if len(buf) == 0 {
		return "tool"
	}
	return string(buf[:])
}

// Salva `raw_content` em `<tee_dir>/<label>_<fnv1a64>.log`.
// O hash no nome deduplica automaticamente dumps repetidos entre turnos ReAct.
tee_save_raw :: proc(
	tee_dir: string,
	label: string,
	raw_content: string,
	allocator: mem.Allocator,
) -> (path: string, ok: bool) {
	if len(tee_dir) == 0 || len(raw_content) == 0 {
		return "", false
	}

	_ = os.make_directory_all(tee_dir)

	safe_label := sanitize_tee_label(label, allocator)
	h := fnv1a_64(raw_content)
	dir_clean := strings.trim_right(tee_dir, "/")
	full_path := fmt.aprintf("%s/%s_%016x.log", dir_clean, safe_label, h, allocator = allocator)

	err := os.write_entire_file(full_path, raw_content)
	if err != nil {
		return "", false
	}
	return full_path, true
}

// Anexa um ponteiro compacto de recuperação ao output comprimido.
tee_append_pointer :: proc(
	compressed: string,
	tee_path: string,
	orig_tokens: u32,
	allocator: mem.Allocator,
) -> string {
	if len(tee_path) == 0 {
		return compressed
	}
	return fmt.aprintf(
		"%s\n[full output saved: %s (%d orig tok)]",
		compressed,
		tee_path,
		orig_tokens,
		allocator = allocator,
	)
}
