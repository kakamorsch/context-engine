package engine

import "core:fmt"
import "core:mem"
import "core:net"
import "core:strconv"
import "core:strings"

// Camada de transporte HTTP/1.1 com streaming (Fase 4).
//
// Roteamento por esquema de URL:
// - http://  → core:net puro (TCP plano): endpoints locais (Ollama, vLLM),
//   zero dependências externas.
// - https:// → vendor:curl (FFI para TLS): APIs remotas (ver http_curl.odin).
//
// O corpo da resposta é entregue em `on_chunk` conforme chega do socket —
// nunca bufferizado por inteiro fora da arena. Suporta
// `Transfer-Encoding: chunked` (de-chunking incremental, zero-copy: os slices
// despachados apontam para o buffer de leitura) e `Content-Length` /
// close-delimited. O slice de `on_chunk` é válido apenas durante a chamada.

Stream_Callback :: proc(user: rawptr, chunk: []u8)

// Posta `body` em `url` e faz streaming da resposta via `on_chunk`.
// Retorna o status HTTP e ok=true se o transporte completou (status de erro
// HTTP ainda retorna ok=true com o corpo de erro encaminhado; falhas de
// rede/parse retornam ok=false com status 0).
http_post_stream :: proc(
	alloc: mem.Allocator,
	url: string,
	headers: []string,
	body: string,
	on_chunk: Stream_Callback,
	user: rawptr,
) -> (status: int, ok: bool) {
	scheme, host, path, queries, fragment := net.split_url(url, alloc)
	switch scheme {
	case "http":
		return http_post_stream_tcp(alloc, host, path, queries, headers, body, on_chunk, user)
	case "https":
		return http_post_stream_tls(alloc, url, headers, body, on_chunk, user)
	case:
		return 0, false
	}
}

// Leitor de socket com buffer único na arena e compactação in-place:
// o prefixo já consumido é movido para o início quando o buffer enche,
// mantendo ocupação O(capacidade) independente do tamanho do stream.
TCP_Reader :: struct {
	socket: net.TCP_Socket,
	buf:    []u8,
	pos:    int, // próximo byte a consumir
	length: int, // bytes válidos em buf
	eof:    bool,
}

tcp_reader_init :: proc(socket: net.TCP_Socket, buf: []u8) -> TCP_Reader {
	return TCP_Reader{socket = socket, buf = buf}
}

tcp_reader_available :: proc(r: ^TCP_Reader) -> int {
	return r.length - r.pos
}

// Recebe mais bytes do socket. Retorna false em EOF ou erro.
tcp_reader_fill :: proc(r: ^TCP_Reader) -> bool {
	if r.pos == r.length {
		r.pos, r.length = 0, 0
	} else if r.pos > 0 && r.length == len(r.buf) {
		copy(r.buf[:r.length - r.pos], r.buf[r.pos:r.length])
		r.length -= r.pos
		r.pos = 0
	}
	if r.length == len(r.buf) {
		return false // linha/chunk maior que o buffer: protocolo fora do esperado
	}
	n, err := net.recv_tcp(r.socket, r.buf[r.length:])
	if err != nil || n == 0 {
		r.eof = true
		return false
	}
	r.length += n
	return true
}

// Implementação http:// sobre core:net (TCP plano).
http_post_stream_tcp :: proc(
	alloc: mem.Allocator,
	host: string,
	path: string,
	queries: map[string]string,
	headers: []string,
	body: string,
	on_chunk: Stream_Callback,
	user: rawptr,
) -> (status: int, ok: bool) {
	target := host
	if strings.index_byte(target, ':') < 0 {
		target = strings.concatenate({target, ":80"}, alloc)
	}
	socket, err := net.dial_tcp(target)
	if err != nil {
		return 0, false
	}
	defer net.close(socket)

	// Request HTTP/1.1 montado num builder da arena.
	b := strings.builder_make(alloc)
	req_path := path
	if req_path == "" {
		req_path = "/"
	}
	fmt.sbprintf(&b, "POST %s", req_path)
	first := true
	for k, v in queries {
		fmt.sbprintf(&b, "%s%s=%s", first ? "?" : "&", k, v)
		first = false
	}
	fmt.sbprintf(&b, " HTTP/1.1\r\nHost: %s\r\n", host)
	for h in headers {
		fmt.sbprintf(&b, "%s\r\n", h)
	}
	fmt.sbprintf(&b, "Content-Length: %d\r\n", len(body))
	strings.write_string(&b, "Connection: close\r\n\r\n")
	strings.write_string(&b, body)
	if _, serr := net.send_tcp(socket, transmute([]u8)strings.to_string(b)); serr != nil {
		return 0, false
	}

	r := tcp_reader_init(socket, make([]u8, 64 * 1024, alloc))

	// Fase 1: headers até \r\n\r\n.
	header: string
	for {
		if idx := strings.index(string(r.buf[r.pos:r.length]), "\r\n\r\n"); idx >= 0 {
			header = string(r.buf[r.pos:r.pos + idx])
			r.pos += idx + 4
			break
		}
		if !tcp_reader_fill(&r) {
			return 0, false
		}
	}
	code, chunked, content_length, hp_ok := http_parse_response_head(header, alloc)
	if !hp_ok {
		return 0, false
	}

	// Fase 2: corpo em streaming.
	if chunked {
		return code, http_stream_chunked(&r, on_chunk, user)
	}
	if content_length >= 0 {
		return code, http_stream_fixed(&r, content_length, on_chunk, user)
	}
	// Sem comprimento declarado: stream até EOF.
	for {
		if tcp_reader_available(&r) == 0 {
			if !tcp_reader_fill(&r) {
				break
			}
			continue
		}
		on_chunk(user, r.buf[r.pos:r.length])
		r.pos = r.length
	}
	return code, true
}

