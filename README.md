# Context Engine

Harness de ultra-performance para gerenciamento de contexto de LLMs, escrito em Odin
com Data-Oriented Design. Intercepta, avalia, compacta e estrutura o fluxo de dados
enviado a LLMs, reduzindo latência e custo de tokens.

## Status: Fase 1 implementada

| Fase | Descrição | Status |
|---|---|---|
| 1 | Arena por requisição, modelo de dados plano, tokenizador BPE | ✅ |
| 2 | Motor de relevância BM25 + sliding window com âncora | pendente |
| 3 | Compactador de sintaxe (serialização TOON) | pendente |
| 4 | Despacho HTTP async + streaming passthrough | pendente |

## Componentes (Fase 1)

- **`Request_Arena`** (`src/engine/memory.odin`) — arena growing sobre memória
  virtual; um ciclo de vida por requisição, liberação O(1) via `request_arena_destroy`.
- **`Chat_Context`** (`src/engine/context.odin`) — `Message`/`Message_Score` em
  arrays dinâmicos contíguos dentro da arena; strings zero-copy.
- **`Tokenizer`** (`src/engine/tokenizer.odin`) — BPE byte-level greedy
  longest-match sobre trie de arrays planos com tabelas diretas nos dois
  primeiros níveis. Ranks estilo tiktoken (`data/vocab.bpe`, cl100k_base).
  Fallback determinístico: byte sem match vira token de id = valor do byte.

## Uso

```sh
odin test src/engine        # 6 testes (core:testing)
odin run bench -o:speed     # benchmark de latência
```

## Baseline de benchmark

Medido em x86_64 (CachyOS, Odin dev-2026-08, `-o:speed`), 1000 iterações:

| Cenário | Carga/ciclo | p50 | p99 | Throughput |
|---|---|---|---|---|
| típico | 16 msgs (~32KB) | ~0,28 ms | ~0,32 ms | ~120 MB/s |
| pesado | 100 msgs (~200KB) | ~1,7 ms | ~1,8 ms | ~120 MB/s |

A meta de **< 1ms/ciclo** é atingida no cenário típico. O cenário pesado
(reprocessar ~50k tokens de contexto a cada request) fica acima da meta por
conta do volume bruto; a resposta arquitetural prevista é tokenização
incremental (só a mensagem nova de cada turno passa pelo BPE), mantendo o
custo real por request na casa das dezenas de microssegundos.

Evolução do tokenizador nesta fase: greedy via mapa de hashes (236ms) →
trie plana (2,1ms) → tabelas diretas nos 2 primeiros níveis (1,6ms pesado).

## Layout

```
src/engine/   package engine (memory, context, tokenizer + testes)
bench/        benchmark do pipeline da Fase 1
data/         vocab.bpe (cl100k_base), test_vocab.bpe (fixture)
```
