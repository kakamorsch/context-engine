package engine

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

// ============================================================================
// Fase 8 & 10 — Gerador e Instalador de Integrações (`context-engine init`)
// Gera scripts, extensões TypeScript e configs drop-in para:
//   - Claude Code (`PreToolUse` hook)
//   - Hermes Agent (`~/.hermes/.env` + `~/.hermes/config.yaml` + `/v1/models`)
//   - pi.dev / pidotdev (`~/.pi/agent/models.json` + extensão `context-engine.ts`)
//   - OpenClaw (`~/.openclaw/openclaw.json` + plugin hook `before_tool_call`)
//   - Shell bash/zsh (`ce-run`, `ce-read`, `ce-gain`)
// ============================================================================

Hook_Target :: enum {
	Claude,
	Hermes,
	Pi,
	OpenClaw,
	Agy,
	Kimi,
	Shell,
}

Hook_Options :: struct {
	binary_path: string,
	tee_dir:     string,
	proxy_port:  int,
	budget:      int,
	model_id:    string,
}

// Gera script wrapper `ce-hook.sh` compatível com Claude Code PreToolUse (Bash).
// Reescreve comandos verbosos para passar pelo `context-engine filter` mantendo
// o código de saída original (`set -o pipefail`) e respeitando `--nocapture`/`--verbose`.
generate_hook_wrapper_script :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	bin := (len(opts.binary_path) > 0) ? opts.binary_path : "context-engine"
	tee_flag := ""
	if len(opts.tee_dir) > 0 {
		tee_flag = fmt.aprintf(" -tee-dir '%s'", opts.tee_dir, allocator = allocator)
	}

	b := strings.builder_make(allocator)
	strings.write_string(&b, "#!/usr/bin/env bash\n")
	strings.write_string(&b, "# Context Engine — PreToolUse hook (gerado por `context-engine init -target claude`)\n")
	strings.write_string(&b, "set -euo pipefail\n\n")
	fmt.sbprintf(&b, "CE_BIN=\"%s\"\n", bin)
	fmt.sbprintf(&b, "CE_TEE_FLAG=\"%s\"\n\n", tee_flag)
	strings.write_string(&b, `INPUT="$(cat)"
CMD="$(printf '%s' "$INPUT" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("tool_input",{}).get("command",""))' 2>/dev/null || true)"

# Sem comando ou já filtrado ou flag explícita de verbosidade -> pass-through
if [ -z "$CMD" ]; then exit 0; fi
case "$CMD" in
  *"context-engine filter"*|*"--nocapture"*|*"--verbose"*|*" -vv"*|*"--raw"*|*"--no-filter"*)
    exit 0 ;;
esac

# Intercepta apenas comandos reconhecidos de alto volume de saída
SHOULD_FILTER=0
case "$CMD" in
  "cargo test"*|"cargo build"*|"cargo clippy"*|"pytest"*|"python -m pytest"*|"go test"*|"odin test"*|"odin check"*|"npm test"*|"pnpm test"*|"jest"*|"vitest"*|"git status"*|"git diff"*|"docker build"*|"docker pull"*|"kubectl "*|"terraform plan"*|"terraform apply"*)
    SHOULD_FILTER=1 ;;
esac

if [ "$SHOULD_FILTER" -eq 0 ]; then
  exit 0
fi

# Preserva exit code real com pipefail e canaliza stdout+stderr para o filtro
WRAPPED="bash -o pipefail -c $(printf '%q' "($CMD) 2>&1 | \"$CE_BIN\" filter -cmd $(printf '%q' "$CMD")$CE_TEE_FLAG")"

python3 -c 'import sys,json; print(json.dumps({"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"allow","updatedInput":{"command":sys.argv[1]}}}))' "$WRAPPED"
`)
	return strings.to_string(b)
}

