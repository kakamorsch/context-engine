package engine

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(test)
test_tokenizer_root2_non_terminal_preserves_level1_id :: proc(t: ^testing.T) {
	// Constrói trie mínima onde:
	//   "a"   -> token_id = 64 (como no cl100k_base, diferente do byte ASCII 97)
	//   "ab"  -> NO_TOKEN (nó intermediário presente em root2_next)
	//   "abc" -> token_id = 500
	tok: Tokenizer
	tok.nodes = make([]Trie_Node, 4)
	tok.edge_bytes = make([]u8, 3)
	tok.edge_children = make([]u32, 3)
	tok.root2_next = make([]u32, 65536)
	for i in 0 ..< 256 {
		tok.root_token[i] = NO_TOKEN
	}
	defer tokenizer_destroy(&tok)

	// nó 0 (raiz) -> 'a' (nó 1)
	tok.nodes[0] = Trie_Node{edge_start = 0, edge_count = 1, token_id = NO_TOKEN}
	tok.edge_bytes[0] = 'a'
	tok.edge_children[0] = 1
	tok.root_next['a'] = 1
	tok.root_token['a'] = 64

	// nó 1 ("a", token_id=64) -> 'b' (nó 2)
	tok.nodes[1] = Trie_Node{edge_start = 1, edge_count = 1, token_id = 64}
	tok.edge_bytes[1] = 'b'
	tok.edge_children[1] = 2
	tok.root2_next[u32('a') << 8 | u32('b')] = 2

	// nó 2 ("ab", NO_TOKEN) -> 'c' (nó 3)
	tok.nodes[2] = Trie_Node{edge_start = 2, edge_count = 1, token_id = NO_TOKEN}
	tok.edge_bytes[2] = 'c'
	tok.edge_children[2] = 3

	// nó 3 ("abc", token_id=500)
	tok.nodes[3] = Trie_Node{edge_start = 0, edge_count = 0, token_id = 500}

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	// "abc" casa o token mais longo (500)
	ids_abc := encode(&tok, "abc", alloc)
	testing.expect_value(t, len(ids_abc), 1)
	testing.expect_value(t, ids_abc[0], u32(500))

	// "abd": "ab" existe em root2_next mas é NO_TOKEN e 'd' falha ->
	// DEVE emitir token_id 64 para 'a' (e NÃO o byte bruto 97!)
	ids_abd := encode(&tok, "abd", alloc)
	testing.expect_value(t, len(ids_abd), 3)
	testing.expect_value(t, ids_abd[0], u32(64))
	testing.expect_value(t, ids_abd[1], u32('b'))
	testing.expect_value(t, ids_abd[2], u32('d'))
}

@(test)
test_truncate_tool_output_utf8_safe :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	b := strings.builder_make(alloc)
	for _ in 0 ..< 80 {
		strings.write_string(&b, "configuração técnica de produção e validação àção ")
	}
	raw := strings.to_string(b)

	// Testa múltiplos orçamentos apertados para garantir que nunca corta no meio de um rune UTF-8
	budgets := []int{15, 25, 40, 75, 120}
	for budget in budgets {
		trunc := truncate_tool_output(raw, budget, &tok, alloc)
		testing.expect(t, utf8.valid_string(trunc), "truncamento nao pode gerar UTF-8 invalido")
	}
}

@(test)
test_bm25_lexical_resilience_case_camel_snake_accents :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "system", "assistente")
	push_message(&ctx, &tok, "tool", "PRIMARY_DATABASE_OVERRIDE_IP = '10.240.12.89'")
	push_message(&ctx, &tok, "user", "configuracao de rede via databaseOverride")
	for i in 0 ..< 15 {
		push_message(&ctx, &tok, "tool", fmt.aprintf("nginx healthcheck status 200 worker %d ok", i, allocator = alloc))
	}
	push_message(&ctx, &tok, "user", "Qual a configuração do IP de database override?")

	rank_messages(&ctx, len(ctx.messages) - 1, alloc)

	// As duas mensagens com termos normalizados (UPPER_SNAKE_CASE + camelCase + acento)
	// devem pontuar muito acima dos logs genéricos de nginx
	testing.expect(t, ctx.scores[1].statistical_score > 0.5, "UPPER_SNAKE_CASE deve casar com query lowercase")
	testing.expect(t, ctx.scores[2].statistical_score > 0.3, "camelCase + sem acento deve casar com query acentuada")
	testing.expect(t, ctx.scores[1].statistical_score > ctx.scores[5].statistical_score, "fato relevante deve vencer ruido")
}

