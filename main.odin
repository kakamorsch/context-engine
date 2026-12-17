package main

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

import engine "src/engine"

Config :: struct {
	cmd:                    string, // "serve", "chat", "filter", "gain", "help"
	server_mode:            string, // "chat" ou "agent"
	port:                   int,
	upstream_url:           string,
	upstream_key:           string,
	budget:                 int,
	model:                  string,
	vocab_path:             string,
	max_tool_output_tokens: int,
	tool_recency_decay:     f32,
	atomic_tool_pairing:    bool,
	enable_tool_filter:     bool,
	disable_tool_filter:    bool,
	tee_dir:                string,
	metrics_file:           string,
	no_metrics:             bool,
	// Flags específicas de `filter`
	filter_cmd:             string,
	filter_file:            string,
	filter_kind:            string,
	filter_max_tokens:      int,
	filter_stats:           bool,
	filter_exact_bpe:       bool,
	// Flags específicas de `gain`
	gain_daily:             bool,
	gain_history:           bool,
	gain_cost_per_m:        f64,
	// Flags específicas de `init`
	init_target:            string, // "claude", "hermes", "pi", "pidotdev", "openclaw", "shell"
	init_write:             bool,   // false = dry-run/preview; true = grava em ~/.local/share/...
	// Flags específicas de `serve` cache incremental, concorrência & prompt caching (Fases 9–12)
	cache_size:             int,
	no_cache:               bool,
	single_thread:          bool,
	rules_file:             string, // arquivo de regras declarativas (Fase 10)
	cache_friendly:         bool,   // prefixo estável p/ KV Prompt Caching (Fase 12)
	no_cache_friendly:      bool,
	compact_ratio:          f32,    // alvo de histerese na compactação em lote (default: 0.60)
	// Flags específicas de `discover` (Fase 9)
	discover_path:          string,
	// Flags específicas de `run` (Fase 9)
	run_argv:               []string,
}

parse_env_or_default :: proc(env_name, def: string) -> string {
	val, ok := os.lookup_env(env_name, context.allocator)
	if ok && len(val) > 0 {
		return val
	}
	return def
}

parse_int_env_or_default :: proc(env_name: string, def: int) -> int {
	val, ok := os.lookup_env(env_name, context.allocator)
	if ok {
		if n, nok := strconv.parse_int(val); nok {
			return n
		}
	}
	return def
}

default_vocab_path :: proc() -> string {
	if env_v, ok := os.lookup_env("VOCAB_PATH", context.allocator); ok && len(env_v) > 0 {
		return env_v
	}
	if os.exists("data/vocab.bpe") {
		return "data/vocab.bpe"
	}
	if home, hok := os.lookup_env("HOME", context.allocator); hok && len(home) > 0 {
		global_v := fmt.aprintf("%s/.local/share/context-engine/vocab.bpe", strings.trim_right(home, "/"))
		if os.exists(global_v) {
			return global_v
		}
	}
	return "data/vocab.bpe"
}

