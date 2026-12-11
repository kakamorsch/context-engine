# Context Engine

Harness de ultra-performance para gerenciamento de contexto de LLMs, escrito em Odin
com Data-Oriented Design. Intercepta, avalia, compacta e estrutura o fluxo de dados
enviado a LLMs, reduzindo latência e custo de tokens.

## Status: Fases 1–11 implementadas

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

## Componentes

**Fase 1**
- **`Request_Arena`** (`src/engine/memory.odin`) — arena growing sobre memória
  virtual; um ciclo de vida por requisição, liberação O(1) via `request_arena_destroy`.
- **`Chat_Context`** (`src/engine/context.odin`) — `Message`/`Message_Score` em
  arrays dinâmicos contíguos dentro da arena; strings zero-copy.
- **`Tokenizer`** (`src/engine/tokenizer.odin`) — BPE byte-level greedy
  longest-match sobre trie de arrays planos com tabelas diretas nos dois
  primeiros níveis. Ranks estilo tiktoken (`data/vocab.bpe`, cl100k_base).
  Fallback determinístico: byte sem match vira token de id = valor do byte.

**Fase 2**
- **`Term_Stats`** (`src/engine/relevance.odin`) — histograma TF por mensagem
  (ids únicos ordenados + contagens paralelas), computado uma única vez na
  entrada via radix sort LSD local (`slice.sort` usa smoothsort com chamada
  indireta por comparação — ~2x mais lento para u32 neste volume).
- **`rank_messages`** — BM25 sobre ids de token (k1=1.2, b=0.75, IDF de
  Robertson), normalizado pelo máximo do conjunto, combinado com decaimento
  exponencial de recência: `final = (1-α)·BM25_norm + α·e^(-λ·Δt)`,
  α=0.35, λ=0.15. Soma ponderada (não produto) para não zerar mensagens
  antigas com definições cruciais.
- **`window_enforce`** (`src/engine/window.odin`) — poda as mensagens de menor
  score final até `total_tokens <= budget`. Âncoras nunca podadas:
  `messages[0]` se `role == "system"` e a última mensagem. Compactação
  in-place preservando ordem cronológica.

**Fase 3**
- **Serializers** (`src/engine/serialize.odin`) — `serialize_toon` (escolhido),
  `serialize_tron` e `serialize_json` (baseline) escrevem num
  `strings.Builder` preso à arena da requisição (zero heap fora da arena).
  Escape mínimo compartilhado (`write_escaped`): aspas só quando o valor tem
  vírgula, aspas, backslash ou caractere de controle.

**Fase 4**
- **`http_post_stream`** (`src/engine/http.odin`) — transporte HTTP/1.1 com
  streaming por callback. Roteamento por esquema: `http://` via `core:net`
  puro (endpoints locais: Ollama, vLLM), com de-chunking incremental
  zero-copy sobre buffer único compactado na arena; `https://` delega ao
  transporte TLS.
- **Transporte TLS** (`src/engine/http_curl.odin`) — FFI direto com a libcurl
  do sistema (bindings privados mínimos; `vendor:curl` assume libcurl linkada
  contra mbedTLS no Linux, ausente em builds OpenSSL). Keep-alive/HTTP/2 e
  DNS assíncrono ficam por conta da libcurl. Única exceção à regra
  "apenas `core:*`".
- **`SSE_Parser`** (`src/engine/sse.odin`) — parser SSE zero-copy: eventos
  completos são processados como slices do chunk de rede; só o tail parcial
  entre chunks vai para o carry (arena). Extração especializada de
  `"content"` (sem parser JSON genérico por delta) com unescape inline,
  incluindo `\uXXXX` e surrogate pairs. UTF-8 partido entre chunks é seguro
  (delimitadores são ASCII). `[DONE]` sinaliza fim de stream.
- **`stream_turn`** (`src/engine/stream.odin`) — orquestra o turno: serializa
  o contexto em TOON dentro do envelope JSON chat-completions, faz passthrough
  dos deltas via callback (TTFT mínimo) enquanto acumula o texto bruto na
  arena e, no fim do stream, chama `push_message` — uma passagem de BPE +
  `Term_Stats`, deixando o contexto pronto para o próximo turno.

