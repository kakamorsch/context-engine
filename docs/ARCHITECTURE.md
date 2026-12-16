# Arquitetura, Progresso & Benchmarks — Context Engine

Este documento reúne o histórico de implementação por fase (Fases 1–11), o
detalhamento interno dos componentes em Data-Oriented Design (DOD), a decisão
de formato **TOON vs. TRON** e os baselines de benchmark medidos.

Para instalação e guia de uso, veja o [README.md](../README.md).
Para os próximos ciclos planejados, veja o [ROADMAP.md](ROADMAP.md).

---

## Status de Implementação (Fases 1–12)

| Fase | Descrição | Status |
|---|---|---|
| 1 | Arena por requisição, modelo de dados plano, tokenizador BPE | ✅ |
| 2 | Motor de relevância BM25 + sliding window com âncora | ✅ |
| 3 | Compactador de sintaxe (serialização TOON) | ✅ |
| 4 | Transporte HTTP/HTTPS + streaming SSE passthrough | ✅ |
| 5 | Camada de entrada (servidor HTTP proxy drop-in + CLI interativo) | ✅ |
| 6 | Otimização de contexto agêntico & integração Hermes Agent (ReAct) | ✅ |
| 7 | Filtro determinístico de tools (RTK-inspired), Tee Recovery & Analytics (`gain`) | ✅ |
| 8 | Redução de perda de contexto (Tokenizer/BM25 lexical + PT↔EN), filtros `code`/`infra`/`linter` & `init` hooks | ✅ |
| 9 | Cache incremental de tokenização (`Message_Cache`), wrapper `run` & auditoria `discover` | ✅ |
| 10 | Proxy multi-thread concorrente, `/v1/models`, regras declarativas (`rules.odin`) & integrações Hermes / pi.dev / OpenClaw | ✅ |
| 11 | Retrabalho de performance do Tokenizer SoA + histograma L1 + extrator lexical online (`< 20 µs` em 2 KB) | ✅ |
| 12 | Prompt Caching estável (`Prefix_Cache` c/ checkpoints em lote), `Tool_Filter_Cache`, eval 12 tarefas & FinOps KV Cache | ✅ |

---

## Componentes por Fase

### Fase 1 — Memória, Modelo de Dados & Tokenizador
- **`Request_Arena`** (`src/engine/memory.odin`) — arena growing sobre memória virtual; um ciclo de vida por requisição, liberação O(1) via `request_arena_destroy`.
- **`Chat_Context`** (`src/engine/context.odin`) — `Message`/`Message_Score`/`Term_Stats` em 3 arrays dinâmicos paralelos contíguos dentro da arena; strings zero-copy.
- **`Tokenizer`** (`src/engine/tokenizer.odin`) — BPE byte-level greedy longest-match sobre trie de arrays planos com tabelas diretas nos dois primeiros níveis. Ranks estilo tiktoken (`data/vocab.bpe`, `cl100k_base`). Fallback determinístico: byte sem match vira token de id = valor do byte.

### Fase 2 — Relevância & Janela Deslizante
- **`Term_Stats`** (`src/engine/relevance.odin`) — histograma TF por mensagem (ids únicos ordenados + contagens paralelas), computado uma única vez na entrada.
- **`rank_messages`** — BM25 sobre ids de token (`k1=1.2`, `b=0.75`, IDF de Robertson), normalizado pelo máximo do conjunto, combinado com decaimento exponencial de recência: `final = (1-α)·BM25_norm + α·e^(-λ·Δt)` (`α=0.35`, `λ=0.15`). Soma ponderada (não produto) para não zerar mensagens antigas com definições cruciais.
- **`window_enforce`** (`src/engine/window.odin`) — poda as mensagens de menor score final até `total_tokens <= budget`. Âncoras nunca podadas: `messages[0]` se `role == "system"` e a última mensagem. Compactação in-place preservando ordem cronológica.

