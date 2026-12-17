package engine

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:strconv"
import "core:strings"
import "core:thread"
import "core:time"

// ============================================================================
// Fase 5 — Camada de Entrada: Servidor HTTP Proxy Drop-in
// Ingestão de requisições OpenAI-compatible, arena por conexão e zero-copy.
// ============================================================================

HTTP_Method :: enum {
	UNKNOWN,
	GET,
	POST,
	OPTIONS,
	HEAD,
}

HTTP_Request_Head :: struct {
	method:         HTTP_Method,
	path:           string,
	version:        string,
	host:           string,
	authorization:  string,
	content_type:   string,
	content_length: int,
	budget_header:  int, // X-Context-Budget (-1 se ausente)
	is_chunked:     bool,
	raw_header:     string, // fatia zero-copy dos cabeçalhos brutos para passthrough (User-Agent, X-Msh-*, etc.)
}

Chat_Message_Input :: struct {
	role:              string,
	content:           string,
	name:              string,
	tool_call_id:      string,
	tool_calls:        [dynamic]Tool_Call,
	reasoning_content: string,
}

Chat_Completion_Request :: struct {
	model:                 string,
	messages:              [dynamic]Chat_Message_Input,
	stream:                bool,
	temperature:           Maybe(f32),
	max_tokens:            Maybe(int),
	max_completion_tokens: Maybe(int),
	prompt_cache_key:      string,
	reasoning_effort:      string,
	thinking_raw:          string,
}

Server_Request :: struct {
	head: HTTP_Request_Head,
	body: []u8,
}

Server_Config :: struct {
	port:                   int,
	upstream_url:           string,
	upstream_key:           string,
	default_budget:         int,
	tokenizer:              ^Tokenizer,
	mode:                   string, // "chat" ou "agent"
	max_tool_output_tokens: int,    // default 1024 no modo agent
	tool_recency_decay:     f32,    // default 0.35 no modo agent
	atomic_tool_pairing:    bool,   // default true no modo agent
	enable_tool_filter:     bool,             // default true no modo agent (compressor RTK-inspired)
	tee_dir:                string,           // se != "", salva outputs brutos comprimidos em disco
	telemetry:              ^Telemetry_Store, // opcional: métricas acumuladas + persistência TSV
	cache:                  ^Message_Cache,   // opcional: cache incremental de BPE + Term_Stats (Fase 9)
	default_model:          string,             // anunciado em GET /v1/models (Hermes/Pi/OpenClaw)
	concurrent:             bool,               // atende conexões em threads paralelas (Fase 10)
	rules:                  ^Rule_Set,          // opcional: regras customizáveis externas (Fase 10)
	tool_filter_cache:      ^Tool_Filter_Cache, // opcional: cache de filtragem de tools (Fase 12)
	prefix_cache:           ^Prefix_Cache,      // opcional: checkpoints imutáveis para KV Prompt Caching (Fase 12)
	cache_friendly:         bool,               // ativa framing de prefixo estável (Fase 12)
	compact_ratio:          f32,                // alvo de histerese na compactação em lote (default: 0.60)
}

// Faz parse da linha de requisição e headers HTTP/1.1 a partir de `header` (até \r\n\r\n).
// Todas as strings retornadas são fatias zero-copy do buffer original.
http_parse_request_head :: proc(header: string) -> (head: HTTP_Request_Head, ok: bool) {
	head.content_length = -1
	head.budget_header = -1
	head.raw_header = header
	rest := header

	// Linha de requisição: "METHOD PATH HTTP/1.1"
	line := rest
	if idx := strings.index_byte(rest, '\r'); idx >= 0 {
		line = rest[:idx]
		rest = rest[idx + 2:]
	} else {
		rest = ""
	}

	sp1 := strings.index_byte(line, ' ')
	if sp1 < 0 {
		return head, false
	}
	method_str := line[:sp1]
	remainder := strings.trim_left_space(line[sp1 + 1:])
	sp2 := strings.index_byte(remainder, ' ')
	if sp2 < 0 {
		head.path = remainder
		head.version = "HTTP/1.1"
	} else {
		head.path = remainder[:sp2]
		head.version = strings.trim_space(remainder[sp2 + 1:])
	}

	switch method_str {
	case "GET":
		head.method = .GET
	case "POST":
		head.method = .POST
	case "OPTIONS":
		head.method = .OPTIONS
	case "HEAD":
		head.method = .HEAD
	case:
		head.method = .UNKNOWN
	}

	// Parsing dos headers
	for len(rest) > 0 {
		hline := rest
		if idx := strings.index_byte(rest, '\r'); idx >= 0 {
			hline = rest[:idx]
			rest = rest[idx + 2:]
		} else {
			hline = rest
			rest = ""
		}
		if len(hline) == 0 {
			continue
		}
		colon := strings.index_byte(hline, ':')
		if colon < 0 {
			continue
		}
		hname := strings.trim_space(hline[:colon])
		hval := strings.trim_space(hline[colon + 1:])

		if strings.equal_fold(hname, "host") {
			head.host = hval
		} else if strings.equal_fold(hname, "authorization") {
			head.authorization = hval
		} else if strings.equal_fold(hname, "content-type") {
			head.content_type = hval
		} else if strings.equal_fold(hname, "content-length") {
			if cl, cl_ok := strconv.parse_int(hval); cl_ok {
				head.content_length = cl
			}
		} else if strings.equal_fold(hname, "x-context-budget") {
			if b, b_ok := strconv.parse_int(hval); b_ok {
				head.budget_header = b
			}
		} else if strings.equal_fold(hname, "transfer-encoding") {
			if strings.contains(strings.to_lower(hval, context.temp_allocator), "chunked") {
				head.is_chunked = true
			}
		}
	}

	return head, true
}

