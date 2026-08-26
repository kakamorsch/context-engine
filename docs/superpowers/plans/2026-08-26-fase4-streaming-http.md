# Plano — Fase 4: Conectividade & Streaming Passthrough

## Objetivo

Fechar o ciclo do Context Engine: enviar o payload serializado (TOON) para um
endpoint de LLM, fazer streaming SSE zero-copy com TTFT mínimo, e ao `[DONE]`
atualizar o `Chat_Context` com a resposta (BPE + Term_Stats em uma passagem),
mantendo as invariantes DOD: arena por requisição, zero heap fora dela,
zero-copy, arrays planos.

Metas de validação (do usuário):

| Métrica | Meta |
| --- | --- |
| Overhead de TTFT | < 0,1ms sobre o socket bruto |
| Parsing SSE | zero cópias na heap durante o fluxo |
| Atualização incremental | contexto pronto p/ próximo turno em < 20µs após `[DONE]` |

## Contexto do código atual (verificado)

- `Request_Arena` em `src/engine/memory.odin` — allocator por requisição.
- `push_message(ctx, tok, role, content)` em `src/engine/context.odin:47` já faz
  exatamente a "atualização incremental" desejada: `encode` BPE único +
  `term_stats_build` + append nos 3 arrays paralelos. **Nenhum código novo é
  necessário para o pós-stream** — basta chamá-la com o texto acumulado.
- Serializers escrevem em `strings.Builder` com allocator da arena
  (`serialize.odin`); `encode(tok, text, alloc)` retorna `[]u32` na arena.
- Odin **tem** `vendor:curl` (`/usr/lib/odin/vendor/curl`, com
  `easy_perform`/write callback). Exige `libcurl` no link — verificar
  `pkg-config --exists libcurl` no setup.
- AGENTS.md hoje diz "Sem dependências externas: apenas `core:*`" — a Fase 4
  introduz `vendor:curl` como exceção documentada (FFI para TLS).

## Arquivos novos

### 1. `src/engine/sse.odin` — parser SSE zero-copy

- `SSE_Parser :: struct { carry: [dynamic]u8 }` — carry pequeno (na arena) só
  para o pedaço de linha/evento partido entre dois chunks de rede. Eventos
  completos são processados como slices do chunk de entrada, sem cópia.
- `sse_parser_init(allocator) -> SSE_Parser`
- `sse_parser_feed(p: ^SSE_Parser, chunk: []u8, on_text: proc(data: rawptr, text: string), user: rawptr) -> (done: bool)`
  - Odin não tem closures: callback com `rawptr` de contexto explícito (mesmo
    padrão já usado nos comparadores de sort do projeto).
  - Varredura linear por `\n\n` / `\r\n\r\n`; para cada evento `data: ...`:
    - `data: [DONE]` → retorna `done = true`.
    - Extração do campo `content` por busca de substring `"content":"` +
      unescape JSON mínimo inline (`\" \\ \n \r \t \/ \b \f` e `\uXXXX`,
      incluindo surrogate pairs) direto para um `strings.Builder` da arena.
      Documentar que é um extrator especializado do formato chat-completions,
      não um parser JSON genérico.
    - Despacho imediato via `on_text` (passthrough p/ TTFT mínimo).
  - Segurança UTF-8: o unescape opera por byte e nunca corta sequência
    multi-byte (delimitadores JSON/SSE são ASCII), então chunks partidos no
    meio de um caractere UTF-8 são tratados naturalmente pelo carry.

### 2. `src/engine/http.odin` — transporte

Interface única orientada a callback (sem closures, `rawptr` de contexto):

```odin
Stream_Callback :: proc(user: rawptr, chunk: []u8)

http_post_stream :: proc(
    arena_alloc: mem.Allocator,
    url: string,
    headers: []string,          // ex.: {"Authorization: Bearer ...", "Content-Type: application/json"}
    body: string,               // construído na arena
    on_chunk: Stream_Callback,
    user: rawptr,
) -> (status: int, ok: bool)
```

- **Roteamento por esquema de URL:**
  - `https://` → `vendor:curl`: easy handle, `CURLOPT_WRITEFUNCTION`
    repassando ao `on_chunk`, keep-alive. Erros mapeados para `ok=false`.
  - `http://` → `core:net` puro: `net.dial_tcp`, request HTTP/1.1 escrito com
    `strings.Builder` da arena, parse de status line + headers até `\r\n\r\n`,
    corpo lido em buffer da arena com suporte a `Content-Length` e
    `Transfer-Encoding: chunked` (de-chunking in-place, zero-copy). Conexão
    fechada ao fim do stream.
- Nenhum retry/timeouts sofisticados nesta fase — timeout de conexão básico.

### 3. `src/engine/stream.odin` — orquestração do turno

- `stream_turn :: proc(ctx: ^Chat_Context, tok: ^Tokenizer, url, api_key, model: string) -> (ok: bool)`
  1. Serializa o contexto atual (TOON via `serialize_toon`) e monta o body
     OpenAI-compatible `{"model": ..., "stream": true, "messages": [{"role":"system","content": <toon>}]}` em `strings.Builder` da arena.
     (Decisão pragmática: o wire format das APIs é JSON; o TOON vai como
     conteúdo da mensagem — a economia de tokens medida na Fase 3 se mantém.)
  2. `on_chunk` do transporte alimenta o `SSE_Parser`.
  3. `on_text` do parser: (a) escreve no stdout (passthrough, TTFT) e
     (b) acumula num `strings.Builder` da arena (resposta bruta contígua).
  4. No `done`: `push_message(ctx, tok, "assistant", builder_string)` —
     uma passagem de BPE + Term_Stats; contexto pronto p/ o próximo turno.