### Fase 3 — Compactação de Sintaxe (TOON)
- **Serializers** (`src/engine/serialize.odin`) — `serialize_toon` (escolhido), `serialize_tron` e `serialize_json` (baseline) escrevem em `strings.Builder` preso à arena da requisição. Escape mínimo compartilhado (`write_escaped`): aspas só quando o valor contém vírgula, aspas, backslash ou caractere de controle.

### Fase 4 — Transporte HTTP/HTTPS & Streaming SSE
- **`http_post_stream`** (`src/engine/http.odin`) — transporte HTTP/1.1 com streaming por callback. `http://` via `core:net` puro (Ollama, vLLM) com de-chunking incremental zero-copy; `https://` delega ao transporte TLS.
- **Transporte TLS** (`src/engine/http_curl.odin`) — FFI direto com a `libcurl` do sistema (`foreign import "system:curl"`, bindings privados mínimos; evita `vendor:curl` que assume mbedTLS no Linux). Única exceção à regra "apenas `core:*`".
- **`SSE_Parser`** (`src/engine/sse.odin`) — parser SSE zero-copy: eventos completos são slices do chunk de rede; apenas o tail parcial entre chunks vai para o carry (arena). Extração especializada de `"content"` com unescape inline (`\uXXXX` e surrogate pairs).
- **`stream_turn`** (`src/engine/stream.odin`) — serializa o contexto em TOON no envelope chat-completions, faz passthrough dos deltas via callback e, no `[DONE]`, executa `push_message` sobre o texto acumulado.

### Fase 5 — Proxy Drop-in & REPL
- **Servidor Proxy Drop-in** (`src/engine/server.odin`) — daemon HTTP/1.1 compatível com OpenAI (`/v1/chat/completions`, `/health`, CORS) com streaming passthrough chunked zero-copy e telemetria nos headers `X-Tokens-*`.
- **CLI & REPL** (`main.odin`) — binário standalone `context-engine` com `serve` e `chat`.

### Fase 6 — Contexto Agêntico (ReAct Loops)
- **Metadados & Preservação de Tools** (`src/engine/context.odin`, `server.odin`) — suporte nativo a `role: "tool"`, `tool_call_id`, `name`, `tool_calls` e extração zero-copy do array raiz `tools: [...]` (`extract_json_field_raw`).
- **Poda Atômica em Pares (`atomic_tool_pairing`)** (`src/engine/window.odin`) — agrupa chamadas `assistant.tool_calls` às suas respostas `role: "tool"`, eliminando erros HTTP 400 por IDs órfãos.
- **Truncamento Head/Tail** (`truncate_tool_output`), **Decaimento Acelerado para Tools** (`tool_lambda = 0.35`), **TOON Agêntico Híbrido** (`tools_history[K]{id,name,output}` + últimos turnos nativos) e cross-compilação validada para `linux_arm64`.

### Fase 7 — Compressão Determinística de Tools (RTK-inspired), Tee & Analytics
- **Compressor Determinístico** (`src/engine/filter.odin`) — 4 estratégias sem regex/deps na `Request_Arena`:
  1. *Noise Stripping*: strip ANSI (CSI/OSC) e sobrescritas `\r` de progress bars (fast-path zero-copy).
  2. *Command/Content-Aware Filtering*: minificação lossless de JSON, limpeza de `git status`/`git diff`, filtragem de test runners preservando erros (±2 linhas) e sumários.
  3. *Line Deduplication*: colapsa linhas repetidas consecutivas (com normalização de timestamp) e de alta frequência em logs intercalados (`[xN]`).
  4. *Smart Error-Preserving Truncation* (`window.odin`): preserva erros críticos do trecho intermediário junto com head e tail.
  5. *Verbose Safeguard*: respeita `--nocapture`, `--verbose`, `-vv`, `--raw` e `--no-filter`.