// Extrai texto de um campo `content` OpenAI-compatible: aceita string, null ou
// array de blocos (`[{"type":"text","text":"..."}]`, usado por Kimi Code / SDKs).
@(private)
extract_message_content :: proc(val: json.Value, allocator: mem.Allocator) -> string {
	#partial switch v in val {
	case json.String:
		return v
	case json.Array:
		b := strings.builder_make(allocator)
		first := true
		for item in v {
			obj, is_obj := item.(json.Object)
			if !is_obj {
				continue
			}
			if txt, has_txt := obj["text"].(json.String); has_txt {
				if !first {
					strings.write_byte(&b, '\n')
				}
				strings.write_string(&b, txt)
				first = false
			}
		}
		return strings.to_string(b)
	}
	return ""
}

// Deserializa o corpo JSON de uma requisição de chat completion utilizando o allocator da arena.
// Suporta `content` tanto como string quanto como array de partes (`[{"type":"text","text":"..."}]`),
// além de `reasoning_content`, `prompt_cache_key`, `thinking` e `max_completion_tokens`.
parse_chat_completion_request :: proc(body: []u8, allocator: mem.Allocator) -> (req: Chat_Completion_Request, ok: bool) {
	// Fast-path: tenta unmarshal estruturado direto primeiro.
	Wire_Message :: struct {
		role:              string,
		content:           json.Value,
		name:              string,
		tool_call_id:      string,
		tool_calls:        [dynamic]Tool_Call,
		reasoning_content: string,
	}
	Wire_Request :: struct {
		model:                 string,
		messages:              [dynamic]Wire_Message,
		stream:                bool,
		temperature:           Maybe(f32),
		max_tokens:            Maybe(int),
		max_completion_tokens: Maybe(int),
		prompt_cache_key:      string,
		reasoning_effort:      string,
		thinking:              json.Value,
	}

	wire: Wire_Request
	if err := json.unmarshal(body, &wire, allocator = allocator); err != nil {
		return req, false
	}

	req.model = wire.model
	req.stream = wire.stream
	req.temperature = wire.temperature
	req.max_tokens = wire.max_tokens
	req.max_completion_tokens = wire.max_completion_tokens
	req.prompt_cache_key = wire.prompt_cache_key
	req.reasoning_effort = wire.reasoning_effort
	if wire.thinking != nil {
		if tb, merr := json.marshal(wire.thinking, allocator = allocator); merr == nil {
			req.thinking_raw = string(tb)
		}
	}

	req.messages = make([dynamic]Chat_Message_Input, 0, len(wire.messages), allocator)
	for wm in wire.messages {
		append(&req.messages, Chat_Message_Input{
			role              = wm.role,
			content           = extract_message_content(wm.content, allocator),
			name              = wm.name,
			tool_call_id      = wm.tool_call_id,
			tool_calls        = wm.tool_calls,
			reasoning_content = wm.reasoning_content,
		})
	}
	return req, true
}

// Localiza o valor bruto de um campo (objeto ou array) no JSON sem deserializá-lo.
// Retorna a fatia exata (ex: "[{...}]" ou "{...}"). Zero-copy.
extract_json_field_raw :: proc(json_str: string, field_name: string) -> string {
	target := strings.concatenate({"\"", field_name, "\""}, context.temp_allocator)
	idx := strings.index(json_str, target)
	if idx < 0 {
		return ""
	}

	rest := json_str[idx + len(target):]
	colon := strings.index_byte(rest, ':')
	if colon < 0 {
		return ""
	}

	val_part := strings.trim_left_space(rest[colon + 1:])
	if len(val_part) == 0 {
		return ""
	}

	open_char := val_part[0]
	if open_char == '"' {
		escaped := false
		for i in 1 ..< len(val_part) {
			c := val_part[i]
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				return val_part[:i + 1]
			}
		}
		return ""
	}
	close_char: u8 = 0
	if open_char == '[' {
		close_char = ']'
	} else if open_char == '{' {
		close_char = '}'
	} else {
		return ""
	}

	depth := 0
	in_string := false
	escaped := false

	for i in 0 ..< len(val_part) {
		c := val_part[i]
		if in_string {
			if escaped {
				escaped = false
			} else if c == '\\' {
				escaped = true
			} else if c == '"' {
				in_string = false
			}
		} else {
			if c == '"' {
				in_string = true
			} else if c == open_char {
				depth += 1
			} else if c == close_char {
				depth -= 1
				if depth == 0 {
					return val_part[:i + 1]
				}
			}
		}
	}
	return ""
}