**Fase 5**
- **Servidor Proxy Drop-in** (`src/engine/server.odin`) — daemon HTTP/1.1
  compatível com OpenAI escutando na porta `:8080` (rota `/v1/chat/completions`
  e health check em `/health`). Intercepta a requisição, tokeniza e ranqueia por
  BM25 na arena por requisição, poda excedentes com `window_enforce`, compacta
  para TOON e despacha ao upstream (`UPSTREAM_URL`) com streaming passthrough
  chunked zero-copy. Informa economia nos headers `X-Tokens-*`.
- **CLI & REPL Interativo** (`main.odin`) — binário standalone `context-engine`
  com os comandos `serve` (daemon proxy) e `chat` (REPL com terminal interativo
  para testes rápidos, métricas de tokens em tempo real e comandos `/context`,
  `/stats`, `/clear`, `/exit`).

**Fase 6**
- **Ingestão Agêntica & Preservação de Tools** (`src/engine/context.odin`, `server.odin`) —
  suporte nativo a mensagens `role: "tool"`, `tool_call_id`, `name` e blocos de `tool_calls`.
  Extração zero-copy de alta fidelidade do array raiz `tools: [...]` do payload JSON
  bruto para preservar schemas de ferramentas upstream sem corrupção ou re-ordenação.
- **Poda Atômica em Pares (`atomic_tool_pairing`)** (`src/engine/window.odin`) —
  agrupa chamadas de ferramentas de `assistant` aos seus respectivos resultados `tool`.
  Se o orçamento for excedido, o par é podado conjuntamente (ou ancorado conjuntamente
  se fizer parte do turno ativo), eliminando por completo erros 400 por chamadas órfãs.
- **Truncamento Head/Tail de Saídas de Ferramentas** (`src/engine/window.odin`) —
  procedimento `truncate_tool_output` que mantém início e final de respostas gigantes
  (logs, dumps, JSONs brutos) com marcador central indicativo, evitando contexto inflado.
- **Decaimento Temporal Acelerado para Ferramentas** (`src/engine/relevance.odin`) —
  parâmetro `tool_lambda` (padrão 0.35) em `rank_messages` aplicando decaimento
  exponencial acelerado a saídas intermediárias de ferramentas antigas, favorecendo
  o raciocínio atual do agente.
- **Serialização TOON Agêntica & Modo Híbrido** (`src/engine/serialize.odin`, `server.odin`) —
  `serialize_toon_agent` separa o histórico conversacional da tabela `tools_history[K]{id,name,output}`.
  No proxy, turnos passados usam TOON compacto enquanto os últimos 2 turnos mantêm JSON nativo
  com chamadas de função explícitas.
- **Perfil Hermes Agent (`-mode agent`) & Target ARM64** (`main.odin`) —
  suporte ao perfil agêntico via CLI (`-mode agent`, `-max-tool-tokens`, `-tool-decay`) ou variáveis
  de ambiente (`CE_MODE=agent`), com compilação testada e compatível com `linux_arm64`.

**Fase 7**
- **Compressor Determinístico de Saídas de Ferramentas** (`src/engine/filter.odin`) —
  estratégias determinísticas inspiradas no RTK (Rust Token Killer), implementadas
  em DOD puro dentro da `Request_Arena` (zero regex, zero deps):
  1. *Noise Stripping*: remove sequências ANSI (CSI/OSC) e sobrescritas `\r` de progress bars (fast-path zero-copy quando limpo);
  2. *Domain/Command-Aware Filtering*: detecta automaticamente (ou via `tool_calls` do turno anterior / `-cmd`) minificação lossless de JSON, limpeza de dicas/contexto de `git status`/`git diff` e filtragem de logs de teste/build preservando falhas (±2 linhas de contexto) e sumários;
  3. *Line Deduplication*: colapsa linhas repetidas consecutivas (com normalização de timestamp) e de alta frequência em logs intercalados (`[xN]`), além de linhas em branco/separadores decorativos;
  4. *Smart Signal-Preserving Truncation* (`src/engine/window.odin`): ao truncar outputs acima do limite, preserva linhas de erro críticas do trecho intermediário junto com head e tail;
  5. *Verbose Safeguard*: respeita flags explícitas (`--nocapture`, `--verbose`, `-vv`, `--raw`).
