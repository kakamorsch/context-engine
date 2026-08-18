# Fase 3 — Serialização TOON vs TRON + Benchmark Comparativo — Plano de Implementação

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Serializar o `Chat_Context` pós-janela em TOON e TRON, medir redução exata de tokens vs JSON bruto no payload real e fechar a escolha do formato com dados.

**Architecture:** Três serializers (`serialize_json` como baseline, `serialize_toon`, `serialize_tron`) escrevendo direto num `strings.Builder` preso ao allocator da `Request_Arena` — zero alocação fora da arena. Escape mínimo e rápido compartilhado. O bench compara bytes, tempo (µs) e **tokens exatos** (medidos com o próprio tokenizador BPE do engine, régua consistente entre formatos).

**Tech Stack:** Odin dev-2026-08, `core:strings` (Builder), `core:testing`. Repo: `/home/kaio/projetos/context-engine`.

## Global Constraints

- Toda alocação usa o allocator da `Request_Arena` passado por parâmetro (meta: zero heap fora da arena).
- Formatos (payload = mensagens sobreviventes da Fase 2, ordem cronológica):
  - **JSON baseline**: `{"messages":[{"role":"user","content":"..."},...]}` (compacto, sem espaços).
  - **TOON**: header `messages[N]{role,content}:` + uma linha `role,content` por mensagem (indentação de 2 espaços).
  - **TRON**: `class A: role,content` + linha em branco + `{"messages":[A("user","..."),...]}`.
- **Escape mínimo compartilhado** (`write_escaped`): valor recebe aspas e escapes (`\`→`\\`, `"`→`\"`, `\n`→`\n`, `\r`→`\r`, `\t`→`\t`) se contém `,` `"` `\` ou controle (`\n`, `\r`, `\t`); caso contrário (TOON) vai cru. JSON/TRON sempre escapam strings entre aspas (obrigatório); TOON só cita quando necessário.
- Comandos a partir da raiz: `odin test src/engine`, `odin run bench -o:speed`. Commits em português, um por task.
- Odin sem closures: helpers recebem tudo por parâmetro.

## Metas de validação

| Métrica | Meta |
|---|---|
| Redução de tokens | ≥ 40% vs JSON bruto (medido com o BPE do engine) |
| Tempo de serialização | < 50µs no cenário típico (16 msgs, 32KB) |
| Alocações | 100% na `Request_Arena` |

## Estado atual (Fases 1+2)

- `Chat_Context{messages, scores, term_stats}` paralelos; `window_enforce` já compacta preservando ordem.
- `strings.builder_make(allocator)`, `strings.write_string(&b, s) -> int`, `strings.to_string(b) -> string` (verificado em `/usr/lib/odin/core/strings/builder.odin`).
- Fixture de testes `data/test_vocab.bpe`; `make_window_ctx` em `window_test.odin` (mesmo package `engine` — reusável nos novos testes).

---

### Task 1: Escape compartilhado + JSON baseline

**Files:**
- Create: `src/engine/serialize.odin`
- Test: `src/engine/serializer_test.odin`

**Interfaces:**
- Produces:
  - `needs_quotes(s: string) -> bool` — true se contém `,` `"` `\` ou controle.
  - `write_escaped(b: ^strings.Builder, s: string, force_quotes: bool)` — escreve valor, citando/escapando conforme necessário.
  - `serialize_json(ctx: ^Chat_Context, allocator: mem.Allocator) -> string`
  - Constante de controle: byte < 0x20 conta como controle.

- [ ] **Step 1: Teste que falha** — `src/engine/serializer_test.odin`:

```odin
package engine

import "core:strings"
import "core:testing"

@(test)
test_needs_quotes :: proc(t: ^testing.T) {
	testing.expect(t, !needs_quotes("hello"), "texto simples não precisa de aspas")
	testing.expect(t, needs_quotes("a,b"), "vírgula exige aspas")
	testing.expect(t, needs_quotes("a\nb"), "quebra de linha exige aspas")
	testing.expect(t, needs_quotes("a\"b"), "aspas internas exigem aspas")
}

@(test)
test_serialize_json_formato :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "user", "hello")
	push_message(&ctx, &tok, "assistant", "world")

	out := serialize_json(&ctx, alloc)
	expected := `{"messages":[{"role":"user","content":"hello"},{"role":"assistant","content":"world"}]}`
	testing.expect(t, out == expected, "JSON fora do formato esperado")
}

@(test)
test_serialize_json_escape :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	// Conteúdo com quebra de linha e aspas: monta o texto na arena.
	buf := make([]u8, 0, 64, alloc)
	buf_dyn := cast(^[dynamic]u8)&buf
	_ = buf_dyn
	content := strings.concatenate([]string{"linha1\n", "diz \"oi\""}, alloc)

	ctx := chat_context_init(alloc)
	push_message(&ctx, nil_safe_tok(), "user", content) // ver nota abaixo

	out := serialize_json(&ctx, alloc)
	testing.expect(t, strings.contains(out, `\"diz \"oi\"\"`) || strings.contains(out, `\n`),
		"escape de controle/aspas ausente")
}
```

> **Nota de implementação do teste de escape:** `push_message` exige `^Tokenizer`. Para não depender do vocab, adicionar sobrecarga `push_message_raw :: proc(ctx: ^Chat_Context, role, content: string)` em `context.odin` que pula tokenização (token_count=0, term_stats vazio). Usá-la nos testes de serializer onde o conteúdo tem caracteres fora da fixture. A versão com tokenizer permanece para os demais testes.

- [ ] **Step 2: Rodar e verificar que falha**

Run: `odin test src/engine`
Expected: FAIL de compilação — `needs_quotes`, `serialize_json` não definidos.

- [ ] **Step 3: Implementação mínima** — `src/engine/serialize.odin`:

```odin
package engine

