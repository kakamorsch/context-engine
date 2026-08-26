package engine

// Integração HTTPS via FFI direto com libcurl — caminho de transporte para
// APIs remotas (OpenAI, Anthropic, Groq, etc.). Reimplementar TLS em Odin
// puro adicionaria complexidade sem ganho; libcurl é C otimizado, com
// connection pooling (Keep-Alive/HTTP/2) e callbacks de streaming que se
// conectam direto ao nosso parser SSE.
//
// Por que bindings privados e não vendor:curl: o pacote vendor assume no
// Linux uma libcurl linkada contra mbedTLS (-lmbedtls/-lmbedx509/-lmbedcrypto),
// ausente em sistemas cuja libcurl usa OpenSSL. Aqui declaramos só o mínimo
// do ABI estável de curl/curl.h e linkamos apenas "system:curl".
// Constantes numéricas copiadas de vendor/curl/curl.odin (que espelha
// curl/curl.h): OPTTYPE_LONG=0, OBJECTPOINT=10000, FUNCTIONPOINT=20000,
// INFO_LONG=0x200000.
//
// Esta é a ÚNICA exceção à regra "apenas core:*" do projeto (documentada no
// AGENTS.md). O caminho http:// continua 100% core:net (ver http.odin).

import "base:runtime"
import "core:c"
import "core:mem"
import "core:strings"

@(private)
CURL :: struct {}

@(private)
curl_slist :: struct {
	data: cstring,
	next: ^curl_slist,
}

@(private)
CURLOPT_WRITEDATA :: 10001 // CBPOINT + 1
@(private)
CURLOPT_URL :: 10002 // STRINGPOINT + 2
@(private)
CURLOPT_POST :: 47 // LONG + 47
@(private)
CURLOPT_POSTFIELDS :: 10015 // OBJECTPOINT + 15
@(private)
CURLOPT_POSTFIELDSIZE :: 60 // LONG + 60
@(private)
CURLOPT_HTTPHEADER :: 10023 // SLISTPOINT + 23
@(private)
CURLOPT_WRITEFUNCTION :: 20011 // FUNCTIONPOINT + 11
@(private)
CURLINFO_RESPONSE_CODE :: 0x200002 // INFO_LONG + 2
@(private)
CURLE_OK :: 0

@(private)
curl_write_callback :: #type proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, outstream: rawptr) -> c.size_t

foreign import curllib "system:curl"

foreign curllib {
	curl_easy_init :: proc() -> ^CURL ---
	curl_easy_setopt :: proc(curl: ^CURL, option: c.int, #c_vararg args: ..any) -> c.int ---
	curl_easy_perform :: proc(curl: ^CURL) -> c.int ---
	curl_easy_cleanup :: proc(curl: ^CURL) ---
	curl_easy_getinfo :: proc(curl: ^CURL, info: c.int, #c_vararg args: ..any) -> c.int ---
	curl_slist_append :: proc(list: ^curl_slist, data: cstring) -> ^curl_slist ---
	curl_slist_free_all :: proc(list: ^curl_slist) ---
}

// Contexto repassado ao write callback da libcurl (WRITEDATA).
Curl_Stream_Ctx :: struct {
	on_chunk: Stream_Callback,
	user:     rawptr,
}

// Write callback: despacha os bytes recebidos direto para o consumidor,
// zero-copy (slice do buffer interno da libcurl, válido só na chamada).
curl_write_cb :: proc "c" (buffer: [^]byte, size: c.size_t, nitems: c.size_t, outstream: rawptr) -> c.size_t {
	context = runtime.default_context()
	n := int(size * nitems)
	ctx := cast(^Curl_Stream_Ctx)outstream
	if n > 0 {
		ctx.on_chunk(ctx.user, buffer[:n])
	}
	return c.size_t(n)
}

// Implementação https://: POST com streaming via libcurl. Falhas de
// transporte/TLS retornam (0, false); erros HTTP retornam (status, true)
// com o corpo de erro encaminhado — mesma semântica do caminho core:net.
http_post_stream_tls :: proc(
	alloc: mem.Allocator,
	url: string,
	headers: []string,
	body: string,
	on_chunk: Stream_Callback,
	user: rawptr,
) -> (status: int, ok: bool) {
	handle := curl_easy_init()
	if handle == nil {
		return 0, false
	}
	defer curl_easy_cleanup(handle)

	curl_easy_setopt(handle, CURLOPT_URL, strings.clone_to_cstring(url, alloc))
	curl_easy_setopt(handle, CURLOPT_POST, c.long(1))
	// POSTFIELDSIZE explícito: o corpo não é necessariamente NUL-safe.
	curl_easy_setopt(handle, CURLOPT_POSTFIELDS, raw_data(body))
	curl_easy_setopt(handle, CURLOPT_POSTFIELDSIZE, c.long(len(body)))

	slist: ^curl_slist
	for h in headers {
		slist = curl_slist_append(slist, strings.clone_to_cstring(h, alloc))
	}
	// defer em escopo de FUNÇÃO: um defer dentro do bloco `if` liberaria a
	// lista antes de easy_perform (heap-use-after-free).
	defer if slist != nil {
		curl_slist_free_all(slist)
	}
	if slist != nil {
		curl_easy_setopt(handle, CURLOPT_HTTPHEADER, slist)
	}

	ctx := Curl_Stream_Ctx{on_chunk = on_chunk, user = user}
	curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, curl_write_cb)
	curl_easy_setopt(handle, CURLOPT_WRITEDATA, &ctx)

	if curl_easy_perform(handle) != CURLE_OK {
		return 0, false
	}
	code: c.long
	curl_easy_getinfo(handle, CURLINFO_RESPONSE_CODE, &code)
	return int(code), true
}