- **Tee Recovery** (`src/engine/tee.odin`) — com `-tee-dir`, salva o bruto integral em disco (deduplicado por FNV-1a) e anexa `[full output saved: ...]`.
- **Telemetria Persistente** (`src/engine/telemetry.odin`) — log append-only TSV (sem SQLite), `GET /stats`, headers `X-Tokens-Filtered` e `X-Context-Engine-Us`, e CLI `filter`/`gain`.

### Fase 8 — Redução de Perda de Contexto, Filtros `code`/`infra`/`linter` & `init`
- **Tokenizer & BM25** (`tokenizer.odin`, `relevance.odin`, `window.odin`):
  - Fix em `match_token`: preserva `best_id` do nível 1 antes de saltar para `root2_next` quando prefixos de 2 bytes são não-terminais (`NO_TOKEN`).
  - Truncamento UTF-8 safe (`snap_utf8_start`/`snap_utf8_end`).
  - Índice lexical normalizado paralelo em `Term_Stats` (case/acento-folded, split `camelCase`/`snake_case`/`kebab-case`, stem de 6 bytes, expansão bilíngue PT↔EN na query — resolve NIaH T2) + `entity_salience`/`entity_boost` para fatos críticos estruturados.
- **Filtros `code`, `infra` e `linter`** (`filter.odin`): assinaturas/tipos preservados com corpos omitidos (Odin, Rust, Go, TS/JS, Python), limpeza de `docker`/`kubectl`/`terraform` e agrupamento de warnings repetidos.
- **Gerador de Hooks (`init`)** (`src/engine/hooks.odin`): suporte inicial a Claude Code (`PreToolUse`), Hermes e Shell.

### Fase 9 — Cache Incremental, `run` & `discover`
- **`Message_Cache`** (`src/engine/cache.odin`) — tabela plana power-of-two de capacidade limitada (default 2048 slots, fingerprint 128-bit + len) memorizando `token_count` e `Term_Stats` entre turnos HTTP; expõe `X-Context-Cache-Hits` e métricas em `GET /stats`.
- **`run`** (`main.odin`) — executa comandos via `core:os.process_exec`, filtra stdout+stderr e preserva exatamente o exit code.
- **`discover`** (`src/engine/discover.odin`) — audita `.zsh_history`/`.bash_history` e transcrições JSONL medindo adoção e economia recuperável.

### Fase 10 — Concorrência, `/v1/models`, Regras Declarativas & Ecossistema
- **Proxy Multi-Thread Concorrente** (`server.odin`, `cache.odin`, `telemetry.odin`) — `thread.run_with_poly_data2` com `sync.Mutex` protegendo `Message_Cache` e `Telemetry_Store` (desabilitável via `-single-thread`).
- **`GET /v1/models` (`/models`)** — anuncia `context_length: 128000` para compatibilidade com o probing do Hermes Agent (≥ 64k), pi.dev e OpenClaw.
- **Regras Declarativas** (`src/engine/rules.odin`) — arquivo INI/TOML leve (`-rules` / `CE_RULES_FILE`) com `match_cmd`, `drop_contains`, `drop_prefix`, `keep_contains`, `max_lines`.
- **Integrações Nativas** (`hooks.odin`): `-target hermes`, `-target pi` (`pidotdev`: `models.json` + extensão `tool:call`) e `-target openclaw` (`openclaw.json` + plugin `before_tool_call`).

### Fase 11 — Retrabalho de Performance do Tokenizer & Indexação
- **Trie SoA** (`tokenizer.odin`) — `edge_bytes: []u8` (1 byte/aresta) + `edge_children: []u32`, `root_token: [256]i32` em L1, `ROOT2_LEAF_FLAG` empacotado em `root2_next`, scan linear para `<= 16` arestas com single-load de `Trie_Node` e pré-alocação direta no `encode`.
- **Histograma L1 & Extrator Lexical Online** (`relevance.odin`) — `build_sorted_histogram_u32` (tabela hash L1 na pilha para `n <= 1024` + insertion sort `<= 48` únicos + radix sort adaptativo 2–3 passes para `cl100k_base`) e `extract_lexical_hashes_into` (FNV-1a + stem 6B em registradores escrevendo direto em pilha até 3 KB).

