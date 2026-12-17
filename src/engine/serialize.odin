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

// Serializador TOON especializado para loops agênticos:
// Separa o fluxo conversacional de histórico e a tabela de execuções de ferramentas:
// tools_history[K]{id,name,output}:
serialize_toon_agent_slice :: proc(messages: []Message, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)

	tool_count := 0
	msg_count := 0
	for m in messages {
		if m.role == "tool" {
			tool_count += 1
		} else {
			msg_count += 1
		}
	}

	// 1. Tabela de mensagens conversacionais
	strings.write_string(&b, "messages[")
	fmt.sbprintf(&b, "%d", msg_count)
	strings.write_string(&b, "]{role,content}:\n")
	for m in messages {
		if m.role == "tool" {
			continue
		}
		strings.write_string(&b, "  ")
		write_escaped(&b, m.role, false)
		strings.write_byte(&b, ',')
		if len(m.content) > 0 {
			write_escaped(&b, m.content, false)
		} else if len(m.tool_calls) > 0 {
			cb := strings.builder_make(allocator)
			strings.write_string(&cb, "call:")
			for tc, idx in m.tool_calls {
				if idx > 0 {
					strings.write_byte(&cb, ';')
				}
				strings.write_string(&cb, tc.function.name)
				strings.write_byte(&cb, '(')
				strings.write_string(&cb, tc.function.arguments)
				strings.write_byte(&cb, ')')
			}
			write_escaped(&b, strings.to_string(cb), false)
		} else {
			strings.write_string(&b, `""`)
		}
		strings.write_byte(&b, '\n')
	}

	// 2. Tabela de execuções de ferramentas (se houver)
	if tool_count > 0 {
		strings.write_string(&b, "\ntools_history[")
		fmt.sbprintf(&b, "%d", tool_count)
		strings.write_string(&b, "]{id,name,output}:\n")
		for m in messages {
			if m.role != "tool" {
				continue
			}
			strings.write_string(&b, "  ")
			write_escaped(&b, m.tool_call_id, false)
			strings.write_byte(&b, ',')
			write_escaped(&b, m.name, false)
			strings.write_byte(&b, ',')
			write_escaped(&b, m.content, false)
			strings.write_byte(&b, '\n')
		}
	}

	return strings.to_string(b)
}

serialize_toon_agent_ctx :: proc(ctx: ^Chat_Context, allocator: mem.Allocator) -> string {
	return serialize_toon_agent_slice(ctx.messages[:], allocator)
}

serialize_toon_agent :: proc{serialize_toon_agent_ctx, serialize_toon_agent_slice}

// Escreve uma mensagem individual em JSON estrito OpenAI-compatible
write_native_message_json :: proc(b: ^strings.Builder, m: ^Message) {
	strings.write_string(b, `{"role":`)
	write_escaped(b, m.role, true)
	if len(m.content) > 0 {
		strings.write_string(b, `,"content":`)
		write_escaped(b, m.content, true)
	} else if len(m.tool_calls) == 0 {
		strings.write_string(b, `,"content":""`)
	}
	if len(m.name) > 0 {
		strings.write_string(b, `,"name":`)
		write_escaped(b, m.name, true)
	}
	if len(m.tool_call_id) > 0 {
		strings.write_string(b, `,"tool_call_id":`)
		write_escaped(b, m.tool_call_id, true)
	}
	if len(m.reasoning_content) > 0 {
		strings.write_string(b, `,"reasoning_content":`)
		write_escaped(b, m.reasoning_content, true)
	}
	if len(m.tool_calls) > 0 {
		strings.write_string(b, `,"tool_calls":[`)
		for tc, i in m.tool_calls {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			strings.write_string(b, `{"id":`)
			write_escaped(b, tc.id, true)
			strings.write_string(b, `,"type":"function","function":{"name":`)
			write_escaped(b, tc.function.name, true)
			strings.write_string(b, `,"arguments":`)
			write_escaped(b, tc.function.arguments, true)
			strings.write_string(b, `}}`)
		}
		strings.write_byte(b, ']')
	}
	strings.write_byte(b, '}')
}
