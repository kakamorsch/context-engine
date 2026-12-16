# AGENTS.md — Context Engine

Harness de ultra-performance para gerenciamento de contexto de LLMs, escrito em Odin
seguindo Data-Oriented Design (DOD). Blueprint: documento de arquitetura v1.0
(Fases: 1 ingestão/arena, 2 BM25/sliding window, 3 TOON, 4 HTTP streaming).

## Status

- **Fase 1 implementada**: arena por requisição, modelo de dados plano, tokenizador
  BPE (byte-level, greedy longest-match, ranks estilo tiktoken em `data/vocab.bpe`).
- **Fase 2 implementada**: relevância BM25 sobre ids de token (`relevance.odin`)
  + sliding window com âncoras (`window.odin`).
- **Fase 3 implementada**: serializers em `serialize.odin`. Formato escolhido:
  **TOON** (`serialize_toon`) — decisão medida no payload real (tabela no README).
- **Fase 4 implementada**: transporte HTTP/HTTPS com streaming
  (`http.odin` via `core:net` para `http://` local; `http_curl.odin` via FFI
  direto com libcurl para `https://`), parser SSE zero-copy (`sse.odin`) e
  orquestração do turno (`stream.odin`): TOON no envelope JSON
  chat-completions, passthrough dos deltas via callback, e no fim do stream
  `push_message` com o texto acumulado (uma passagem de BPE + Term_Stats).
- **Fase 5 implementada**: Camada de entrada (servidor HTTP proxy drop-in
  OpenAI-compatible em `server.odin` + CLI interativo em `main.odin`).
  Parser de request head zero-copy, ingestão JSON na arena da requisição,
  servidor TCP loopback, rotas `/health`, CORS, tratamento de erros,
  escrita chunked SSE, pipeline interceptador completo (Chat_Context -> BM25 ->
  window_enforce -> TOON -> upstream -> client SSE passthrough e non-streaming)
  com headers de telemetria `X-Tokens-*`, e binário `context-engine` (`main.odin`)
  suportando `serve` (daemon proxy) e `chat` (REPL interativo com telemetria).
- **Fase 6 implementada**: Otimização de contexto agêntico & integração Hermes Agent
  (ReAct loops). Ingestão e modelo de dados plano com metadados agênticos (`role: "tool"`,
  `tool_call_id`, `name`, `tool_calls: []Tool_Call`), preservação zero-copy de alta
  fidelidade do bloco raiz `tools: [...]` (`extract_json_field_raw`), truncamento
  in-place de ferramentas com preservação head/tail (`truncate_tool_output`), decaimento
  temporal acelerado para tools em `rank_messages` ($\lambda_{\text{tool}} = 0.35$),
  poda atômica em pares (`atomic_tool_pairing`) em `window_enforce` garantindo zero orfandade
  de IDs e eliminando erros 400 da upstream API, serialização agêntica TOON
  (`serialize_toon_agent` com `tools_history[K]{id,name,output}`), serialização
  nativa para mensagens ativas (`write_native_message_json`), perfil `-mode agent`
  e cross-compilação limpa para `linux_arm64`. Simulação ReAct de 10 turnos com
  overhead de poda e ranking sub-milissegundo (< 500µs).
- **Fase 7 implementada**: Compressão determinística de saídas de ferramentas
  (RTK-inspired) em `filter.odin` (strip ANSI/CR zero-copy fast-path, minificação
  lossless de JSON, filtragem command/content-aware para `git status`/`git diff` e
  runners de teste preservando erros ±2 linhas, deduplicação de linhas com
  normalização de timestamp, salvaguarda `--nocapture`/`--verbose`), truncamento
  inteligente preservando erros intermediários (`window.odin`), recovery em disco
  via `tee.odin` (`-tee-dir`), telemetria persistente append-only TSV em
  `telemetry.odin` (`GET /stats`, headers `X-Tokens-Filtered` e
  `X-Context-Engine-Us`), subcomandos CLI `filter` e `gain` (`main.odin`), além
  de correções no proxy (prefixo `Authorization:`, reset de `temp_allocator`,
  contagem pré-filtro em `X-Tokens-Original`, fronteira segura de cauda nativa em
  modo híbrido). 59 testes passando; filtro de log 18KB reduz −98,9% em p50 ~89µs.
- **Fase 8 implementada**: Redução de perda de contexto no tokenizer/BM25 +
  filtros `code`/`infra`/`linter` + gerador de hooks `init`:
  - Fix em `match_token` (`tokenizer.odin`): preserva `best_id` do nível 1 antes
    de saltar para `root2_next`, evitando emissão incorreta do byte ASCII bruto
    quando prefixos de 2 bytes são não-terminais.
  - Truncamento UTF-8 safe (`snap_utf8_start`/`snap_utf8_end` em `window.odin`).
  - Índice lexical normalizado paralelo em `Term_Stats` (`relevance.odin`):
    case/acento-folded, split `camelCase`/`snake_case`/`kebab-case`, stem de 6
    bytes, expansão bilíngue PT↔EN na query (resolve NIaH T2) e `entity_salience`
    com `entity_boost` para fatos críticos estruturados.
  - Filtros `code` (assinaturas/tipos preservados, corpos omitidos — −81,3% em
    `server.odin` em ~98µs), `infra` (`docker`/`kubectl`/`terraform`) e `linter`
    (agrupamento de warnings repetidos) em `filter.odin`.
  - Subcomando `init` (`hooks.odin` + `main.odin`) para Claude Code (`PreToolUse`),
    Hermes Agent e Shell (`ce-run`/`ce-read`/`ce-gain`). 68 testes passando;
    ciclo típico (32KB) p50 ~0,74ms / p99 ~0,88ms (< 1ms).