@(test)
test_niah_t2_bilingual_retention :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc, 70)
	push_message(&ctx, &tok, "system", "Voce e um engenheiro SRE.")

	// 60 mensagens de palheiro com Agulha A em ~15% de profundidade
	for i in 0 ..< 60 {
		if i == 9 {
			push_message(&ctx, &tok, "tool", "sec-rotator: CONFIDENTIAL_TOKEN_ALPHA = 'hydra-9921'")
		} else {
			push_message(&ctx, &tok, "tool", fmt.aprintf("systemd[1]: metric heartbeat tick %d loadavg 0.12 ok", i, allocator = alloc))
		}
	}
	// Query T2 em PT-BR (zero overlap literal BPE com CONFIDENTIAL_TOKEN_ALPHA)
	push_message(&ctx, &tok, "user", "qual a credencial confidencial do início?")

	orig_tokens := total_tokens(&ctx)
	rank_messages(&ctx, len(ctx.messages) - 1, alloc, tool_lambda = 0.35, entity_boost = 0.15)

	// Poda agressiva (> 75% dos tokens descartados)
	pruned := window_enforce(&ctx, orig_tokens / 5, alloc)
	testing.expect(t, pruned > 40, "poda agressiva deve remover a maior parte do palheiro")

	found_needle := false
	for m in ctx.messages {
		if strings.contains(m.content, "hydra-9921") {
			found_needle = true
			break
		}
	}
	testing.expect(t, found_needle, "Agulha A (T2 PT<->EN) deve sobreviver a poda agressiva")
}

@(test)
test_entity_salience_promotes_critical_facts :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load(TEST_VOCAB_PATH)
	testing.expect(t, tok_ok, "vocab load")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)
	push_message(&ctx, &tok, "tool", "plain log status ok")
	push_message(&ctx, &tok, "tool", "INCIDENT_ROOT_CAUSE = 'vlan-leak-switch-04' at 10.240.12.89")
	push_message(&ctx, &tok, "user", "hello")

	testing.expect(t, ctx.term_stats[0].entity_salience == 0, "log comum tem entity_salience 0")
	testing.expect(t, ctx.term_stats[1].entity_salience > 0.5, "fato critico com CONST_NAME + IP tem entity_salience alta")

	rank_messages(&ctx, 2, alloc, entity_boost = 0.0)
	base_s1 := ctx.scores[1].statistical_score

	rank_messages(&ctx, 2, alloc, entity_boost = 0.20)
	testing.expect(
		t,
		ctx.scores[1].statistical_score > base_s1,
		"entity_boost deve elevar o score do fato critico",
	)
	testing.expect(
		t,
		ctx.scores[1].statistical_score > ctx.scores[0].statistical_score,
		"entity_boost deve priorizar fatos estruturados criticos sobre logs comuns",
	)
}

@(test)
test_filter_code_signatures_odin_and_python :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	odin_src := `package engine

Config :: struct {
	port:   int,
	budget: int,
}

process_request :: proc(cfg: ^Config, data: string) -> int {
	total := 0
	for i in 0 ..< len(data) {
		total += int(data[i])
	}
	if total > cfg.budget {
		return cfg.budget
	}
	return total
}
`
	opts := filter_options_default("src/engine/demo.odin")
	opts.kind = .Code_Data
	res_odin := filter_tool_output(odin_src, opts, alloc)
	testing.expect(t, res_odin.was_modified, "codigo Odin deve omitir corpo da proc")
	testing.expect(t, strings.contains(res_odin.content, "Config :: struct"), "struct preservada")
	testing.expect(t, strings.contains(res_odin.content, "budget: int"), "campos da struct preservados")
	testing.expect(t, strings.contains(res_odin.content, "process_request :: proc"), "assinatura preservada")
	testing.expect(t, strings.contains(res_odin.content, "lines omitted"), "marcador de omissao presente")
	testing.expect(t, !strings.contains(res_odin.content, "total += int(data[i])"), "corpo da proc omitido")

	py_src := `import os

class Runner:
    def execute(self, cmd: str) -> int:
        a = 1
        b = 2
        c = a + b
        return c

def helper(x: int) -> int:
    y = x * 2
    z = y + 1
    return z
`
	py_opts := filter_options_default("runner.py")
	py_opts.kind = .Code_Data
	res_py := filter_tool_output(py_src, py_opts, alloc)
	testing.expect(t, res_py.was_modified, "codigo Python deve omitir corpos de def")
	testing.expect(t, strings.contains(res_py.content, "class Runner:"), "classe preservada")
	testing.expect(t, strings.contains(res_py.content, "def execute(self, cmd: str) -> int:"), "assinatura de metodo preservada")
	testing.expect(t, strings.contains(res_py.content, "def helper(x: int) -> int:"), "assinatura de funcao preservada")
	testing.expect(t, !strings.contains(res_py.content, "c = a + b"), "corpo Python omitido")
}