// Escreve resposta HTTP simples com status, headers e corpo
http_write_response :: proc(
	socket: net.TCP_Socket,
	status_code: int,
	status_text: string,
	content_type: string,
	body: string,
	extra_headers: []string = nil,
) -> bool {
	buf: [2048]u8
	b := strings.builder_from_bytes(buf[:])
	fmt.sbprintf(&b, "HTTP/1.1 %d %s\r\n", status_code, status_text)
	if content_type != "" {
		fmt.sbprintf(&b, "Content-Type: %s\r\n", content_type)
	}
	fmt.sbprintf(&b, "Content-Length: %d\r\n", len(body))
	strings.write_string(&b, "Connection: close\r\n")
	for h in extra_headers {
		fmt.sbprintf(&b, "%s\r\n", h)
	}
	strings.write_string(&b, "\r\n")
	if len(body) > 0 {
		strings.write_string(&b, body)
	}
	raw := strings.to_string(b)
	_, err := net.send_tcp(socket, transmute([]u8)raw)
	return err == nil
}

// Escreve os cabeçalhos de streaming SSE com Transfer-Encoding: chunked
http_write_sse_headers :: proc(socket: net.TCP_Socket, extra_headers: []string = nil) -> bool {
	buf: [2048]u8
	b := strings.builder_from_bytes(buf[:])
	strings.write_string(&b, "HTTP/1.1 200 OK\r\n")
	strings.write_string(&b, "Content-Type: text/event-stream\r\n")
	strings.write_string(&b, "Cache-Control: no-cache\r\n")
	strings.write_string(&b, "Connection: close\r\n")
	strings.write_string(&b, "Transfer-Encoding: chunked\r\n")
	for h in extra_headers {
		fmt.sbprintf(&b, "%s\r\n", h)
	}
	strings.write_string(&b, "\r\n")
	raw := strings.to_string(b)
	_, err := net.send_tcp(socket, transmute([]u8)raw)
	return err == nil
}

// Escreve um chunk no socket no formato HTTP/1.1 chunked: <hex_len>\r\n<data>\r\n
http_write_chunk :: proc(socket: net.TCP_Socket, data: []u8) -> bool {
	if len(data) == 0 {
		return true
	}
	header_buf: [32]u8
	header_str := fmt.bprintf(header_buf[:], "%x\r\n", len(data))
	if _, err := net.send_tcp(socket, transmute([]u8)header_str); err != nil {
		return false
	}
	if _, err := net.send_tcp(socket, data); err != nil {
		return false
	}
	_, err := net.send_tcp(socket, transmute([]u8)string("\r\n"))
	return err == nil
}

// Finaliza a transferência chunked com 0\r\n\r\n
http_write_chunk_end :: proc(socket: net.TCP_Socket) -> bool {
	_, err := net.send_tcp(socket, transmute([]u8)string("0\r\n\r\n"))
	return err == nil
}

// Lê a requisição HTTP completa do socket utilizando a arena
server_read_request :: proc(socket: net.TCP_Socket, arena_alloc: mem.Allocator) -> (req: Server_Request, ok: bool) {
	buf := make([]u8, 64 * 1024, arena_alloc)
	length := 0

	header_end := -1
	for {
		if idx := strings.index(string(buf[:length]), "\r\n\r\n"); idx >= 0 {
			header_end = idx
			break
		}
		if length == len(buf) {
			return req, false // cabeçalho maior que o buffer inicial
		}
		n, err := net.recv_tcp(socket, buf[length:])
		if err != nil || n == 0 {
			return req, false
		}
		length += n
	}

	header_str := string(buf[:header_end + 4])
	head, h_ok := http_parse_request_head(header_str)
	if !h_ok {
		return req, false
	}
	req.head = head

	body_start := header_end + 4
	already_read_body := length - body_start

	if head.content_length > 0 {
		total_needed := head.content_length
		if total_needed > len(buf) - body_start {
			new_buf := make([]u8, total_needed, arena_alloc)
			copy(new_buf[:already_read_body], buf[body_start:length])
			curr := already_read_body
			for curr < total_needed {
				n, err := net.recv_tcp(socket, new_buf[curr:total_needed])
				if err != nil || n == 0 {
					return req, false
				}
				curr += n
			}
			req.body = new_buf
		} else {
			curr := length
			target := body_start + total_needed
			for curr < target {
				n, err := net.recv_tcp(socket, buf[curr:target])
				if err != nil || n == 0 {
					return req, false
				}
				curr += n
			}
			req.body = buf[body_start:target]
		}
	} else {
		req.body = nil
	}

	return req, true
}