// Parse da status line + headers relevantes. content_length = -1 quando ausente.
http_parse_response_head :: proc(
	header: string,
	alloc: mem.Allocator,
) -> (status: int, chunked: bool, content_length: int, ok: bool) {
	content_length = -1
	rest := header
	// Status line: "HTTP/1.1 200 OK"
	line := rest
	if idx := strings.index_byte(rest, '\r'); idx >= 0 {
		line = rest[:idx]
		rest = rest[idx + 2:]
	} else {
		rest = ""
	}
	sp := strings.index_byte(line, ' ')
	if sp < 0 {
		return 0, false, -1, false
	}
	// Apenas o código numérico: "200 OK" → "200" (parse_int rejeita lixo no fim).
	code_str := strings.trim_left_space(line[sp + 1:])
	if end := strings.index_byte(code_str, ' '); end >= 0 {
		code_str = code_str[:end]
	}
	code, code_ok := strconv.parse_int(code_str)
	if !code_ok {
		return 0, false, -1, false
	}
	status = code

	for len(rest) > 0 {
		hline := rest
		if idx := strings.index_byte(rest, '\r'); idx >= 0 {
			hline = rest[:idx]
			rest = rest[idx + 2:]
		} else {
			rest = ""
		}
		colon := strings.index_byte(hline, ':')
		if colon < 0 {
			continue
		}
		name := strings.to_lower(hline[:colon], alloc)
		value := strings.trim_space(hline[colon + 1:])
		switch name {
		case "transfer-encoding":
			if strings.contains(strings.to_lower(value, alloc), "chunked") {
				chunked = true
			}
		case "content-length":
			if n, n_ok := strconv.parse_int(value); n_ok {
				content_length = n
			}
		}
	}
	return status, chunked, content_length, true
}

// Streaming de corpo `Transfer-Encoding: chunked` com de-chunking incremental.
http_stream_chunked :: proc(r: ^TCP_Reader, on_chunk: Stream_Callback, user: rawptr) -> bool {
	Chunk_State :: enum { Size_Line, Data, Trailing_CRLF }
	state := Chunk_State.Size_Line
	remaining := 0
	for {
		switch state {
		case .Size_Line:
			idx := strings.index(string(r.buf[r.pos:r.length]), "\r\n")
			if idx < 0 {
				if !tcp_reader_fill(r) {
					return false
				}
				continue
			}
			line := string(r.buf[r.pos:r.pos + idx])
			r.pos += idx + 2
			if semi := strings.index_byte(line, ';'); semi >= 0 {
				line = line[:semi] // chunk extensions: ignoradas
			}
			size, ok := strconv.parse_uint(strings.trim_space(line), 16)
			if !ok {
				return false
			}
			if size == 0 {
				return true // último chunk; trailers ignorados
			}
			remaining = int(size)
			state = .Data
		case .Data:
			if tcp_reader_available(r) == 0 {
				if !tcp_reader_fill(r) {
					return false
				}
				continue
			}
			take := min(tcp_reader_available(r), remaining)
			on_chunk(user, r.buf[r.pos:r.pos + take])
			r.pos += take
			remaining -= take
			if remaining == 0 {
				state = .Trailing_CRLF
			}
		case .Trailing_CRLF:
			if tcp_reader_available(r) < 2 {
				if !tcp_reader_fill(r) {
					return false
				}
				continue
			}
			r.pos += 2 // \r\n pós-dados
			state = .Size_Line
		}
	}
}

// Streaming de corpo com Content-Length conhecido.
http_stream_fixed :: proc(
	r: ^TCP_Reader,
	content_length: int,
	on_chunk: Stream_Callback,
	user: rawptr,
) -> bool {
	left := content_length
	for left > 0 {
		if tcp_reader_available(r) == 0 {
			if !tcp_reader_fill(r) {
				return false // corpo truncado
			}
			continue
		}
		take := min(tcp_reader_available(r), left)
		on_chunk(user, r.buf[r.pos:r.pos + take])
		r.pos += take
		left -= take
	}
	return true
}

// Implementação https:// (vendor:curl) — ver http_curl.odin.