### Fase 12 — Prompt Caching Estável, `Tool_Filter_Cache` & Avaliação de Retenção
- **Framing de Prefixo Imutável (`Prefix_Cache`)** (`src/engine/prefix_cache.odin`, `server.odin`) —
  mantém mensagens nativas byte-a-byte idênticas abaixo do orçamento (~100% KV cache hit) e, ao estourar o budget, compacta o histórico antigo em **lote com histerese** (`-compact-ratio 0.60`) num bloco TOON congelado (`[Context Engine Checkpoint]`) reutilizado byte-a-byte nos turnos seguintes. Expõe `X-Prefix-Stable-Tokens`, `X-Prefix-Stable-Percent`, `X-Prefix-Checkpoint` e métricas em `GET /stats` / `gain`.
- **`Tool_Filter_Cache`** (`src/engine/cache.odin`) — cache limitado thread-safe para `(raw_tokens, filtered_content)` de mensagens `role: "tool"`, eliminando re-filtragem entre turnos ReAct e garantindo determinismo byte-a-byte do prefixo.
- **Avaliação de Retenção × Corte & Simulador FinOps KV Cache** (`src/engine/eval.odin`, `bench/bench.odin`) — suíte determinística de 12 tarefas de engenharia + comparativo de custo efetivo com KV Prompt Caching ligado (Anthropic 0,1× read / 1,25× write e OpenAI 0,5× read).

---

## Decisão TOON vs. TRON (medida no payload real)

Tokens exatos via BPE do engine, 16 mensagens por ciclo:

| Carga | JSON | TOON | TRON |
|---|---|---|---|
| 16 × 2 KB (conteúdo longo) | 8.836 tok | 8.792 tok (**+0,5%**) | 8.810 tok (+0,3%) |
| 16 × 64 B (chat curto) | 372 tok | 328 tok (**+11,8%**) | 346 tok (+7,0%) |
| Overhead sintático (bytes) | ref | **−60,7%** | −48,7% |

O **TOON** reduz **~61% do peso sintático** (meta: ≥ 40% ✅) e vence o TRON nas duas cargas. Serialização: 1,7–29 µs por ciclo (meta `< 50 µs` ✅).

---

## Baselines de Benchmark

Medido em x86_64 (CachyOS, Odin `dev-2026-10`, `-o:speed`), 1000 iterações, ciclo completo (arena + encode BPE + índice lexical + TF + BM25 + window):

| Cenário | Carga/ciclo | p50 | p99 | Throughput | Meta |
|---|---|---|---|---|---|
| Típico (cold, índice duplo BPE + lexical) | 16 msgs (~32 KB) | **~0,38 ms** | **~0,51 ms** | **~86 MB/s** | `< 1 ms` ✅ |
| Pesado sem cache (cold, pior caso) | 100 msgs (~200 KB) | ~2,12 ms | ~2,16 ms | ~96 MB/s | — |
| **Pesado incremental (`Message_Cache`, 99% hit)** | 100 msgs (~200 KB) | **~0,45 ms** | **~0,55 ms** | — | `< 1 ms` ✅ |

### Evolução do Tokenizador & TF (cenário pesado 200 KB)
- Fase 1 (mapa de hashes): `236 ms` → trie plana: `2,1 ms` → tabelas diretas 2 níveis (`1,6 ms` só BPE)
- Fase 8 (+ índice lexical normalizado + `entity_salience`): `4,37 ms` (ciclo completo)
- Fase 11 (trie SoA + `ROOT2_LEAF_FLAG` + `root_token` L1 + histograma L1 + radix adaptativo + extrator lexical online): **`2,12 ms` cold** (2× mais rápido) e **`0,45 ms` incremental** com `Message_Cache` (9,5× mais rápido).

### Streaming & Atualização Incremental (Fase 4 + retrabalho Fase 11)