// Gera snippet JSON pronto para ~/.claude/settings.json (PreToolUse -> Bash).
generate_claude_settings_snippet :: proc(hook_script_path: string, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\n  \"hooks\": {\n    \"PreToolUse\": [\n      {\n")
	strings.write_string(&b, "        \"matcher\": \"Bash\",\n")
	strings.write_string(&b, "        \"hooks\": [\n          {\n")
	strings.write_string(&b, "            \"type\": \"command\",\n")
	strings.write_string(&b, "            \"command\": ")
	write_escaped(&b, hook_script_path, true)
	strings.write_string(&b, "\n          }\n        ]\n      }\n    ]\n  }\n}\n")
	return strings.to_string(b)
}

// Gera configuração drop-in (.env + ~/.hermes/config.yaml + comando daemon) para Hermes Agent.
generate_hermes_config :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	bin := (len(opts.binary_path) > 0) ? opts.binary_path : "./context-engine"
	port := (opts.proxy_port > 0) ? opts.proxy_port : 8080
	budget := (opts.budget > 0) ? opts.budget : 48000
	model := (len(opts.model_id) > 0) ? opts.model_id : "MiniMax-M3"

	b := strings.builder_make(allocator)
	strings.write_string(&b, "# 1. Subir o daemon Context Engine em modo agent (cache-friendly + passthrough p/ read_file/skill_view):\n")
	fmt.sbprintf(&b, "%s serve -mode agent -cache-friendly -compact-ratio 0.65 -port %d -budget %d -max-tool-tokens 2048 -model %s", bin, port, budget, model)
	if len(opts.tee_dir) > 0 {
		fmt.sbprintf(&b, " -tee-dir %s", opts.tee_dir)
	}
	strings.write_string(&b, " \\\n  -upstream https://api.minimax.io/v1/chat/completions -api-key \"$MINIMAX_API_KEY\"\n\n")
	strings.write_string(&b, "# 2a. Opção A (recomendada) — ~/.hermes/config.yaml:\n")
	strings.write_string(&b, "model:\n")
	fmt.sbprintf(&b, "  default: %s\n", model)
	strings.write_string(&b, "  provider: custom\n")
	fmt.sbprintf(&b, "  base_url: http://127.0.0.1:%d/v1\n", port)
	strings.write_string(&b, "  api_mode: chat_completions\n\n")
	strings.write_string(&b, "# 2b. Opção B — ~/.hermes/.env ou custom_providers:\n")
	fmt.sbprintf(&b, "OPENAI_BASE_URL=\"http://127.0.0.1:%d/v1\"\n", port)
	strings.write_string(&b, "# custom_providers:\n")
	strings.write_string(&b, "#   - name: context-engine\n")
	fmt.sbprintf(&b, "#     base_url: http://127.0.0.1:%d/v1\n\n", port)
	fmt.sbprintf(&b, "# Validação /models (window=128000): curl http://127.0.0.1:%d/v1/models\n", port)
	fmt.sbprintf(&b, "# Telemetria em tempo real:          curl http://127.0.0.1:%d/stats\n", port)
	return strings.to_string(b)
}

// Gera snippet ~/.pi/agent/models.json para o Pi coding agent (pi.dev / pidotdev).
generate_pi_models_json :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	port := (opts.proxy_port > 0) ? opts.proxy_port : 8080
	model := (len(opts.model_id) > 0) ? opts.model_id : "MiniMax-M3"

	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\n")
	strings.write_string(&b, "  \"providers\": {\n")
	strings.write_string(&b, "    \"context-engine\": {\n")
	fmt.sbprintf(&b, "      \"baseUrl\": \"http://127.0.0.1:%d/v1\",\n", port)
	strings.write_string(&b, "      \"api\": \"openai-completions\",\n")
	strings.write_string(&b, "      \"apiKey\": \"${OPENAI_API_KEY}\",\n")
	strings.write_string(&b, "      \"models\": [\n")
	strings.write_string(&b, "        {\n")
	strings.write_string(&b, "          \"id\": ")
	write_escaped(&b, model, true)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, "          \"name\": ")
	write_escaped(&b, fmt.aprintf("Context Engine (%s)", model, allocator = allocator), true)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, "          \"input\": [\"text\"],\n")
	strings.write_string(&b, "          \"cost\": { \"input\": 0, \"output\": 0 }\n")
	strings.write_string(&b, "        }\n")
	strings.write_string(&b, "      ]\n")
	strings.write_string(&b, "    }\n")
	strings.write_string(&b, "  }\n")
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

