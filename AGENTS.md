# AGENTS.md — Context Engine

Harness de ultra-performance para gerenciamento de contexto de LLMs, escrito em Odin
seguindo Data-Oriented Design (DOD). Blueprint: documento de arquitetura v1.0
(Fases: 1 ingestão/arena, 2 BM25/sliding window, 3 TOON, 4 HTTP streaming).

## Status

- **Fase 1 implementada**: arena por requisição, modelo de dados plano, tokenizador
  BPE (byte-level, greedy longest-match, ranks estilo tiktoken em `data/vocab.bpe`).
- **Fase 2 implementada**: relevância BM25 sobre ids de token (`relevance.odin`)
  + sliding window com âncoras (`window.odin`).
- Fases 3–4: não implementadas.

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
  de pacotes.
- **Sort**: não usar `slice.sort`/`sort_by` em caminho quente de volume — a stdlib
  usa smoothsort com chamada indireta por comparação. Para `[]u32` usar o radix
  sort LSD local em `relevance.odin`. `sort_by` é aceitável para N pequeno
  (ex.: candidatos de poda em `window_enforce`).
- **Janela**: `window_enforce` nunca poda as âncoras (índice 0 se `role == "system"`
  e a última mensagem) e preserva a ordem cronológica das sobreviventes.
- Odin não tem closures: comparadores de sort não capturam variáveis — ordenar
  structs autocontidas `{index, score}`.

## Comandos

```sh
odin test src/engine        # testes (core:testing)
odin run bench -o:speed     # benchmark: cenário típico (32KB, meta <1ms) e pesado (200KB, throughput)
```

Ambos devem ser executados a partir da raiz do projeto (os caminhos em `data/` são
relativos ao cwd). Baselines medidos estão no README.

## Layout

```
src/engine/   package engine: memory.odin, context.odin, tokenizer.odin,
              relevance.odin, window.odin + *_test.odin
bench/        benchmark do pipeline (Fases 1+2; package main, importa ../src/engine)
data/         vocab.bpe (cl100k_base, ~100k ranks), test_vocab.bpe (fixture de testes)
docs/superpowers/plans/   planos de implementação por fase
```