parse_cli_args :: proc() -> Config {
	cfg := Config{
		cmd                    = "serve",
		server_mode            = parse_env_or_default("CE_MODE", parse_env_or_default("MODE", "chat")),
		port                   = parse_int_env_or_default("PORT", parse_int_env_or_default("CE_PORT", 8080)),
		upstream_url           = parse_env_or_default("UPSTREAM_URL", "http://localhost:11434/v1/chat/completions"),
		upstream_key           = parse_env_or_default("OPENAI_API_KEY", ""),
		budget                 = parse_int_env_or_default("CONTEXT_BUDGET", 4096),
		model                  = parse_env_or_default("DEFAULT_MODEL", "llama3"),
		vocab_path             = default_vocab_path(),
		max_tool_output_tokens = parse_int_env_or_default("MAX_TOOL_OUTPUT_TOKENS", 0),
		tool_recency_decay     = 0,
		atomic_tool_pairing    = false,
		tee_dir                = parse_env_or_default("CE_TEE_DIR", ""),
		metrics_file           = engine.telemetry_default_metrics_path(context.allocator),
		filter_kind            = "auto",
		gain_cost_per_m        = 0.30,
		init_target            = "claude",
		cache_size             = parse_int_env_or_default("CE_CACHE_SIZE", engine.DEFAULT_CACHE_CAPACITY),
		rules_file             = parse_env_or_default("CE_RULES_FILE", ""),
		cache_friendly         = parse_env_or_default("CE_CACHE_FRIENDLY", "") == "1",
		compact_ratio          = engine.DEFAULT_COMPACT_RATIO,
	}

	args := os.args[1:]
	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "serve" || arg == "chat" || arg == "filter" || arg == "run" || arg == "gain" || arg == "discover" || arg == "init" || arg == "help" {
			cfg.cmd = arg
			i += 1
			// Para `run`, consome apenas flags conhecidas do engine antes do comando alvo
			if arg == "run" {
				for i < len(args) {
					a := args[i]
					if a == "--" {
						i += 1
						break
					}
					if a == "-stats" || a == "--stats" {
						cfg.filter_stats = true
						i += 1
					} else if a == "-exact-bpe" || a == "--exact-bpe" {
						cfg.filter_exact_bpe = true
						i += 1
					} else if a == "-no-metrics" || a == "--no-metrics" {
						cfg.no_metrics = true
						i += 1
					} else if (a == "-kind" || a == "--kind") && i + 1 < len(args) {
						cfg.filter_kind = args[i + 1]
						i += 2
					} else if (a == "-max-tokens" || a == "--max-tokens") && i + 1 < len(args) {
						if mt, ok := strconv.parse_int(args[i + 1]); ok {
							cfg.filter_max_tokens = mt
						}
						i += 2
					} else if (a == "-tee-dir" || a == "--tee-dir") && i + 1 < len(args) {
						cfg.tee_dir = args[i + 1]
						i += 2
					} else if (a == "-metrics-file" || a == "--metrics-file") && i + 1 < len(args) {
						cfg.metrics_file = args[i + 1]
						i += 2
					} else if (a == "-vocab" || a == "--vocab") && i + 1 < len(args) {
						cfg.vocab_path = args[i + 1]
						i += 2
					} else if (a == "-rules" || a == "--rules") && i + 1 < len(args) {
						cfg.rules_file = args[i + 1]
						i += 2
					} else {
						break
					}
				}
				if i < len(args) {
					cfg.run_argv = args[i:]
				}
				break
			}
			continue
		}
		if arg == "-h" || arg == "--help" {
			cfg.cmd = "help"
			i += 1
			continue
		}
		if (arg == "-mode" || arg == "--mode") && i + 1 < len(args) {
			cfg.server_mode = args[i + 1]
			i += 2
			continue
		}
		if (arg == "-port" || arg == "--port") && i + 1 < len(args) {
			if p, ok := strconv.parse_int(args[i + 1]); ok {
				cfg.port = p
			}
			i += 2
			continue
		}
		if (arg == "-upstream" || arg == "--upstream") && i + 1 < len(args) {
			cfg.upstream_url = args[i + 1]
			i += 2
			continue
		}
		if (arg == "-api-key" || arg == "--api-key") && i + 1 < len(args) {
			cfg.upstream_key = args[i + 1]
			i += 2
			continue
		}
		if (arg == "-budget" || arg == "--budget") && i + 1 < len(args) {
			if b, ok := strconv.parse_int(args[i + 1]); ok {
				cfg.budget = b
			}
			i += 2
			continue
		}
		if (arg == "-model" || arg == "--model") && i + 1 < len(args) {
			cfg.model = args[i + 1]
			i += 2
			continue
		}
		if (arg == "-vocab" || arg == "--vocab") && i + 1 < len(args) {
			cfg.vocab_path = args[i + 1]
			i += 2
			continue
		}
		if (arg == "-max-tool-tokens" || arg == "--max-tool-tokens") && i + 1 < len(args) {
			if mtt, ok := strconv.parse_int(args[i + 1]); ok {
				cfg.max_tool_output_tokens = mtt
			}
			i += 2
			continue
		}
		if (arg == "-tool-decay" || arg == "--tool-decay") && i + 1 < len(args) {
			if td, ok := strconv.parse_f32(args[i + 1]); ok {
				cfg.tool_recency_decay = td
			}
			i += 2
			continue
		}
		if arg == "-tool-filter" || arg == "--tool-filter" {
			cfg.enable_tool_filter = true
			i += 1
			continue
		}
		if arg == "-no-tool-filter" || arg == "--no-tool-filter" {
			cfg.disable_tool_filter = true
			i += 1
			continue
		}
		if (arg == "-tee-dir" || arg == "--tee-dir") && i + 1 < len(args) {
			cfg.tee_dir = args[i + 1]
			i += 2
			continue
		}
		if (arg == "-metrics-file" || arg == "--metrics-file") && i + 1 < len(args) {
			cfg.metrics_file = args[i + 1]
			i += 2
			continue
		}
		if arg == "-no-metrics" || arg == "--no-metrics" {
			cfg.no_metrics = true
			i += 1
			continue
		}
		if (arg == "-cmd" || arg == "--cmd") && i + 1 < len(args) {
			cfg.filter_cmd = args[i + 1]
			i += 2
			continue
		}
		if (arg == "-file" || arg == "--file") && i + 1 < len(args) {
			cfg.filter_file = args[i + 1]
			i += 2
			continue
		}
		if (arg == "-kind" || arg == "--kind") && i + 1 < len(args) {
			cfg.filter_kind = args[i + 1]
			i += 2
			continue
		}
		if (arg == "-max-tokens" || arg == "--max-tokens") && i + 1 < len(args) {
			if mt, ok := strconv.parse_int(args[i + 1]); ok {
				cfg.filter_max_tokens = mt
			}
			i += 2
			continue
		}
		if arg == "-stats" || arg == "--stats" {
			cfg.filter_stats = true
			i += 1
			continue
		}
		if arg == "-exact-bpe" || arg == "--exact-bpe" {
			cfg.filter_exact_bpe = true
			i += 1
			continue
		}
		if arg == "-daily" || arg == "--daily" {
			cfg.gain_daily = true
			i += 1
			continue
		}
		if arg == "-history" || arg == "--history" {
			cfg.gain_history = true
			i += 1
			continue
		}
		if (arg == "-cost-per-m" || arg == "--cost-per-m") && i + 1 < len(args) {
			if c, ok := strconv.parse_f64(args[i + 1]); ok {
				cfg.gain_cost_per_m = c
			}
			i += 2
			continue
		}
		if (arg == "-target" || arg == "--target") && i + 1 < len(args) {
			cfg.init_target = args[i + 1]
			i += 2
			continue
		}
		if arg == "-g" || arg == "--global" || arg == "-write" || arg == "--write" {
			cfg.init_write = true
			i += 1
			continue
		}
		if (arg == "-cache-size" || arg == "--cache-size") && i + 1 < len(args) {
			if cs, ok := strconv.parse_int(args[i + 1]); ok {
				cfg.cache_size = cs
			}
			i += 2
			continue
		}
		if arg == "-no-cache" || arg == "--no-cache" {
			cfg.no_cache = true
			i += 1
			continue
		}
		if (arg == "-path" || arg == "--path") && i + 1 < len(args) {
			cfg.discover_path = args[i + 1]
			i += 2
			continue
		}
		if (arg == "-rules" || arg == "--rules") && i + 1 < len(args) {
			cfg.rules_file = args[i + 1]
			i += 2
			continue
		}
		if arg == "-single-thread" || arg == "--single-thread" {
			cfg.single_thread = true
			i += 1
			continue
		}
		if arg == "-cache-friendly" || arg == "--cache-friendly" {
			cfg.cache_friendly = true
			i += 1
			continue
		}
		if arg == "-no-cache-friendly" || arg == "--no-cache-friendly" {
			cfg.no_cache_friendly = true
			i += 1
			continue
		}
		if (arg == "-compact-ratio" || arg == "--compact-ratio") && i + 1 < len(args) {
			if cr, ok := strconv.parse_f32(args[i + 1]); ok {
				cfg.compact_ratio = cr
			}
			i += 2
			continue
		}
		i += 1
	}

	if cfg.server_mode == "agent" {
		cfg.atomic_tool_pairing = true
		if !cfg.disable_tool_filter {
			cfg.enable_tool_filter = true
		}
		if !cfg.no_cache_friendly {
			cfg.cache_friendly = true
		}
		if cfg.max_tool_output_tokens == 0 {
			cfg.max_tool_output_tokens = 1024
		}
		if cfg.tool_recency_decay == 0 {
			cfg.tool_recency_decay = 0.35
		}
	}

	return cfg
}