// Gera extensão TypeScript nativa para pi.dev (~/.pi/agent/extensions/context-engine.ts).
// Intercepta `tool:call` em comandos bash verbosos e roteia pelo `context-engine run`.
generate_pi_extension_ts :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	bin := (len(opts.binary_path) > 0) ? opts.binary_path : "context-engine"
	tee_arg := ""
	if len(opts.tee_dir) > 0 {
		tee_arg = fmt.aprintf(" -tee-dir '%s'", opts.tee_dir, allocator = allocator)
	}

	b := strings.builder_make(allocator)
	strings.write_string(&b, "// Context Engine Extension for pi.dev (pidotdev)\n")
	strings.write_string(&b, "// Instale em ~/.pi/agent/extensions/context-engine.ts e execute /reload\n\n")
	strings.write_string(&b, "const CE_BIN = ")
	write_escaped(&b, bin, true)
	strings.write_string(&b, ";\n")
	strings.write_string(&b, "const CE_TEE = ")
	write_escaped(&b, tee_arg, true)
	strings.write_string(&b, ";\n\n")
	strings.write_string(&b, `const FILTERABLE = /^(cargo\s+(test|build|clippy)|pytest|python3?\s+-m\s+pytest|go\s+test|odin\s+(test|check)|npm\s+test|pnpm\s+test|jest|vitest|git\s+(status|diff|log)|docker\s+(build|pull|logs)|kubectl\s+|terraform\s+(plan|apply))/;
const VERBOSE_OPT_OUT = /(context-engine\s+(run|filter)|--nocapture|--verbose|\s-vv|--raw|--no-filter)/;

export default function (pi: any) {
  pi.on("tool:call", async (event: { tool: string; args: Record<string, any> }) => {
    if (event.tool !== "bash" && event.tool !== "shell") return;
    const cmd = typeof event.args?.command === "string" ? event.args.command.trim() : "";
    if (!cmd || VERBOSE_OPT_OUT.test(cmd) || !FILTERABLE.test(cmd)) return;

    event.args.command = ` + "`\"${CE_BIN}\" run${CE_TEE} -- bash -c ${JSON.stringify(cmd)}`" + `;
  });
}
`)
	return strings.to_string(b)
}

// Gera snippet ~/.openclaw/openclaw.json com provider OpenAI-compatible para OpenClaw.
generate_openclaw_config_json :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	port := (opts.proxy_port > 0) ? opts.proxy_port : 8080
	model := (len(opts.model_id) > 0) ? opts.model_id : "MiniMax-M3"

	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\n")
	strings.write_string(&b, "  \"models\": {\n")
	strings.write_string(&b, "    \"mode\": \"merge\",\n")
	strings.write_string(&b, "    \"providers\": {\n")
	strings.write_string(&b, "      \"context-engine\": {\n")
	fmt.sbprintf(&b, "        \"baseUrl\": \"http://127.0.0.1:%d/v1\",\n", port)
	strings.write_string(&b, "        \"apiKey\": \"${OPENAI_API_KEY}\",\n")
	strings.write_string(&b, "        \"api\": \"openai-completions\",\n")
	strings.write_string(&b, "        \"models\": [\n")
	strings.write_string(&b, "          {\n")
	strings.write_string(&b, "            \"id\": ")
	write_escaped(&b, model, true)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, "            \"name\": ")
	write_escaped(&b, fmt.aprintf("Context Engine (%s)", model, allocator = allocator), true)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, "            \"reasoning\": true,\n")
	strings.write_string(&b, "            \"input\": [\"text\"],\n")
	strings.write_string(&b, "            \"contextWindow\": 128000,\n")
	strings.write_string(&b, "            \"maxTokens\": 32000\n")
	strings.write_string(&b, "          }\n")
	strings.write_string(&b, "        ]\n")
	strings.write_string(&b, "      }\n")
	strings.write_string(&b, "    }\n")
	strings.write_string(&b, "  },\n")
	strings.write_string(&b, "  \"agents\": {\n")
	strings.write_string(&b, "    \"defaults\": {\n")
	strings.write_string(&b, "      \"model\": {\n")
	strings.write_string(&b, "        \"primary\": ")
	write_escaped(&b, fmt.aprintf("context-engine/%s", model, allocator = allocator), true)
	strings.write_string(&b, "\n      }\n")
	strings.write_string(&b, "    }\n")
	strings.write_string(&b, "  }\n")
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

