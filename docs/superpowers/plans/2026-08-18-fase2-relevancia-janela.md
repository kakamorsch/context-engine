# Fase 2 — Motor de Relevância (BM25) + Sliding Window com Âncora — Plano de Implementação

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Ranquear mensagens do `Chat_Context` por relevância (BM25 sobre ids de token + decaimento exponencial de recência) e podar o histórico para caber num orçamento de tokens, preservando âncoras.

**Architecture:** BM25 opera diretamente sobre ids `[]u32` já produzidos pelo tokenizador da Fase 1 — cada mensagem cacheia um `Term_Stats` (ids únicos ordenados + contagens paralelas) calculado uma única vez na entrada. Por turno, `rank_messages` recalcula apenas IDF da query e os scores relativos. `window_enforce` poda pelos piores scores finais, compactando os arrays in-place e preservando ordem.

**Tech Stack:** Odin dev-2026-08, apenas `core:*` (math, slice, testing). Repo: `/home/kaio/projetos/context-engine`.

**Spec (decisões do usuário, 2026-08-18):**
1. BM25 sobre ids de token `[]u32` (zero parsing extra, comparação de inteiros).
2. `Score_final = (1-α)·BM25_norm + α·e^(-λ·Δt)`, α=0.35, λ=0.15. Δt = distância ordinal do turno atual. Soma ponderada (não produto).
3. Poda seletiva: `messages[0]` se `role=="system"` e `messages[len-1]` são âncoras (nunca podadas). Remove pior score até `total_tokens <= budget`. Na Fase 2, apenas dropa.
4. Incremental: tokens e TF cacheados no `Chat_Context` na entrada da mensagem; por turno só IDF + scores são recalculados.

## Global Constraints

- Toda alocação de requisição usa o allocator da `Request_Arena`; setup estático (ranks do Tokenizer) é a única exceção.
- Zero-copy: strings e slices de token nunca são duplicados além do necessário (a cópia ordenada em `term_stats_build` é o custo único e intencional por mensagem).
- Sem dependências fora de `core:*`.
- Constantes: `BM25_K1 = 1.2`, `BM25_B = 0.75`, `RECENCY_ALPHA = 0.35`, `RECENCY_LAMBDA = 0.15`.
- Odin não tem closures: comparadores de `slice.sort_by` não capturam variáveis — ordenar structs `{index, score}`.
- `math.ln`/`math.exp` em `core:math` aceitam f32 (verificar sobrecarga na implementação; fallback: `math.ln_f32`/`math.exp_f32`).
- Comandos a partir da raiz do repo: `odin test src/engine`, `odin run bench -o:speed`.
- Commits em português, um por task.

## Estado atual (Fase 1, commit 92a882e)

- `src/engine/context.odin`: `Message{role, content}`, `Message_Score{msg_index, statistical_score, recency_weight, token_count}`, `Chat_Context{messages, scores}`, `chat_context_init(allocator, capacity_hint)`, `push_message(ctx, tok, role, content)`, `total_tokens(ctx)`.
- `src/engine/tokenizer.odin`: `Tokenizer`, `tokenizer_load/destroy`, `encode(t, text, allocator) []u32`, `count_tokens(t, text) u32`.
- `src/engine/memory.odin`: `Request_Arena`, `request_arena_init/allocator/reset/destroy`.
- Testes em `src/engine/engine_test.odin`; fixture `data/test_vocab.bpe` (tokens: `hello`=0, ` `=1, `world`=2, `a`=3, `b`=4, `ab`=5).
- Bench em `bench/bench.odin` (`run_cycle(tok, text, num_messages)`, cenários típico/pesado).

---

### Task 1: Cache de Term_Stats por mensagem

**Files:**
- Create: `src/engine/relevance.odin`
- Modify: `src/engine/context.odin`
- Test: `src/engine/relevance_test.odin`

**Interfaces:**
- Consumes: `encode(tok, text, allocator) []u32` (tokenizer.odin); `Request_Arena` helpers.
- Produces:
  - `Term_Stats :: struct { ids: []u32, counts: []u32, total: u32 }`
  - `term_stats_build(tokens: []u32, allocator: mem.Allocator) -> Term_Stats`
  - `term_stats_tf(ts: ^Term_Stats, id: u32) -> u32`
  - `Chat_Context` ganha campo `term_stats: [dynamic]Term_Stats`
  - `push_message` passa a cachear tokens (uma passada só: encode → stats + token_count)

