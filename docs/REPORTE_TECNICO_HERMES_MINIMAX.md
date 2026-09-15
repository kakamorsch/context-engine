# Reporte Técnico — Context Engine × Hermes Agent × MiniMax M3

**Documento:** avaliação técnica e guia de adoção
**Audiência:** time de engenharia do Hermes Agent e clientes B2B
**Data dos ensaios:** 2026-09-15
**Versão do engine:** Fases 1–6 implementadas (v1.0)
**Modelo upstream:** MiniMax-M3 (reasoning model, OpenAI-compatible)

---

## 1. Sumário Executivo

Agentes autônomos em loops **ReAct** (Reason→Act→Observe) e chats de longa
duração sofrem de **explosão de contexto**: cada iteração do loop reanexa o
histórico completo — mensagens, chamadas de ferramentas e saídas brutas de
tools (logs, dumps, JSONs) — ao payload da próxima requisição. O custo de
input tokens cresce de forma superlinear em relação ao trabalho útil, o TTFT
degrada, e a janela do modelo vira o limite operacional do agente.

O **Context Engine** é um proxy *drop-in* OpenAI-compatible que intercepta
cada requisição, ranqueia o histórico por relevância (BM25 + decaimento de
recência), poda o excedente dentro de um orçamento de tokens e recompacta o
resultado em formato tabular TOON — tudo isso **antes** do despacho ao
upstream, de forma transparente para o cliente.

**Resultado central medido contra MiniMax-M3 (produção, 2026-09-15):**

```
Histórico de 81 mensagens (40 turnos ReAct-like)

  X-Tokens-Original  ██████████████████████████████████████  33.789
  X-Tokens-TOON      █████████                                8.118
                     └─ X-Tokens-Pruned: 25.742
                     └─ Economia: 76,0%  (mantida a coerência semântica)
```

- **76% de redução de tokens de entrada** (33.789 → 8.118) com o modelo
  respondendo corretamente ao tema central da conversa após a poda.
- **Overhead computacional desprezível**: ciclo completo de otimização
  (arena + BPE + TF + BM25 + window) em **p50 ~0,47ms** no cenário típico;
  overhead de **TTFT ~2µs** sobre socket cru em loopback (meta < 100µs).
- **Zero alteração de código** no agente: basta apontar `OPENAI_BASE_URL`
  para o daemon.

---

## 2. Diferencial Arquitetural (Odin & Data-Oriented Design)

### 2.1 Por que não um middleware em Python

Stacks tradicionais de orquestração (LangChain/LlamaIndex) executam a
compressão de contexto **dentro do processo do agente**, em Python, com
alocação por objeto, parsing JSON materializado por mensagem e cópias de
strings em cada transformação. O Context Engine adota o extremo oposto:

| Aspecto | Middleware Python típico | Context Engine (Odin/DOD) |
|---|---|---|
| Memória por requisição | heap global, GC, objetos por mensagem | `Request_Arena` sobre memória virtual; liberação O(1) por ciclo |
| Parsing SSE/JSON | parser genérico por delta, strings copiadas | parser SSE **zero-copy** sobre slices do chunk de rede |
| Modelo de dados | listas de dicts/objetos (pointer chasing) | 3 arrays planos paralelos (`messages`, `scores`, `term_stats`) — localidade de cache |
| Tokenização | chamada externa ou BPE interpretado | BPE byte-level sobre trie de arrays planos, tabelas diretas nos 2 primeiros níveis |
| Custo por ciclo (16 msgs/32KB) | ordem de ms a dezenas de ms | **p50 ~0,47ms** (medido, 1000 iterações) |
| Dependências | pip/venv, árvore de deps | binário estático único; única FFI: libcurl do sistema (TLS) |

### 2.2 Invariantes de performance

- **Zero-copy**: strings são slices do buffer original. No streaming, eventos
  SSE completos são processados diretamente sobre o chunk de rede; apenas o
  *tail* parcial entre dois chunks TCP vai para o carry da arena. Parser SSE
  medido: **~740 MB/s** (268KB em chunks de 4KB) — nunca será o gargalo.
- **Arena por requisição**: toda alocação do ciclo (tokens, builders,
  de-chunking HTTP) usa o allocator da `Request_Arena`; fim do ciclo =
  `request_arena_destroy` em O(1), sem fragmentação de heap.
- **Sort dedicado**: radix sort LSD local para `[]u32` no cálculo de TF
  (o smoothsort da stdlib com chamada indireta era ~2x mais lento neste
  volume). `rank_messages` + `window_enforce` custam **~13µs** por turno
  (16 mensagens).

### 2.3 Poda atômica de ferramentas (*atomic tool pairing*)

Em loops agênticos, podar mensagens de forma ingênua quebra o protocolo de
tool calling: uma mensagem `assistant` com `tool_calls` sem a respectiva
resposta `role: "tool"` (ou vice-versa) faz o upstream responder **HTTP 400**.
A Fase 6 introduziu:

- **Pares atômicos** (`atomic_tool_pairing` em `window_enforce`): chamada e
  resultado são podados — ou ancorados — **conjuntamente**. Órfãos de ID são
  estruturalmente impossíveis; erros 400 eliminados por construção.
- **Truncamento head/tail** (`truncate_tool_output`): saídas gigantes de
  ferramentas (logs, dumps) são cortadas preservando início e fim, com
  marcador central — o raciocínio recente do agente não é prejudicado por
  payloads brutos.
- **Decaimento acelerado para tools** (`tool_lambda = 0,35`): saídas
  intermediárias antigas perdem relevância exponencialmente mais rápido que
  mensagens conversacionais.
- **Modo híbrido de serialização**: histórico antigo vira tabela TOON
  `tools_history[K]{id,name,output}`; os últimos 2 turnos ativos mantêm JSON
  nativo de tool calling — compatibilidade total com o protocolo do upstream.

Simulação ReAct de 10 turnos: overhead de poda + ranking **< 500µs** total.

---

## 3. Bateria de Testes com MiniMax M3 (Reasoning Model)

**Setup:** `context-engine serve -port 8080 -upstream https://api.minimax.io/v1/chat/completions -model MiniMax-M3 -budget 8192`, streaming SSE em todos os cenários. Contagens via BPE cl100k_base do engine — aproximação conservadora do tokenizer real do MiniMax-M3.

### 3.1 Cenários medidos

| Cenário | X-Tokens-Original | X-Tokens-Pruned | X-Tokens-TOON | Economia |
|---|---:|---:|---:|---:|
| **A — Direto** (cliente → MiniMax, sem engine) | — | — | — | — (baseline) |
| **B — Contexto curto** (2 msgs, pergunta simples) | 20 | 0 | 34 | 0% |
| **C — Contexto longo** (81 msgs / 40 turnos) | 33.789 | 25.742 | 8.118 | **76,0%** |

Leituras:

- **A — Direto:** streaming funcional, usado como referência de comportamento
  e latência do upstream puro.
- **B — Contexto curto:** nenhuma poda aplicada (abaixo do orçamento) — o
  engine é inócuo onde não há o que otimizar. Nota de transparência: neste
  cenário o payload TOON (34) supera o conteúdo bruto (20) porque
  `X-Tokens-Original` contabiliza apenas o conteúdo das mensagens, enquanto
  `X-Tokens-TOON` inclui a sintaxe estrutural do envelope. Em volume, a
  relação se inverte (tabela TOON vs JSON da Fase 3: −60,7% de overhead
  sintático; +11,8% de tokens em chat curto, +0,5% em conteúdo longo).
- **C — Contexto longo:** 76% do histórico eliminado antes do despacho. O
  upstream recebeu 8.118 tokens em vez de 33.789 — e ainda assim respondeu
  corretamente à pergunta-síntese ("qual o tema central de toda a conversa"),
  evidenciando que as âncoras (system + turno ativo) e as mensagens de maior
  relevância foram preservadas.

### 3.2 Transparência aos blocos de raciocínio (`<think>...</think>`)

O MiniMax-M3 emite seus traços de raciocínio inline no campo `content`
(`<think>...</think>` antes da resposta final). O parser SSE do engine é
**agnóstico a conteúdo**: os deltas são repassados byte a byte, sem
interpretação, truncamento ou reordenação — blocos `<think>` chegam ao
cliente exatamente como emitidos pelo upstream, e o stream encerra
corretamente em `finish_reason: stop` / `data: [DONE]`.

```
cliente                context-engine                MiniMax-M3
  │  POST /v1/chat/completions │                          │
  │ ─────────────────────────> │  BPE + BM25 + window     │
  │                            │  TOON (8.118 tok)        │
  │                            │ ───────────────────────> │
  │                            │                          │ <think>...
  │  data: {"delta":{...}}     │  SSE passthrough         │
  │ <───────────────────────── │ <─────────────────────── │
  │  (zero-copy, TTFT +~2µs)   │                          │
  │                            │  [DONE] → push_message   │
  │                            │  (BPE + Term_Stats ~26µs)│
```

---

## 4. Análise de Impacto Financeiro (FinOps)

