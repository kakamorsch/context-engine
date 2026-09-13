# Fase 5 — Camada de Entrada: Servidor HTTP Proxy Drop-in & CLI — Plano de Implementação

> **Meta:** Encapsular o pipeline do Context Engine em um ponto de entrada executável: servidor HTTP proxy compatível com OpenAI (`/v1/chat/completions`) na porta 8080 e modo CLI interativo (REPL).

**Arquitetura DOD:**
- Arena por conexão/requisição (`Request_Arena`), desalocação O(1).
- Servidor TCP via `core:net` escutando em `:8080`.
- Ingestão do JSON na arena via `core:encoding/json`.
- Zero-copy stream passthrough do upstream para o cliente.
- CLI interativo para testes no terminal via stdin/stdout.

## Tasks

- [x] **Task 1: Parsing e Estruturas de Requisição HTTP / JSON do Proxy na Arena**
  - Parsing de request line HTTP (`POST /v1/chat/completions`, `GET /health`)
  - Leitura de headers (`Host`, `Authorization`, `Content-Length`, `Content-Type`, `X-Context-Budget`)
  - Estruturas de request OpenAI (`Chat_Completion_Request`, `Chat_Message_Input`)
  - Parse de JSON alocado na arena
  - Testes em `src/engine/server_test.odin`

- [x] **Task 2: Despachador HTTP e Streaming Chunked do Servidor**
  - TCP Listener via `core:net`
  - Respostas HTTP formatadas (status line, headers, chunked transfer encoding)
  - Rota `/health` e rota `/v1/chat/completions` stub
  - Tratamento de erros HTTP (400 Bad Request, 404 Not Found, 405 Method Not Allowed)
  - Testes em `src/engine/server_test.odin`

- [x] **Task 3: Pipeline Interceptador (Context Ingest -> BM25 -> Window Enforce -> TOON -> Upstream -> Client SSE)**
  - Ingestão no `Chat_Context`
  - Cálculo de tokens originais vs podados vs TOON
  - Poda com `window_enforce` respeitando `budget`
  - Serialização TOON e envelope upstream
  - Dispatch upstream via `http_post_stream` e passthrough SSE chunked pro cliente
  - Suporte a `stream: false`
  - Headers de telemetria `X-Tokens-*`

- [x] **Task 4: Entrypoint `main.odin` e CLI Interativo**
  - Parser de flags e env vars (`--port`, `--upstream`, `--budget`, `--model`, `--vocab`, `--api-key`)
  - Modos: `serve` (daemon proxy) e `chat` (REPL interativo com streaming e comandos `/context`, `/stats`, `/clear`)
  - Build do executável `context-engine`

- [x] **Task 5: Validação E2E, Documentação e Fechamento**
  - Teste de integração E2E com mock upstream e requisição HTTP real
  - Atualização do `README.md` com guia de uso e endpoints
  - Atualização de status no `AGENTS.md`