// Trata uma conexão cliente aceita pelo servidor proxy
server_handle_connection :: proc(socket: net.TCP_Socket, cfg: ^Server_Config) {
	arena: Request_Arena
	if request_arena_init(&arena) != nil {
		net.close(socket)
		return
	}
	defer {
		request_arena_destroy(&arena)
		free_all(context.temp_allocator)
		net.close(socket)
	}
	alloc := request_arena_allocator(&arena)

	req, ok := server_read_request(socket, alloc)
	if !ok {
		http_write_response(socket, 400, "Bad Request", "application/json", `{"error":"bad_request"}`)
		return
	}

	// OPTIONS (CORS preflight)
	if req.head.method == .OPTIONS {
		cors := []string{
			"Access-Control-Allow-Origin: *",
			"Access-Control-Allow-Methods: POST, GET, OPTIONS",
			"Access-Control-Allow-Headers: *",
		}
		http_write_response(socket, 204, "No Content", "text/plain", "", cors)
		return
	}

	// GET /health ou GET /
	if req.head.method == .GET && (req.head.path == "/health" || req.head.path == "/") {
		http_write_response(socket, 200, "OK", "application/json", `{"status":"ok","engine":"context-engine","version":"1.5"}`)
		return
	}

	// GET /v1/models ou GET /models — compatibilidade com probing de Hermes Agent (window >= 64k),
	// pi.dev (pidotdev) e OpenClaw.
	if req.head.method == .GET && (req.head.path == "/v1/models" || req.head.path == "/models") {
		model_id := (len(cfg.default_model) > 0) ? cfg.default_model : "context-engine-proxy"
		mb := strings.builder_make(alloc)
		strings.write_string(&mb, `{"object":"list","data":[{"id":`)
		write_escaped(&mb, model_id, true)
		strings.write_string(&mb, `,"object":"model","owned_by":"context-engine","context_length":128000,"context_window":128000,"max_context_length":128000}]}`)
		http_write_response(socket, 200, "OK", "application/json", strings.to_string(mb))
		return
	}

	// GET /stats — telemetria acumulada do daemon (incluindo caches e estabilidade de prefixo)
	if req.head.method == .GET && req.head.path == "/stats" {
		summary := telemetry_snapshot(cfg.telemetry)
		stats_json := telemetry_summary_json(summary, alloc, cfg.cache, cfg.tool_filter_cache, cfg.prefix_cache)
		http_write_response(socket, 200, "OK", "application/json", stats_json)
		return
	}

	// Validar rota (/v1/chat/completions e alias /chat/completions)
	if req.head.path != "/v1/chat/completions" && req.head.path != "/chat/completions" {
		http_write_response(socket, 404, "Not Found", "application/json", `{"error":"not_found"}`)
		return
	}

	if req.head.method != .POST {
		http_write_response(socket, 405, "Method Not Allowed", "application/json", `{"error":"method_not_allowed"}`)
		return
	}

	server_handle_chat_completions(socket, &req, cfg, alloc)
}

// Contexto do callback do stream upstream -> cliente
Proxy_Stream_Context :: struct {
	client_socket:   net.TCP_Socket,
	headers_written: bool,
	telemetry:       []string,
	error_builder:   strings.Builder,
	is_stream_req:   bool,
	parser:          SSE_Parser,
	accum_text:      strings.Builder,
}

proxy_stream_callback :: proc(user: rawptr, chunk: []u8) {
	ctx := cast(^Proxy_Stream_Context)user
	if ctx.is_stream_req {
		if !ctx.headers_written {
			chunk_str := string(chunk)
			trimmed := strings.trim_left_space(chunk_str)
			if strings.has_prefix(trimmed, "data:") || strings.has_prefix(trimmed, ":") {
				http_write_sse_headers(ctx.client_socket, ctx.telemetry)
				ctx.headers_written = true
				http_write_chunk(ctx.client_socket, chunk)
			} else {
				strings.write_bytes(&ctx.error_builder, chunk)
			}
		} else {
			http_write_chunk(ctx.client_socket, chunk)
		}
	} else {
		sse_parser_feed(&ctx.parser, chunk, proc(data: rawptr, text: string) {
			pctx := cast(^Proxy_Stream_Context)data
			strings.write_string(&pctx.accum_text, text)
		}, ctx)
	}
}

// Identifica ferramentas de leitura intencional de documentos/skills/arquivos
// (ou leitura de arquivos já salvos em `tee_dir`), que NÃO devem sofrer filtragem
// com perda nem truncamento agressivo de log de terminal — caso contrário agentes
// entram em loop re-lendo o mesmo arquivo repetidamente.
@(private)
is_passthrough_read_tool :: proc(tool_name, cmd_hint, tee_dir: string) -> (is_doc_read: bool, is_tee_read: bool) {
	if len(tee_dir) > 0 && strings.contains(cmd_hint, tee_dir) {
		return true, true
	}
	// Clientes OpenAI-compatible (ex.: Hermes) frequentemente omitem `name` em `role: "tool"`
	// e enviam apenas `tool_call_id`; nesses casos o nome real está no 1º token de `cmd_hint`.
	name := tool_name
	if len(name) == 0 && len(cmd_hint) > 0 {
		if sp := strings.index_byte(cmd_hint, ' '); sp > 0 {
			name = cmd_hint[:sp]
		} else {
			name = cmd_hint
		}
	}
	if strings.equal_fold(name, "read_file") ||
		strings.equal_fold(name, "view_file") ||
		strings.equal_fold(name, "get_file") ||
		strings.equal_fold(name, "file_read") ||
		strings.equal_fold(name, "skill_view") ||
		strings.equal_fold(name, "skills_list") ||
		strings.equal_fold(name, "load_skill") ||
		strings.equal_fold(name, "read") {
		return true, false
	}
	return false, false
}