print_help :: proc() {
	fmt.println("Context Engine v1.5 — Harness de ultra-performance para contexto de LLMs")
	fmt.println("\nUso:")
	fmt.println("  context-engine [comando] [flags]")
	fmt.println("\nComandos:")
	fmt.println("  serve       Inicia o servidor proxy HTTP drop-in concorrente (/v1/chat/completions, /v1/models, /stats, /health)")
	fmt.println("  chat        Inicia o modo interativo estilo REPL no terminal")
	fmt.println("  run         Executa um comando diretamente, filtra stdout+stderr e preserva exit code (estilo rtk <cmd>)")
	fmt.println("  filter      Filtra e compacta saída de terminal/ferramenta/código via stdin ou -file (estilo RTK)")
	fmt.println("  gain        Exibe dashboard de economia de tokens (BPE exato) e custo estimado")
	fmt.println("  discover    Audita histórico de shell / sessões JSONL buscando oportunidades perdidas de economia")
	fmt.println("  init        Gera/instala integrações para Claude Code, Antigravity (agy), Kimi, Hermes, pi.dev, OpenClaw ou Shell")
	fmt.println("  help        Exibe esta mensagem de ajuda")
	fmt.println("\nFlags gerais / serve:")
	fmt.println("  -port <num>            Porta do servidor (default: 8080 ou $PORT)")
	fmt.println("  -upstream <url>        URL de chat completions (default: http://localhost:11434/v1/chat/completions)")
	fmt.println("  -api-key <key>         Bearer token de autenticação (default: $OPENAI_API_KEY)")
	fmt.println("  -budget <tokens>       Orçamento máximo de tokens (default: 4096)")
	fmt.println("  -model <nome>          Modelo upstream padrão e anunciado em /v1/models (default: llama3)")
	fmt.println("  -vocab <path>          Caminho do vocabulário BPE (default: data/vocab.bpe)")
	fmt.println("  -mode <chat|agent>     Perfil: chat ou agent (Hermes/Pi/OpenClaw/ReAct) (default: chat)")
	fmt.println("  -max-tool-tokens <num> Limite máximo de tokens por output de tool (default: 1024 em agent)")
	fmt.println("  -tool-decay <f32>      Taxa de decaimento temporal para role=tool (default: 0.35 em agent)")
	fmt.println("  -tool-filter           Ativa filtro determinístico RTK-style para role=tool (default: on em agent)")
	fmt.println("  -rules <path>          Arquivo de regras declarativas customizadas (default: $CE_RULES_FILE)")
	fmt.println("  -cache-friendly        Preserva prefixo imutável p/ KV Prompt Caching com checkpoints em lote (default: on em agent)")
	fmt.println("  -no-cache-friendly     Força re-serialização TOON a cada turno (desabilita checkpoints estáveis)")
	fmt.println("  -compact-ratio <f32>   Alvo de histerese na compactação em lote (default: 0.60)")
	fmt.println("  -cache-size <slots>    Capacidade do cache incremental de BPE/Term_Stats (default: 2048)")
	fmt.println("  -no-cache              Desabilita cache incremental no servidor proxy")
	fmt.println("  -single-thread         Desabilita atendimento multi-thread no servidor proxy")
	fmt.println("  -tee-dir <dir>         Diretório para salvar outputs brutos comprimidos (lazy-load recovery)")
	fmt.println("  -metrics-file <path>   Arquivo TSV de telemetria (default: ~/.local/share/context-engine/metrics.tsv)")
	fmt.println("  -no-metrics            Desabilita gravação de métricas em disco")
	fmt.println("\nFlags de run / filter:")
	fmt.println("  context-engine run [-stats] [-rules FILE] [-max-tokens N] [-tee-dir DIR] [--] <comando> [args...]")
	fmt.println("  -cmd <hint>            Pista do comando para filter (ex: \"cargo test\", \"git status\", \"docker build\")")
	fmt.println("  -file <path>           Lê entrada de arquivo ao invés de stdin (filter)")
	fmt.println("  -kind <tipo>           Tipo: auto, generic, test, git, json, code, infra, linter, raw (default: auto)")
	fmt.println("  -max-tokens <num>      Trunca saída preservando head/erros/tail se exceder limite BPE")
	fmt.println("  -exact-bpe             Carrega vocab.bpe para contagem exata (default: fast est <2ms; auto-on com -max-tokens)")
	fmt.println("  -stats                 Imprime resumo de economia e latência em stderr")
	fmt.println("\nFlags de gain / discover:")
	fmt.println("  -daily                 Exibe quebra diária de economia (gain)")
	fmt.println("  -history               Exibe os últimos 15 eventos registrados (gain)")
	fmt.println("  -path <dir|file>       Caminho para auditar em discover (default: shell history + ~/.claude/projects)")
	fmt.println("  -cost-per-m <usd>      Preço por milhão de input tokens (default: 0.30)")
	fmt.println("\nFlags de init:")
	fmt.println("  -target <tipo>         Alvo: claude, agy (antigravity), kimi, hermes, pi (pidotdev), openclaw, shell (default: claude)")
	fmt.println("  -g / -write            Grava scripts/configs em ~/.local/share/context-engine/ (default: preview)")
}

parse_filter_kind :: proc(s: string) -> engine.Filter_Kind {
	switch strings.to_lower(s, context.temp_allocator) {
	case "generic":
		return .Generic
	case "test":
		return .Test_Log
	case "git":
		return .Git_Output
	case "json":
		return .Json_Data
	case "code":
		return .Code_Data
	case "infra":
		return .Infra_Log
	case "linter", "lint":
		return .Linter_Log
	case "raw":
		return .Raw
	case:
		return .Auto
	}
}

