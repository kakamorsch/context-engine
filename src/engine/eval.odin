package engine

import "core:fmt"
import "core:mem"
import "core:strings"

// ============================================================================
// Fase 12 — Suíte de Avaliação de Retenção (Taxa de Acerto × Corte de Tokens)
// e Simulador FinOps com KV Prompt Caching Ligado (Anthropic 0,1x / OpenAI 0,5x)
// ============================================================================

Eval_Task_Result :: struct {
	name:           string,
	tokens_orig:    u32,
	tokens_final:   u32,
	saved_pct:      f64,
	signal_retained: bool,
}

// Executa 12 tarefas determinísticas de engenharia (logs de teste, diffs, infra,
// linter, leitura de código, truncamento inteligente, NIaH T1/T2 e ReAct pairing)
// medindo simultaneamente redução de tokens BPE e retenção exata do sinal crítico.
run_task_retention_eval :: proc(
	tok: ^Tokenizer,
	allocator: mem.Allocator,
) -> (results: [dynamic]Eval_Task_Result, passed: int, total: int) {
	results = make([dynamic]Eval_Task_Result, 0, 12, allocator)

	record :: proc(
		res: ^[dynamic]Eval_Task_Result,
		passed: ^int,
		name: string,
		orig_tok, final_tok: u32,
		ok: bool,
	) {
		pct: f64 = 0.0
		if orig_tok > 0 && orig_tok > final_tok {
			pct = f64(orig_tok - final_tok) / f64(orig_tok) * 100.0
		}
		if ok {
			passed^ += 1
		}
		append(res, Eval_Task_Result{
			name            = name,
			tokens_orig     = orig_tok,
			tokens_final    = final_tok,
			saved_pct       = pct,
			signal_retained = ok,
		})
	}

	// 1. Rust cargo test (200 passing + 1 falha + panic line)
	{
		b := strings.builder_make(allocator)
		for i in 0 ..< 60 {
			fmt.sbprintf(&b, "\x1b[32m   Compiling\x1b[0m dep_%d v0.1.0\n", i)
		}
		for i in 0 ..< 200 {
			fmt.sbprintf(&b, "test core::case_%03d ... ok\n", i)
		}
		strings.write_string(&b, "test core::auth_token_expiry ... FAILED\n")
		strings.write_string(&b, "thread 'core::auth_token_expiry' panicked at src/auth.rs:88:12:\n")
		strings.write_string(&b, "assertion `left == right` failed: left: 401, right: 200\n")
		strings.write_string(&b, "test result: FAILED. 200 passed; 1 failed; 0 ignored\n")
		raw := strings.to_string(b)
		fres := filter_tool_output(raw, filter_options_default("cargo test"), allocator)
		ok := strings.contains(fres.content, "src/auth.rs:88:12") &&
			strings.contains(fres.content, "left: 401, right: 200") &&
			strings.contains(fres.content, "200 passed; 1 failed")
		record(&results, &passed, "01. cargo test (panic + assertion)", count_tokens(tok, raw), count_tokens(tok, fres.content), ok)
	}

	// 2. Python pytest (100 passing + AssertionError traceback)
	{
		b := strings.builder_make(allocator)
		for i in 0 ..< 100 {
			fmt.sbprintf(&b, "tests/test_api.py::test_endpoint_%03d PASSED [ %d%%]\n", i, i)
		}
		strings.write_string(&b, "FAILED tests/test_billing.py::test_proration - AssertionError: expected 1990 got 2000\n")
		strings.write_string(&b, "1 failed, 100 passed in 3.42s\n")
		raw := strings.to_string(b)
		fres := filter_tool_output(raw, filter_options_default("pytest"), allocator)
		ok := strings.contains(fres.content, "test_proration") &&
			strings.contains(fres.content, "expected 1990 got 2000") &&
			strings.contains(fres.content, "1 failed, 100 passed")
		record(&results, &passed, "02. pytest (AssertionError)", count_tokens(tok, raw), count_tokens(tok, fres.content), ok)
	}

	// 3. git diff (bug fix de 1 linha dentro de 80 linhas inalteradas)
	{
		b := strings.builder_make(allocator)
		strings.write_string(&b, "diff --git a/src/router.go b/src/router.go\n--- a/src/router.go\n+++ b/src/router.go\n@@ -10,80 +10,80 @@\n")
		for i in 0 ..< 40 {
			fmt.sbprintf(&b, " contextLineBefore(%d)\n", i)
		}
		strings.write_string(&b, "-if retries > 3 {\n+if retries >= maxRetries {\n")
		for i in 0 ..< 40 {
			fmt.sbprintf(&b, " contextLineAfter(%d)\n", i)
		}
		raw := strings.to_string(b)
		fres := filter_tool_output(raw, filter_options_default("git diff"), allocator)
		ok := strings.contains(fres.content, "-if retries > 3 {") &&
			strings.contains(fres.content, "+if retries >= maxRetries {") &&
			strings.contains(fres.content, "src/router.go")
		record(&results, &passed, "03. git diff (hunk change)", count_tokens(tok, raw), count_tokens(tok, fres.content), ok)
	}

	// 4. git status (arquivos modificados + untracked sem dicas verbosas)
	{
		raw := "On branch master\nChanges not staged for commit:\n" +
			"  (use \"git add <file>...\" to update what will be committed)\n" +
			"  (use \"git restore <file>...\" to discard working directory changes)\n" +
			"\tmodified:   src/engine/server.odin\n\nUntracked files:\n" +
			"  (use \"git add <file>...\" to include in what will be committed)\n" +
			"\tsrc/engine/prefix_cache.odin\n"
		fres := filter_tool_output(raw, filter_options_default("git status"), allocator)
		ok := strings.contains(fres.content, "src/engine/server.odin") &&
			strings.contains(fres.content, "src/engine/prefix_cache.odin") &&
			!strings.contains(fres.content, "use \"git ")
		record(&results, &passed, "04. git status (modified + untracked)", count_tokens(tok, raw), count_tokens(tok, fres.content), ok)
	}

	// 5. terraform plan (destruição crítica em meio a 50 Refreshing state)
	{
		b := strings.builder_make(allocator)
		for i in 0 ..< 50 {
			fmt.sbprintf(&b, "aws_subnet.priv_%d: Refreshing state... [id=subnet-%04d]\n", i, i)
		}
		strings.write_string(&b, "  - resource \"aws_db_instance\" \"primary_prod\" {\n")
		strings.write_string(&b, "      - identifier = \"prod-pg-01\"\n  }\n")
		strings.write_string(&b, "Plan: 0 to add, 0 to change, 1 to destroy.\n")
		raw := strings.to_string(b)
		fres := filter_tool_output(raw, filter_options_default("terraform plan"), allocator)
		ok := strings.contains(fres.content, "aws_db_instance") &&
			strings.contains(fres.content, "prod-pg-01") &&
			strings.contains(fres.content, "1 to destroy")
		record(&results, &passed, "05. terraform plan (destructive change)", count_tokens(tok, raw), count_tokens(tok, fres.content), ok)
	}

	// 6. kubectl describe (OOMKilled em meio a eventos Normal)
	{
		b := strings.builder_make(allocator)
		for i in 0 ..< 30 {
			fmt.sbprintf(&b, "Normal   Pulled     %dm  kubelet  Successfully pulled image \"app:v%d\"\n", i, i)
		}
		strings.write_string(&b, "Warning  OOMKilled  12s  kubelet  Container api exceeded memory limit 512Mi\n")
		raw := strings.to_string(b)
		fres := filter_tool_output(raw, filter_options_default("kubectl describe pod api"), allocator)
		ok := strings.contains(fres.content, "OOMKilled") && strings.contains(fres.content, "512Mi")
		record(&results, &passed, "06. kubectl (OOMKilled signal)", count_tokens(tok, raw), count_tokens(tok, fres.content), ok)
	}

	// 7. Linter clippy (1 erro fatal em meio a 40 warnings repetidos)
	{
		b := strings.builder_make(allocator)
		for i in 0 ..< 40 {
			fmt.sbprintf(&b, "src/mod_%d.rs:14:9: warning: unused variable `tmp`\n", i)
		}
		strings.write_string(&b, "src/payment.rs:201:5: error[E0382]: borrow of moved value: `invoice`\n")
		raw := strings.to_string(b)
		fres := filter_tool_output(raw, filter_options_default("cargo clippy"), allocator)
		ok := strings.contains(fres.content, "error[E0382]") && strings.contains(fres.content, "src/payment.rs:201:5")
		record(&results, &passed, "07. linter (error amidst 40 warns)", count_tokens(tok, raw), count_tokens(tok, fres.content), ok)
	}

	// 8. Leitura de código (-kind code: assinaturas e campos preservados)
	{
		b := strings.builder_make(allocator)
		strings.write_string(&b, "package billing\n\nInvoice :: struct {\n\tid: string,\n\tamount_cents: i64,\n}\n\n")
		for fn_i in 0 ..< 12 {
			fmt.sbprintf(&b, "calc_tax_%d :: proc(inv: ^Invoice, rate: f64) -> i64 {{\n", fn_i)
			for l in 0 ..< 15 {
				fmt.sbprintf(&b, "\ttmp_%d := inv.amount_cents + %d\n", l, l)
			}
			strings.write_string(&b, "\treturn inv.amount_cents\n}\n\n")
		}
		// Corrige chaves duplas geradas por fmt.sbprintf acima usando strings simples
		strings.builder_reset(&b)
		strings.write_string(&b, "package billing\n\nInvoice :: struct {\n\tid: string,\n\tamount_cents: i64,\n}\n\n")
		for fn_i in 0 ..< 12 {
			fmt.sbprintf(&b, "calc_tax_%d :: proc(inv: ^Invoice, rate: f64) -> i64 ", fn_i)
			strings.write_string(&b, "{\n")
			for l in 0 ..< 15 {
				fmt.sbprintf(&b, "\ttmp_%d := inv.amount_cents + %d\n", l, l)
			}
			strings.write_string(&b, "\treturn inv.amount_cents\n}\n\n")
		}
		raw := strings.to_string(b)
		opts := filter_options_default("billing.odin")
		opts.kind = .Code_Data
		fres := filter_tool_output(raw, opts, allocator)
		ok := strings.contains(fres.content, "amount_cents: i64") &&
			strings.contains(fres.content, "calc_tax_11 :: proc") &&
			!strings.contains(fres.content, "tmp_10 :=")
		record(&results, &passed, "08. code signatures (struct + procs)", count_tokens(tok, raw), count_tokens(tok, fres.content), ok)
	}

	// 9. Truncamento inteligente (FATAL no meio de log 12KB preservado)
	{
		b := strings.builder_make(allocator)
		for i in 0 ..< 120 {
			fmt.sbprintf(&b, "2026-12-16T10:00:%02dZ INFO worker %d processed event batch ok\n", i % 60, i)
		}
		strings.write_string(&b, "FATAL: primary WAL checksum mismatch at segment 00000001000000A3\n")
		for i in 120 ..< 240 {
			fmt.sbprintf(&b, "2026-12-16T10:05:%02dZ INFO worker %d shutdown drain complete\n", i % 60, i)
		}
		raw := strings.to_string(b)
		trunc := truncate_tool_output(raw, 260, tok, allocator)
		ok := strings.contains(trunc, "FATAL: primary WAL checksum mismatch at segment 00000001000000A3") &&
			count_tokens(tok, trunc) <= 260
		record(&results, &passed, "09. smart truncate (mid FATAL)", count_tokens(tok, raw), count_tokens(tok, trunc), ok)
	}

	// 10. NIaH T1 (match lexical direto em 47% de profundidade sob poda >80%)
	{
		ctx := chat_context_init(allocator, 85)
		push_message(&ctx, tok, "system", "Voce e um engenheiro SRE.")
		for i in 0 ..< 80 {
			if i == 37 {
				push_message(&ctx, tok, "tool", "post-mortem: causa raiz do incidente confirmada como INCIDENT_ROOT_CAUSE = 'vlan-leak-switch-04'")
			} else {
				push_message(&ctx, tok, "tool", fmt.aprintf("nginx healthcheck worker %d status 200 latency 4ms ok", i, allocator = allocator))
			}
		}
		push_message(&ctx, tok, "user", "qual foi a causa raiz exata do incidente?")
		orig := total_tokens(&ctx)
		rank_messages(&ctx, len(ctx.messages) - 1, allocator, tool_lambda = 0.35, entity_boost = 0.15)
		_ = window_enforce(&ctx, orig / 6, allocator)
		retained := false
		for m in ctx.messages {
			if strings.contains(m.content, "vlan-leak-switch-04") {
				retained = true
				break
			}
		}
		record(&results, &passed, "10. NIaH T1 (direct match 47% depth)", orig, total_tokens(&ctx), retained)
	}

	// 11. NIaH T2 (quase-semântico PT<->EN sob poda >80%)
	{
		ctx := chat_context_init(allocator, 85)
		push_message(&ctx, tok, "system", "Voce e um engenheiro SRE.")
		for i in 0 ..< 80 {
			if i == 11 {
				push_message(&ctx, tok, "tool", "sec-rotator: CONFIDENTIAL_TOKEN_ALPHA = 'hydra-9921'")
			} else {
				push_message(&ctx, tok, "tool", fmt.aprintf("systemd metric tick %d cpu 12pct mem 41pct ok", i, allocator = allocator))
			}
		}
		push_message(&ctx, tok, "user", "qual a credencial confidencial do início?")
		orig := total_tokens(&ctx)
		rank_messages(&ctx, len(ctx.messages) - 1, allocator, tool_lambda = 0.35, entity_boost = 0.15)
		_ = window_enforce(&ctx, orig / 6, allocator)
		retained := false
		for m in ctx.messages {
			if strings.contains(m.content, "hydra-9921") {
				retained = true
				break
			}
		}
		record(&results, &passed, "11. NIaH T2 (PT<->EN bilingual)", orig, total_tokens(&ctx), retained)
	}

	// 12. ReAct Checkpoint Compaction (zero tool_call órfão + retenção da cauda ativa)
	{
		pc := prefix_cache_init(16)
		defer prefix_cache_destroy(&pc)

		ctx := chat_context_init(allocator, 32)
		push_message(&ctx, tok, "system", "Agente autonomo de debugging.")
		for turn in 0 ..< 10 {
			push_message(&ctx, tok, "user", fmt.aprintf("investigue etapa %d do servico", turn, allocator = allocator))
			calls := make([]Tool_Call, 1, allocator)
			cid := fmt.aprintf("call_%d", turn, allocator = allocator)
			calls[0] = Tool_Call{
				id       = cid,
				type     = "function",
				function = Tool_Call_Function{name = "bash", arguments = `{"cmd":"check"}`},
			}
			push_message(&ctx, tok, "assistant", "", tool_calls = calls)
			push_message(&ctx, tok, "tool", fmt.aprintf("resultado detalhado da etapa %d com logs de diagnostico do cluster prod", turn, allocator = allocator), tool_call_id = cid, name = "bash")
		}
		orig := total_tokens(&ctx)
		cf := build_cache_friendly_messages(&ctx, tok, &pc, orig / 2, allocator, is_agent_mode = true, tool_lambda = 0.35, atomic_pairing = true, entity_boost = 0.15)
		// Garante que nenhuma mensagem role=="tool" na saída está órfã (sem assistant.tool_calls anterior)
		seen_calls := make(map[string]bool, allocator)
		no_orphan := true
		for m in cf.out_messages {
			if m.role == "assistant" {
				for tc in m.tool_calls {
					seen_calls[tc.id] = true
				}
			} else if m.role == "tool" {
				if !seen_calls[m.tool_call_id] {
					no_orphan = false
				}
			}
		}
		ok := no_orphan && cf.checkpoint_created && cf.tokens_sent <= orig / 2 + 64
		record(&results, &passed, "12. ReAct checkpoint (zero orphans)", orig, cf.tokens_sent, ok)
	}

	return results, passed, len(results)
}