// Gera plugin hook TypeScript para OpenClaw (`api.on("before_tool_call", ...)`).
generate_openclaw_hook_ts :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	bin := (len(opts.binary_path) > 0) ? opts.binary_path : "context-engine"
	tee_arg := ""
	if len(opts.tee_dir) > 0 {
		tee_arg = fmt.aprintf(" -tee-dir '%s'", opts.tee_dir, allocator = allocator)
	}

	b := strings.builder_make(allocator)
	strings.write_string(&b, "// Context Engine Plugin Hook for OpenClaw\n")
	strings.write_string(&b, "// Registra interceptação determinística em `before_tool_call` para comandos verbosos\n\n")
	strings.write_string(&b, "const CE_BIN = ")
	write_escaped(&b, bin, true)
	strings.write_string(&b, ";\n")
	strings.write_string(&b, "const CE_TEE = ")
	write_escaped(&b, tee_arg, true)
	strings.write_string(&b, ";\n\n")
	strings.write_string(&b, `const FILTERABLE = /^(cargo\s+(test|build|clippy)|pytest|python3?\s+-m\s+pytest|go\s+test|odin\s+(test|check)|npm\s+test|pnpm\s+test|jest|vitest|git\s+(status|diff|log)|docker\s+(build|pull|logs)|kubectl\s+|terraform\s+(plan|apply))/;
const VERBOSE_OPT_OUT = /(context-engine\s+(run|filter)|--nocapture|--verbose|\s-vv|--raw|--no-filter)/;

export function register(api: any) {
  api.on("before_tool_call", async (event: any) => {
    const tool = event?.toolName ?? event?.tool ?? "";
    if (tool !== "exec" && tool !== "bash" && tool !== "shell") return;
    const params = event?.params ?? event?.args;
    const cmd = typeof params?.command === "string" ? params.command.trim() : "";
    if (!cmd || VERBOSE_OPT_OUT.test(cmd) || !FILTERABLE.test(cmd)) return;

    params.command = ` + "`\"${CE_BIN}\" run${CE_TEE} -- bash -c ${JSON.stringify(cmd)}`" + `;
  });
}
`)
	return strings.to_string(b)
}

@(private)
ensure_dir_exists :: proc(dir: string) -> bool {
	if os.exists(dir) {
		return true
	}
	err := os.make_directory_all(dir)
	return err == nil || err == .Exist
}

// Instala arquivos de integração para pi.dev em `<home>/.local/share/context-engine/integrations/pi/`.
install_pi_integration :: proc(
	home_dir: string,
	opts: Hook_Options,
	allocator: mem.Allocator,
) -> (models_path: string, ext_path: string, ok: bool) {
	if len(home_dir) == 0 {
		return "", "", false
	}
	dir := fmt.aprintf("%s/.local/share/context-engine/integrations/pi", strings.trim_right(home_dir, "/"), allocator = allocator)
	if !ensure_dir_exists(dir) {
		return "", "", false
	}
	models_path = fmt.aprintf("%s/models.json", dir, allocator = allocator)
	ext_path = fmt.aprintf("%s/context-engine.ts", dir, allocator = allocator)
	if os.write_entire_file(models_path, generate_pi_models_json(opts, allocator)) != nil {
		return "", "", false
	}
	if os.write_entire_file(ext_path, generate_pi_extension_ts(opts, allocator)) != nil {
		return "", "", false
	}
	return models_path, ext_path, true
}

