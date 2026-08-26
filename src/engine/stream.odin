package engine

import "core:mem"
import "core:strings"

// Orquestração do turno de streaming (Fase 4): serializa o contexto (TOON),
// posta no endpoint, faz passthrough SSE com TTFT mínimo e, no fim do stream,
// atualiza o Chat_Context com a resposta em UMA passagem de BPE + Term_Stats
// (via push_message), pronto para o próximo turno.
//
// Nota de wire format: as APIs de chat-completions falam JSON; o payload TOON
// (Fase 3) viaja como `content` da mensagem — a economia de tokens medida se
// mantém, pois o JSON aqui é apenas o envelope.

// Estado interno do turno: parser SSE + acumulador do texto bruto na arena +
// sink opcional de passthrough. Sem closures: tudo via rawptr explícito.
Stream_State :: struct {
	parser: SSE_Parser,
	accum:  strings.Builder,
	sink:   SSE_Text_Callback, // nil = sem passthrough
	user:   rawptr,
}

// Callback do transporte: alimenta o parser SSE com o chunk bruto.
stream_on_chunk :: proc(user: rawptr, chunk: []u8) {
	s := cast(^Stream_State)user
	sse_parser_feed(&s.parser, chunk, stream_on_text, s)
}

// Callback do parser: acumula o delta e repassa ao sink (TTFT).
stream_on_text :: proc(user: rawptr, text: string) {
	s := cast(^Stream_State)user
	strings.write_string(&s.accum, text)
	if s.sink != nil {
		s.sink(s.user, text)
	}
}

// Executa um turno completo contra um endpoint OpenAI-compatible
// (`POST <url>` com `stream: true`). `api_key` vazia omite o header
// Authorization (endpoints locais). Retorna o status HTTP; ok=false em
// falha de transporte ou status fora de 2xx (contexto inalterado nesse caso).
stream_turn :: proc(
	ctx: ^Chat_Context,
	tok: ^Tokenizer,
	url: string,
	api_key: string,
	model: string,
	on_text: SSE_Text_Callback = nil,
	user: rawptr = nil,
) -> (status: int, ok: bool) {
	alloc := ctx.messages.allocator
	payload := serialize_toon(ctx, alloc)

	b := strings.builder_make(alloc)
	strings.write_string(&b, `{"model":`)
	write_escaped(&b, model, true)
	strings.write_string(&b, `,"stream":true,"messages":[{"role":"user","content":`)
	write_escaped(&b, payload, true)
	strings.write_string(&b, `}]}`)

	headers := make([dynamic]string, 0, 2, alloc)
	append(&headers, "Content-Type: application/json")
	if api_key != "" {
		append(&headers, strings.concatenate({"Authorization: Bearer ", api_key}, alloc))
	}

	state := Stream_State{
		parser = sse_parser_init(alloc),
		accum  = strings.builder_make(alloc),
		sink   = on_text,
		user   = user,
	}

	status, ok = http_post_stream(alloc, url, headers[:], strings.to_string(b), stream_on_chunk, &state)
	if !ok || status < 200 || status >= 300 {
		return status, false
	}

	text := strings.to_string(state.accum)
	if len(text) > 0 {
		push_message(ctx, tok, "assistant", text)
	}
	return status, true
}