- [ ] **Step 1: Escrever o teste que falha**

Criar `src/engine/relevance_test.odin`:

```odin
package engine

import "core:testing"

@(test)
test_term_stats_build_rle :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	// "hello hello" -> tokens [0, 1, 0] (hello, espaço, hello)
	tokens := encode(&tok, "hello hello", alloc)
	ts := term_stats_build(tokens, alloc)

	testing.expect_value(t, ts.total, 3)
	testing.expect_value(t, len(ts.ids), 2) // ids únicos: 0 e 1
	testing.expect_value(t, term_stats_tf(&ts, 0), 2) // hello x2
	testing.expect_value(t, term_stats_tf(&ts, 1), 1) // espaço x1
	testing.expect_value(t, term_stats_tf(&ts, 999), 0) // ausente
}

@(test)
test_push_message_cacheia_term_stats :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello world")

	testing.expect_value(t, len(ctx.term_stats), 1)
	testing.expect_value(t, ctx.term_stats[0].total, 3)
	testing.expect_value(t, ctx.scores[0].token_count, 3)
}
```

- [ ] **Step 2: Rodar e verificar que falha**

Run: `odin test src/engine`
Expected: FAIL de compilação — `term_stats_build` não definido, `Chat_Context` sem campo `term_stats`.

- [ ] **Step 3: Implementação mínima**

Criar `src/engine/relevance.odin`:

```odin
package engine

import "core:mem"
import "core:slice"

BM25_K1 :: f32(1.2)
BM25_B  :: f32(0.75)
RECENCY_ALPHA  :: f32(0.35)
RECENCY_LAMBDA :: f32(0.15)

// Term_Stats é o histograma TF de uma mensagem, computado UMA vez quando ela
// entra no contexto (incrementalidade). Dois arrays paralelos ordenados por id:
// busca binária por termo, layout plano, sem hashing por consulta.
Term_Stats :: struct {
	ids:    []u32, // ids únicos de token, ordenados
	counts: []u32, // paralelo a ids
	total:  u32,   // |d| = número total de tokens da mensagem
}

// Ordena uma cópia dos tokens e faz run-length encoding.
// A cópia é o único custo extra por mensagem; vive na arena da requisição.
term_stats_build :: proc(tokens: []u32, allocator: mem.Allocator) -> Term_Stats {
	if len(tokens) == 0 {
		return {}
	}
	sorted := make([]u32, len(tokens), allocator)
	copy(sorted, tokens)
	slice.sort(sorted)

	ids := make([dynamic]u32, 0, 64, allocator)
	counts := make([dynamic]u32, 0, 64, allocator)
	run: u32 = 1
	for i in 1 ..< len(sorted) {
		if sorted[i] == sorted[i - 1] {
			run += 1
		} else {
			append(&ids, sorted[i - 1])
			append(&counts, run)
			run = 1
		}
	}
	append(&ids, sorted[len(sorted) - 1])
	append(&counts, run)
	return Term_Stats{ids = ids[:], counts = counts[:], total = u32(len(tokens))}
}

// TF de um termo via busca binária nos ids ordenados.
term_stats_tf :: proc(ts: ^Term_Stats, id: u32) -> u32 {
	lo, hi := 0, len(ts.ids)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if ts.ids[mid] == id {
			return ts.counts[mid]
		} else if id < ts.ids[mid] {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return 0
}
```

Em `src/engine/context.odin`:
- Adicionar ao struct: `term_stats: [dynamic]Term_Stats`.
- Em `chat_context_init`: `term_stats = make([dynamic]Term_Stats, 0, capacity_hint, allocator)`.
- Reescrever `push_message` (uma passada de tokenização, cacheia stats):

```odin
push_message :: proc(ctx: ^Chat_Context, tok: ^Tokenizer, role, content: string) {
	alloc := ctx.messages.allocator
	tokens := encode(tok, content, alloc)
	append(&ctx.messages, Message{role = role, content = content})
	append(&ctx.scores, Message_Score{
		msg_index         = len(ctx.messages) - 1,
		statistical_score = 0,
		recency_weight    = 0,
		token_count       = u32(len(tokens)),
	})
	append(&ctx.term_stats, term_stats_build(tokens, alloc))
}
```