run_filter :: proc(cfg: Config) {
	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		fmt.eprintln("Erro: falha ao inicializar arena")
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	raw_bytes: []u8
	read_err: os.Error
	if len(cfg.filter_file) > 0 {
		raw_bytes, read_err = os.read_entire_file_from_path(cfg.filter_file, alloc)
	} else {
		raw_bytes, read_err = os.read_entire_file_from_file(os.stdin, alloc)
	}
	if read_err != nil {
		fmt.eprintfln("Erro ao ler entrada: %v", read_err)
		return
	}

	input := string(raw_bytes)

	// Carrega tokenizer BPE apenas se -max-tokens ou -exact-bpe forem solicitados,
	// mantendo latência de cold-start do CLI filter em ~1ms (como hook de shell).
	tok: engine.Tokenizer
	tok_ok := false
	if cfg.filter_max_tokens > 0 || cfg.filter_exact_bpe {
		tok, tok_ok = engine.tokenizer_load(cfg.vocab_path)
	}
	defer if tok_ok {
		engine.tokenizer_destroy(&tok)
	}

	rules_set: engine.Rule_Set
	rules_ptr: ^engine.Rule_Set = nil
	if len(cfg.rules_file) > 0 {
		if rs, rok := engine.rule_set_load(cfg.rules_file, alloc); rok {
			rules_set = rs
			rules_ptr = &rules_set
		}
	}

	t_start := time.now()

	opts := engine.filter_options_default(cfg.filter_cmd)
	opts.kind = parse_filter_kind(cfg.filter_kind)
	opts.rules = rules_ptr
	fres := engine.filter_tool_output(input, opts, alloc)
	out := fres.content

	orig_tokens: u32
	final_tokens: u32
	if tok_ok {
		orig_tokens = engine.count_tokens(&tok, input)
		if cfg.filter_max_tokens > 0 {
			out = engine.truncate_tool_output(out, cfg.filter_max_tokens, &tok, alloc)
		}
		final_tokens = engine.count_tokens(&tok, out)
	} else {
		orig_tokens = u32((len(input) + 3) / 4)
		final_tokens = u32((len(out) + 3) / 4)
	}

	// Tee recovery se habilitado e houve redução relevante
	if len(cfg.tee_dir) > 0 && len(out) < len(input) {
		label := (len(cfg.filter_cmd) > 0) ? cfg.filter_cmd : "stdin"
		if tee_path, saved := engine.tee_save_raw(cfg.tee_dir, label, input, alloc); saved {
			out = engine.tee_append_pointer(out, tee_path, orig_tokens, alloc)
			if tok_ok {
				final_tokens = engine.count_tokens(&tok, out)
			}
		}
	}

	elapsed_us := u64(time.duration_microseconds(time.since(t_start)))

	// Emite resultado filtrado no stdout
	_, _ = os.write_string(os.stdout, out)
	if len(out) > 0 && out[len(out) - 1] != '\n' {
		_, _ = os.write_string(os.stdout, "\n")
	}

	// Persiste telemetria
	if !cfg.no_metrics && len(cfg.metrics_file) > 0 && orig_tokens > 0 {
		store := engine.Telemetry_Store{metrics_path = cfg.metrics_file}
		label := (len(cfg.filter_cmd) > 0) ? cfg.filter_cmd : (len(cfg.filter_file) > 0 ? cfg.filter_file : "stdin")
		engine.telemetry_record_event(&store, engine.Telemetry_Record{
			timestamp_unix      = time.to_unix_seconds(time.now()),
			mode                = "filter",
			label               = label,
			tokens_original     = u64(orig_tokens),
			tokens_after_filter = u64(final_tokens),
			tokens_after_prune  = u64(final_tokens),
			tokens_final        = u64(final_tokens),
			elapsed_us          = elapsed_us,
		}, alloc)
	}

	if cfg.filter_stats {
		saved := int(orig_tokens) - int(final_tokens)
		if saved < 0 {
			saved = 0
		}
		pct: f64 = 0.0
		if orig_tokens > 0 {
			pct = f64(saved) / f64(orig_tokens) * 100.0
		}
		tok_mode := tok_ok ? "BPE" : "est"
		fmt.eprintfln(
			"[context-engine filter] kind=%v | %d -> %d tok (%s, -%.1f%%) | %d -> %d B | %d us",
			fres.kind_applied,
			orig_tokens,
			final_tokens,
			tok_mode,
			pct,
			len(input),
			len(out),
			elapsed_us,
		)
	}
}

print_ascii_bar :: proc(pct: f64, width := 32) {
	filled := int(pct / 100.0 * f64(width))
	if filled < 0 {
		filled = 0
	}
	if filled > width {
		filled = width
	}
	fmt.print("[")
	for i in 0 ..< width {
		if i < filled {
			fmt.print("█")
		} else {
			fmt.print("░")
		}
	}
	fmt.print("]")
}

run_gain :: proc(cfg: Config) {
	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		fmt.eprintln("Erro: falha ao inicializar arena")
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	records, ok := engine.telemetry_load_records(cfg.metrics_file, alloc)
	if !ok || len(records) == 0 {
		fmt.printfln("Nenhuma métrica encontrada em '%s'.", cfg.metrics_file)
		fmt.println("Execute requisições via `context-engine serve` ou `context-engine filter` primeiro.")
		return
	}

	summary := engine.telemetry_aggregate(records[:])
	pct := engine.telemetry_saved_percent(summary)
	avg_us := engine.telemetry_avg_elapsed_us(summary)
	usd_saved := f64(summary.tokens_saved_total) / 1_000_000.0 * cfg.gain_cost_per_m

	fmt.println("\x1b[1;36m==========================================================\x1b[0m")
	fmt.println("\x1b[1;36m  Context Engine — Token Savings Analytics (`gain`)       \x1b[0m")
	fmt.println("\x1b[1;36m==========================================================\x1b[0m")
	fmt.printfln("Fonte:             %s", cfg.metrics_file)
	fmt.printfln("Eventos totais:    %d", summary.total_requests)
	fmt.printfln("Tokens originais:  %d", summary.tokens_original)
	fmt.printfln("Tokens finais:     %d", summary.tokens_final)
	fmt.printf("Tokens salvos:     \x1b[1;32m%d (%.1f%%)\x1b[0m  ", summary.tokens_saved_total, pct)
	print_ascii_bar(pct, 24)
	fmt.println()
	fmt.println("\nQuebra por estágio:")
	fmt.printfln("  • Filtro de ferramentas (RTK-style): %d tokens", summary.tokens_saved_filter)
	fmt.printfln("  • Poda BM25 + Janela deslizante:     %d tokens", summary.tokens_saved_prune)
	fmt.printfln("  • Compactação sintática TOON:        %d tokens", summary.tokens_saved_toon)
	if summary.prefix_stable_tokens > 0 {
		fmt.printfln("  • Prefixo estável (KV Prompt Cache): %d tokens (%.1f%% do enviado)",
			summary.prefix_stable_tokens, engine.telemetry_prefix_stable_percent(summary))
	}
	fmt.printfln("\nLatência média interna: %.1f us", avg_us)
	fmt.printfln("Economia estimada (@ $%.2f / 1M input tok): \x1b[1;32m$%.4f\x1b[0m", cfg.gain_cost_per_m, usd_saved)

	if cfg.gain_daily {
		Day_Bucket :: struct {
			day:     string,
			summary: engine.Telemetry_Summary,
		}
		day_map := make(map[string]int, alloc)
		days := make([dynamic]Day_Bucket, 0, 16, alloc)

		for rec in records {
			t := time.unix(rec.timestamp_unix, 0)
			y, m, d := time.date(t)
			day_str := fmt.aprintf("%04d-%02d-%02d", y, int(m), d, allocator = alloc)
			if idx, exists := day_map[day_str]; exists {
				engine.telemetry_accumulate_record(&days[idx].summary, rec)
			} else {
				day_map[day_str] = len(days)
				b := Day_Bucket{day = day_str}
				engine.telemetry_accumulate_record(&b.summary, rec)
				append(&days, b)
			}
		}
		slice.sort_by(days[:], proc(a, b: Day_Bucket) -> bool { return a.day < b.day })

		fmt.println("\n--- Quebra Diária ---")
		fmt.println("Data        | Reqs | Original | Final   | Salvos   | %     | Lat(us)")
		fmt.println("------------|------|----------|---------|----------|-------|--------")
		for d in days {
			fmt.printfln(
				"%s  | %-4d | %-8d | %-7d | %-8d | %4.1f%% | %.1f",
				d.day,
				d.summary.total_requests,
				d.summary.tokens_original,
				d.summary.tokens_final,
				d.summary.tokens_saved_total,
				engine.telemetry_saved_percent(d.summary),
				engine.telemetry_avg_elapsed_us(d.summary),
			)
		}
	}

	if cfg.gain_history {
		fmt.println("\n--- Últimos Eventos ---")
		start := 0
		if len(records) > 15 {
			start = len(records) - 15
		}
		fmt.println("Modo   | Label                | Orig    -> Final   | Salvo | Lat(us)")
		fmt.println("-------|----------------------|--------------------|-------|--------")
		for rec in records[start:] {
			saved: u64 = 0
			if rec.tokens_original > rec.tokens_final {
				saved = rec.tokens_original - rec.tokens_final
			}
			rpct: f64 = 0
			if rec.tokens_original > 0 {
				rpct = f64(saved) / f64(rec.tokens_original) * 100.0
			}
			lbl := rec.label
			if len(lbl) > 20 {
				lbl = lbl[:20]
			}
			fmt.printfln(
				"%-6s | %-20s | %-7d -> %-7d | %4.1f%% | %d",
				rec.mode,
				lbl,
				rec.tokens_original,
				rec.tokens_final,
				rpct,
				rec.elapsed_us,
			)
		}
	}
}