| Métrica | Medido | Meta |
|---|---|---|
| Parser SSE (stream 268 KB em chunks de 4 KB) | p50 ~413 µs (~666 MB/s) | não ser gargalo de rede ✅ |
| **Atualização incremental pós-`[DONE]` (resposta 2 KB)** | **p50 ~17,0 µs** / p99 ~21,1 µs | **`< 20 µs` ✅** |
| Overhead de TTFT (pipeline − socket cru, loopback) | ~3,0 µs | `< 100 µs` ✅ |

### Filtros Determinísticos (Fases 7–8)

| Métrica | Medido |
|---|---|
| Log de teste 18 KB (ANSI + compiling + 250 passing + 40 warns + 1 falha) | **7.319 → 77 tokens (−98,9%)**, **18.542 → 266 B**, **p50 ~77 µs** / **p99 ~85 µs** |
| Filtro de código (`src/engine/server.odin`, 27 KB) | **7.781 → 1.451 tokens (−81,4%)**, **27.871 → 5.716 B**, **p50 ~113 µs** |

### Avaliação de Retenção × Corte de Tokens & FinOps com KV Prompt Caching (Fase 12)

**1. Suíte determinística de 12 tarefas (BPE `cl100k_base`):**
- **Taxa de retenção do sinal crítico:** **12/12 tarefas (100,0%)** (`cargo test`, `pytest`, `git diff`, `git status`, `terraform plan`, `kubectl OOMKilled`, `clippy`, assinaturas de código, truncamento inteligente com `FATAL` intermediário, NIaH T1, NIaH T2 PT↔EN e checkpoint ReAct sem órfãos).
- **Redução agregada de tokens:** **18.039 → 1.651 tokens (−90,8%)**.

**2. Comparativo FinOps com KV Prompt Caching LIGADO (30 turnos ReAct, `budget = 4096`):**
*(Anthropic: $3,00/M base, 1,25× cache write, 0,10× cache read | OpenAI: $2,50/M base, 0,50× cache read)*

| Estratégia | Tokens Enviados | KV Read % | Pico/Turno | Anthropic ($) | OpenAI ($) |
|---|---:|---:|---:|---:|---:|
| 1. Sem Proxy (Raw + KV Cache ON) | 447.255 | 93,6% | 28.843 | $0,2337 (base) | $0,5951 |
| 2. Proxy Clássico (TOON reescrito todo turno) | 87.187 | **0,0%** | 4.502 | $0,2616 (**+11,9%**) | $0,2180 |
| 3. Hook/CLI Filter + KV Cache ON | 85.020 | 93,6% | 5.473 | **$0,0444 (−81,0%)** | $0,1131 |
| **4. Fase 12 Cache-Friendly + Filter** | **72.292** | **89,1%** | **4.017** | **$0,0489 (−79,1%)** | **$0,1002 (−83,2%)** |

Leitura chave: reescrever o prefixo em TOON a cada turno (linha 2) quebra o KV cache (0% read) e pode custar **+11,9% mais caro** que o raw com cache na Anthropic. O modo **Cache-Friendly da Fase 12** (linha 4) recupera **89,1% de KV cache read**, derruba o custo na Anthropic em **−79,1%** (5,3× mais barato que o proxy clássico) e mantém o pico por turno estritamente dentro do budget (`4.017 ≤ 4096` vs. `28.843` raw).

**3. Eval ponta a ponta ao vivo com LLM real (`MiniMax-M3`, `scripts/eval_e2e.py`):**
Executado contra `https://api.minimax.io/v1/chat/completions` (`temperature=0`, `stream=true` + `stream_options={"include_usage":true}`), medindo `prompt_tokens` e `prompt_tokens_details.cached_tokens` diretamente da API upstream (`budget=3000`, `max-tool-tokens=900`):

*Bloco A — Precisão `pass@1` em 8 tarefas de engenharia com ruído pesado (`cargo test`, `pytest`, `git diff`, `kubectl OOMKilled`, `terraform plan`, `FATAL` intermediário em log, `clippy E0382`, assinatura Go):*