- Atualizar o comentário de `Message_Score`: os campos agora são preenchidos por `rank_messages` (Fase 2), remover "ficam zerados até o motor BM25 existir".

- [ ] **Step 4: Rodar testes**

Run: `odin test src/engine`
Expected: PASS (8 testes: 6 da Fase 1 + 2 novos).

- [ ] **Step 5: Commit**

```bash
git add src/engine/relevance.odin src/engine/relevance_test.odin src/engine/context.odin
git commit -m "Fase 2: cache de Term_Stats (TF) por mensagem no Chat_Context"
```

---

### Task 2: BM25 + recência (rank_messages)

**Files:**
- Modify: `src/engine/relevance.odin`
- Test: `src/engine/relevance_test.odin`

**Interfaces:**
- Consumes: `Term_Stats`, `term_stats_tf` (Task 1); `Chat_Context.term_stats`, `ctx.scores`.
- Produces:
  - `bm25_idf(n_docs, df: int) -> f32`
  - `rank_messages(ctx: ^Chat_Context, query_index: int, allocator: mem.Allocator, alpha := RECENCY_ALPHA, lambda := RECENCY_LAMBDA)` — preenche `statistical_score` (BM25 normalizado pelo máximo do conjunto) e `recency_weight` (`e^(-λ·Δt)`) de todas as mensagens; a query é o conjunto de termos de `term_stats[query_index]`.
  - `final_score(s: Message_Score, alpha := RECENCY_ALPHA) -> f32`

**Números de referência para o teste (corpus de 2 mensagens, fixture):**
- m0 = `"hello world"` → tokens [0,1,2]; m1 = `"hello hello"` → tokens [0,1,0] (query_index=1).
- N=2, avgdl=3, query ids {0,1}, df(0)=df(1)=2, IDF = ln(1.2) ≈ 0,182321.
- BM25(m0) = 2 × 0,182321 × (1×2,2)/(1+1,2×1) = 0,364643.
- BM25(m1) = 0,182321 × (2×2,2)/(2+1,2) + 0,182321 × 2,2/2,2 = 0,250691 + 0,182321 = 0,433012.
- BM25_norm: m0 ≈ 0,8421, m1 = 1,0.

- [ ] **Step 1: Escrever o teste que falha**

Adicionar a `src/engine/relevance_test.odin`:

```odin
import "core:math"

@(test)
test_rank_messages_bm25 :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello world")
	push_message(&ctx, &tok, "user", "hello hello")

	rank_messages(&ctx, 1, alloc)

	// BM25 normalizado: m1 (mais ocorrências do termo da query) vence m0.
	testing.expect(t, ctx.scores[1].statistical_score > ctx.scores[0].statistical_score,
		"mensagem com mais TF da query deveria pontuar mais")
	testing.expect_value(t, ctx.scores[1].statistical_score, 1.0)
	testing.expect(t, abs(ctx.scores[0].statistical_score - 0.8421) < 0.01,
		"BM25_norm de m0 fora do esperado (0.8421)")
}

@(test)
test_rank_messages_recency :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello world")
	push_message(&ctx, &tok, "user", "hello hello")

	rank_messages(&ctx, 1, alloc)

	// Δt=0 -> e^0 = 1; Δt=1 -> e^-0.15 ≈ 0.8607.
	testing.expect_value(t, ctx.scores[1].recency_weight, 1.0)
	testing.expect(t, abs(ctx.scores[0].recency_weight - 0.8607) < 0.001,
		"recency_weight de m0 fora do esperado (e^-0.15)")

	// Combinação por soma ponderada.
	s := final_score(ctx.scores[0])
	expected := (1 - RECENCY_ALPHA) * ctx.scores[0].statistical_score +
		RECENCY_ALPHA * ctx.scores[0].recency_weight
	testing.expect(t, abs(s - expected) < 1e-6, "final_score diverge da fórmula")
	_ = math.exp // força import usado caso asserts mudem
}
```

- [ ] **Step 2: Rodar e verificar que falha**

Run: `odin test src/engine`
Expected: FAIL de compilação — `rank_messages`, `final_score` não definidos.