- **Failure Recovery / Tee Spillover** (`src/engine/tee.odin`) —
  com `-tee-dir` (ou `CE_TEE_DIR`), salva o output bruto integral em disco (deduplicado por hash FNV-1a) e anexa um ponteiro de 1 linha (`[full output saved: ...]`) para lazy-load sob demanda pelo agente.
- **Telemetria Persistente & Analytics (`gain` / `GET /stats`)** (`src/engine/telemetry.odin`, `server.odin`, `main.odin`) —
  log append-only TSV sem dependências externas (sem SQLite), headers `X-Tokens-Filtered` e `X-Context-Engine-Us`, endpoint `GET /stats` no proxy e subcomando CLI `context-engine gain` (`-daily`, `-history`, `-cost-per-m`).
- **CLI Pipe Filter (`context-engine filter`)** (`main.odin`) —
  permite usar o mesmo motor como filtro CLI/hook estilo RTK (`cargo test 2>&1 | ./context-engine filter -cmd "cargo test" -stats`) com execução na casa de dezenas de microssegundos.

**Fase 8**
- **Redução de Perda de Contexto no Tokenizer & BM25** (`src/engine/tokenizer.odin`, `relevance.odin`, `window.odin`) —
  - Correção em `match_token` quando um prefixo de 2 bytes existe em `root2_next` como nó não-terminal (`NO_TOKEN`): preserva `best_id`/`best_len` do nível 1 em vez de cair para o valor ASCII bruto (que colidia com ranks reais do vocabulário `cl100k_base`).
  - Truncamento seguro para UTF-8 (`snap_utf8_start`/`snap_utf8_end` em `window.odin`): nunca fatia caracteres acentuados ou multi-byte no meio.
  - Índice lexical normalizado paralelo em `Term_Stats` (`norm_ids`/`norm_counts` + `entity_salience`), imune a prefixo de espaço BPE (`" database"` vs `"DATABASE"`), maiúsculas/minúsculas, acentos UTF-8, `camelCase`/`snake_case`/`kebab-case`, com stem de 6 bytes e expansão bilíngue PT↔EN na query (fecha o gap T2 do benchmark NIaH).
  - `entity_salience` + `entity_boost`: promove declarações críticas estruturadas (`UPPER_SNAKE_CASE = ...`, endereços IPv4) sobre logs genéricos.
- **Filtros `code`, `infra` e `linter`** (`src/engine/filter.odin`) —
  - `code` (`filter_code_signatures`): extrai assinaturas, imports e definições de tipos (`struct`/`enum`/`interface`/`trait`) omitindo corpos de funções (Odin, Rust, Go, TS/JS, Python), equivalente ao `rtk read -l aggressive`.
  - `infra` (`filter_infra_output`): limpa ruído de `docker build`/`pull`, `terraform plan`/`apply` e eventos `Normal` do `kubectl`.
  - `linter` (`filter_linter_output`): preserva 100% dos erros e agrupa warnings idênticos (`[+N more identical warnings]`).
- **Auto-configuração de Hooks (`context-engine init`)** (`src/engine/hooks.odin`, `main.odin`) —
  gera e instala scripts `PreToolUse` para Claude Code (`-target claude -g`), guia/env para Hermes Agent (`-target hermes`) e funções bash/zsh (`-target shell`: `ce-run`, `ce-read`, `ce-gain`).

**Fase 9**
- **Cache Incremental de Tokenização (`Message_Cache`)** (`src/engine/cache.odin`, `server.odin`) —
  tabela plana power-of-two de capacidade limitada (padrão 2048 slots, configurável via `-cache-size` / `CE_CACHE_SIZE`), indexada por fingerprint de 128 bits + comprimento. Memoriza `token_count` e `Term_Stats` (BPE + índice lexical + `entity_salience`) entre turnos HTTP consecutivos — derruba o cenário pesado (100 msgs / 200KB) de **~4,35 ms** para **p50 ~0,48 ms / p99 ~0,54 ms (< 1 ms ✅)**, reportando `X-Context-Cache-Hits` nos headers e `cache_hits`/`cache_misses`/`cache_evictions` em `GET /stats`.