run_chat :: proc(cfg: Config) {
	tok, ok := engine.tokenizer_load(cfg.vocab_path)
	if !ok {
		fmt.eprintfln("Erro: falha ao carregar vocab em '%s'", cfg.vocab_path)
		return
	}
	defer engine.tokenizer_destroy(&tok)

	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		fmt.eprintln("Erro: falha ao inicializar arena")
		return
	}
	defer engine.request_arena_destroy(&arena)

	alloc := engine.request_arena_allocator(&arena)
	ctx := engine.chat_context_init(alloc)

	fmt.println("\x1b[1;36m====================================================\x1b[0m")
	fmt.println("\x1b[1;36m  Context Engine v1.1 — Modo Chat Interativo (CLI) \x1b[0m")
	fmt.println("\x1b[1;36m====================================================\x1b[0m")
	fmt.printfln("Upstream:  %s", cfg.upstream_url)
	fmt.printfln("Modelo:    %s", cfg.model)
	fmt.printfln("Orçamento: %d tokens", cfg.budget)
	fmt.println("Comandos:  /context (ver TOON), /stats, /clear, /exit\n")

	buf: [4096]u8
	for {
		fmt.print("\x1b[1;34mVocê>\x1b[0m ")
		n, err := os.read(os.stdin, buf[:])
		if err != nil || n == 0 {
			break
		}
		line := strings.trim_space(string(buf[:n]))
		if len(line) == 0 {
			continue
		}

		if line == "/exit" || line == "/quit" {
			fmt.println("Encerrando sessão.")
			break
		}
		if line == "/clear" {
			engine.request_arena_reset(&arena)
			ctx = engine.chat_context_init(alloc)
			fmt.println("\x1b[33mHistórico limpo.\x1b[0m\n")
			continue
		}
		if line == "/context" {
			toon := engine.serialize_toon(&ctx, alloc)
			fmt.printfln("\x1b[33m--- Payload TOON (%d tokens) ---\n%s\x1b[0m\n", engine.count_tokens(&tok, toon), toon)
			continue
		}
		if line == "/stats" {
			fmt.printfln("\x1b[33mMensagens: %d | Tokens: %d / %d\x1b[0m\n", len(ctx.messages), engine.total_tokens(&ctx), cfg.budget)
			continue
		}

		// Ingestão da mensagem do usuário
		engine.push_message(&ctx, &tok, "user", line)

		// Relevância BM25 + Poda da Janela
		if len(ctx.messages) > 1 {
			engine.rank_messages(&ctx, len(ctx.messages) - 1, alloc)
			pruned := engine.window_enforce(&ctx, u32(cfg.budget), alloc)
			if pruned > 0 {
				fmt.printfln("\x1b[90m[Janela: %d mensagens podadas por score BM25]\x1b[0m", pruned)
			}
		}

		fmt.print("\x1b[1;32mAssistente>\x1b[0m ")
		status, stream_ok := engine.stream_turn(
			&ctx,
			&tok,
			cfg.upstream_url,
			cfg.upstream_key,
			cfg.model,
			on_text = proc(user: rawptr, text: string) {
				fmt.print(text)
			},
		)
		fmt.println()
		if !stream_ok {
			fmt.printfln("\x1b[31m[Erro: status %d do upstream]\x1b[0m", status)
		}
		fmt.printfln("\x1b[90m[%d msgs | %d tokens retidos]\x1b[0m\n", len(ctx.messages), engine.total_tokens(&ctx))
	}
}

