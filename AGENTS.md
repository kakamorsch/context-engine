# AGENTS.md — Context Engine

Harness de ultra-performance para gerenciamento de contexto de LLMs, escrito em Odin
seguindo Data-Oriented Design (DOD). Blueprint: documento de arquitetura v1.0
(Fases: 1 ingestão/arena, 2 BM25/sliding window, 3 TOON, 4 HTTP streaming).

## Status

- **Fase 1 implementada**: arena por requisição, modelo de dados plano, tokenizador
  BPE (byte-level, greedy longest-match, ranks estilo tiktoken em `data/vocab.bpe`).
- Fases 2–4: não implementadas.

## Regras de código (DOD)

- **Zero-copy**: strings são `[]u8`/`string` slices do buffer original. Nunca copiar
  bytes para recortar, dividir ou ranquear.
- **Arena por requisição**: toda alocação de um ciclo de requisição usa o allocator
  de `Request_Arena` (`src/engine/memory.odin`). Fim do ciclo = `request_arena_destroy`
  (O(1)). Exceção: setup estático de longa vida (ex.: ranks do `Tokenizer`) usa o
  allocator default uma única vez.
- **Arrays planos** sobre árvores/nós encadeados: `[dynamic]` crescendo dentro da
  arena mantém localidade de cache.
- **Sem dependências externas**: apenas `core:*` da stdlib do Odin. Sem gerenciadores
  de pacotes.
- Campos de Fase 2 em `Message_Score` (`statistical_score`, `recency_weight`) ficam
  zerados até o motor BM25 existir — não inventar valores provisórios.

## Comandos

```sh
odin test src/engine        # testes (core:testing)
odin run bench -o:speed     # benchmark da Fase 1: cenário típico (32KB, meta <1ms) e pesado (200KB, throughput)
```

Ambos devem ser executados a partir da raiz do projeto (os caminhos em `data/` são
relativos ao cwd). Baselines medidos estão no README.

## Layout

```
src/engine/   package engine: memory.odin, context.odin, tokenizer.odin, engine_test.odin
bench/        benchmark do pipeline da Fase 1 (package main, importa ../src/engine)
data/         vocab.bpe (cl100k_base, ~100k ranks), test_vocab.bpe (fixture de testes)
```