// Instala arquivos de integração para OpenClaw em `<home>/.local/share/context-engine/integrations/openclaw/`.
install_openclaw_integration :: proc(
	home_dir: string,
	opts: Hook_Options,
	allocator: mem.Allocator,
) -> (config_path: string, hook_path: string, ok: bool) {
	if len(home_dir) == 0 {
		return "", "", false
	}
	dir := fmt.aprintf("%s/.local/share/context-engine/integrations/openclaw", strings.trim_right(home_dir, "/"), allocator = allocator)
	if !ensure_dir_exists(dir) {
		return "", "", false
	}
	config_path = fmt.aprintf("%s/openclaw-provider.json", dir, allocator = allocator)
	hook_path = fmt.aprintf("%s/context-engine-hook.ts", dir, allocator = allocator)
	if os.write_entire_file(config_path, generate_openclaw_config_json(opts, allocator)) != nil {
		return "", "", false
	}
	if os.write_entire_file(hook_path, generate_openclaw_hook_ts(opts, allocator)) != nil {
		return "", "", false
	}
	return config_path, hook_path, true
}

// Instala arquivos de integração para Hermes em `<home>/.local/share/context-engine/integrations/hermes/`.
install_hermes_integration :: proc(
	home_dir: string,
	opts: Hook_Options,
	allocator: mem.Allocator,
) -> (guide_path: string, ok: bool) {
	if len(home_dir) == 0 {
		return "", false
	}
	dir := fmt.aprintf("%s/.local/share/context-engine/integrations/hermes", strings.trim_right(home_dir, "/"), allocator = allocator)
	if !ensure_dir_exists(dir) {
		return "", false
	}
	guide_path = fmt.aprintf("%s/hermes-setup.yaml", dir, allocator = allocator)
	if os.write_entire_file(guide_path, generate_hermes_config(opts, allocator)) != nil {
		return "", false
	}
	return guide_path, true
}

// Gera helpers bash/zsh para uso com `eval "$(context-engine init -target shell)"`.
generate_shell_init :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	bin := (len(opts.binary_path) > 0) ? opts.binary_path : "context-engine"
	b := strings.builder_make(allocator)
	strings.write_string(&b, "# Context Engine — helpers de shell (eval \"$(context-engine init -target shell)\")\n")
	strings.write_string(&b, "ce-run() { local cmd=\"$*\"; ( \"$@\" ) 2>&1 | \"")
	strings.write_string(&b, bin)
	strings.write_string(&b, "\" filter -cmd \"$cmd\" -stats; }\n")
	strings.write_string(&b, "ce-read() { \"")
	strings.write_string(&b, bin)
	strings.write_string(&b, "\" filter -kind code -file \"$1\" -cmd \"$1\" -stats; }\n")
	strings.write_string(&b, "ce-gain() { \"")
	strings.write_string(&b, bin)
	strings.write_string(&b, "\" gain -daily \"$@\"; }\n")
	return strings.to_string(b)
}

