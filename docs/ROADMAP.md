# Roadmap — Próximos Passos do Context Engine

Com a conclusão das **Fases 1–11**, todas as metas originais de latência e
engenharia do motor central em Odin foram atingidas (ciclo típico 32 KB em
**p50 0,38 ms**, pesado incremental 200 KB em **p50 0,45 ms**, atualização
pós-`[DONE]` 2 KB em **p50 17,0 µs < 20 µs**, 78 testes sem vazamentos).

Os próximos ciclos mudam o foco de micro-otimização de CPU para **alavancas de
economia real de tokens, custo financeiro (FinOps) e compatibilidade de
ecossistema**.

---

## Fase 12 — Prompt Caching Estável & Cache de Tool-Filter no Proxy

**Objetivo:** combinar a poda do Context Engine com o *KV Prompt Caching* dos
provedores upstream (OpenAI, Anthropic, DeepSeek, MiniMax), evitando invalidação
de prefixo entre turnos consecutivos e eliminando reprocessamento de outputs
gigantes de ferramentas.

- **Prefixo Imutável (Cache-Friendly Framing)** (`serialize.odin`, `server.odin`):
  - Separar o payload enviado ao upstream em duas zonas:
    1. **Prefixo estável** (`system` + bloco de fatos/turnos consolidados imutável até atingir threshold de compactação em lote, com `cache_control` opcional);
    2. **Zona móvel** (turnos recentes + query ativa).
  - Evita que a poda incremental invalide o KV cache a cada turno, destravando
    descontos adicionais de **50%–90%** nos tokens de entrada cacheados no provedor.
- **Cache de Filtragem de Tools (`Tool_Filter_Cache`)** (`cache.odin`, `server.odin`):
  - Estender `Message_Cache` (ou tabela irmã limitada) para memorizar
    `(raw_token_count, filtered_content)` de mensagens `role: "tool"`,
    eliminando re-execuções de `count_tokens`, `filter_tool_output` e
    `truncate_tool_output` quando o mesmo dump de ferramenta volta em turnos
    seguintes de loops ReAct.
- **Métrica de Estabilidade de Prefixo**:
  - Novo header `X-Prefix-Stable-Tokens` e indicador em `GET /stats` + `gain`.

---

## Fase 13 — Compressão & Roteamento Dinâmico de Schemas `tools: [...]`

**Objetivo:** atacar o segundo maior vilão de input tokens em agentes autônomos
(Hermes, OpenClaw, pi.dev, Claude Code): o array raiz `tools: [...]`, que hoje
envia **3.000 a 12.000 tokens** de JSON Schema bruto em *toda* requisição.

- **Minificação Lossless de Schemas**:
  - Remoção de whitespace/formatação redundante e compactação opcional de
    descrições longas em `tools: [...]` preservando nomes, tipos e parâmetros
    obrigatórios.
- **Roteamento BM25 de Ferramentas (`-tool-routing`)**:
  - Ranquear os schemas disponíveis contra a query atual + últimos 2 turnos
    (reutilizando o índice lexical normalizado da Fase 8), mantendo sempre um
    conjunto *core* fixo (ex.: `bash`, `read_file`, `edit_file`) e enviando
    apenas o top-K de ferramentas relevantes quando o catálogo exceder um limiar
    (ex.: `> 12` tools).
- **Telemetria dedicada**:
  - Header `X-Tokens-Tools-Saved` e nova linha na quebra por estágio de `gain`.

---

## Fase 14 — Protocolo Nativo Anthropic Messages (`/v1/messages`)

**Objetivo:** permitir que clientes nativos da API Anthropic (como **Claude Code**
via `ANTHROPIC_BASE_URL`) operem integralmente pelo servidor proxy HTTP —
somando a poda BM25 + TOON + `Message_Cache` ao hook CLI `PreToolUse`.

- **Ingestão & Serialização `/v1/messages`** (`server.odin`, `sse.odin`):
  - Suporte a blocos `content: [{type: "text" | "tool_use" | "tool_result"}]`,
    `system` de topo, headers `x-api-key` / `anthropic-version` e passthrough
    SSE dos eventos `message_start` / `content_block_delta` / `message_stop`.
  - Poda atômica equivalente para pares `tool_use` ↔ `tool_result` (zero erros
    400 na API Anthropic).
- **`context-engine init -target claude` ampliado**:
  - Opção de configurar tanto o hook `PreToolUse` quanto `ANTHROPIC_BASE_URL`
    apontando para o daemon local.

---

## Fase 15 — Distribuição, Observabilidade & Micro-Otimizações Opcionais

- **Packaging & Releases**:
  - Binários estáticos pré-compilados para `linux_x86_64`, `linux_arm64` e
    `darwin_arm64`, com `vocab.bpe` embutível (`#load`) ou resolvido via
    `$XDG_DATA_HOME/context-engine/vocab.bpe` para execução global fora da raiz
    do repositório.
- **Observabilidade**:
  - Endpoint `GET /metrics` em formato Prometheus (contadores de tokens salvos
    por estágio, cache hit ratio, histograma de latência interna) e rotação/retenção
    automática do diretório `-tee-dir` (`-tee-max-mb`).
- **Polimento de CPU (opcional / baixa prioridade)**:
  - Vetorização SIMD (`core:simd`) na busca linear de `edge_bytes` (16 bytes em
    1 instrução) para derrubar também o `p99` da atualização pós-`[DONE]` (2 KB)
    para `< 15 µs`.

---

## Priorização Recomendada

| Prioridade | Fase | Impacto em Custo / Tokens | Complexidade |
|---|---|---|---:|
| **1 (próxima)** | Fase 12 — Prompt Caching Estável + Cache de Tool-Filter | Muito Alto (soma KV cache do upstream à poda local) | Média |
| **2** | Fase 13 — Compressão & Roteamento de `tools: [...]` | Muito Alto em agentes com muitas tools (Hermes/OpenClaw) | Média |
| **3** | Fase 14 — Proxy nativo Anthropic `/v1/messages` | Alto (abre proxy completo para Claude Code) | Média-Alta |
| **4** | Fase 15 — Releases multi-arch, `#load` vocab & Prometheus | Alto para adoção externa e produção B2B | Baixa-Média |