run_serve :: proc(cfg: Config) {
	tok, ok := engine.tokenizer_load(cfg.vocab_path)
	if !ok {
		fmt.eprintfln("Erro: falha ao carregar vocab em '%s'", cfg.vocab_path)
		return
	}
	defer engine.tokenizer_destroy(&tok)

	telemetry_store := engine.Telemetry_Store{
		metrics_path = cfg.no_metrics ? "" : cfg.metrics_file,
	}

	msg_cache: engine.Message_Cache
	cache_ptr: ^engine.Message_Cache = nil
	tf_cache: engine.Tool_Filter_Cache
	tf_cache_ptr: ^engine.Tool_Filter_Cache = nil
	if !cfg.no_cache && cfg.cache_size > 0 {
		msg_cache = engine.message_cache_init(cfg.cache_size)
		cache_ptr = &msg_cache
		tf_cache = engine.tool_filter_cache_init(min(cfg.cache_size, 512))
		tf_cache_ptr = &tf_cache
	}
	defer if cache_ptr != nil {
		engine.message_cache_destroy(cache_ptr)
	}
	defer if tf_cache_ptr != nil {
		engine.tool_filter_cache_destroy(tf_cache_ptr)
	}

	prefix_cache: engine.Prefix_Cache
	prefix_cache_ptr: ^engine.Prefix_Cache = nil
	cache_friendly_active := cfg.cache_friendly && !cfg.no_cache_friendly
	if cache_friendly_active {
		prefix_cache = engine.prefix_cache_init()
		prefix_cache_ptr = &prefix_cache
	}
	defer if prefix_cache_ptr != nil {
		engine.prefix_cache_destroy(prefix_cache_ptr)
	}

	rules_set: engine.Rule_Set
	rules_ptr: ^engine.Rule_Set = nil
	if len(cfg.rules_file) > 0 {
		if rs, rok := engine.rule_set_load(cfg.rules_file); rok {
			rules_set = rs
			rules_ptr = &rules_set
		} else {
			fmt.eprintfln("Aviso: falha ao carregar regras em '%s'", cfg.rules_file)
		}
	}
	defer if rules_ptr != nil {
		engine.rule_set_destroy(rules_ptr)
	}

	server_cfg := engine.Server_Config{
		port                   = cfg.port,
		upstream_url           = cfg.upstream_url,
		upstream_key           = cfg.upstream_key,
		default_budget         = cfg.budget,
		tokenizer              = &tok,
		mode                   = cfg.server_mode,
		max_tool_output_tokens = cfg.max_tool_output_tokens,
		tool_recency_decay     = cfg.tool_recency_decay,
		atomic_tool_pairing    = cfg.atomic_tool_pairing,
		enable_tool_filter     = cfg.enable_tool_filter && !cfg.disable_tool_filter,
		tee_dir                = cfg.tee_dir,
		telemetry              = &telemetry_store,
		cache                  = cache_ptr,
		default_model          = cfg.model,
		concurrent             = !cfg.single_thread,
		rules                  = rules_ptr,
		tool_filter_cache      = tf_cache_ptr,
		prefix_cache           = prefix_cache_ptr,
		cache_friendly         = cache_friendly_active,
		compact_ratio          = cfg.compact_ratio,
	}

	fmt.println("\x1b[1;32m====================================================\x1b[0m")
	fmt.println("\x1b[1;32m  Context Engine v1.5 — Servidor Proxy Drop-in     \x1b[0m")
	fmt.println("\x1b[1;32m====================================================\x1b[0m")
	fmt.printfln("Porta:     :%d (rotas: /v1/chat/completions, /v1/models, /stats, /health)", cfg.port)
	fmt.printfln("Upstream:  %s", cfg.upstream_url)
	fmt.printfln("Modelo:    %s (anunciado em /v1/models com context_length=128000)", cfg.model)
	fmt.printfln("Orçamento: %d tokens", cfg.budget)
	fmt.printfln("Vocab:     %s", cfg.vocab_path)
	fmt.printfln("Modo HTTP: %s", server_cfg.concurrent ? "multi-thread concorrente" : "single-thread")
	fmt.printfln("KV Prefix: %s", cache_friendly_active ? fmt.tprintf("cache-friendly (checkpoints em lote %.0f%%)", cfg.compact_ratio * 100.0) : "TOON por turno (clássico)")
	if rules_ptr != nil {
		fmt.printfln("Regras:    %d regra(s) carregada(s) de %s", len(rules_ptr.rules), cfg.rules_file)
	}
	if cache_ptr != nil {
		fmt.printfln("Cache:     %d slots (tokenização incremental ativa)", len(cache_ptr.entries))
	} else {
		fmt.println("Cache:     desabilitado")
	}
	if cfg.server_mode == "agent" {
		fmt.printfln(
			"Perfil:    AGENT (poda atômica, tool-filter=%v, decay %.2f, max tool %d tok)",
			server_cfg.enable_tool_filter,
			cfg.tool_recency_decay,
			cfg.max_tool_output_tokens,
		)
	} else {
		fmt.printfln("Perfil:    CHAT (tool-filter=%v)", server_cfg.enable_tool_filter)
	}
	if len(cfg.tee_dir) > 0 {
		fmt.printfln("Tee dir:   %s (recovery ativo)", cfg.tee_dir)
	}
	if !cfg.no_metrics {
		fmt.printfln("Métricas:  %s", cfg.metrics_file)
	}
	fmt.println("Pronto para receber requisições OpenAI-compatible...\n")

	err := engine.server_listen_and_serve(&server_cfg)
	if err != nil {
		fmt.eprintfln("Erro ao executar servidor: %v", err)
	}
}