// Instala `ce-hook.sh` + `claude-settings-snippet.json` dentro de `<base_dir>/.local/share/context-engine/hooks/`.
// Não sobrescreve `~/.claude/settings.json` diretamente para segurança do usuário.
install_claude_hook :: proc(
	home_dir: string,
	opts: Hook_Options,
	allocator: mem.Allocator,
) -> (script_path: string, snippet_path: string, snippet_json: string, ok: bool) {
	if len(home_dir) == 0 {
		return "", "", "", false
	}
	hooks_dir := fmt.aprintf("%s/.local/share/context-engine/hooks", strings.trim_right(home_dir, "/"), allocator = allocator)
	if !ensure_dir_exists(hooks_dir) {
		return "", "", "", false
	}

	script_path = fmt.aprintf("%s/ce-hook.sh", hooks_dir, allocator = allocator)
	snippet_path = fmt.aprintf("%s/claude-settings-snippet.json", hooks_dir, allocator = allocator)

	script := generate_hook_wrapper_script(opts, allocator)
	snippet_json = generate_claude_settings_snippet(script_path, allocator)

	// Permissão executável (0755) no script wrapper
	exec_perm := os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User}
	if werr := os.write_entire_file(script_path, script, exec_perm); werr != nil {
		return "", "", "", false
	}
	if werr := os.write_entire_file(snippet_path, snippet_json); werr != nil {
		return "", "", "", false
	}
	return script_path, snippet_path, snippet_json, true
}

// Gera script wrapper `ce-agy-hook.sh` compatível com Google Antigravity (`agy`)
// PreToolUse (`matcher: "run_command"`) usando o contrato protojson camelCase
// (`toolCall.args.CommandLine` -> `{"decision":"allow","overwrite":{"CommandLine":...}}`).
// Preserva 100% do KV Prompt Caching e nunca intercepta `read_file`/`view_file`.
generate_agy_hook_script :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	bin := (len(opts.binary_path) > 0) ? opts.binary_path : "context-engine"
	tee_dir := opts.tee_dir

	b := strings.builder_make(allocator)
	strings.write_string(&b, "#!/usr/bin/env bash\n")
	strings.write_string(&b, "# Context Engine — Antigravity (`agy`) PreToolUse hook (gerado por `context-engine init -target agy`)\n")
	strings.write_string(&b, "set -euo pipefail\n\n")
	strings.write_string(&b, "CE_BIN=\"${CE_BIN:-")
	strings.write_string(&b, bin)
	strings.write_string(&b, "}\"\n")
	strings.write_string(&b, "CE_TEE_DIR=\"${CE_TEE_DIR:-")
	strings.write_string(&b, tee_dir)
	strings.write_string(&b, "}\"\n\n")
	strings.write_string(&b, `python3 -c '
import json, shlex, sys

ce_bin, tee_dir = sys.argv[1], sys.argv[2]
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(0)

cmd = (data.get("toolCall", {}).get("args") or {}).get("CommandLine", "")
if not cmd or "context-engine " in cmd:
    sys.exit(0)

# Escape hatch explícito ou pipelines/comandos compostos -> pass-through seguro (stdout vazio + exit 0)
if any(tok in cmd for tok in ("--nocapture", "--verbose", " -vv", "--raw", "--no-filter", "<<", "&&", "||", ";", "|")):
    sys.exit(0)

NOISY_PREFIXES = (
    "npm test", "pnpm test", "yarn test", "vitest", "npx vitest", "jest", "npx jest",
    "go test", "cargo test", "cargo build", "cargo clippy", "pytest", "python -m pytest", "python3 -m pytest",
    "odin test", "odin check", "git status", "git diff", "git log",
    "docker build", "docker pull", "docker logs", "kubectl ", "terraform plan",
    "eslint", "npx eslint", "tsc", "npx tsc",
)

stripped = cmd.lstrip()
if not stripped.startswith(NOISY_PREFIXES):
    sys.exit(0)

tee_part = f" -tee-dir {shlex.quote(tee_dir)}" if tee_dir else ""
wrapped = f"{shlex.quote(ce_bin)} run{tee_part} -- {cmd}"
print(json.dumps({
    "decision": "allow",
    "overwrite": {"CommandLine": wrapped},
}))
' "$CE_BIN" "$CE_TEE_DIR"
`)
	return strings.to_string(b)
}