- [ ] **Step 3: Implementação mínima**

Adicionar a `src/engine/relevance.odin` (imports `core:math`):

```odin
// IDF de Robertson (não-negativo): ln(1 + (N - df + 0.5) / (df + 0.5)).
bm25_idf :: proc(n_docs, df: int) -> f32 {
	return math.ln(1 + (f32(n_docs) - f32(df) + 0.5) / (f32(df) + 0.5))
}

// Recalcula statistical_score e recency_weight de todas as mensagens para a
// query do turno. Custo por turno: |termos únicos da query| × N buscas
// binárias — os TF por mensagem já estão cacheados (Task 1).
rank_messages :: proc(ctx: ^Chat_Context, query_index: int, allocator: mem.Allocator,
	alpha := RECENCY_ALPHA, lambda := RECENCY_LAMBDA) {
	n := len(ctx.messages)
	if n == 0 {
		return
	}
	query := &ctx.term_stats[query_index]

	// df de cada termo da query sobre o corpus inteiro.
	dfs := make([]u32, len(query.ids), allocator)
	avgdl: f32 = 0
	for i in 0 ..< n {
		avgdl += f32(ctx.term_stats[i].total)
	}
	avgdl /= f32(n)
	for qid, qi in query.ids {
		df: u32 = 0
		for i in 0 ..< n {
			if term_stats_tf(&ctx.term_stats[i], qid) > 0 {
				df += 1
			}
		}
		dfs[qi] = df
	}

	raw := make([]f32, n, allocator)
	max_score: f32 = 0
	for i in 0 ..< n {
		ts := &ctx.term_stats[i]
		dl := f32(ts.total)
		s: f32 = 0
		for qid, qi in query.ids {
			tf := f32(term_stats_tf(ts, qid))
			if tf == 0 {
				continue
			}
			idf := bm25_idf(n, int(dfs[qi]))
			s += idf * (tf * (BM25_K1 + 1)) /
				(tf + BM25_K1 * (1 - BM25_B + BM25_B * dl / avgdl))
		}
		raw[i] = s
		if s > max_score {
			max_score = s
		}
	}

	for i in 0 ..< n {
		norm: f32 = 0
		if max_score > 0 {
			norm = raw[i] / max_score
		}
		dt := f32(n - 1 - i)
		ctx.scores[i].statistical_score = norm
		ctx.scores[i].recency_weight = math.exp(-lambda * dt)
	}
}

// Score_final = (1-α)·BM25_norm + α·recency. Soma ponderada (não produto):
// não zera mensagens antigas com definições cruciais quando a query não
// repete os termos exatos.
final_score :: proc(s: Message_Score, alpha := RECENCY_ALPHA) -> f32 {
	return (1 - alpha) * s.statistical_score + alpha * s.recency_weight
}
```

- [ ] **Step 4: Rodar testes**

Run: `odin test src/engine`
Expected: PASS (10 testes). Se `math.ln`/`math.exp` não resolverem para f32, trocar por `math.ln_f32`/`math.exp_f32`.

- [ ] **Step 5: Commit**

```bash
git add src/engine/relevance.odin src/engine/relevance_test.odin
git commit -m "Fase 2: rank_messages com BM25 sobre ids de token + decaimento exponencial de recência"
```

---

### Task 3: Sliding window com âncora (window_enforce)

**Files:**
- Create: `src/engine/window.odin`
- Test: `src/engine/window_test.odin`

**Interfaces:**
- Consumes: `Chat_Context`, `total_tokens`, `final_score` (Tasks 1–2).
- Produces:
  - `window_enforce(ctx: ^Chat_Context, token_budget: u32, allocator: mem.Allocator, alpha := RECENCY_ALPHA) -> (pruned: int)` — se `total_tokens > budget`, ordena não-âncoras por score final crescente e remove até caber; compacta `messages`/`scores`/`term_stats` in-place preservando ordem; renumera `msg_index`. Âncoras: índice 0 se `role == "system"` e último índice. Se nem as âncoras couberem, remove tudo que não é âncora e retorna sobre-orçamento (documentado).

- [ ] **Step 1: Escrever o teste que falha**

Criar `src/engine/window_test.odin`:

```odin
package engine

import "core:testing"

// Helper local: monta um contexto com system + 3 intermediárias + última,
// com scores controlados diretamente (window_enforce consome scores prontos).
make_window_ctx :: proc(alloc: mem.Allocator, tok: ^Tokenizer) -> Chat_Context {
	ctx := chat_context_init(alloc)
	push_message(&ctx, tok, "system", "hello")    // âncora (1 token)
	push_message(&ctx, tok, "user", "hello")      // m1 (1 token)
	push_message(&ctx, tok, "assistant", "world") // m2 (1 token)
	push_message(&ctx, tok, "user", "hello")      // m3 (1 token)
	push_message(&ctx, tok, "user", "hello")      // última: âncora (1 token)
	return ctx
}
```

(importar `core:mem` no topo do arquivo de teste.)

```odin
@(test)
test_window_preserva_ancoras_e_ordem :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := make_window_ctx(alloc, &tok)
	pruned := window_enforce(&ctx, 2, alloc) // só cabem as 2 âncoras

	testing.expect_value(t, pruned, 3)
	testing.expect_value(t, len(ctx.messages), 2)
	testing.expect(t, ctx.messages[0].role == "system", "âncora system perdida")
	testing.expect_value(t, total_tokens(&ctx), 2)
	// msg_index renumerado.
	testing.expect_value(t, ctx.scores[0].msg_index, 0)
	testing.expect_value(t, ctx.scores[1].msg_index, 1)
	// term_stats compactado junto.
	testing.expect_value(t, len(ctx.term_stats), 2)
}

@(test)
test_window_poda_pior_score_primeiro :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := make_window_ctx(alloc, &tok)
	// m1 relevante, m2 irrelevante, m3 mediano (stat e recency altos/baixos).
	ctx.scores[1].statistical_score = 0.9
	ctx.scores[1].recency_weight = 0.9
	ctx.scores[2].statistical_score = 0.0
	ctx.scores[2].recency_weight = 0.0
	ctx.scores[3].statistical_score = 0.5
	ctx.scores[3].recency_weight = 0.5

	pruned := window_enforce(&ctx, 4, alloc) // remove apenas 1 (total 5 -> 4)

	testing.expect_value(t, pruned, 1)
	testing.expect_value(t, len(ctx.messages), 4)
	// m2 (assistant, "world") era o pior: removido; m1 e m3 permanecem em ordem.
	testing.expect(t, ctx.messages[1].role == "user")
	testing.expect(t, ctx.messages[2].role == "user")
	testing.expect(t, ctx.messages[3].role == "user")
	testing.expect_value(t, total_tokens(&ctx), 4)
}

@(test)
test_window_sem_poda_quando_cabe :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := make_window_ctx(alloc, &tok)
	pruned := window_enforce(&ctx, 100, alloc)

	testing.expect_value(t, pruned, 0)
	testing.expect_value(t, len(ctx.messages), 5)
}
```

- [ ] **Step 2: Rodar e verificar que falha**

Run: `odin test src/engine`
Expected: FAIL de compilação — `window_enforce` não definido.

- [ ] **Step 3: Implementação mínima**

Criar `src/engine/window.odin`:

```odin
package engine

import "core:mem"
import "core:slice"

// Garante total_tokens <= token_budget podando as mensagens de menor score
// final. Âncoras (nunca podadas): messages[0] se role == "system", e a
// última mensagem (prompt atual do usuário). Preserva a ordem cronológica
// das sobreviventes. Se nem as âncoras couberem no orçamento, poda todo o
// resto e retorna ainda acima do budget (decisão documentada: nunca dropar
// âncoras).
window_enforce :: proc(ctx: ^Chat_Context, token_budget: u32, allocator: mem.Allocator,
	alpha := RECENCY_ALPHA) -> (pruned: int) {
	n := len(ctx.messages)
	total := total_tokens(ctx)
	if n == 0 || total <= token_budget {
		return 0
	}

	is_anchor := make([]bool, n, allocator)
	if ctx.messages[0].role == "system" {
		is_anchor[0] = true
	}
	is_anchor[n - 1] = true

	// Ordena candidatos por score final crescente. Odin não tem closures:
	// o comparador ordena structs {index, score} autocontidas.
	Entry :: struct {
		index: int,
		score: f32,
	}
	entries := make([]Entry, n, allocator)
	for i in 0 ..< n {
		entries[i] = Entry{index = i, score = final_score(ctx.scores[i], alpha)}
	}
	slice.sort_by(entries, proc(a, b: Entry) -> bool { return a.score < b.score })

	remove := make([]bool, n, allocator)
	for e in entries {
		if total <= token_budget {
			break
		}
		if is_anchor[e.index] {
			continue
		}
		remove[e.index] = true
		total -= ctx.scores[e.index].token_count
		pruned += 1
	}
	if pruned == 0 {
		return 0
	}

	// Compactação in-place preservando ordem; os três arrays andam juntos.
	w := 0
	for i in 0 ..< n {
		if remove[i] {
			continue
		}
		ctx.messages[w] = ctx.messages[i]
		ctx.scores[w] = ctx.scores[i]
		ctx.term_stats[w] = ctx.term_stats[i]
		w += 1
	}
	resize(&ctx.messages, w)
	resize(&ctx.scores, w)
	resize(&ctx.term_stats, w)
	for i in 0 ..< w {
		ctx.scores[i].msg_index = i
	}
	return
}
```

- [ ] **Step 4: Rodar testes**

Run: `odin test src/engine`
Expected: PASS (13 testes).

- [ ] **Step 5: Commit**

```bash
git add src/engine/window.odin src/engine/window_test.odin
git commit -m "Fase 2: window_enforce — poda por score com âncoras system/última e compactação in-place"
```

---

### Task 4: Bench integrado + documentação

**Files:**
- Modify: `bench/bench.odin` (`run_cycle`)
- Modify: `README.md`, `AGENTS.md`

**Interfaces:**
- Consumes: `rank_messages`, `window_enforce` (Tasks 2–3).

- [ ] **Step 1: Integrar Fase 2 ao ciclo do benchmark**

Em `run_cycle`, após o loop de push, adicionar (orçamento alto = sem poda, mede custo puro do ranking):

```odin
	engine.rank_messages(&ctx, len(ctx.messages) - 1, engine.request_arena_allocator(&arena))
	bench_sink += u32(engine.window_enforce(&ctx, 1_000_000, engine.request_arena_allocator(&arena)))
```

- [ ] **Step 2: Rodar bench e registrar baseline**

Run: `odin run bench -o:speed`
Expected: cenário típico continua < 1ms p99. Anotar os novos números.

- [ ] **Step 3: Atualizar docs**

- `README.md`: Fase 2 → ✅ na tabela; nova seção de componentes (`Term_Stats`, `rank_messages`, `window_enforce`, constantes α/λ/k1/b); baseline atualizado do bench.
- `AGENTS.md`: status Fase 2 implementada; remover a regra "campos de Fase 2 ficam zerados"; adicionar invariante: `window_enforce` nunca poda âncoras (índice 0 `system` + última mensagem) e preserva ordem.

- [ ] **Step 4: Validação final + commit**

Run: `odin test src/engine && odin run bench -o:speed`
Expected: 13 testes verdes; típico < 1ms.

```bash
git add bench/bench.odin README.md AGENTS.md
git commit -m "Fase 2: bench integrado (rank+window no ciclo) e docs atualizados"
```

---

## Self-Review

- **Cobertura da spec:** decisão 1 (ids u32) → Task 1/2; decisão 2 (fórmula, α, λ) → Task 2 (`final_score`, constantes, teste de recência); decisão 3 (âncoras, poda) → Task 3; decisão 4 (TF cacheado, IDF por turno) → Tasks 1+2. Sem gaps.
- **Placeholders:** nenhum — todo código e valores de teste estão no plano.
- **Consistência de tipos:** `Term_Stats`/`term_stats_build`/`term_stats_tf` (Task 1) consumidos com as mesmas assinaturas na Task 2; `final_score` e constantes (Task 2) consumidos na Task 3; `window_enforce` consome `ctx.term_stats` criado na Task 1. `make_window_ctx` usa `mem.Allocator` — import de `core:mem` anotado no teste.
- **Risco conhecido:** nomes exatos de `math.ln`/`math.exp` para f32 — Step 4 da Task 2 prevê o fallback `math.ln_f32`/`math.exp_f32`.