import "core:mem"
import "core:strings"

// needs_quotes decide se um valor precisa de aspas/escape na saída tabular.
needs_quotes :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if c == ',' || c == '"' || c == '\\' || c < 0x20 {
			return true
		}
	}
	return false
}

// Escreve `s` no builder, escapando \, ", \n, \r, \t. Com force_quotes (ou se
// needs_quotes), envolve em aspas. Varredura única, sem alocação intermediária.
write_escaped :: proc(b: ^strings.Builder, s: string, force_quotes: bool) {
	quoted := force_quotes || needs_quotes(s)
	if quoted {
		strings.write_byte(b, '"')
	}
	start := 0
	for i in 0 ..< len(s) {
		c := s[i]
		esc: u8 = 0
		switch c {
		case '\\': esc = '\\'
		case '"':  esc = '"'
		case '\n': esc = 'n'
		case '\r': esc = 'r'
		case '\t': esc = 't'
		}
		if esc != 0 {
			strings.write_string(b, s[start:i])
			strings.write_byte(b, '\\')
			strings.write_byte(b, esc)
			start = i + 1
		}
	}
	strings.write_string(b, s[start:])
	if quoted {
		strings.write_byte(b, '"')
	}
}

// Baseline JSON compacto: {"messages":[{"role":"...","content":"..."},...]}
serialize_json :: proc(ctx: ^Chat_Context, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"messages":[`)
	for msg, i in ctx.messages {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, `{"role":`)
		write_escaped(&b, msg.role, true)
		strings.write_string(&b, `,"content":`)
		write_escaped(&b, msg.content, true)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `]}`)
	return strings.to_string(b)
}
```

E em `context.odin`, adicionar:

```odin
// Variante sem tokenização para testes/ingestão de conteúdo já processado.
push_message_raw :: proc(ctx: ^Chat_Context, role, content: string) {
	append(&ctx.messages, Message{role = role, content = content})
	append(&ctx.scores, Message_Score{msg_index = len(ctx.messages) - 1})
	append(&ctx.term_stats, Term_Stats{})
}
```

- [ ] **Step 4: Rodar testes**

Run: `odin test src/engine`
Expected: PASS (16 testes: 13 existentes + 3 novos; ajustar o teste de escape para usar `push_message_raw`).

- [ ] **Step 5: Commit**

```bash
git add src/engine/serialize.odin src/engine/serializer_test.odin src/engine/context.odin
git commit -m "Fase 3: escape compartilhado + serializer JSON baseline"
```

---

### Task 2: Serializer TOON

**Files:**
- Modify: `src/engine/serialize.odin`
- Test: `src/engine/serializer_test.odin`

**Interfaces:**
- Produces: `serialize_toon(ctx: ^Chat_Context, allocator: mem.Allocator) -> string`
  - Header: `messages[N]{role,content}:\n`
  - Linhas: `  role,content\n` (2 espaços de indentação; vírgula separadora; valores crus quando `!needs_quotes`).

- [ ] **Step 1: Teste que falha**

```odin
@(test)
test_serialize_toon_formato :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)
	push_message_raw(&ctx, "user", "hello")
	push_message_raw(&ctx, "assistant", "world")

	out := serialize_toon(&ctx, alloc)
	expected := "messages[2]{role,content}:\n  user,hello\n  assistant,world\n"
	testing.expect(t, out == expected, "TOON fora do formato esperado")
}

@(test)
test_serialize_toon_escape_tabular :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)
	push_message_raw(&ctx, "user", "preciso otimizar tokens, urgente")

	out := serialize_toon(&ctx, alloc)
	// Conteúdo com vírgula deve vir citado e escapado.
	testing.expect(t, strings.contains(out, `user,"preciso otimizar tokens, urgente"`),
		"valor com vírgula deveria ser citado")
}

@(test)
test_serialize_preserva_ordem_pos_janela :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tok, ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, ok, "fixture de vocab não carregou")
	defer tokenizer_destroy(&tok)

	ctx := make_window_ctx(alloc, &tok) // system + 3 intermediárias + última
	pruned := window_enforce(&ctx, 3, alloc) // remove 2 intermediárias
	testing.expect_value(t, pruned, 2)

	out := serialize_toon(&ctx, alloc)
	lines := 0
	rest := out
	for line in strings.split_lines_iterator(&rest) {
		lines += 1
		_ = line
	}
	testing.expect_value(t, lines, 1 + len(ctx.messages)) // header + sobreviventes
	testing.expect(t, strings.contains(out, "  system,hello"), "âncora system ausente")
}
```

- [ ] **Step 2: Rodar e verificar que falha** — `odin test src/engine`; FAIL: `serialize_toon` não definido.

- [ ] **Step 3: Implementação mínima** — adicionar a `serialize.odin`:

```odin
// TOON tabular: header declara N e as colunas; uma linha por mensagem.
serialize_toon :: proc(ctx: ^Chat_Context, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "messages[")
	strings.write_int(&b, len(ctx.messages))
	strings.write_string(&b, "]{role,content}:\n")
	for msg in ctx.messages {
		strings.write_string(&b, "  ")
		write_escaped(&b, msg.role, false)
		strings.write_byte(&b, ',')
		write_escaped(&b, msg.content, false)
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}
```

(Verificar `strings.write_int` existe; fallback: `strconv.itoa` em buffer local ou `fmt.sbprintf(&b, "%d", n)`.)

- [ ] **Step 4: Rodar testes** — `odin test src/engine`; PASS (19 testes).

- [ ] **Step 5: Commit**

```bash
git add src/engine/serialize.odin src/engine/serializer_test.odin
git commit -m "Fase 3: serializer TOON tabular com escape mínimo"
```

---

### Task 3: Serializer TRON

**Files:**
- Modify: `src/engine/serialize.odin`
- Test: `src/engine/serializer_test.odin`

**Interfaces:**
- Produces: `serialize_tron(ctx: ^Chat_Context, allocator: mem.Allocator) -> string`
  - `class A: role,content\n\n{"messages":[A("user","hello"),...]}` (strings sempre citadas, escape JSON).

- [ ] **Step 1: Teste que falha**

```odin
@(test)
test_serialize_tron_formato :: proc(t: ^testing.T) {
	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "arena init falhou")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)
	push_message_raw(&ctx, "user", "hello")
	push_message_raw(&ctx, "assistant", "world")

	out := serialize_tron(&ctx, alloc)
	expected := "class A: role,content\n\n{\"messages\":[A(\"user\",\"hello\"),A(\"assistant\",\"world\")]}"
	testing.expect(t, out == expected, "TRON fora do formato esperado")
}
```

- [ ] **Step 2: Rodar e verificar que falha** — FAIL: `serialize_tron` não definido.

- [ ] **Step 3: Implementação mínima** — adicionar a `serialize.odin`:

```odin
// TRON: JSON superset com class instantiation para eliminar nomes de campo
// repetidos no array uniforme.
serialize_tron :: proc(ctx: ^Chat_Context, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "class A: role,content\n\n{\"messages\":[")
	for msg, i in ctx.messages {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, "A(")
		write_escaped(&b, msg.role, true)
		strings.write_byte(&b, ',')
		write_escaped(&b, msg.content, true)
		strings.write_byte(&b, ')')
	}
	strings.write_string(&b, "]}")
	return strings.to_string(b)
}
```

- [ ] **Step 4: Rodar testes** — `odin test src/engine`; PASS (20 testes).

- [ ] **Step 5: Commit**

```bash
git add src/engine/serialize.odin src/engine/serializer_test.odin
git commit -m "Fase 3: serializer TRON (class instantiation) para comparação"
```

---

### Task 4: Benchmark comparativo + docs

**Files:**
- Modify: `bench/bench.odin`
- Modify: `README.md`, `AGENTS.md`

**Interfaces:**
- Consumes: `serialize_json/toon/tron`, `count_tokens` (tokenizer.odin).

- [ ] **Step 1: Bloco comparativo no bench** — após os cenários, medir no típico (16 msgs, 32KB):

```odin
	// Comparativo de serialização: bytes, tempo médio e tokens exatos (BPE do engine).
	{
		arena: engine.Request_Arena
		if engine.request_arena_init(&arena) != nil {
			return
		}
		defer engine.request_arena_destroy(&arena)
		alloc := engine.request_arena_allocator(&arena)

		ctx := engine.chat_context_init(alloc)
		for _ in 0 ..< 16 {
			engine.push_message(&ctx, &tok, "user", text)
		}

		Format :: struct {
			name: string,
			ser:  proc(ctx: ^engine.Chat_Context, allocator: mem.Allocator) -> string,
		}
		formats := []Format{
			{"JSON", engine.serialize_json},
			{"TOON", engine.serialize_toon},
			{"TRON", engine.serialize_tron},
		}
		ref_tokens: u32 = 0
		for f in formats {
			payload := f.ser(&ctx, alloc)
			tokens := engine.count_tokens(&tok, payload)
			if f.name == "JSON" {
				ref_tokens = tokens
			}
			// tempo médio de serialização (arena reset por iteração)
			start := time.tick_now()
			for _ in 0 ..< NUM_ITERATIONS {
				engine.request_arena_reset(&arena)
				ctx2 := engine.chat_context_init(alloc)
				for _ in 0 ..< 16 {
					engine.push_message_raw(&ctx2, "user", text)
				}
				out := f.ser(&ctx2, alloc)
				bench_sink += out[0]
			}
			us := f64(time.tick_since(start)) / NUM_ITERATIONS / 1e3
			reduction := 100 * (1 - f64(tokens) / f64(ref_tokens))
			fmt.printfln("%s: %d bytes | %d tokens | %.1f%% vs JSON | %.1f µs",
				f.name, len(payload), tokens, reduction, us)
		}
	}
```

(Necessita `import "core:mem"` no bench. Atenção: `payload`/`tokens` medidos antes do loop de tempo, com a arena crescendo — reset antes do loop de tempo, e re-criar `ctx` dentro do loop como acima.)

- [ ] **Step 2: Rodar e registrar** — `odin run bench -o:speed`. Expected: TOON ≥ 40% de redução de tokens vs JSON; serialização < 50µs; anotar números reais.

- [ ] **Step 3: Docs** — README: Fase 3 ✅, tabela comparativa JSON/TOON/TRON (bytes/tokens/µs/redução), decisão final do formato justificada pelos números. AGENTS.md: status Fase 3, formato escolhido, regra de escape.

- [ ] **Step 4: Validação final + commit**

Run: `odin test src/engine && odin run bench -o:speed`

```bash
git add bench/bench.odin README.md AGENTS.md
git commit -m "Fase 3: benchmark comparativo JSON vs TOON vs TRON + docs"
```

---

## Self-Review

- **Cobertura da spec:** toon.odin/tron.odin pedidos pelo usuário → consolidados em `serialize.odin` (um arquivo por formato seria 3 arquivos de <60 linhas com escape duplicado; justificativa: escape compartilhado é o núcleo e os serializers são finos). Se preferir arquivos separados, split trivial. Testes de integridade de caracteres/ordem → Tasks 1–2. Metas → Task 4.
- **Placeholders:** nenhum; código completo em todas as tasks.
- **Consistência de tipos:** `push_message_raw` (Task 1) usado nas Tasks 2–4; `write_escaped`/`needs_quotes` (Task 1) usados nas Tasks 2–3; assinaturas idênticas.
- **Riscos conhecidos:** `strings.write_int` pode não existir (fallback documentado no Step 3 da Task 2); escape de Unicode não é necessário (bytes >0x1F passam crus — válido em JSON/TOON/TRON UTF-8).