| Modo | Pass@1 | Prompt Tokens (API) | Redução | TTFT Médio |
|---|---:|---:|---:|---:|
| `raw` (direto upstream) | **8/8 (100%)** | 35.006 | ref | 1.114 ms |
| `classic` (`-no-cache-friendly`) | **8/8 (100%)** | 9.392 | −73,2% | 958 ms |
| **`cache_friendly` (Fase 12)** | **8/8 (100%)** | **9.269** | **−73,5%** | **793 ms** |

*Bloco B — Sessão ReAct de 10 turnos (KV Prompt Caching real da API + recall multi-hop PT↔EN combinando Turno 1 + Turno 4 + Turno 9):*

| Modo | Multi-Hop | Prompt Tokens | KV Cached (API) | KV Hit % | Pico/Turno | TTFT Médio | Custo Efetivo* |
|---|---:|---:|---:|---:|---:|---:|---:|
| `raw` (direto upstream) | **5/5 (100%)** | 227.262 | 184.704 | 81,3% | 42.236 | 1.235 ms | 61.028 (ref) |
| `classic` (`-no-cache-friendly`) | **5/5 (100%)** | 29.560 | 2.828 | **9,6%** | 3.597 | 878 ms | 27.015 (−55,7%) |
| **`cache_friendly` (Fase 12)** | **5/5 (100%)** | **27.142** | **18.366** | **67,7%** | **3.404** | **959 ms** | **10.613 (−82,6%)** |

*\* Custo efetivo equivalente em tokens de entrada = `(prompt_tokens − cached_tokens) + 0,10 × cached_tokens` (tier de leitura KV `0,1×`). Em turnos com reuso de checkpoint congelado (Turnos 7, 9 e 10), o KV Hit real reportado pela API do MiniMax atingiu **89,6% → 91,9% → 96,1%** mantendo **5/5 (100%)** no recall multi-hop.*

---

## Layout do Código

```text
main.odin                 entrypoint CLI (serve, chat, run, filter, gain, discover, init)
src/engine/               package engine:
  memory.odin             Request_Arena (virtual growing arena)
  context.odin            Chat_Context, Message, Tool_Call
  tokenizer.odin          BPE cl100k_base (trie SoA + tabelas diretas L1/L2)
  relevance.odin          Term_Stats, índice lexical normalizado, BM25, radix sort
  window.odin             sliding window, atomic_tool_pairing, truncate_tool_output
  serialize.odin          TOON, TOON agêntico, TRON, JSON baseline
  sse.odin                parser SSE zero-copy
  http.odin               cliente HTTP/1.1 streaming (core:net)
  http_curl.odin          transporte HTTPS/TLS via FFI direto com libcurl
  stream.odin             orquestração de turno com streaming
  server.odin             proxy HTTP OpenAI-compatible multi-thread
  filter.odin             compressor determinístico (ANSI/CR, JSON, git, test, code, infra, linter)
  rules.odin              regras declarativas externas (INI/TOML leve)
  tee.odin                recovery em disco (lazy-load)
  telemetry.odin          métricas persistentes TSV e /stats
  cache.odin              Message_Cache e Tool_Filter_Cache thread-safe
  prefix_cache.odin       Prefix_Cache (checkpoints TOON congelados em lote c/ histerese)
  eval.odin               eval determinístico de 12 tarefas + simulador FinOps KV Cache
  discover.odin           auditoria de shell history e transcrições JSONL
  hooks.odin              geradores/instaladores (Claude Code, Hermes, pi.dev, OpenClaw, Shell)
  *_test.odin             suíte de 85 testes automatizados (core:testing)
bench/                    benchmark do pipeline completo
scripts/eval_e2e.py       eval ponta a ponta ao vivo (raw vs classic vs cache_friendly)
data/                     vocab.bpe (cl100k_base), test_vocab.bpe (fixture)
docs/                     ARCHITECTURE.md, ROADMAP.md, reportes técnicos, planos por fase
```