- Estrutura de estado do callback: struct autocontida
  `{parser: ^SSE_Parser, accum: ^strings.Builder, ...}` passada como `rawptr`.

## Testes (`core:testing`, padrão do projeto)

- `src/engine/sse_test.odin`:
  - Stream sintético de chat-completions alimentado byte-a-byte (pior caso de
    fragmentação TCP) e em chunks aleatórios — texto final idêntico ao esperado.
  - `\n` e escapes JSON dentro de `content`; eventos sem `content` (ping/role);
    detecção de `[DONE]`; carry entre chunks no meio de UTF-8 multi-byte.
  - Assert de zero crescimento inesperado: parser reutiliza carry (sem leak por
    chunk — verificável via tamanho do carry ao final).
- `src/engine/http_test.odin`:
  - Servidor TCP local (`core:net` em thread) respondendo HTTP/1.1 chunked com
    SSE enlatado; cliente `http_post_stream` consome e o parser produz o texto
    esperado. Só exercita o caminho `http://` (sem rede externa).
  - Caminho `https://`/curl: teste de integração **opcional**, gated por env
    var (`CE_TEST_HTTPS=1` + URL), pulado por padrão — CI/dev sem rede não
    quebra.
- `src/engine/stream_test.odin` (ou dentro de `http_test.odin`):
  - Fim-a-fim local: servidor emite SSE → `stream_turn` → `Chat_Context` ganha
    a mensagem `assistant` com `token_count` e `Term_Stats` consistentes
    (arrays paralelos no mesmo tamanho).

## Bench

- Estender `bench/bench.odin` (ou `bench/bench_stream.odin` separado, package
  main importando `../src/engine` — seguir o padrão existente):
  - Throughput do parser SSE sobre stream sintético (ex.: 200KB de deltas):
    meta > largura de banda de rede típica com folga (≥ 1 GB/s ordem de
    grandeza, medir e registrar baseline real).
  - Custo da atualização incremental pós-`[DONE]` (`push_message` sobre
    resposta de ~2KB): meta < 20µs.
  - Overhead de TTFT: medir tempo do primeiro byte do socket até o primeiro
    `on_text` no servidor local; registrar baseline (meta < 0,1ms — em
    localhost deve ficar na casa de µs).

## Documentação

- `AGENTS.md`:
  - Status: marcar Fase 4 implementada; descrever arquitetura (transporte
    híbrido, SSE zero-copy, atualização incremental via `push_message`).
  - Regra de dependências: registrar a exceção `vendor:curl` (TLS/HTTPS),
    mantendo "apenas `core:*`" para o restante.
  - Layout: adicionar `http.odin`, `sse.odin`, `stream.odin` + testes.
- `README.md`: baselines medidos da Fase 4 (parser SSE, incremental, TTFT).

## Verificação

```sh
odin test src/engine        # todos os testes, incluindo novos
odin run bench -o:speed     # cenários existentes não regrediram
odin run bench -o:speed -- stream   # ou binário separado, conforme escolha
```

Ordem de implementação sugerida:
1. `sse.odin` + `sse_test.odin` (sem rede, totalmente testável).
2. `http.odin` caminho `core:net` + `http_test.odin` com servidor local.
3. `stream.odin` + teste fim-a-fim local.
4. `http.odin` caminho `vendor:curl` (HTTPS) + teste opcional gated.
5. Bench da Fase 4 + baselines no README.
6. Atualizar `AGENTS.md`.

## Abordagens

- **A — Híbrido completo (recomendada)**: `core:net` para `http://` local +
  `vendor:curl` para `https://` remoto, conforme o design aprovado. Cobre Ollama/
  vLLM local e OpenAI/Anthropic/Groq na mesma fase. Custo: dependência de link
  em `libcurl` (exceção documentada no AGENTS.md).
- **B — Só transporte local nesta fase**: implementa `sse.odin`, `stream.odin`
  e o caminho `core:net`; `vendor:curl` fica para uma Fase 4b. Menor escopo,
  zero dependências externas, mas APIs remotas (o caso de economia de tokens
  que motiva o projeto) só funcionam através de proxy local.

---

## Nota pós-implementação (as-built)

Duas divergências em relação ao plano, descobertas durante a implementação:

1. **Bindings privados de libcurl em vez de `vendor:curl`**: o pacote vendor
   assume no Linux uma libcurl linkada contra mbedTLS
   (`-lmbedtls -lmbedx509 -lmbedcrypto`), inexistente em sistemas com libcurl
   OpenSSL. `http_curl.odin` declara o ABI mínimo estável de `curl/curl.h` e
   linka apenas `system:curl`.
2. **`defer` é por escopo de bloco em Odin**: `defer curl_slist_free_all`
   dentro do bloco `if` liberava a lista de headers antes do
   `curl_easy_perform` (use-after-free detectado pelo teste de integração
   HTTPS real). Padrão adotado: `defer if x != nil { libera(x) }` em escopo de
   função — registrado como regra no AGENTS.md.

Resultado medido: 38 testes verdes; parser SSE ~730 MB/s; overhead de TTFT
~2µs (meta < 100µs); atualização incremental ~26µs (meta 20µs — limitada pelo
`encode` BPE de ~17µs/2KB da Fase 1, ver README).