**Premissas:** agente em produção executando **10.000 requisições/dia**,
histórico médio de **15.000 tokens de entrada** por requisição, precificação
oficial MiniMax-M3 (tier ≤ 512k): **US$ 0,30 / M input tokens** e
**US$ 1,20 / M output tokens** ([pricing oficial](https://platform.minimax.io/docs/guides/pricing-paygo)).
Tokens de saída não são afetados pelo engine e foram excluídos do cálculo
(conservador).

### 4.1 Projeção de custo de input

| Cenário | Tokens input/req | Tokens input/dia | Custo/dia | Custo/mês |
|---|---:|---:|---:|---:|
| Sem Context Engine | 15.000 | 150,0 M | US$ 45,00 | US$ 1.350,00 |
| Com engine — conservador (−50%) | 7.500 | 75,0 M | US$ 22,50 | US$ 675,00 |
| Com engine — caso medido (−76%) | 3.600 | 36,0 M | US$ 10,80 | US$ 324,00 |

```
Economia mensal projetada (input tokens)

  Conservador (−50%)  ████████████████████████▌              US$ 675/mês
  Caso medido  (−76%)  ████████████████████████████████████  US$ 1.026/mês
```

- O cenário conservador assume históricos de 15k tokens comprimidos para um
  orçamento de 8k; o caso medido reproduz a taxa observada no ensaio C (76%).
- **Custo do engine:** < 0,5ms de CPU por requisição → 10.000 req/dia somam
  **< 5 segundos de CPU/dia**. Custo de infraestrutura marginal, amortizado
  na primeira centena de requisições.
- **Alavanca adicional não contabilizada:** ao reduzir o input abaixo de
  thresholds de tier e ao viabilizar *prompt caching* de prefixos estáveis
  (âncoras preservadas mantêm o prefixo idêntico entre turnos), a economia
  efetiva pode superar a projeção linear.

### 4.2 Largura de banda e tempo de transmissão

Assumindo ~4 bytes/token no wire format:

| Métrica (diária agregada) | Sem engine | Com engine (−76%) |
|---|---:|---:|
| Upload de payloads ao upstream | ~600 MB/dia | ~145 MB/dia |
| Tempo de transmissão @ 100 Mbps | ~48 s/dia | ~12 s/dia |

Menos bytes no fio também reduzem a variância de latência até o primeiro
byte em redes corporativas ou links transoceânicos — efeito particularmente
relevante para clientes B2B fora da região do upstream.

---

## 5. Guia de Adoção Drop-in para o Hermes Agent

### 5.1 Subir o daemon (modo agêntico)

```sh
# Compilação (binário estático único)
odin build . -out:context-engine -o:speed

# Daemon proxy em modo agêntico (atomic tool pairing, truncamento head/tail,
# decaimento acelerado de tools, TOON agêntico híbrido)
./context-engine serve -mode agent -port 8080 \
  -upstream https://api.minimax.io/v1/chat/completions \
  -api-key <MINIMAX_API_KEY> \
  -budget 8192 -max-tool-tokens 1024 -tool-decay 0.35
```

Equivalente por variáveis de ambiente (containers/deployments):

```sh
CE_MODE=agent PORT=8080 \
UPSTREAM_URL=https://api.minimax.io/v1/chat/completions \
OPENAI_API_KEY=<MINIMAX_API_KEY> \
./context-engine
```

### 5.2 Apontar o Hermes Agent para o proxy

Nenhuma linha de código do agente é alterada. No `.env` do Hermes:

```dotenv
# Antes: OPENAI_BASE_URL="https://api.minimax.io/v1"
OPENAI_BASE_URL="http://localhost:8080/v1"
OPENAI_API_KEY="<MINIMAX_API_KEY>"   # encaminhada ao upstream pelo proxy
DEFAULT_MODEL="MiniMax-M3"
```

A economia de cada requisição é reportada nos headers de resposta
(`X-Tokens-Original`, `X-Tokens-Pruned`, `X-Tokens-TOON`,
`X-Tokens-Saved-Percent`), pronta para dashboards de observabilidade.
Health check em `GET /health`.

### 5.3 Compatibilidade de plataforma

| Target | Status |
|---|---|
| `linux_x86_64` | validado (todos os ensaios deste reporte) |
| `linux_arm64` | cross-compilação limpa validada (Fase 6) — Graviton/ARM servers |

## 6. Apêndice — Baselines de Engenharia (Fases 1–6)

Medidos em x86_64 (CachyOS, Odin dev-2026-08, `-o:speed`):

| Métrica | Valor | Meta |
|---|---:|---|
| Ciclo típico (16 msgs, 32KB): arena + BPE + TF + BM25 + window | p50 ~0,47ms / p99 ~0,62ms | < 1ms ✅ |
| `rank_messages` + `window_enforce` por turno | ~13µs (16 msgs) | — |
| Serialização TOON por ciclo | 1,5–23µs | < 50µs ✅ |
| Redução de overhead sintático (TOON vs JSON) | −60,7% | ≥ 40% ✅ |
| Parser SSE (268KB em chunks de 4KB) | ~740 MB/s | não ser gargalo ✅ |
| Overhead de TTFT (pipeline − socket cru, loopback) | ~2µs | < 100µs ✅ |
| Atualização incremental pós-`[DONE]` (resposta 2KB) | ~26µs | < 20µs (ver nota¹) |
| Simulação ReAct 10 turnos (poda + ranking, Fase 6) | < 500µs | sub-milissegundo ✅ |
| Suíte de testes | 50 testes (`core:testing`) | verde ✅ |

¹ A meta de 20µs assumia encode BPE < 10µs/2KB; o medido é ~17µs de encode +
~8µs de TF. Representa ~5% do orçamento de 1ms/ciclo — reduzi-la exige
trabalho no tokenizador (Fase 1), fora do escopo das fases atuais.

---

*Context Engine — harness de ultra-performance para gerenciamento de contexto
de LLMs. Odin, Data-Oriented Design, zero dependências além de libcurl.*