// Gera snippet `~/.gemini/config/hooks.json` para Google Antigravity (`agy`).
generate_agy_hooks_json :: proc(hook_script_path: string, allocator: mem.Allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, "{\n")
	strings.write_string(&b, "  \"context-engine-filter\": {\n")
	strings.write_string(&b, "    \"PreToolUse\": [\n")
	strings.write_string(&b, "      {\n")
	strings.write_string(&b, "        \"matcher\": \"run_command\",\n")
	strings.write_string(&b, "        \"hooks\": [\n")
	strings.write_string(&b, "          {\n")
	strings.write_string(&b, "            \"type\": \"command\",\n")
	strings.write_string(&b, "            \"command\": ")
	write_escaped(&b, hook_script_path, true)
	strings.write_string(&b, ",\n")
	strings.write_string(&b, "            \"timeout\": 5\n")
	strings.write_string(&b, "          }\n")
	strings.write_string(&b, "        ]\n")
	strings.write_string(&b, "      }\n")
	strings.write_string(&b, "    ]\n")
	strings.write_string(&b, "  }\n")
	strings.write_string(&b, "}\n")
	return strings.to_string(b)
}

// Gera regra opcional para `~/.gemini/config/rules/context-engine.md`.
generate_agy_rule_md :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	bin := (len(opts.binary_path) > 0) ? opts.binary_path : "context-engine"
	b := strings.builder_make(allocator)
	strings.write_string(&b, "# Context Engine — Economia de Tokens em CLI\n\n")
	fmt.sbprintf(&b, "- Para inspecionar rapidamente assinaturas e tipos de arquivos-fonte grandes (> 300 linhas) antes de ler o arquivo inteiro, prefira `%s filter -kind code -file <caminho>`.\n", bin)
	fmt.sbprintf(&b, "- Para comandos de build/teste/logs verbosos fora do hook automático, use `%s run -- <comando>`.\n", bin)
	strings.write_string(&b, "- Se precisar da saída bruta completa de um teste ou comando filtrado, passe `--verbose` ou `--nocapture`.\n")
	return strings.to_string(b)
}

// Instala arquivos de integração para Antigravity (`agy`) em
// `<home>/.local/share/context-engine/integrations/agy/`.
// Não sobrescreve `~/.gemini/config/hooks.json` diretamente para segurança do usuário.
install_agy_integration :: proc(
	home_dir: string,
	opts: Hook_Options,
	allocator: mem.Allocator,
) -> (script_path: string, hooks_json_path: string, rule_path: string, ok: bool) {
	if len(home_dir) == 0 {
		return "", "", "", false
	}
	dir := fmt.aprintf("%s/.local/share/context-engine/integrations/agy", strings.trim_right(home_dir, "/"), allocator = allocator)
	if !ensure_dir_exists(dir) {
		return "", "", "", false
	}

	script_path = fmt.aprintf("%s/ce-agy-hook.sh", dir, allocator = allocator)
	hooks_json_path = fmt.aprintf("%s/hooks.json", dir, allocator = allocator)
	rule_path = fmt.aprintf("%s/context-engine.md", dir, allocator = allocator)

	exec_perm := os.Permissions_Read_All + os.Permissions_Execute_All + {.Write_User}
	if os.write_entire_file(script_path, generate_agy_hook_script(opts, allocator), exec_perm) != nil {
		return "", "", "", false
	}
	if os.write_entire_file(hooks_json_path, generate_agy_hooks_json(script_path, allocator)) != nil {
		return "", "", "", false
	}
	if os.write_entire_file(rule_path, generate_agy_rule_md(opts, allocator)) != nil {
		return "", "", "", false
	}
	return script_path, hooks_json_path, rule_path, true
}

