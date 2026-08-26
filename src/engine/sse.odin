package engine

import "core:mem"
import "core:strconv"
import "core:strings"

// Parser SSE (Server-Sent Events) zero-copy para streams de chat-completions.
//
// Invariantes DOD:
// - Fast path sem cópia: quando o carry está vazio, eventos completos são
//   processados como slices do próprio chunk de rede. Só o tail parcial de um
//   evento partido entre chunks é copiado para o carry (na arena).
// - O texto despachado em `on_text` é slice do chunk (quando não há escapes
//   JSON) ou materializado na arena (quando há unescape). O slice é válido
//   apenas durante a chamada do callback — o consumidor deve copiar se
//   quiser reter (o acumulador da Fase 4 faz isso num strings.Builder).
// - Extração especializada do formato {"choices":[{"delta":{"content":"..."}}]}:
//   busca de substring + unescape mínimo, sem parser JSON genérico por delta.
// - UTF-8 seguro: delimitadores SSE/JSON são ASCII; o carry preserva bytes
//   brutos, então caracteres multi-byte partidos entre chunks se remontam
//   naturalmente.

SSE_Text_Callback :: proc(user: rawptr, text: string)

SSE_Parser :: struct {
	carry: [dynamic]u8, // bytes de evento parcial entre chunks (na arena)
	alloc: mem.Allocator,
}

sse_parser_init :: proc(allocator: mem.Allocator, carry_hint := 4096) -> SSE_Parser {
	return SSE_Parser{
		carry = make([dynamic]u8, 0, carry_hint, allocator),
		alloc = allocator,
	}
}

// Alimenta o parser com um chunk bruto da rede. Despacha cada delta de
// `content` completo via `on_text` e retorna true ao encontrar `data: [DONE]`.
sse_parser_feed :: proc(
	p: ^SSE_Parser,
	chunk: []u8,
	on_text: SSE_Text_Callback,
	user: rawptr,
) -> (done: bool) {
	data := chunk
	from_carry := false
	if len(p.carry) > 0 {
		append(&p.carry, ..chunk)
		data = p.carry[:]
		from_carry = true
	}

	pos := 0
	for pos < len(data) {
		ev_end, sep := sse_find_event_end(data, pos)
		if ev_end < 0 {
			break // evento parcial: vai para o carry
		}
		if sse_handle_event(p, data[pos:ev_end], on_text, user) {
			done = true
		}
		pos = ev_end + sep
	}

	tail := data[pos:]
	if from_carry {
		// Compacta o carry in-place para reter só o evento parcial.
		copy(p.carry[:len(tail)], tail)
		resize(&p.carry, len(tail))
	} else if len(tail) > 0 {
		append(&p.carry, ..tail)
	}
	return
}

// Localiza o fim do próximo evento (linha em branco: `\n\n` ou `\r\n\r\n`)
// a partir de `start`. Retorna o fim exclusivo do evento e o tamanho do
// separador, ou -1 se o evento ainda está incompleto.
sse_find_event_end :: proc(data: []u8, start: int) -> (ev_end: int, sep: int) {
	line_start := start
	for i in start ..< len(data) {
		if data[i] != '\n' {
			continue
		}
		line_len := i - line_start
		if line_len > 0 && data[i - 1] == '\r' {
			line_len -= 1
		}
		if line_len == 0 {
			return line_start, (i + 1) - line_start
		}
		line_start = i + 1
	}
	return -1, 0
}

// Processa um evento completo: varre as linhas `data:` e despacha o content.
sse_handle_event :: proc(
	p: ^SSE_Parser,
	event: []u8,
	on_text: SSE_Text_Callback,
	user: rawptr,
) -> (done: bool) {
	rest := string(event)
	for len(rest) > 0 {
		line := rest
		if idx := strings.index_byte(rest, '\n'); idx >= 0 {
			line = rest[:idx]
			rest = rest[idx + 1:]
		} else {
			rest = ""
		}
		if strings.has_suffix(line, "\r") {
			line = line[:len(line) - 1]
		}
		if !strings.has_prefix(line, "data:") {
			continue
		}
		payload := strings.trim_left_space(line[5:])
		if payload == "[DONE]" {
			return true
		}
		if text, ok := sse_extract_content(p, payload); ok {
			on_text(user, text)
		}
	}
	return false
}

// Extrai o valor de "content" do JSON de um delta, sem parser genérico.
// Retorna ok=false para eventos sem content (role, finish_reason) ou vazio.
sse_extract_content :: proc(p: ^SSE_Parser, payload: string) -> (string, bool) {
	key := strings.index(payload, `"content"`)
	if key < 0 {
		return "", false
	}
	rest := payload[key + len(`"content"`):]
	colon := strings.index_byte(rest, ':')
	if colon < 0 {
		return "", false
	}
	rest = strings.trim_left_space(rest[colon + 1:])
	if len(rest) < 2 || rest[0] != '"' {
		return "", false // null ou formato inesperado
	}

	// Varredura do valor respeitando escapes para achar a aspa de fechamento.
	value := rest[1:]
	end := -1
	has_escape := false
	for i := 0; i < len(value); i += 1 {
		if value[i] == '\\' {
			has_escape = true
			i += 1
			continue
		}
		if value[i] == '"' {
			end = i
			break
		}
	}
	if end < 0 || end == 0 {
		return "", false // truncado ou vazio: nada a despachar
	}
	raw := value[:end]
	if !has_escape {
		return raw, true // zero-copy: slice do payload
	}
	return sse_unescape_json(p.alloc, raw), true
}

// Unescape JSON mínimo de string (\" \\ \/ \n \r \t \b \f \uXXXX com
// surrogate pairs) direto num builder da arena.
sse_unescape_json :: proc(alloc: mem.Allocator, raw: string) -> string {
	b := strings.builder_make(alloc)
	for i := 0; i < len(raw); i += 1 {
		c := raw[i]
		if c != '\\' || i + 1 >= len(raw) {
			strings.write_byte(&b, c)
			continue
		}
		i += 1
		switch raw[i] {
		case '"':
			strings.write_byte(&b, '"')
		case '\\':
			strings.write_byte(&b, '\\')
		case '/':
			strings.write_byte(&b, '/')
		case 'n':
			strings.write_byte(&b, '\n')
		case 'r':
			strings.write_byte(&b, '\r')
		case 't':
			strings.write_byte(&b, '\t')
		case 'b':
			strings.write_byte(&b, '\b')
		case 'f':
			strings.write_byte(&b, '\f')
		case 'u':
			cp, ok := sse_parse_hex4(raw, i + 1)
			if !ok {
				continue
			}
			i += 4
			// Surrogate pair: high (D800-DBFF) seguido de \uDC00-DFFF.
			if cp >= 0xD800 && cp <= 0xDBFF &&
			   i + 5 < len(raw) && raw[i + 1] == '\\' && raw[i + 2] == 'u' {
				if lo, lo_ok := sse_parse_hex4(raw, i + 3); lo_ok && lo >= 0xDC00 && lo <= 0xDFFF {
					cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
					i += 6
				}
			}
			strings.write_rune(&b, rune(cp))
		case:
			// Escape desconhecido: preserva o caractere literal.
			strings.write_byte(&b, raw[i])
		}
	}
	return strings.to_string(b)
}

// Lê 4 dígitos hexadecimais em raw[pos:pos+4].
sse_parse_hex4 :: proc(raw: string, pos: int) -> (u32, bool) {
	if pos + 4 > len(raw) {
		return 0, false
	}
	v, ok := strconv.parse_uint(raw[pos:pos + 4], 16)
	return u32(v), ok
}