- **Fase 9 implementada**: Cache incremental de tokenização (`Message_Cache`) +
  wrapper CLI `run` + auditoria `discover`:
  - `Message_Cache` (`src/engine/cache.odin`): tabela plana power-of-two de
    capacidade limitada (default 2048 slots, fingerprint 128-bit + len)
    memorizando `token_count` e `Term_Stats` entre turnos HTTP; integrado no
    proxy (`server.odin` + header `X-Context-Cache-Hits` + métricas em
    `GET /stats`). Derruba o cenário pesado (100 msgs / 200KB) de ~4,35ms para
    **p50 ~0,48ms / p99 ~0,54ms (< 1ms)**.
  - Subcomando `run` (`main.odin`): executa comandos filhos diretamente via
    `os.process_exec`, filtra stdout+stderr (com tee opcional em falha) e
    preserva exatamente o exit code (estilo `rtk <cmd>`).
  - Subcomando `discover` (`src/engine/discover.odin` + `main.odin`): audita
    `.zsh_history`/`.bash_history` e transcrições JSONL de sessões para medir
    adoção e oportunidades perdidas de economia. 72 testes passando.
- **Fase 10 implementada**: Concorrência multi-thread no proxy + `/v1/models` +
  regras declarativas customizáveis (`rules.odin`) + integrações nativas para
  Hermes, pi.dev (`pidotdev`) e OpenClaw:
  - `Message_Cache` e `Telemetry_Store` thread-safe com `sync.Mutex`; proxy
    concorrente via `thread.run_with_poly_data2` (desabilitável via `-single-thread`)
    e endpoint `GET /v1/models` (`/models`) anunciando `context_length: 128000`
    para compatibilidade com o probe de Hermes, pi.dev e OpenClaw.
  - `Rule_Set` (`src/engine/rules.odin`): regras externas estilo INI/TOML
    (`-rules <path>` / `CE_RULES_FILE`) com `match_cmd`, `drop_contains`,
    `drop_prefix`, `keep_contains`, `max_lines` integradas em `serve`, `filter` e `run`.
  - `init` expandido (`src/engine/hooks.odin`): `-target hermes`, `-target pi`
    (`pidotdev`: `models.json` + extensão TypeScript `tool:call`) e `-target openclaw`
    (`openclaw.json` + plugin hook `before_tool_call`). 77 testes passando.
- **Fase 11 implementada**: Retrabalho de performance do tokenizer e indexação
  (`tokenizer.odin` + `relevance.odin`), sanando a meta original de `< 20 µs` na
  atualização incremental pós-`[DONE]` (2KB):
  - Trie SoA (`edge_bytes: []u8` + `edge_children: []u32`), `root_token[256]` em
    L1, flag de folha `ROOT2_LEAF_FLAG` em `root2_next`, scan linear para `<= 16`
    arestas com single-load de `Trie_Node` e pré-alocação direta no `encode`.
  - Histograma `build_sorted_histogram_u32`: tabela hash L1 na pilha (`n <= 1024`)
    deduplicando antes de ordenar + insertion sort (`<= 48` únicos) / radix sort
    LSD adaptativo (2–3 passes para `cl100k_base` de 17 bits).
  - Extrator lexical online (`extract_lexical_hashes_into`): hash FNV-1a + stem
    6B em registradores escrevendo direto em buffer na pilha até 3 KB.
  - Resultados: pós-`[DONE]` (2KB) caiu de 36,9 µs → **p50 17,0 µs (< 20 µs ✅)**;
    ciclo típico (32KB) 0,73 ms → **p50 0,38 ms (86 MB/s)**; pesado cold 4,37 ms →
    **2,12 ms (96 MB/s)**. 78 testes passando.
- **Fase 12 implementada**: Prompt Caching estável (`Prefix_Cache` em
  `src/engine/prefix_cache.odin`), `Tool_Filter_Cache` (`src/engine/cache.odin`),
  avaliação de retenção de 12 tarefas + simulador FinOps KV Cache (`src/engine/eval.odin`):
  - Modo `-cache-friendly` (default ON em `-mode agent`, histerese `-compact-ratio 0.60`):
    mantém prefixo byte-a-byte imutável abaixo do budget e usa checkpoints TOON
    congelados em lote quando o budget estoura; headers `X-Prefix-Stable-Tokens`,
    `X-Prefix-Stable-Percent`, `X-Prefix-Checkpoint` + métricas em `GET /stats` e `gain`.
  - Eval de 12 tarefas: **12/12 (100% retenção de sinal crítico)** com **−90,8% tokens**.
  - Simulador FinOps 30 turnos ReAct com KV Cache ON: Proxy Clássico 0% KV read
    (+11,9% na Anthropic) vs. Fase 12 Cache-Friendly **89,1% KV read** (**−79,1% na
    Anthropic**, **−83,2% na OpenAI**, pico ≤ 4096). 83 testes passando.

