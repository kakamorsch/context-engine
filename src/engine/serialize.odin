package engine

import "core:fmt"
import "core:mem"
import "core:strings"

// needs_quotes decide se um valor precisa de aspas/escape na saída tabular.
needs_quotes :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if c == ',' || c == '"' || c == '\\' || c < 0x20 {
			return true
		}
	}
	return false
}

// Escreve `s` no builder, escapando \, ", \n, \r, \t. Com force_quotes (ou se
// needs_quotes), envolve em aspas. Varredura única, sem alocação intermediária.
write_escaped :: proc(b: ^strings.Builder, s: string, force_quotes: bool) {
	quoted := force_quotes || needs_quotes(s)
	if quoted {
		strings.write_byte(b, '"')
	}
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		esc: u8 = 0
		switch c {
		case '\\':
			esc = '\\'
		case '"':
			esc = '"'
		case '\n':
			esc = 'n'
		case '\r':
			esc = 'r'
		case '\t':
			esc = 't'
		}
		if esc != 0 {
			strings.write_string(b, s[start:i])
			strings.write_byte(b, '\\')
			strings.write_byte(b, esc)
			start = i + 1
		}
	}
	strings.write_string(b, s[start:])
	if quoted {
		strings.write_byte(b, '"')
	}
}

// Baseline JSON compacto: {"messages":[{"role":"...","content":"..."},...]}
serialize_json :: proc(ctx: ^Chat_Context, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"messages":[`)
	for msg, i in ctx.messages {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, `{"role":`)
		write_escaped(&b, msg.role, true)
		strings.write_string(&b, `,"content":`)
		write_escaped(&b, msg.content, true)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}

// TOON tabular: header declara N e as colunas; uma linha por mensagem.
serialize_toon :: proc(ctx: ^Chat_Context, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "messages[")
	fmt.sbprintf(&b, "%d", len(ctx.messages))
	strings.write_string(&b, "]{role,content}:\n")
	for msg in ctx.messages {
		strings.write_string(&b, "  ")
		write_escaped(&b, msg.role, false)
		strings.write_byte(&b, ',')
		write_escaped(&b, msg.content, false)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

// TRON: JSON superset com class instantiation para eliminar nomes de campo
// repetidos no array uniforme. Strings sempre citadas (escape JSON).
serialize_tron :: proc(ctx: ^Chat_Context, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "class A: role,content\n\n{\"messages\":[")
	for msg, i in ctx.messages {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, "A(")
		write_escaped(&b, msg.role, true)
		strings.write_byte(&b, ',')
		write_escaped(&b, msg.content, true)
		strings.write_byte(&b, ')')
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}
