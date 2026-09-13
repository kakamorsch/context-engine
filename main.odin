package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

import engine "src/engine"

Config :: struct {
	cmd:                    string, // "serve", "chat", "help"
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

parse_cli_args :: proc() -> Config {
	cfg := Config{
		cmd                    = "serve",
		server_mode            = parse_env_or_default("CE_MODE", parse_env_or_default("MODE", "chat")),
		port                   = parse_int_env_or_default("PORT", parse_int_env_or_default("CE_PORT", 8080)),
		upstream_url           = parse_env_or_default("UPSTREAM_URL", "http://localhost:11434/v1/chat/completions"),
		upstream_key           = parse_env_or_default("OPENAI_API_KEY", ""),
		budget                 = parse_int_env_or_default("CONTEXT_BUDGET", 4096),
		model                  = parse_env_or_default("DEFAULT_MODEL", "llama3"),
		vocab_path             = parse_env_or_default("VOCAB_PATH", "data/vocab.bpe"),
		max_tool_output_tokens = parse_int_env_or_default("MAX_TOOL_OUTPUT_TOKENS", 0),
		tool_recency_decay     = 0,
		atomic_tool_pairing    = false,
	}

	args := os.args[1:]
	i := 0
	for i < len(args) {
		arg := args[i]
		if arg == "serve" || arg == "chat" || arg == "help" {
			cfg.cmd = arg
			i += 1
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
		i += 1
	}

	if cfg.server_mode == "agent" {
		cfg.atomic_tool_pairing = true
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
	fmt.println("Context Engine v1.0 — Harness de ultra-performance para contexto de LLMs")
	fmt.println("\nUso:")
	fmt.println("  context-engine [comando] [flags]")
	fmt.println("\nComandos:")
	fmt.println("  serve       Inicia o servidor proxy HTTP drop-in (padrão)")
	fmt.println("  chat        Inicia o modo interativo estilo REPL no terminal")
	fmt.println("  help        Exibe esta mensagem de ajuda")
	fmt.println("\nFlags:")
	fmt.println("  -port <num>       Porta do servidor (default: 8080 ou $PORT)")
	fmt.println("  -upstream <url>   URL de chat completions (default: http://localhost:11434/v1/chat/completions)")
	fmt.println("  -api-key <key>    Bearer token de autenticação (default: $OPENAI_API_KEY)")
	fmt.println("  -budget <tokens>  Orçamento máximo de tokens (default: 4096)")
	fmt.println("  -model <nome>          Modelo upstream padrão (default: llama3)")
	fmt.println("  -vocab <path>          Caminho do vocabulário BPE (default: data/vocab.bpe)")
	fmt.println("  -mode <chat|agent>     Perfil de operação: chat convencional ou agent (Hermes/ReAct) (default: chat)")
	fmt.println("  -max-tool-tokens <num> Limite máximo de tokens por output de tool (default: 1024 em agent)")
	fmt.println("  -tool-decay <f32>      Taxa de decaimento temporal para role=tool (default: 0.35 em agent)")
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
	fmt.println("\x1b[1;36m  Context Engine v1.0 — Modo Chat Interativo (CLI) \x1b[0m")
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
	}

	fmt.println("\x1b[1;32m====================================================\x1b[0m")
	fmt.println("\x1b[1;32m  Context Engine v1.0 — Servidor Proxy Drop-in     \x1b[0m")
	fmt.println("\x1b[1;32m====================================================\x1b[0m")
	fmt.printfln("Porta:     :%d (rota: /v1/chat/completions)", cfg.port)
	fmt.printfln("Upstream:  %s", cfg.upstream_url)
	fmt.printfln("Orçamento: %d tokens", cfg.budget)
	fmt.printfln("Vocab:     %s", cfg.vocab_path)
	if cfg.server_mode == "agent" {
		fmt.printfln("Perfil:    AGENT (Hermes bridge: poda atômica, decay %.2f, max tool %d tok)", cfg.tool_recency_decay, cfg.max_tool_output_tokens)
	} else {
		fmt.println("Perfil:    CHAT (convencional)")
	}
	fmt.println("Pronto para receber requisições OpenAI-compatible...\n")

	err := engine.server_listen_and_serve(&server_cfg)
	if err != nil {
		fmt.eprintfln("Erro ao executar servidor: %v", err)
	}
}

main :: proc() {
	cfg := parse_cli_args()
	switch cfg.cmd {
	case "help":
		print_help()
	case "chat":
		run_chat(cfg)
	case "serve":
		run_serve(cfg)
	case:
		print_help()
	}
}