- **Execução Direta Wrapper (`context-engine run`)** (`main.odin`) —
  executa comandos diretamente (`./context-engine run cargo test`, `./context-engine run git status`), captura stdout+stderr via `core:os.process_exec`, aplica o compressor determinístico (+ tee opcional em erro) e **preserva exatamente o exit code** do processo filho (equivalente a `rtk <cmd>`).
- **Descoberta de Economia Perdida (`context-engine discover`)** (`src/engine/discover.odin`, `main.odin`) —
  audita históricos de shell (`.zsh_history`/`.bash_history`) e transcrições JSONL de sessões de agentes (`~/.claude/projects` ou `-path <dir|file>`), calculando taxa de adoção, categorias de maior desperdício e economia recuperável em tokens e USD (equivalente a `rtk discover`).

**Fase 10**
- **Proxy Multi-Thread Concorrente & `/v1/models`** (`src/engine/server.odin`, `cache.odin`, `telemetry.odin`) —
  atendimento concorrente por conexão (`core:thread.run_with_poly_data2`) com `sync.Mutex` protegendo `Message_Cache` e `Telemetry_Store`, eliminando bloqueio *head-of-line* durante streams SSE longos quando múltiplos agentes operam em paralelo. Novo endpoint `GET /v1/models` (e alias `/models`) anunciando `context_length: 128000` (compatível com o probe de ≥ 64k do Hermes Agent, pi.dev e OpenClaw).
- **Regras Declarativas Customizáveis** (`src/engine/rules.odin`) —
  arquivo externo estilo INI/TOML (`-rules <path>` / `CE_RULES_FILE`, zero dependências) suportando `match_cmd`, `drop_contains`, `drop_prefix`, `keep_contains` e `max_lines` — aplicável em `serve`, `filter` e `run`.
- **Integrações Nativas: Hermes, pi.dev (`pidotdev`) e OpenClaw** (`src/engine/hooks.odin`, `main.odin`) —
  `context-engine init -target <hermes|pi|pidotdev|openclaw|claude|shell> [-g]` gera tanto as configurações de provider proxy OpenAI-compatible (`~/.hermes/config.yaml`, `~/.pi/agent/models.json`, `~/.openclaw/openclaw.json`) quanto as extensões/hooks TypeScript nativos (`tool:call` no pi.dev e `before_tool_call` no OpenClaw).

**Fase 11**
- **Retrabalho do Tokenizer & Pipeline de Indexação** (`src/engine/tokenizer.odin`, `relevance.odin`) —
  - Arestas da trie convertidas para SoA (`edge_bytes: []u8` compacto de 1 byte/aresta + `edge_children: []u32`), `root_token: [256]i32` residente em L1, flag de folha `ROOT2_LEAF_FLAG` empacotada diretamente em `root2_next` (retorno O(1) para tokens folha de 2 bytes sem tocar em `nodes`), varredura linear para nós com `<= 16` arestas e pré-alocação direta no `encode`.
  - Histograma TF (`build_sorted_histogram_u32`): deduplicação em tabela hash L1 na pilha antes de ordenar + insertion sort (`<= 48` únicos) / radix sort LSD adaptativo (2 ou 3 passes para IDs `cl100k_base` de 17 bits, eliminando o 4º passe ocioso).
  - Extrator lexical online (`extract_lexical_hashes_into`): hash FNV-1a e stem de 6 bytes computados em registradores em passagem única sobre buffer na pilha (zero buffer de palavra e zero alocação intermediária até 3 KB).
  - Resultado: atualização incremental pós-`[DONE]` (2 KB) cai de **~36,9 µs** (e 26 µs na Fase 4 original) para **p50 ~17,0 µs** (**meta `< 20 µs` atingida ✅**), e o ciclo típico (32 KB) cai para **p50 ~0,38 ms (86 MB/s)**.


## Decisão TOON vs TRON (medida no payload real)

Tokens exatos via BPE do engine, 16 mensagens por ciclo:

| Carga | JSON | TOON | TRON |
|---|---|---|---|
| 16 × 2KB (conteúdo longo) | 8836 tok | 8792 tok (**+0,5%**) | 8810 tok (+0,3%) |
| 16 × 64B (chat curto) | 372 tok | 328 tok (**+11,8%**) | 346 tok (+7,0%) |
| Overhead sintático (bytes) | ref | **−60,7%** | −48,7% |