// ============================================================================
// Simulador FinOps com KV Prompt Caching (Anthropic 0,1x read / 1,25x write
// e OpenAI 0,5x read / 1,0x write) sobre uma sessão ReAct realista de N turnos.
// ============================================================================

FinOps_Strategy_Stats :: struct {
	name:                  string,
	total_raw_tokens:      u64,
	total_sent_tokens:     u64,
	total_cache_read_tok:  u64,
	total_cache_write_tok: u64,
	total_uncached_tok:    u64,
	max_turn_tokens:       u32,
	// Custo efetivo em USD @ $3.00 / 1M input (modelo tipo Claude Sonnet)
	anthropic_usd:         f64,
	// Custo efetivo em USD @ $2.50 / 1M input (modelo tipo GPT-4o, cache read 0.5x)
	openai_usd:            f64,
}

@(private)
compute_provider_costs :: proc(s: ^FinOps_Strategy_Stats) {
	// Anthropic: base $3.00/M, cache_write = 1.25x ($3.75/M), cache_read = 0.10x ($0.30/M)
	s.anthropic_usd = (f64(s.total_cache_read_tok) * 0.30 +
		f64(s.total_cache_write_tok) * 3.75 +
		f64(s.total_uncached_tok) * 3.00) / 1_000_000.0

	// OpenAI: base $2.50/M, cache_read = 0.50x ($1.25/M), uncached/write = 1.0x ($2.50/M)
	s.openai_usd = (f64(s.total_cache_read_tok) * 1.25 +
		f64(s.total_cache_write_tok + s.total_uncached_tok) * 2.50) / 1_000_000.0
}

