package engine

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"

// ============================================================================
// Fase 8 — Gerador e Instalador de Hooks (`context-engine init`)
// Inspirado no `rtk init -g`: gera scripts/snippets transparentes para
// Claude Code (PreToolUse), Hermes Agent (proxy drop-in) e Shell (bash/zsh).
// ============================================================================

Hook_Target :: enum {
	Claude,
	Hermes,
	Shell,
}

Hook_Options :: struct {
	binary_path: string,
	tee_dir:     string,
	proxy_port:  int,
	budget:      int,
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

// Gera configuração drop-in (.env + comando do daemon) para Hermes Agent.
generate_hermes_config :: proc(opts: Hook_Options, allocator: mem.Allocator) -> string {
	bin := (len(opts.binary_path) > 0) ? opts.binary_path : "./context-engine"
	port := (opts.proxy_port > 0) ? opts.proxy_port : 8080
	budget := (opts.budget > 0) ? opts.budget : 8192

	b := strings.builder_make(allocator)
	strings.write_string(&b, "# 1. Subir o daemon Context Engine em modo agent:\n")
	fmt.sbprintf(&b, "%s serve -mode agent -port %d -budget %d", bin, port, budget)
	if len(opts.tee_dir) > 0 {
		fmt.sbprintf(&b, " -tee-dir %s", opts.tee_dir)
	}
	strings.write_string(&b, " \\\n  -upstream https://api.openai.com/v1/chat/completions\n\n")
	strings.write_string(&b, "# 2. Apontar o Hermes Agent (.env) para o proxy:\n")
	fmt.sbprintf(&b, "OPENAI_BASE_URL=\"http://127.0.0.1:%d/v1\"\n", port)
	strings.write_string(&b, "# Telemetria em tempo real: curl http://127.0.0.1:")
	fmt.sbprintf(&b, "%d/stats\n", port)
	return strings.to_string(b)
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
	if derr := os.make_directory_all(hooks_dir); derr != nil {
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