## Regras de código (DOD)

- **Zero-copy**: strings são `[]u8`/`string` slices do buffer original. Nunca copiar
  bytes para recortar, dividir ou ranquear. Exceção intencional: a cópia ordenada
  (radix sort) em `term_stats_build`, custo único por mensagem.
- **Arena por requisição**: toda alocação de um ciclo de requisição usa o allocator
  de `Request_Arena` (`src/engine/memory.odin`). Fim do ciclo = `request_arena_destroy`
  (O(1)). Exceção: setup estático de longa vida (ex.: ranks do `Tokenizer`) usa o
  allocator default uma única vez.
- **Arrays planos** sobre árvores/nós encadeados: `[dynamic]` crescendo dentro da
  arena mantém localidade de cache. Os 3 arrays de `Chat_Context` (`messages`,
  `scores`, `term_stats`) são paralelos — qualquer poda/reordenação deve movê-los
  juntos (ver `window_enforce`).
- **Sem dependências externas**: apenas `core:*` da stdlib do Odin. Sem gerenciadores
  de pacotes. **Exceção (Fase 4)**: `http_curl.odin` faz FFI direto com a libcurl
  do sistema (`foreign import "system:curl"`, bindings privados mínimos) para
  TLS/HTTPS. NÃO usar `vendor:curl`: ele assume libcurl linkada contra mbedTLS
  no Linux, quebrando o link em sistemas com libcurl OpenSSL.
- **Sort**: não usar `slice.sort`/`sort_by` em caminho quente de volume — a stdlib
  usa smoothsort com chamada indireta por comparação. Para `[]u32` usar o radix
  sort LSD local em `relevance.odin`. `sort_by` é aceitável para N pequeno
  (ex.: candidatos de poda em `window_enforce`).
- **Janela**: `window_enforce` nunca poda as âncoras (índice 0 se `role == "system"`
  e a última mensagem) e preserva a ordem cronológica das sobreviventes.
- **Serialização**: todo serializer escreve em `strings.Builder` com o allocator da
  arena da requisição (zero heap fora dela). Escape centralizado em
  `write_escaped` (`serialize.odin`) — não inventar variantes por formato.
- **Streaming SSE**: eventos completos são processados como slices do chunk de
  rede; só o tail parcial entre chunks vai para o carry do `SSE_Parser` (arena).
  Callbacks recebem slices válidos APENAS durante a chamada — quem retém, copia
  (o acumulador de `stream.odin` usa `strings.Builder` da arena). Extração de
  `"content"` é especializada (busca de substring + unescape mínimo); não
  instanciar parser JSON genérico por delta.
- Odin não tem closures: comparadores de sort não capturam variáveis — ordenar
  structs autocontidas `{index, score}`. O mesmo vale para callbacks de
  stream/FFI: sempre `proc(user: rawptr, ...)` com struct de estado autocontida.
- **`defer` em Odin é por escopo de BLOCO, não de função**: um `defer` dentro de
  um bloco `if` executa ao sair do bloco. Recursos FFI que precisam viver até o
  fim da função (ex.: `curl_slist`) exigem `defer` em escopo de função — padrão:
  `defer if x != nil { libera(x) }`.
- Callbacks FFI (`proc "c"`) não têm `context` implícito: iniciar com
  `context = runtime.default_context()` (import `base:runtime`; `core:runtime`
  está deprecated).

## Comandos

```sh
odin test src/engine        # testes (core:testing)
odin run bench -o:speed     # benchmark: típico (32KB, meta <1ms), pesado (200KB), streaming (Fase 4)
```

Teste de integração HTTPS real é gated (pulado por padrão):
`CE_TEST_HTTPS=1 CE_TEST_URL=<endpoint> odin test src/engine -define:ODIN_TEST_NAMES=engine.test_https_integracao_real`

Ambos devem ser executados a partir da raiz do projeto (os caminhos em `data/` são
relativos ao cwd). Baselines medidos estão no README.

## Layout

```
src/engine/   package engine: memory.odin, context.odin, tokenizer.odin,
              relevance.odin, window.odin, serialize.odin, sse.odin,
              http.odin, http_curl.odin, stream.odin + *_test.odin
bench/        benchmark do pipeline (Fases 1–4; package main, importa ../src/engine)
data/         vocab.bpe (cl100k_base, ~100k ranks), test_vocab.bpe (fixture de testes)
docs/superpowers/plans/   planos de implementação por fase
```