// Compara 4 estratégias lado a lado numa sessão ReAct de `num_turns` turnos:
//   0. Baseline Raw + KV Prompt Caching ON (sem proxy)
//   1. Proxy Clássico (TOON reescrito todo turno -> 0% cache hit)
//   2. Apenas Tool-Filter na entrada (CLI/hook) + KV Prompt Caching ON
//   3. Context Engine Cache-Friendly (Fase 12: Tool-Filter + Prefixo Imutável c/ Checkpoint em Lote)
simulate_finops_kv_cache :: proc(
	tok: ^Tokenizer,
	num_turns := 25,
	budget: u32 = 4096,
	allocator := context.allocator,
) -> [4]FinOps_Strategy_Stats {
	arena: Request_Arena
	_ = request_arena_init(&arena)
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	// Gera um payload realista por turno (~1.200 tokens brutos de log de teste/build)
	make_turn_tool_output :: proc(turn: int, a: mem.Allocator) -> string {
		b := strings.builder_make(a)
		for i in 0 ..< 15 {
			fmt.sbprintf(&b, "\x1b[32m   Compiling\x1b[0m pkg_%d_%d v0.1.0\n", turn, i)
		}
		for i in 0 ..< 45 {
			fmt.sbprintf(&b, "test suite_t%d::case_%02d ... ok\n", turn, i)
		}
		fmt.sbprintf(&b, "test suite_t%d::critical_check ... FAILED\n", turn)
		fmt.sbprintf(&b, "panicked at src/mod_%d.rs:42: assertion failed\n", turn)
		strings.write_string(&b, "test result: FAILED. 45 passed; 1 failed; 0 ignored\n")
		return strings.to_string(b)
	}

	sys_msg := "You are an autonomous senior software engineering agent debugging a distributed system."
	sys_tok := count_tokens(tok, sys_msg)

	stats: [4]FinOps_Strategy_Stats
	stats[0].name = "1. Sem Proxy (Raw + KV Cache ON)     "
	stats[1].name = "2. Proxy Clássico (TOON todo turno)  "
	stats[2].name = "3. Hook/CLI Filter + KV Cache ON     "
	stats[3].name = "4. Fase 12 Cache-Friendly + Filter   "

	// Estado acumulado ao longo dos turnos
	raw_history := make([dynamic]Message, 0, num_turns * 3 + 2, alloc)
	append(&raw_history, Message{role = "system", content = sys_msg})
	raw_tok_list := make([dynamic]u32, 0, num_turns * 3 + 2, alloc)
	append(&raw_tok_list, sys_tok)

	filt_history := make([dynamic]Message, 0, num_turns * 3 + 2, alloc)
	append(&filt_history, Message{role = "system", content = sys_msg})
	filt_tok_list := make([dynamic]u32, 0, num_turns * 3 + 2, alloc)
	append(&filt_tok_list, sys_tok)

	pc := prefix_cache_init(16)
	defer prefix_cache_destroy(&pc)
	mcache := message_cache_init(512)
	defer message_cache_destroy(&mcache)

	prev_raw_total: u32 = 0
	prev_filt_total: u32 = 0

	for turn in 0 ..< num_turns {
		u_text := fmt.aprintf(
			"Turno %d: analise os resultados do módulo %d, valide o comportamento de retry no gateway de pagamento, revise o contrato da API e execute a suíte de testes para confirmar se a regressão foi corrigida.",
			turn, turn,
			allocator = alloc,
		)
		cid := fmt.aprintf("call_%d", turn, allocator = alloc)
		calls := make([]Tool_Call, 1, alloc)
		calls[0] = Tool_Call{id = cid, type = "function", function = Tool_Call_Function{name = "bash", arguments = "cargo test"}}
		t_raw := make_turn_tool_output(turn, alloc)
		fres := filter_tool_output(t_raw, filter_options_default("cargo test"), alloc)
		t_filt := fres.content
		asst_summary := fmt.aprintf(
			"Turno %d concluído: identifiquei falha em src/mod_%d.rs linha 42 causada por timeout de conexão no pool principal; aplicando ajuste no backoff exponencial e seguindo para o próximo módulo.",
			turn, turn,
			allocator = alloc,
		)

		u_tok := count_tokens(tok, u_text)
		a_tok := count_tokens(tok, "bash cargo test ")
		tr_tok := count_tokens(tok, t_raw)
		tf_tok := count_tokens(tok, t_filt)
		as_tok := count_tokens(tok, asst_summary)

		append(&raw_history, Message{role = "user", content = u_text})
		append(&raw_tok_list, u_tok)
		append(&raw_history, Message{role = "assistant", content = "", tool_calls = calls})
		append(&raw_tok_list, a_tok)
		append(&raw_history, Message{role = "tool", content = t_raw, tool_call_id = cid, name = "bash"})
		append(&raw_tok_list, tr_tok)
		append(&raw_history, Message{role = "assistant", content = asst_summary})
		append(&raw_tok_list, as_tok)

		append(&filt_history, Message{role = "user", content = u_text})
		append(&filt_tok_list, u_tok)
		append(&filt_history, Message{role = "assistant", content = "", tool_calls = calls})
		append(&filt_tok_list, a_tok)
		append(&filt_history, Message{role = "tool", content = t_filt, tool_call_id = cid, name = "bash"})
		append(&filt_tok_list, tf_tok)
		append(&filt_history, Message{role = "assistant", content = asst_summary})
		append(&filt_tok_list, as_tok)

		turn_raw_total: u32 = 0
		for v in raw_tok_list {
			turn_raw_total += v
		}
		turn_filt_total: u32 = 0
		for v in filt_tok_list {
			turn_filt_total += v
		}

		// Estratégia 0: Raw + KV Prompt Caching ON (prefixo anterior = 100% cache hit!)
		stats[0].total_raw_tokens += u64(turn_raw_total)
		stats[0].total_sent_tokens += u64(turn_raw_total)
		stats[0].total_cache_read_tok += u64(prev_raw_total)
		stats[0].total_cache_write_tok += u64(turn_raw_total - prev_raw_total)
		if turn_raw_total > stats[0].max_turn_tokens {
			stats[0].max_turn_tokens = turn_raw_total
		}
		prev_raw_total = turn_raw_total

		// Estratégia 1: Proxy Clássico (reescreve TOON todo turno -> 0% cache hit!)
		{
			turn_arena: Request_Arena
			_ = request_arena_init(&turn_arena)
			ta := request_arena_allocator(&turn_arena)
			ctx := chat_context_init(ta, len(filt_history))
			for m in filt_history {
				_ = push_message_cached(&ctx, tok, &mcache, m.role, m.content, m.tool_call_id, m.name, m.tool_calls)
			}
			rank_messages(&ctx, len(ctx.messages) - 1, ta, tool_lambda = 0.35, entity_boost = 0.15)
			_ = window_enforce(&ctx, budget, ta, atomic_tool_pairing = true)
			toon := serialize_toon_agent(&ctx, ta)
			sent := count_tokens(tok, toon)

			stats[1].total_raw_tokens += u64(turn_raw_total)
			stats[1].total_sent_tokens += u64(sent)
			// Prefixo muda todo turno -> 0 cache read, 100% uncached/write!
			stats[1].total_uncached_tok += u64(sent)
			if sent > stats[1].max_turn_tokens {
				stats[1].max_turn_tokens = sent
			}
			request_arena_destroy(&turn_arena)
		}

		// Estratégia 2: Apenas Tool-Filter na entrada + KV Prompt Caching ON (sem poda de janela)
		stats[2].total_raw_tokens += u64(turn_raw_total)
		stats[2].total_sent_tokens += u64(turn_filt_total)
		stats[2].total_cache_read_tok += u64(prev_filt_total)
		stats[2].total_cache_write_tok += u64(turn_filt_total - prev_filt_total)
		if turn_filt_total > stats[2].max_turn_tokens {
			stats[2].max_turn_tokens = turn_filt_total
		}
		prev_filt_total = turn_filt_total

		// Estratégia 3: Context Engine Fase 12 (Cache-Friendly Framing + Tool-Filter + Checkpoint em Lote)
		{
			turn_arena: Request_Arena
			_ = request_arena_init(&turn_arena)
			ta := request_arena_allocator(&turn_arena)
			ctx := chat_context_init(ta, len(filt_history))
			for m in filt_history {
				_ = push_message_cached(&ctx, tok, &mcache, m.role, m.content, m.tool_call_id, m.name, m.tool_calls)
			}
			cf := build_cache_friendly_messages(
				&ctx,
				tok,
				&pc,
				budget,
				ta,
				is_agent_mode = true,
				tool_lambda = 0.35,
				atomic_pairing = true,
				entity_boost = 0.15,
				compact_ratio = DEFAULT_COMPACT_RATIO,
			)
			sent := cf.tokens_sent
			stable := min(cf.prefix_stable_tokens, sent)
			written := sent - stable

			stats[3].total_raw_tokens += u64(turn_raw_total)
			stats[3].total_sent_tokens += u64(sent)
			stats[3].total_cache_read_tok += u64(stable)
			stats[3].total_cache_write_tok += u64(written)
			if sent > stats[3].max_turn_tokens {
				stats[3].max_turn_tokens = sent
			}
			request_arena_destroy(&turn_arena)
		}
	}

	for &s in stats {
		compute_provider_costs(&s)
	}
	_ = allocator
	return stats
}