// Gera guia + config drop-in para Kimi CLI / Kimi Code (proxy OpenAI-compatible cache-friendly
// preservando Context Caching da Moonshot + fallback zero-proxy via `context-engine run`).
generate_kimi_config :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	bin := (len(opts.binary_path) > 0) ? opts.binary_path : "context-engine"
	port := (opts.proxy_port > 0) ? opts.proxy_port : 18080
	budget := (opts.budget > 0) ? opts.budget : 48000
	model := opts.model_id
	if len(model) == 0 || model == "llama3" {
		model = "k3.1-pro"
	}

	b := strings.builder_make(allocator)
	strings.write_string(&b, "# Context Engine — Integração Kimi Code / Kimi CLI\n\n")
	strings.write_string(&b, "# 1. Subir o proxy local (modo agent + cache-friendly p/ preservar Context Caching do Kimi):\n")
	fmt.sbprintf(&b, "# %s serve -mode agent -cache-friendly -compact-ratio 0.65 -port %d -budget %d -max-tool-tokens 2048 \\\n", bin, port, budget)
	fmt.sbprintf(&b, "#   -model %s -upstream https://api.kimi.com/coding/v1/chat/completions", model)
	if len(opts.tee_dir) > 0 {
		fmt.sbprintf(&b, " -tee-dir %s", opts.tee_dir)
	}
	strings.write_string(&b, "\n\n")
	strings.write_string(&b, "# 2a. Opção A (Recomendada — Kimi Code v2.9+ em ~/.kimi-code/config.toml com OAuth):\n")
	strings.write_string(&b, "#     Mantém `managed:kimi-code` intacto como fallback e reutiliza o token OAuth existente.\n")
	fmt.sbprintf(&b, "default_model = \"context-engine/%s\"\n\n", model)
	strings.write_string(&b, "[providers.context-engine]\n")
	strings.write_string(&b, "type = \"kimi\"\n")
	strings.write_string(&b, "api_key = \"\"\n")
	fmt.sbprintf(&b, "base_url = \"http://127.0.0.1:%d/v1\"\n\n", port)
	strings.write_string(&b, "[providers.context-engine.oauth]\n")
	strings.write_string(&b, "storage = \"file\"\n")
	strings.write_string(&b, "key = \"oauth/kimi-code\"\n\n")
	fmt.sbprintf(&b, "[models.\"context-engine/%s\"]\n", model)
	strings.write_string(&b, "provider = \"context-engine\"\n")
	fmt.sbprintf(&b, "model = \"%s\"\n", model)
	strings.write_string(&b, "max_context_size = 1048576\n")
	strings.write_string(&b, "capabilities = [ \"thinking\", \"always_thinking\", \"image_in\", \"video_in\", \"tool_use\", \"dynamically_loaded_tools\" ]\n")
	fmt.sbprintf(&b, "display_name = \"%s (Context Engine)\"\n\n", model)
	strings.write_string(&b, "# 2b. Opção B — API Key / SDK (ou Kimi CLI legado em ~/.kimi/config.toml):\n")
	fmt.sbprintf(&b, "# export KIMI_BASE_URL=\"http://127.0.0.1:%d/v1\"\n", port)
	strings.write_string(&b, "# export KIMI_API_KEY=\"${KIMI_API_KEY}\"\n\n")
	strings.write_string(&b, "# 3. Fallback zero-proxy (ambientes corporativos sem porta local):\n")
	fmt.sbprintf(&b, "#    Use `%s run -- <comando>` nos comandos verbosos (ou adicione no AGENTS.md).\n", bin)
	fmt.sbprintf(&b, "# 4. Telemetria: curl http://127.0.0.1:%d/stats  |  %s gain -daily\n", port, bin)
	return strings.to_string(b)
}

// Instala arquivos de integração para Kimi CLI em
// `<home>/.local/share/context-engine/integrations/kimi/kimi-setup.toml`.
install_kimi_integration :: proc(
	home_dir: string,
	opts: Hook_Options,
	allocator: mem.Allocator,
) -> (config_path: string, ok: bool) {
	if len(home_dir) == 0 {
		return "", false
	}
	dir := fmt.aprintf("%s/.local/share/context-engine/integrations/kimi", strings.trim_right(home_dir, "/"), allocator = allocator)
	if !ensure_dir_exists(dir) {
		return "", false
	}
	config_path = fmt.aprintf("%s/kimi-setup.toml", dir, allocator = allocator)
	if os.write_entire_file(config_path, generate_kimi_config(opts, allocator)) != nil {
		return "", false
	}
	return config_path, true
}