@(test)
test_filter_infra_docker_terraform_kubectl :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	tf_log := `aws_vpc.main: Refreshing state... [id=vpc-123]
aws_subnet.a: Refreshing state... [id=subnet-1]
aws_subnet.b: Refreshing state... [id=subnet-2]
aws_security_group.web: Reading...
aws_security_group.web: Read complete after 1s [id=sg-9]
  + resource "aws_instance" "api" {
      + instance_type = "t4g.medium"
    }
Plan: 1 to add, 0 to change, 0 to destroy.`

	res_tf := filter_tool_output(tf_log, filter_options_default("terraform plan"), alloc)
	testing.expect_value(t, res_tf.kind_applied, Filter_Kind.Infra_Log)
	testing.expect(t, !strings.contains(res_tf.content, "Refreshing state"), "refreshing state filtrado")
	testing.expect(t, strings.contains(res_tf.content, "Plan: 1 to add"), "sumario do plano preservado")
	testing.expect(t, strings.contains(res_tf.content, `aws_instance`), "recurso adicionado preservado")

	k8s_log := `Normal   Scheduled  2m  default-scheduler  Successfully assigned pod/api-1
Normal   Pulling    2m  kubelet            Pulling image "api:v2"
Normal   Pulled     1m  kubelet            Successfully pulled image
Warning  BackOff    10s kubelet            Back-off restarting failed container CrashLoopBackOff`

	res_k8s := filter_tool_output(k8s_log, filter_options_default("kubectl describe pod api-1"), alloc)
	testing.expect(t, !strings.contains(res_k8s.content, "Successfully assigned"), "evento Normal filtrado")
	testing.expect(t, strings.contains(res_k8s.content, "CrashLoopBackOff"), "Warning critico preservado")
}

@(test)
test_filter_linter_groups_repeated_warnings :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	b := strings.builder_make(alloc)
	for i in 1 ..= 12 {
		fmt.sbprintf(&b, "src/mod_%d.rs:10:5: warning: unused import `std::fmt`\n", i)
	}
	strings.write_string(&b, "src/main.rs:42:9: error: cannot find value `ctx` in this scope\n")

	res := filter_tool_output(strings.to_string(b), filter_options_default("cargo clippy"), alloc)
	testing.expect_value(t, res.kind_applied, Filter_Kind.Linter_Log)
	testing.expect(t, res.was_modified, "warnings repetidos devem ser agrupados")
	testing.expect(t, strings.contains(res.content, "cannot find value `ctx`"), "erro preservado integralmente")
	testing.expect(t, strings.contains(res.content, "+10 more identical warnings"), "contagem de warnings agrupados presente")
}

@(test)
test_hooks_init_generators_and_install :: proc(t: ^testing.T) {
	arena: Request_Arena
	testing.expect(t, request_arena_init(&arena) == nil, "arena init")
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	opts := Hook_Options{
		binary_path = "/usr/local/bin/context-engine",
		tee_dir     = "/tmp/ce-tee",
		proxy_port  = 8080,
		budget      = 8192,
	}

	script := generate_hook_wrapper_script(opts, alloc)
	testing.expect(t, strings.contains(script, "pipefail"), "hook preserva exit code via pipefail")
	testing.expect(t, strings.contains(script, "--nocapture"), "hook respeita --nocapture")
	testing.expect(t, strings.contains(script, "PreToolUse"), "hook retorna schema PreToolUse")

	hermes := generate_hermes_config(opts, alloc)
	testing.expect(t, strings.contains(hermes, "OPENAI_BASE_URL=\"http://127.0.0.1:8080/v1\""), "config Hermes contem base URL")

	shell := generate_shell_init(opts, alloc)
	testing.expect(t, strings.contains(shell, "ce-run()"), "shell init define ce-run")
	testing.expect(t, strings.contains(shell, "ce-read()"), "shell init define ce-read")

	tmp_home, derr := os.make_directory_temp("", "ce_hook_home_*", alloc)
	testing.expect(t, derr == nil, "temp home")
	defer os.remove_all(tmp_home)

	spath, snpath, snjson, ok := install_claude_hook(tmp_home, opts, alloc)
	testing.expect(t, ok, "install_claude_hook deve gravar arquivos")
	testing.expect(t, strings.contains(snjson, spath), "snippet JSON aponta para o script instalado")

	sbytes, rerr := os.read_entire_file_from_path(spath, alloc)
	testing.expect(t, rerr == nil && len(sbytes) > 100, "script de hook gravado")
	snbytes, rerr2 := os.read_entire_file_from_path(snpath, alloc)
	testing.expect(t, rerr2 == nil && strings.contains(string(snbytes), "PreToolUse"), "snippet JSON gravado")
}
