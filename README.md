# Context Engine

Proxy HTTP *drop-in* (OpenAI-compatible) e CLI de ultra-performance em **Odin** para reduzir custo de tokens e latência (TTFT) em agentes autônomos e chats longos de LLMs.

- **−76% a −91% de tokens de entrada** em históricos longos e loops agênticos (ReAct), mantendo coerência e integridade de pares `tool_calls` ↔ `tool` (zero erros HTTP 400).
- **−80% a −98% em saídas verbosas de terminal e código** (logs de testes, `git`, `docker`, `kubectl`, `terraform`, JSON, linters e assinaturas de código).
- **Overhead sub-milissegundo**: ~0,38 ms no ciclo típico (32 KB), ~0,45 ms no cenário pesado incremental (200 KB) e ~17 µs na atualização pós-stream (2 KB).
- **Binário estático único** sem dependências externas além da `libcurl` do sistema (para TLS/HTTPS).

---

## Instalação

Pré-requisitos: [Odin](https://odin-lang.org/) e `libcurl` instalados no sistema.

```sh
git clone https://github.com/kakamorsch/context-engine.git
cd context-engine
odin build . -out:context-engine -o:speed
```

*(O binário resolve automaticamente `data/vocab.bpe` na raiz do projeto ou `~/.local/share/context-engine/vocab.bpe` em instalações globais; também aceita `-vocab <caminho>` ou `VOCAB_PATH`. Para build sem `clang`/`libcurl-dev`, daemon `systemd` e troubleshooting de `agy`/`kimi`, veja [docs/SETUP_TROUBLESHOOTING.md](docs/SETUP_TROUBLESHOOTING.md).)*

---

## Como Usar

### 1. Servidor Proxy HTTP Drop-in (`serve`)

Inicie o proxy apontando para o seu provedor upstream (OpenAI, MiniMax, Ollama, vLLM, etc.):

```sh
# Modo chat convencional
./context-engine serve \
  -port 8080 \
  -upstream http://localhost:11434/v1/chat/completions \
  -model llama3 \
  -budget 4096

# Modo agêntico (loops ReAct: filtro de tools, poda atômica, cache incremental e tee recovery)
./context-engine serve \
  -mode agent \
  -port 8080 \
  -upstream https://api.minimax.io/v1/chat/completions \
  -api-key "$OPENAI_API_KEY" \
  -model MiniMax-M3 \
  -budget 8192 \
  -tee-dir /tmp/ce-tee
```

Também é possível configurar via variáveis de ambiente (ideal para containers):

```sh
CE_MODE=agent PORT=8080 CONTEXT_BUDGET=8192 DEFAULT_MODEL=MiniMax-M3 \
UPSTREAM_URL=https://api.minimax.io/v1/chat/completions \
OPENAI_API_KEY="sk-..." ./context-engine serve
```

Teste rápido com `curl` (streaming SSE):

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

**Endpoints disponíveis no proxy:**
- `POST /v1/chat/completions` (e alias `/chat/completions`) — proxy com streaming SSE ou resposta JSON
- `GET /v1/models` (e alias `/models`) — lista o modelo configurado com `context_length: 128000`
- `GET /stats` — telemetria acumulada em JSON (economia por estágio, latência média e hits de cache)
- `GET /health` — health check

Cada resposta inclui headers de telemetria: `X-Tokens-Original`, `X-Tokens-Filtered`, `X-Tokens-Pruned`, `X-Tokens-TOON`, `X-Tokens-Saved`, `X-Tokens-Saved-Percent`, `X-Context-Cache-Hits`, `X-Prefix-Stable-Tokens`, `X-Prefix-Stable-Percent`, `X-Prefix-Checkpoint` e `X-Context-Engine-Us`.

> **KV Prompt Caching (Anthropic / OpenAI / DeepSeek / MiniMax):** no modo `agent` (ou com `-cache-friendly`), o proxy preserva o prefixo **byte-a-byte imutável** entre turnos (compactando o histórico antigo em *checkpoints* em lote com histerese de 60% somente quando o orçamento estoura), mantendo **~89%–94% de KV cache read** (0,1× na Anthropic) somado à compressão de tools. Use `-no-cache-friendly` se quiser forçar TOON por turno em modelos locais sem prompt caching.

---

### 2. Integração com Agentes (`init`)

Gere configurações prontas de proxy e/ou hooks de ferramenta para os principais ecossistemas:

```sh
# Google Antigravity / agy (hook PreToolUse p/ run_command + regra opcional; zero proxy)
./context-engine init -target agy -g

# Kimi CLI / Kimi Code (proxy OpenAI-compatible cache-friendly + ~/.kimi/config.toml)
./context-engine init -target kimi -g

# Hermes Agent (~/.hermes/config.yaml + daemon cache-friendly + validação /v1/models)
./context-engine init -target hermes -model MiniMax-M3

# pi.dev / pidotdev (~/.pi/agent/models.json + extensão TypeScript tool:call)
./context-engine init -target pi -model MiniMax-M3

# OpenClaw (~/.openclaw/openclaw.json + plugin hook before_tool_call)
./context-engine init -target openclaw -model MiniMax-M3

# Claude Code (hook PreToolUse preservando exit code)
./context-engine init -target claude        # preview seguro
./context-engine init -target claude -g     # grava em ~/.local/share/context-engine/hooks/

# Helpers de shell bash/zsh (ce-run, ce-read, ce-gain)
eval "$(./context-engine init -target shell)"
```

*(Passe `-g` / `-write` em qualquer alvo para gravar os arquivos em `~/.local/share/context-engine/` sem sobrescrever arquivos existentes do agente.)*

---

### 3. Comandos CLI (`run`, `filter`, `gain`, `discover`, `chat`)

#### Executar comandos filtrando saída (`run`)
Executa o comando filho, filtra `stdout` + `stderr` e **preserva exatamente o exit code**:

```sh
./context-engine run -stats -- git status
./context-engine run -stats -tee-dir /tmp/ce-tee -- cargo test
```

#### Filtrar via pipe ou arquivo (`filter`)

```sh
# Via pipe
cargo test 2>&1 | ./context-engine filter -cmd "cargo test" -stats

# Ler apenas assinaturas, structs e tipos de código-fonte (omite corpos de funções)
./context-engine filter -kind code -file src/engine/server.odin -cmd src/engine/server.odin -stats

# Truncamento BPE exato preservando head, erros intermediários e tail + backup bruto em disco
./context-engine filter -file build.log -max-tokens 512 -tee-dir /tmp/ce-tee -stats
```

Tipos suportados em `-kind`: `auto` (padrão), `generic`, `test`, `git`, `json`, `code`, `infra`, `linter`, `raw`.

#### Regras declarativas customizadas (`-rules`)
Você pode estender os filtros sem recompilar usando um arquivo INI/TOML leve (`-rules my-rules.conf` ou `CE_RULES_FILE`) em `serve`, `filter` ou `run`:

```ini
[deploy-noise]
match_cmd = deploy-cli, helmfile
drop_prefix = DEBUG:, TRACE:
drop_contains = heartbeat, Uploading chunk
keep_contains = ERROR, FATAL, Deployed
max_lines = 40
```

#### Dashboard de economia (`gain`) e auditoria (`discover`)

```sh
# Economia acumulada (quebra por Filtro vs. BM25 vs. TOON + custo estimado em USD)
./context-engine gain -daily -history -cost-per-m 0.30

# Auditar histórico de shell e transcrições JSONL buscando oportunidades perdidas
./context-engine discover
./context-engine discover -path ~/.claude/projects
```

#### Chat interativo no terminal (`chat`)

```sh
./context-engine chat -upstream http://localhost:11434/v1/chat/completions -model llama3 -budget 4096
```

Comandos no REPL: `/context` (mostra payload TOON), `/stats`, `/clear`, `/exit`.

---

### 4. Referência Rápida de Flags e Variáveis de Ambiente

| Flag | Variável de Ambiente | Padrão | Descrição |
|---|---|---|---|
| `-port` | `PORT` / `CE_PORT` | `8080` | Porta HTTP do servidor proxy |
| `-upstream` | `UPSTREAM_URL` | `http://localhost:11434/v1/chat/completions` | Endpoint upstream |
| `-api-key` | `OPENAI_API_KEY` | — | Bearer token encaminhado ao upstream (se ausente no request) |
| `-budget` | `CONTEXT_BUDGET` | `4096` | Orçamento máximo de tokens (sobrescrevível por header `X-Context-Budget`) |
| `-model` | `DEFAULT_MODEL` | `llama3` | Modelo padrão e anunciado em `GET /v1/models` |
| `-mode` | `CE_MODE` / `MODE` | `chat` | `chat` ou `agent` (ativa poda atômica, `tool-filter`, `cache-friendly`, decay `0.35`, max tool `1024`) |
| `-cache-friendly` | `CE_CACHE_FRIENDLY=1` | `on` (agent) | Preserva prefixo imutável p/ KV Prompt Caching c/ checkpoints em lote (`-compact-ratio 0.60`, `-no-cache-friendly` desabilita) |
| `-max-tool-tokens` | `MAX_TOOL_OUTPUT_TOKENS` | `1024` (agent) | Limite máximo de tokens por saída `role: "tool"` |
| `-cache-size` | `CE_CACHE_SIZE` | `2048` | Slots do cache incremental (`-no-cache` desabilita) |
| `-tee-dir` | `CE_TEE_DIR` | — | Diretório para salvar outputs brutos comprimidos (*lazy-load*) |
| `-rules` | `CE_RULES_FILE` | — | Arquivo de regras declarativas customizadas |
| `-metrics-file` | `CE_METRICS_FILE` | `~/.local/share/context-engine/metrics.tsv` | Log TSV de telemetria (`-no-metrics` desabilita) |
| `-vocab` | `VOCAB_PATH` | `data/vocab.bpe` | Caminho do vocabulário BPE (`cl100k_base`) |

Rode `./context-engine help` para ver todas as opções disponíveis.

---

## Documentação

- **[Instalação, Integração (`agy` & `kimi`) e Troubleshooting](docs/SETUP_TROUBLESHOOTING.md)** — build sem `clang`/`libcurl-dev`, instalação global, daemon `systemd`, OAuth do Kimi Code v2.9+ e contrato `PreToolUse` do Antigravity.
- **[Arquitetura, Progresso (Fases 1–12) & Benchmarks](docs/ARCHITECTURE.md)** — detalhamento interno DOD, decisão TOON vs. TRON, benchmark FinOps com KV Prompt Caching, avaliação de retenção (12/12 tarefas) e baselines medidos.
- **[Roadmap (Fases 13–15)](docs/ROADMAP.md)** — próximos ciclos planejados (roteamento de `tools: [...]`, API Anthropic `/v1/messages`, releases).
- **[Guia de Contribuição](CONTRIBUTING.md)** — como rodar os testes, benchmarks, regras DOD e fluxo de PRs.
- **[Reporte Técnico — Hermes Agent × MiniMax-M3](docs/REPORTE_TECNICO_HERMES_MINIMAX.md)** — ensaios de produção e análise de impacto financeiro (FinOps).
- **[Benchmark de Retenção em Contexto Ultra-Longo (NIaH)](docs/BENCHMARK_LONG_CONTEXT_RETENTION.md)** — auditoria *Needle in a Haystack* em 96,6k tokens.

---

## Licença

Distribuído sob a licença **Apache 2.0** — veja [LICENSE](LICENSE) para detalhes.
Copyright 2026 Kaio Vitor Morsch (aka kakamorsch).