Conclusão: o TOON reduz **~61% do peso sintático** (meta do documento: ≥40% ✅)
e vence o TRON nas duas cargas. Em conteúdo longo a redução total é pequena
porque o conteúdo domina o payload — o ganho real do formato aparece em turnos
curtos de chat. Serialização: 1,5–23µs por ciclo (meta < 50µs ✅).

## Uso

### Compilação do executável

```sh
odin build . -out:context-engine -o:speed
```

### Iniciar o Servidor Proxy Drop-in (OpenAI-compatible)

```sh
./context-engine serve -port 8080 -upstream http://localhost:11434/v1/chat/completions -budget 4096
```

Requisição de exemplo via cURL com streaming SSE:

```sh
curl -N http://localhost:8080/v1/chat/completions \
  -H "Content-Type: application/json" \
  -d '{
    "model": "llama3",
    "stream": true,
    "messages": [
      {"role": "system", "content": "Você é um assistente conciso."},
      {"role": "user", "content": "Explique computação quântica em duas frases."}
    ]
  }'
```

### Modo Agêntico (Hermes Agent / Loops ReAct)

Para rodar com suporte a loop de ferramentas autônomo (evitando explosão de contexto por saídas de ferramentas, garantindo integridade de pares atômicos `tool_calls` <-> `tool` e preservando schemas raiz de `tools`):

```sh
# Via flags CLI
./context-engine serve -mode agent -port 8080 -upstream http://localhost:11434/v1/chat/completions -budget 8192

# Ou via variáveis de ambiente para containers/deployments
CE_MODE=agent PORT=8080 UPSTREAM_URL=https://api.openai.com/v1/chat/completions OPENAI_API_KEY=sk-... ./context-engine
```

No modo `agent`:
- `max_tool_output_tokens` padrão: 1024 tokens (configurável via `-max-tool-tokens`).
- `tool_recency_decay` padrão: 0.35 (configurável via `-tool-decay`).
- `atomic_tool_pairing` ativado automaticamente: elimina erros 400 da OpenAI/Anthropic/vLLM por chamadas órfãs.
- O histórico antigo é compactado em formato tabular TOON `tools_history[K]{id,name,output}` enquanto os últimos 2 turnos ativos mantêm formato JSON nativo de tool calling.

### Modo CLI Interativo (REPL)

```sh
./context-engine chat -upstream http://localhost:11434/v1/chat/completions -model llama3 -budget 4096
```

### Modo CLI Wrapper (`run`), Filtro (`filter`), Hooks (`init`), Discovery (`discover`) & Analytics (`gain`)

```sh
# Executar um comando diretamente filtrando a saída e preservando o exit code (estilo rtk <cmd>)
./context-engine run -stats -- git status
./context-engine run -stats -tee-dir /tmp/ce-tee -- cargo test

# Filtrar saída de terminal via pipe (ou -file)
cargo test 2>&1 | ./context-engine filter -cmd "cargo test" -stats

# Ler apenas assinaturas e structs de código-fonte (estilo rtk read -l aggressive)
./context-engine filter -kind code -file src/engine/server.odin -cmd src/engine/server.odin -stats

# Auditar histórico de shell / sessões JSONL buscando oportunidades perdidas (estilo rtk discover)
./context-engine discover
./context-engine discover -path ~/.claude/projects

# Gerar/instalar integrações para Claude Code, Hermes, pi.dev (pidotdev), OpenClaw ou Shell
./context-engine init -target hermes -model MiniMax-M3
./context-engine init -target pi -model MiniMax-M3        # ~/.pi/agent/models.json + extensão tool:call
./context-engine init -target openclaw -model MiniMax-M3  # ~/.openclaw/openclaw.json + hook before_tool_call
./context-engine init -target claude -g                   # grava hook PreToolUse em ~/.local/share/context-engine/hooks/
eval "$(./context-engine init -target shell)"

# Regras declarativas customizadas (arquivo INI/TOML leve)
./context-engine serve -mode agent -rules my-rules.conf -model MiniMax-M3

# Dashboard de economia acumulada (quebra: Filtro vs BM25 vs TOON)
./context-engine gain -daily -history -cost-per-m 0.30
```