run_init :: proc(cfg: Config) {
	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		fmt.eprintln("Erro: falha ao inicializar arena")
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	bin_path := (len(os.args) > 0) ? os.args[0] : "context-engine"
	opts := engine.Hook_Options{
		binary_path = bin_path,
		tee_dir     = cfg.tee_dir,
		proxy_port  = cfg.port,
		budget      = (cfg.budget > 0) ? cfg.budget : 8192,
		model_id    = cfg.model,
	}

	target := strings.to_lower(cfg.init_target, alloc)
	switch target {
	case "shell":
		fmt.print(engine.generate_shell_init(opts, alloc))
	case "hermes":
		if cfg.init_write {
			home, hok := os.lookup_env("HOME", alloc)
			if !hok || len(home) == 0 {
				fmt.eprintln("Erro: variável HOME não definida")
				return
			}
			if gpath, ok := engine.install_hermes_integration(home, opts, alloc); ok {
				fmt.printfln("Integração Hermes salva em: %s", gpath)
			} else {
				fmt.eprintln("Erro: falha ao gravar integração Hermes")
			}
		} else {
			fmt.print(engine.generate_hermes_config(opts, alloc))
		}
	case "pi", "pidotdev", "pi.dev":
		if cfg.init_write {
			home, hok := os.lookup_env("HOME", alloc)
			if !hok || len(home) == 0 {
				fmt.eprintln("Erro: variável HOME não definida")
				return
			}
			mpath, epath, ok := engine.install_pi_integration(home, opts, alloc)
			if !ok {
				fmt.eprintln("Erro: falha ao gravar integração pi.dev")
				return
			}
			fmt.printfln("Provider snippet salvo em: %s  (mescle em ~/.pi/agent/models.json)", mpath)
			fmt.printfln("Extensão TypeScript em:    %s  (copie para ~/.pi/agent/extensions/context-engine.ts e rode /reload)", epath)
		} else {
			fmt.println("# Preview da integração pi.dev / pidotdev (use `-g` para gravar arquivos)")
			fmt.println("\n--- ~/.pi/agent/models.json (provider proxy) ---")
			fmt.print(engine.generate_pi_models_json(opts, alloc))
			fmt.println("\n--- ~/.pi/agent/extensions/context-engine.ts (hook tool:call) ---")
			fmt.print(engine.generate_pi_extension_ts(opts, alloc))
		}
	case "openclaw":
		if cfg.init_write {
			home, hok := os.lookup_env("HOME", alloc)
			if !hok || len(home) == 0 {
				fmt.eprintln("Erro: variável HOME não definida")
				return
			}
			cpath, hpath, ok := engine.install_openclaw_integration(home, opts, alloc)
			if !ok {
				fmt.eprintln("Erro: falha ao gravar integração OpenClaw")
				return
			}
			fmt.printfln("Provider snippet salvo em: %s  (mescle em ~/.openclaw/openclaw.json)", cpath)
			fmt.printfln("Plugin hook salvo em:      %s", hpath)
		} else {
			fmt.println("# Preview da integração OpenClaw (use `-g` para gravar arquivos)")
			fmt.println("\n--- ~/.openclaw/openclaw.json (models.providers + agents.defaults) ---")
			fmt.print(engine.generate_openclaw_config_json(opts, alloc))
			fmt.println("\n--- context-engine-hook.ts (plugin before_tool_call) ---")
			fmt.print(engine.generate_openclaw_hook_ts(opts, alloc))
		}
	case "agy", "antigravity":
		if cfg.init_write {
			home, hok := os.lookup_env("HOME", alloc)
			if !hok || len(home) == 0 {
				fmt.eprintln("Erro: variável HOME não definida")
				return
			}
			spath, hpath, rpath, ok := engine.install_agy_integration(home, opts, alloc)
			if !ok {
				fmt.eprintln("Erro: falha ao gravar integração Antigravity (agy)")
				return
			}
			fmt.printfln("Hook script instalado em: %s", spath)
			fmt.printfln("Snippet hooks.json em:    %s  (copie/mescle em ~/.gemini/config/hooks.json)", hpath)
			fmt.printfln("Regra opcional em:        %s  (copie para ~/.gemini/config/rules/context-engine.md)", rpath)
		} else {
			fmt.println("# Preview da integração Antigravity / agy (use `-g` para gravar arquivos)")
			fmt.println("\n--- ce-agy-hook.sh (PreToolUse -> run_command) ---")
			fmt.print(engine.generate_agy_hook_script(opts, alloc))
			fmt.println("\n--- ~/.gemini/config/hooks.json ---")
			fmt.print(engine.generate_agy_hooks_json("~/.local/share/context-engine/integrations/agy/ce-agy-hook.sh", alloc))
			fmt.println("\n--- ~/.gemini/config/rules/context-engine.md (opcional) ---")
			fmt.print(engine.generate_agy_rule_md(opts, alloc))
		}
	case "kimi", "kimi-cli", "moonshot":
		kimi_opts := opts
		if kimi_opts.budget == 4096 || kimi_opts.budget == 8192 {
			kimi_opts.budget = 48000
		}
		if cfg.init_write {
			home, hok := os.lookup_env("HOME", alloc)
			if !hok || len(home) == 0 {
				fmt.eprintln("Erro: variável HOME não definida")
				return
			}
			if cpath, ok := engine.install_kimi_integration(home, kimi_opts, alloc); ok {
				fmt.printfln("Integração Kimi salva em: %s", cpath)
			} else {
				fmt.eprintln("Erro: falha ao gravar integração Kimi")
			}
		} else {
			fmt.print(engine.generate_kimi_config(kimi_opts, alloc))
		}
	case "claude":
		if cfg.init_write {
			home, hok := os.lookup_env("HOME", alloc)
			if !hok || len(home) == 0 {
				fmt.eprintln("Erro: variável HOME não definida")
				return
			}
			script_path, snippet_path, snippet_json, ok := engine.install_claude_hook(home, opts, alloc)
			if !ok {
				fmt.eprintln("Erro: falha ao gravar scripts de hook")
				return
			}
			fmt.printfln("Hook instalado em:  %s", script_path)
			fmt.printfln("Snippet salvo em:   %s", snippet_path)
			fmt.println("\nAdicione o trecho abaixo em ~/.claude/settings.json:")
			fmt.print(snippet_json)
		} else {
			fmt.println("# Preview do hook Claude Code (use `-g` ou `-write` para instalar em ~/.local/share/context-engine/hooks/)")
			fmt.println("\n--- ce-hook.sh ---")
			fmt.print(engine.generate_hook_wrapper_script(opts, alloc))
			fmt.println("\n--- ~/.claude/settings.json snippet ---")
			fmt.print(engine.generate_claude_settings_snippet("~/.local/share/context-engine/hooks/ce-hook.sh", alloc))
		}
	case:
		fmt.eprintfln("Alvo desconhecido '%s'. Use: claude, agy, kimi, hermes, pi (pidotdev), openclaw ou shell.", cfg.init_target)
	}
}