// Processa requisições de chat completions através do pipeline Context Engine
server_handle_chat_completions :: proc(
	socket: net.TCP_Socket,
	req: ^Server_Request,
	cfg: ^Server_Config,
	alloc: mem.Allocator,
) {
	if cfg.tokenizer == nil {
		http_write_response(socket, 500, "Internal Server Error", "application/json", `{"error":"tokenizer_not_initialized"}`)
		return
	}

	chat_req, parse_ok := parse_chat_completion_request(req.body, alloc)
	if !parse_ok {
		http_write_response(socket, 400, "Bad Request", "application/json", `{"error":"invalid_json"}`)
		return
	}

	if len(chat_req.messages) == 0 {
		http_write_response(socket, 400, "Bad Request", "application/json", `{"error":"no_messages_provided"}`)
		return
	}

	t_pipeline_start := time.now()
	is_agent_mode := (cfg.mode == "agent")
	tool_filter_active := cfg.enable_tool_filter || is_agent_mode

	max_tool_tokens := cfg.max_tool_output_tokens
	if max_tool_tokens == 0 && is_agent_mode {
		max_tool_tokens = 1024
	}

	tool_lambda := cfg.tool_recency_decay
	if tool_lambda == 0 {
		tool_lambda = is_agent_mode ? f32(0.35) : RECENCY_LAMBDA
	}

	atomic_pairing := cfg.atomic_tool_pairing || is_agent_mode

	// 1. Orçamento de tokens
	budget: u32 = 4096
	if req.head.budget_header > 0 {
		budget = u32(req.head.budget_header)
	} else if cfg.default_budget > 0 {
		budget = u32(cfg.default_budget)
	}

	// Mapa call_id -> pista de comando (para filtragem command-aware de outputs de tools)
	call_hints := make(map[string]string, alloc)
	if tool_filter_active {
		for m in chat_req.messages {
			if m.role == "assistant" && len(m.tool_calls) > 0 {
				for tc in m.tool_calls {
					if len(tc.id) > 0 {
						hint := strings.concatenate({tc.function.name, " ", tc.function.arguments}, alloc)
						call_hints[tc.id] = hint
					}
				}
			}
		}
	}

	// 2. Ingestão no Chat_Context (com filtragem determinística + truncamento + tee + cache incremental)
	ctx := chat_context_init(alloc, len(chat_req.messages))
	tokens_original: u32 = 0
	cache_hits := 0
	for m in chat_req.messages {
		tc_slice: []Tool_Call = nil
		if len(m.tool_calls) > 0 {
			tc_slice = m.tool_calls[:]
		}
		raw_content := m.content
		content := raw_content
		raw_tool_tokens: u32 = 0
		is_tool_msg := (m.role == "tool")

		if is_tool_msg && (tool_filter_active || max_tool_tokens > 0) {
			cmd_hint := m.name
			if h, ok := call_hints[m.tool_call_id]; ok && len(h) > 0 {
				cmd_hint = h
			}

			is_doc_read, is_tee_read := is_passthrough_read_tool(m.name, cmd_hint, cfg.tee_dir)
			effective_max_tool_tokens := max_tool_tokens
			if is_doc_read && effective_max_tool_tokens > 0 {
				// Documentos/skills lidos intencionalmente recebem teto generoso (ex.: 1/3 do budget
				// ou 8x max_tool_tokens) para nunca mutilar CVs, SKILL.md ou especificações.
				doc_cap := max(effective_max_tool_tokens * 8, int(budget / 3))
				if is_tee_read {
					// Leitura explícita de um arquivo salvo no tee_dir nunca deve ser re-truncada
					doc_cap = max(doc_cap, int(budget / 2))
				}
				effective_max_tool_tokens = doc_cap
			}

			was_filtered := false
			was_truncated := false
			tf_hit := false

			if cfg.tool_filter_cache != nil && len(raw_content) > 0 {
				if c_raw, c_filt, c_was_f, c_was_t, hit := tool_filter_cache_lookup(
					cfg.tool_filter_cache,
					raw_content,
					cmd_hint,
					effective_max_tool_tokens,
					alloc,
				); hit {
					raw_tool_tokens = c_raw
					content = c_filt
					was_filtered = c_was_f
					was_truncated = c_was_t
					tf_hit = true
				}
			}

			if !tf_hit {
				raw_tool_tokens = count_tokens(cfg.tokenizer, raw_content)

				if tool_filter_active && len(content) > 0 {
					if is_doc_read {
						// Apenas limpeza sem perda (ANSI/CR) para leituras diretas de documentos/skills
						stripped, smod := strip_ansi_and_cr(content, alloc)
						if smod {
							content = stripped
							was_filtered = true
						}
					} else {
						fopts := filter_options_default(cmd_hint)
						fopts.rules = cfg.rules
						fres := filter_tool_output(content, fopts, alloc)
						if fres.was_modified {
							content = fres.content
							was_filtered = true
						}
					}
				}

				if effective_max_tool_tokens > 0 {
					before_trunc := content
					content = truncate_tool_output(content, effective_max_tool_tokens, cfg.tokenizer, alloc)
					if len(content) != len(before_trunc) {
						was_truncated = true
					}
				}

				// Tee recovery: salva output bruto em disco quando houve redução relevante
				// (nunca re-salva tee se o agente já estava lendo um arquivo do próprio tee_dir).
				if !is_tee_read && len(cfg.tee_dir) > 0 && (was_truncated || (was_filtered && len(content) * 5 <= len(raw_content) * 4)) {
					label := (len(m.name) > 0) ? m.name : m.tool_call_id
					if tee_path, tok_ok := tee_save_raw(cfg.tee_dir, label, raw_content, alloc); tok_ok {
						content = tee_append_pointer(content, tee_path, raw_tool_tokens, alloc)
					}
				}

				if cfg.tool_filter_cache != nil && len(raw_content) > 0 {
					tool_filter_cache_store(
						cfg.tool_filter_cache,
						raw_content,
						cmd_hint,
						effective_max_tool_tokens,
						raw_tool_tokens,
						content,
						was_filtered,
						was_truncated,
					)
				}
			}
		}

		if push_message_cached(&ctx, cfg.tokenizer, cfg.cache, m.role, content, m.tool_call_id, m.name, tc_slice, m.reasoning_content) {
			cache_hits += 1
		}
		if is_tool_msg && raw_tool_tokens > 0 {
			tokens_original += raw_tool_tokens
		} else {
			tokens_original += ctx.scores[len(ctx.scores) - 1].token_count
		}
	}
	tokens_after_filter := total_tokens(&ctx)
	tokens_filtered: u32 = 0
	if tokens_original > tokens_after_filter {
		tokens_filtered = tokens_original - tokens_after_filter
	}

	// 3 & 4. Pipeline de seleção + serialização:
	//   - Modo cache-friendly (Fase 12): preserva prefixo imutável byte-a-byte
	//     para KV Prompt Caching dos provedores upstream (0,1x read) + checkpoints
	//     TOON em lote com histerese quando o orçamento estoura.
	//   - Modo clássico: BM25 + poda por turno + serialização TOON integral/híbrida.
	tools_raw := extract_json_field_raw(string(req.body), "tools")
	entity_boost: f32 = is_agent_mode ? 0.15 : 0.05

	tokens_after_prune: u32 = tokens_after_filter
	tokens_pruned: u32 = 0
	tokens_toon: u32 = 0
	toon_payload := ""
	cf_res: Cache_Friendly_Result

	if cfg.cache_friendly {
		compact_ratio := (cfg.compact_ratio > 0) ? cfg.compact_ratio : DEFAULT_COMPACT_RATIO
		cf_res = build_cache_friendly_messages(
			&ctx,
			cfg.tokenizer,
			cfg.prefix_cache,
			budget,
			alloc,
			is_agent_mode = is_agent_mode,
			tool_lambda = tool_lambda,
			atomic_pairing = atomic_pairing,
			entity_boost = entity_boost,
			compact_ratio = compact_ratio,
		)
		tokens_pruned = cf_res.tokens_pruned
		tokens_after_prune = (tokens_after_filter > tokens_pruned) ? (tokens_after_filter - tokens_pruned) : cf_res.tokens_sent
		tokens_toon = cf_res.tokens_sent
	} else {
		if len(ctx.messages) > 1 {
			rank_messages(&ctx, len(ctx.messages) - 1, alloc, tool_lambda = tool_lambda, entity_boost = entity_boost)
			_ = window_enforce(&ctx, budget, alloc, atomic_tool_pairing = atomic_pairing, anchor_first_user = is_agent_mode)
		}
		tokens_after_prune = total_tokens(&ctx)
		if tokens_after_filter > tokens_after_prune {
			tokens_pruned = tokens_after_filter - tokens_after_prune
		}
		if is_agent_mode {
			toon_payload = serialize_toon_agent(&ctx, alloc)
		} else {
			toon_payload = serialize_toon(&ctx, alloc)
		}
		tokens_toon = count_tokens(cfg.tokenizer, toon_payload)
	}

	tokens_saved := int(tokens_original) - int(tokens_toon)
	if tokens_saved < 0 {
		tokens_saved = 0
	}

	elapsed_us := u64(time.duration_microseconds(time.since(t_pipeline_start)))

	// Persiste telemetria se configurada
	if cfg.telemetry != nil {
		telemetry_record_event(cfg.telemetry, Telemetry_Record{
			timestamp_unix       = time.to_unix_seconds(time.now()),
			mode                 = is_agent_mode ? "agent" : "proxy",
			label                = chat_req.model,
			tokens_original      = u64(tokens_original),
			tokens_after_filter  = u64(tokens_after_filter),
			tokens_after_prune   = u64(tokens_after_prune),
			tokens_final         = u64(tokens_toon),
			elapsed_us           = elapsed_us,
			prefix_stable_tokens = u64(cf_res.prefix_stable_tokens),
		}, alloc)
	}

	// 5. Telemetria nos headers (alocados na arena da requisição)
	telemetry := make([dynamic]string, 0, 11, alloc)
	append(&telemetry, fmt.aprintf("X-Tokens-Original: %d", tokens_original, allocator = alloc))
	append(&telemetry, fmt.aprintf("X-Tokens-Filtered: %d", tokens_filtered, allocator = alloc))
	append(&telemetry, fmt.aprintf("X-Tokens-Pruned: %d", tokens_pruned, allocator = alloc))
	append(&telemetry, fmt.aprintf("X-Tokens-TOON: %d", tokens_toon, allocator = alloc))
	append(&telemetry, fmt.aprintf("X-Tokens-Saved: %d", tokens_saved, allocator = alloc))
	if tokens_original > 0 {
		pct := f32(tokens_saved) / f32(tokens_original) * 100.0
		append(&telemetry, fmt.aprintf("X-Tokens-Saved-Percent: %.1f%%", pct, allocator = alloc))
	}
	append(&telemetry, fmt.aprintf("X-Context-Engine-Us: %d", elapsed_us, allocator = alloc))
	if cfg.cache != nil {
		append(&telemetry, fmt.aprintf("X-Context-Cache-Hits: %d/%d", cache_hits, len(chat_req.messages), allocator = alloc))
	}
	if cfg.cache_friendly {
		append(&telemetry, fmt.aprintf("X-Prefix-Stable-Tokens: %d", cf_res.prefix_stable_tokens, allocator = alloc))
		spct: f32 = (tokens_toon > 0) ? (f32(cf_res.prefix_stable_tokens) / f32(tokens_toon) * 100.0) : 0.0
		append(&telemetry, fmt.aprintf("X-Prefix-Stable-Percent: %.1f%%", spct, allocator = alloc))
		cp_state := "none"
		if cf_res.checkpoint_reused {
			cp_state = "reused"
		} else if cf_res.checkpoint_created {
			cp_state = "created"
		}
		append(&telemetry, fmt.aprintf("X-Prefix-Checkpoint: %s", cp_state, allocator = alloc))
	}

	// 6. Upstream payload
	upstream_b := strings.builder_make(alloc)
	strings.write_string(&upstream_b, `{"model":`)
	write_escaped(&upstream_b, chat_req.model, true)
	strings.write_string(&upstream_b, `,"stream":true,"messages":[`)

	if cfg.cache_friendly {
		for idx in 0 ..< len(cf_res.out_messages) {
			if idx > 0 {
				strings.write_byte(&upstream_b, ',')
			}
			write_native_message_json(&upstream_b, &cf_res.out_messages[idx])
		}
	} else if is_agent_mode && len(tools_raw) > 0 && len(ctx.messages) > 2 {
		// Modo agêntico híbrido clássico: encontra fronteira segura para não gerar
		// role:"tool" órfão na cauda nativa.
		history_count := len(ctx.messages) - 2
		for history_count > 0 && ctx.messages[history_count].role == "tool" {
			history_count -= 1
		}
		if history_count > 0 {
			toon_history := serialize_toon_agent(ctx.messages[:history_count], alloc)
			strings.write_string(&upstream_b, `{"role":"user","content":`)
			write_escaped(&upstream_b, toon_history, true)
			strings.write_string(&upstream_b, `}`)
			for idx in history_count ..< len(ctx.messages) {
				strings.write_byte(&upstream_b, ',')
				write_native_message_json(&upstream_b, &ctx.messages[idx])
			}
		} else {
			for idx in 0 ..< len(ctx.messages) {
				if idx > 0 {
					strings.write_byte(&upstream_b, ',')
				}
				write_native_message_json(&upstream_b, &ctx.messages[idx])
			}
		}
	} else {
		strings.write_string(&upstream_b, `{"role":"user","content":`)
		write_escaped(&upstream_b, toon_payload, true)
		strings.write_string(&upstream_b, `}`)
	}

	strings.write_byte(&upstream_b, ']')
	if len(tools_raw) > 0 {
		strings.write_string(&upstream_b, `,"tools":`)
		strings.write_string(&upstream_b, tools_raw)
	}
	if tc_raw := extract_json_field_raw(string(req.body), "tool_choice"); len(tc_raw) > 0 {
		strings.write_string(&upstream_b, `,"tool_choice":`)
		strings.write_string(&upstream_b, tc_raw)
	}
	if so_raw := extract_json_field_raw(string(req.body), "stream_options"); len(so_raw) > 0 {
		strings.write_string(&upstream_b, `,"stream_options":`)
		strings.write_string(&upstream_b, so_raw)
	}
	if len(chat_req.prompt_cache_key) > 0 {
		strings.write_string(&upstream_b, `,"prompt_cache_key":`)
		write_escaped(&upstream_b, chat_req.prompt_cache_key, true)
	}
	if len(chat_req.thinking_raw) > 0 {
		strings.write_string(&upstream_b, `,"thinking":`)
		strings.write_string(&upstream_b, chat_req.thinking_raw)
	}
	if len(chat_req.reasoning_effort) > 0 {
		strings.write_string(&upstream_b, `,"reasoning_effort":`)
		write_escaped(&upstream_b, chat_req.reasoning_effort, true)
	}
	if t, t_ok := chat_req.temperature.?; t_ok {
		fmt.sbprintf(&upstream_b, `,"temperature":%f`, t)
	}
	if mt, mt_ok := chat_req.max_tokens.?; mt_ok {
		fmt.sbprintf(&upstream_b, `,"max_tokens":%d`, mt)
	}
	if mct, mct_ok := chat_req.max_completion_tokens.?; mct_ok {
		fmt.sbprintf(&upstream_b, `,"max_completion_tokens":%d`, mct)
	}
	strings.write_byte(&upstream_b, '}')

	upstream_body := strings.to_string(upstream_b)

	// Headers upstream: se o cliente enviou placeholder local (ex.: Hermes `no-key-required`),
	// prefere `cfg.upstream_key` quando configurado no daemon.
	// Preserva também User-Agent e headers X-Msh-* (requeridos por Kimi Coding API).
	upstream_headers := make([dynamic]string, 0, 10, alloc)
	append(&upstream_headers, "Content-Type: application/json")
	client_auth := req.head.authorization
	is_placeholder_auth := strings.equal_fold(client_auth, "Bearer no-key-required") ||
		strings.equal_fold(client_auth, "Bearer local") ||
		strings.equal_fold(client_auth, "Bearer dummy") ||
		strings.equal_fold(client_auth, "Bearer context-engine") ||
		strings.equal_fold(client_auth, "Bearer ollama")
	if client_auth != "" && !(is_placeholder_auth && cfg.upstream_key != "") {
		append(&upstream_headers, strings.concatenate({"Authorization: ", client_auth}, alloc))
	} else if cfg.upstream_key != "" {
		append(&upstream_headers, strings.concatenate({"Authorization: Bearer ", cfg.upstream_key}, alloc))
	}
	if len(req.head.raw_header) > 0 {
		rest := req.head.raw_header
		// Pula a linha de requisição HTTP
		if nl := strings.index_byte(rest, '\n'); nl >= 0 {
			rest = rest[nl + 1:]
		} else {
			rest = ""
		}
		for len(rest) > 0 {
			hline := rest
			if nl := strings.index_byte(rest, '\n'); nl >= 0 {
				hline = strings.trim_right(rest[:nl], "\r")
				rest = rest[nl + 1:]
			} else {
				hline = strings.trim_right(rest, "\r")
				rest = ""
			}
			colon := strings.index_byte(hline, ':')
			if colon <= 0 {
				continue
			}
			hname := strings.trim_space(hline[:colon])
			if strings.equal_fold(hname, "user-agent") ||
				(len(hname) >= 6 && strings.equal_fold(hname[:6], "x-msh-")) {
				hval := strings.trim_space(hline[colon + 1:])
				if len(hval) > 0 {
					append(&upstream_headers, strings.concatenate({hname, ": ", hval}, alloc))
				}
			}
		}
	}

	upstream_url := cfg.upstream_url
	if upstream_url == "" {
		upstream_url = "http://localhost:11434/v1/chat/completions"
	}

	// 7. Dispatch upstream
	stream_ctx := Proxy_Stream_Context{
		client_socket = socket,
		telemetry     = telemetry[:],
		error_builder = strings.builder_make(alloc),
		is_stream_req = chat_req.stream,
		parser        = sse_parser_init(alloc),
		accum_text    = strings.builder_make(alloc),
	}

	status, ok := http_post_stream(
		alloc,
		upstream_url,
		upstream_headers[:],
		upstream_body,
		proxy_stream_callback,
		&stream_ctx,
	)

	if chat_req.stream {
		if stream_ctx.headers_written {
			http_write_chunk_end(socket)
		} else {
			err_body := strings.to_string(stream_ctx.error_builder)
			if len(err_body) == 0 {
				err_body = `{"error":"upstream_request_failed"}`
			}
			resp_status := (status != 0) ? status : 502
			http_write_response(socket, resp_status, "Upstream Error", "application/json", err_body)
		}
	} else {
		if ok && status >= 200 && status < 300 {
			resp_text := strings.to_string(stream_ctx.accum_text)
			resp_b := strings.builder_make(alloc)
			strings.write_string(&resp_b, `{"id":"chatcmpl-ce","object":"chat.completion","model":`)
			write_escaped(&resp_b, chat_req.model, true)
			strings.write_string(&resp_b, `,"choices":[{"index":0,"message":{"role":"assistant","content":`)
			write_escaped(&resp_b, resp_text, true)
			strings.write_string(&resp_b, `},"finish_reason":"stop"}]}`)
			http_write_response(socket, 200, "OK", "application/json", strings.to_string(resp_b), telemetry[:])
		} else {
			err_body := strings.to_string(stream_ctx.error_builder)
			if len(err_body) == 0 {
				err_body = `{"error":"upstream_request_failed"}`
			}
			resp_status := (status != 0) ? status : 502
			http_write_response(socket, resp_status, "Upstream Error", "application/json", err_body)
		}
	}
}

// Inicia o listener TCP na porta configurada e atende requisições em loop.
// Se running != nil, continuará executando enquanto running^ == true.
server_listen_and_serve :: proc(cfg: ^Server_Config, running: ^bool = nil) -> net.Network_Error {
	endpoint := net.Endpoint{
		address = net.IP4_Address{0, 0, 0, 0},
		port    = cfg.port,
	}
	listener, err := net.listen_tcp(endpoint)
	if err != nil {
		return err
	}
	defer net.close(listener)

	for running == nil || running^ {
		client, _, aerr := net.accept_tcp(listener)
		if aerr != nil {
			if running != nil && !running^ {
				break
			}
			continue
		}
		if cfg.concurrent {
			thread.run_with_poly_data2(client, cfg, server_handle_connection)
		} else {
			server_handle_connection(client, cfg)
		}
	}
	return nil
}
