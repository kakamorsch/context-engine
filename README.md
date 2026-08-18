# Context Engine

Harness de ultra-performance para gerenciamento de contexto de LLMs, escrito em Odin
com Data-Oriented Design. Intercepta, avalia, compacta e estrutura o fluxo de dados
enviado a LLMs, reduzindo latência e custo de tokens.

## Status: Fases 1, 2 e 3 implementadas

| Fase | Descrição | Status |
|---|---|---|
| 1 | Arena por requisição, modelo de dados plano, tokenizador BPE | ✅ |
| 2 | Motor de relevância BM25 + sliding window com âncora | ✅ |
| 3 | Compactador de sintaxe (serialização TOON) | ✅ |
| 4 | Despacho HTTP async + streaming passthrough | pendente |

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

```sh
odin test src/engine        # 20 testes (core:testing)
odin run bench -o:speed     # benchmark de latência + comparativo de serialização
```

## Baseline de benchmark

Medido em x86_64 (CachyOS, Odin dev-2026-08, `-o:speed`), 1000 iterações,
ciclo completo (arena + encode BPE + TF + BM25 + window):

| Cenário | Carga/ciclo | p50 | p99 | Throughput |
|---|---|---|---|---|
| típico | 16 msgs (~32KB) | ~0,47 ms | ~0,62 ms | ~69 MB/s |
| pesado | 100 msgs (~200KB) | ~2,9 ms | ~3,1 ms | ~71 MB/s |

A meta de **< 1ms/ciclo** é atingida no cenário típico. O cenário pesado
(reprocessar ~50k tokens de contexto a cada request) fica acima da meta por
conta do volume bruto; a resposta arquitetural prevista é tokenização
incremental (só a mensagem nova de cada turno passa pelo BPE), mantendo o
custo real por request na casa das dezenas de microssegundos. O custo de
`rank_messages`+`window_enforce` por turno é ~13µs para 16 mensagens.

Evolução do tokenizador: greedy via mapa de hashes (236ms) → trie plana
(2,1ms) → tabelas diretas nos 2 primeiros níveis (1,6ms pesado). Evolução do
TF por mensagem: smoothsort da stdlib (14,3µs/msg) → radix sort LSD (7,9µs/msg).

## Layout

```
src/engine/   package engine (memory, context, tokenizer, relevance, window,
              serialize + testes)
bench/        benchmark do pipeline (Fases 1–3)
data/         vocab.bpe (cl100k_base), test_vocab.bpe (fixture)
docs/superpowers/plans/   planos de implementação por fase
```