run_exec :: proc(cfg: Config) {
	if len(cfg.run_argv) == 0 {
		fmt.eprintln("Uso: context-engine run [-stats] [-max-tokens N] [-tee-dir DIR] [--] <comando> [args...]")
		os.exit(2)
	}

	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		fmt.eprintln("Erro: falha ao inicializar arena")
		os.exit(1)
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	state, stdout_bytes, stderr_bytes, exec_err := os.process_exec(
		os.Process_Desc{command = cfg.run_argv},
		alloc,
	)
	if exec_err != nil {
		fmt.eprintfln("Erro ao executar '%s': %v", cfg.run_argv[0], exec_err)
		os.exit(127)
	}

	// Combina stdout + stderr na arena
	combined := ""
	if len(stdout_bytes) > 0 && len(stderr_bytes) > 0 {
		cb := strings.builder_make(alloc)
		strings.write_bytes(&cb, stdout_bytes)
		if stdout_bytes[len(stdout_bytes) - 1] != '\n' {
			strings.write_byte(&cb, '\n')
		}
		strings.write_bytes(&cb, stderr_bytes)
		combined = strings.to_string(cb)
	} else if len(stdout_bytes) > 0 {
		combined = string(stdout_bytes)
	} else {
		combined = string(stderr_bytes)
	}

	cmd_hint := strings.join(cfg.run_argv, " ", alloc)

	tok: engine.Tokenizer
	tok_ok := false
	if cfg.filter_max_tokens > 0 || cfg.filter_exact_bpe {
		tok, tok_ok = engine.tokenizer_load(cfg.vocab_path)
	}
	defer if tok_ok {
		engine.tokenizer_destroy(&tok)
	}

	rules_set: engine.Rule_Set
	rules_ptr: ^engine.Rule_Set = nil
	if len(cfg.rules_file) > 0 {
		if rs, rok := engine.rule_set_load(cfg.rules_file, alloc); rok {
			rules_set = rs
			rules_ptr = &rules_set
		}
	}

	t_start := time.now()
	opts := engine.filter_options_default(cmd_hint)
	opts.kind = parse_filter_kind(cfg.filter_kind)
	opts.rules = rules_ptr
	fres := engine.filter_tool_output(combined, opts, alloc)
	out := fres.content

	orig_tokens: u32
	final_tokens: u32
	if tok_ok {
		orig_tokens = engine.count_tokens(&tok, combined)
		if cfg.filter_max_tokens > 0 {
			out = engine.truncate_tool_output(out, cfg.filter_max_tokens, &tok, alloc)
		}
		final_tokens = engine.count_tokens(&tok, out)
	} else {
		orig_tokens = u32((len(combined) + 3) / 4)
		final_tokens = u32((len(out) + 3) / 4)
	}

	// Em caso de falha (exit_code != 0) ou redução relevante com tee_dir ativo, salva raw
	if len(cfg.tee_dir) > 0 && (state.exit_code != 0 || len(out) < len(combined)) && len(combined) > 0 {
		if tee_path, saved := engine.tee_save_raw(cfg.tee_dir, cfg.run_argv[0], combined, alloc); saved {
			out = engine.tee_append_pointer(out, tee_path, orig_tokens, alloc)
			if tok_ok {
				final_tokens = engine.count_tokens(&tok, out)
			}
		}
	}

	elapsed_us := u64(time.duration_microseconds(time.since(t_start)))

	if len(out) > 0 {
		_, _ = os.write_string(os.stdout, out)
		if out[len(out) - 1] != '\n' {
			_, _ = os.write_string(os.stdout, "\n")
		}
	}

	if !cfg.no_metrics && len(cfg.metrics_file) > 0 && orig_tokens > 0 {
		store := engine.Telemetry_Store{metrics_path = cfg.metrics_file}
		engine.telemetry_record_event(&store, engine.Telemetry_Record{
			timestamp_unix      = time.to_unix_seconds(time.now()),
			mode                = "run",
			label               = cmd_hint,
			tokens_original     = u64(orig_tokens),
			tokens_after_filter = u64(final_tokens),
			tokens_after_prune  = u64(final_tokens),
			tokens_final        = u64(final_tokens),
			elapsed_us          = elapsed_us,
		}, alloc)
	}

	if cfg.filter_stats {
		saved := int(orig_tokens) - int(final_tokens)
		if saved < 0 {
			saved = 0
		}
		pct: f64 = 0.0
		if orig_tokens > 0 {
			pct = f64(saved) / f64(orig_tokens) * 100.0
		}
		fmt.eprintfln(
			"[context-engine run] exit=%d | kind=%v | %d -> %d tok (-%.1f%%) | %d -> %d B | %d us",
			state.exit_code,
			fres.kind_applied,
			orig_tokens,
			final_tokens,
			pct,
			len(combined),
			len(out),
			elapsed_us,
		)
	}

	if state.exit_code != 0 {
		os.exit(state.exit_code)
	}
}

run_discover :: proc(cfg: Config) {
	arena: engine.Request_Arena
	if engine.request_arena_init(&arena) != nil {
		fmt.eprintln("Erro: falha ao inicializar arena")
		return
	}
	defer engine.request_arena_destroy(&arena)
	alloc := engine.request_arena_allocator(&arena)

	report := engine.discover_report_init(alloc)

	if len(cfg.discover_path) > 0 {
		engine.discover_scan_path(cfg.discover_path, &report, alloc)
	} else {
		if home, hok := os.lookup_env("HOME", alloc); hok && len(home) > 0 {
			h := strings.trim_right(home, "/")
			candidates := []string{
				fmt.aprintf("%s/.zsh_history", h, allocator = alloc),
				fmt.aprintf("%s/.bash_history", h, allocator = alloc),
				fmt.aprintf("%s/.claude/projects", h, allocator = alloc),
			}
			for p in candidates {
				engine.discover_scan_path(p, &report, alloc)
			}
		}
	}

	engine.discover_sort_categories(&report)

	fmt.println("\x1b[1;36m==========================================================\x1b[0m")
	fmt.println("\x1b[1;36m  Context Engine — Missed Savings Discovery (`discover`)  \x1b[0m")
	fmt.println("\x1b[1;36m==========================================================\x1b[0m")
	fmt.printfln("Arquivos analisados:     %d", report.files_scanned)
	if report.commands_total > 0 {
		elig := report.commands_adopted + report.commands_missed
		adopt_pct: f64 = (elig > 0) ? (f64(report.commands_adopted) / f64(elig) * 100.0) : 0.0
		fmt.printfln("Comandos de shell lidos: %d (adotados: %d | sem filtro: %d | adoção: %.1f%%)",
			report.commands_total, report.commands_adopted, report.commands_missed, adopt_pct)
	}
	if report.payloads_scanned > 0 {
		fmt.printfln("Payloads JSONL medidos:  %d", report.payloads_scanned)
	}

	usd_missed := f64(report.est_saved_tokens) / 1_000_000.0 * cfg.gain_cost_per_m
	pct: f64 = (report.est_orig_tokens > 0) ? (f64(report.est_saved_tokens) / f64(report.est_orig_tokens) * 100.0) : 0.0
	fmt.printfln("Economia recuperável:    \x1b[1;33m~%d tokens (%.1f%%)\x1b[0m  (@ $%.2f/1M = \x1b[1;32m$%.4f\x1b[0m)",
		report.est_saved_tokens, pct, cfg.gain_cost_per_m, usd_missed)

	if len(report.categories) > 0 {
		fmt.println("\n--- Principais Oportunidades ---")
		fmt.println("Categoria            | Ocorr. | Orig est. | Economia est.")
		fmt.println("---------------------|--------|-----------|--------------")
		limit := min(len(report.categories), 12)
		for cat in report.categories[:limit] {
			fmt.printfln("%-20s | %-6d | %-9d | %d tok", cat.name, cat.count, cat.est_orig_tokens, cat.est_saved_tokens)
		}
		fmt.println("\nDica: rode `context-engine init -target claude -g` ou `eval \"$(context-engine init -target shell)\"`")
	} else {
		fmt.println("\nNenhuma oportunidade pendente encontrada no caminho informado.")
	}
}

main :: proc() {
	cfg := parse_cli_args()
	switch cfg.cmd {
	case "help":
		print_help()
	case "chat":
		run_chat(cfg)
	case "run":
		run_exec(cfg)
	case "filter":
		run_filter(cfg)
	case "gain":
		run_gain(cfg)
	case "discover":
		run_discover(cfg)
	case "init":
		run_init(cfg)
	case "serve":
		run_serve(cfg)
	case:
		print_help()
	}
}