### Testes e Benchmarks

```sh
odin test src/engine        # 78 testes (core:testing)
odin run bench -o:speed     # benchmark de latência + serialização + streaming + filtros + cache incremental
```

Teste de integração HTTPS real (opcional, pulado por padrão):

```sh
CE_TEST_HTTPS=1 CE_TEST_URL=https://postman-echo.com/post odin test src/engine \
  -define:ODIN_TEST_NAMES=engine.test_https_integracao_real
```

## Baseline de benchmark

Medido em x86_64 (CachyOS, Odin `dev-2026-10`, `-o:speed`), 1000 iterações,
ciclo completo (arena + encode BPE + índice lexical + TF + BM25 + window):

| Cenário | Carga/ciclo | p50 | p99 | Throughput | Meta |
|---|---|---|---|---|---|
| típico (cold, índice duplo BPE + lexical) | 16 msgs (~32KB) | **~0,38 ms** | **~0,51 ms** | **~86 MB/s** | < 1 ms ✅ |
| pesado sem cache (cold, piores casos) | 100 msgs (~200KB) | ~2,12 ms | ~2,16 ms | ~96 MB/s | — |
| **pesado incremental (`Message_Cache`, 99% hit)** | 100 msgs (~200KB) | **~0,45 ms** | **~0,55 ms** | — | < 1 ms ✅ |

Evolução do tokenizador & TF (cenário pesado 200 KB):
- Fase 1 (mapa de hashes): 236 ms → trie plana: 2,1 ms → tabelas diretas 2 níveis (1,6 ms só BPE)
- Fase 8 (+ índice lexical normalizado + entity salience): 4,37 ms (ciclo completo)
- Fase 11 (trie SoA `edge_bytes` + `ROOT2_LEAF_FLAG` + `root_token` L1 + histograma L1 + radix adaptativo + extrator lexical online): **2,12 ms** cold (**2× mais rápido**) e **0,45 ms** incremental com `Message_Cache` (**9,5× mais rápido**).

Baseline da Fase 4 (atualizado após retrabalho da Fase 11, `-o:speed`):

| Métrica | Medido | Meta |
|---|---|---|
| Parser SSE (stream 268KB em chunks de 4KB) | p50 ~413 µs (~666 MB/s) | nunca ser gargalo de rede ✅ |
| **Atualização incremental pós-`[DONE]` (resposta 2KB)** | **p50 ~17,0 µs** / p99 ~21,1 µs | **< 20 µs ✅** |
| Overhead de TTFT (pipeline − socket cru, loopback) | ~3,0 µs | < 100 µs ✅ |

*(Antes da Fase 11, a atualização pós-`[DONE]` custava ~26 µs na Fase 4 e ~36,9 µs após o índice lexical da Fase 8; o retrabalho da Fase 11 trouxe o custo completo — BPE + TF + índice lexical + entity salience — para **p50 17,0 µs**, cumprindo a meta de `< 20 µs`.)*

Baseline dos filtros determinísticos (Fases 7–8, mesma máquina, `-o:speed`):

| Métrica | Medido |
|---|---|
| Filtro determinístico (log de teste 18KB c/ ANSI + compiling + 250 passing + 40 warns + 1 falha) | **7.319 → 77 tokens (−98,9%)**, **18.542 → 266 B**, **p50 ~79 µs** / **p99 ~87 µs** |
| Filtro de código (`src/engine/server.odin`, 24KB) | **7.004 → 1.339 tokens (−80,9%)**, **25.084 → 5.301 B**, **p50 ~106 µs** |

## Layout

```
src/engine/   package engine (memory, context, tokenizer, relevance, window,
              serialize, sse, http, http_curl, stream, server, filter, tee,
              telemetry, hooks, cache, discover, rules + testes)
bench/        benchmark do pipeline (Fases 1–4, 7–9)
data/         vocab.bpe (cl100k_base), test_vocab.bpe (fixture)
docs/         ROADMAP.md, reportes técnicos, benchmarks NIaH e planos por fase
```

## Licença

Distribuído sob a licença **Apache 2.0** — veja [LICENSE](LICENSE) para detalhes.
Copyright 2026 Kaio Vitor Morsch (aka kakamorsch).
