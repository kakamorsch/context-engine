package engine

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_agent_message_ingestion :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load("data/test_vocab.bpe")
	testing.expect(t, tok_ok, "falha ao carregar vocab")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "falha ao inicializar arena")
	defer request_arena_destroy(&arena)

	alloc := request_arena_allocator(&arena)
	ctx := chat_context_init(alloc)

	// 1. User message
	push_message(&ctx, &tok, "user", "Leia o arquivo de configuracao")

	// 2. Assistant message com tool_call
	calls := make([]Tool_Call, 1, alloc)
	calls[0] = Tool_Call{
		id       = "call_abc123",
		type     = "function",
		function = Tool_Call_Function{
			name      = "read_file",
			arguments = `{"path":"config.json"}`,
		},
	}
	push_message(&ctx, &tok, "assistant", "", tool_calls = calls)

	// 3. Tool response message
	push_message(
		&ctx,
		&tok,
		"tool",
		`{"host":"127.0.0.1","port":8080}`,
		tool_call_id = "call_abc123",
		name = "read_file",
	)

	// 4. Assistant final response
	push_message(&ctx, &tok, "assistant", "Arquivo lido com sucesso")

	testing.expect_value(t, len(ctx.messages), 4)

	// Verifica integridade dos campos
	m1 := ctx.messages[1]
	testing.expect_value(t, m1.role, "assistant")
	testing.expect_value(t, len(m1.tool_calls), 1)
	testing.expect_value(t, m1.tool_calls[0].id, "call_abc123")
	testing.expect_value(t, m1.tool_calls[0].function.name, "read_file")
	// Token count deve ser > 0 mesmo com content vazio por causa do tool_calls
	testing.expect(t, ctx.scores[1].token_count > 0, "token_count de tool_calls deve ser maior que 0")

	m2 := ctx.messages[2]
	testing.expect_value(t, m2.role, "tool")
	testing.expect_value(t, m2.tool_call_id, "call_abc123")
	testing.expect_value(t, m2.name, "read_file")
	testing.expect(t, strings.contains(m2.content, "127.0.0.1"), "conteudo da ferramenta preservado")
}

@(test)
test_extract_json_field_raw :: proc(t: ^testing.T) {
	sample := `{"model":"gpt-4o","tools":[{"type":"function","function":{"name":"read_file","description":"Reads a file [test] with \"escaped\" quotes"}}],"stream":true}`
	tools := extract_json_field_raw(sample, "tools")
	testing.expect(t, len(tools) > 0, "tools deve ser extraido")
	testing.expect(t, strings.has_prefix(tools, "[{"), "tools deve comecar com [{")
	testing.expect(t, strings.has_suffix(tools, "}]"), "tools deve terminar com }]")
	testing.expect(t, strings.contains(tools, "read_file"), "tools deve conter read_file")

	// Campo inexistente
	none := extract_json_field_raw(sample, "functions")
	testing.expect_value(t, none, "")
}

@(test)
test_truncate_tool_output :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load("data/test_vocab.bpe")
	testing.expect(t, tok_ok, "falha ao carregar vocab")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	request_arena_init(&arena)
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	// Cria string com muitas repetições de "hello world "
	b := strings.builder_make(alloc)
	for _ in 0 ..< 100 {
		strings.write_string(&b, "hello world ")
	}
	long_text := strings.to_string(b)
	initial_tokens := count_tokens(&tok, long_text)
	testing.expect(t, initial_tokens > 100, "texto deve ter mais de 100 tokens")

	truncated := truncate_tool_output(long_text, 40, &tok, alloc)
	final_tokens := count_tokens(&tok, truncated)

	testing.expect(t, final_tokens <= 40, "texto truncado deve respeitar limite de tokens")
	testing.expect(t, strings.contains(truncated, "truncados"), "marcador deve estar presente")
	testing.expect(t, strings.has_prefix(truncated, "hello"), "head deve estar preservado")
	testing.expect(t, strings.has_suffix(truncated, "world "), "tail deve estar preservado")
}

@(test)
test_atomic_tool_pairing_pruning :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load("data/test_vocab.bpe")
	testing.expect(t, tok_ok, "falha ao carregar vocab")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	request_arena_init(&arena)
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)

	// 0: System (âncora)
	push_message(&ctx, &tok, "system", "Voce e o assistente")

	// 1: User
	push_message(&ctx, &tok, "user", "Execute comando")

	// 2: Assistant tool call
	calls := make([]Tool_Call, 1, alloc)
	calls[0] = Tool_Call{
		id       = "call_pair_99",
		type     = "function",
		function = Tool_Call_Function{name = "run", arguments = "{}"},
	}
	push_message(&ctx, &tok, "assistant", "", tool_calls = calls)

	// 3: Tool result
	push_message(&ctx, &tok, "tool", "saida do comando resultado", tool_call_id = "call_pair_99", name = "run")

	// 4: Assistant intermediate
	push_message(&ctx, &tok, "assistant", "ok executado")

	// 5: User query (âncora)
	push_message(&ctx, &tok, "user", "proxima pergunta")

	rank_messages(&ctx, len(ctx.messages) - 1, alloc)

	// Total antes da poda
	total_before := total_tokens(&ctx)
	testing.expect(t, total_before > 0, "total deve ser positivo")

	// Força poda agressiva com budget menor que o total, com atomic_tool_pairing = true
	budget: u32 = 12 // orçamento apertado
	pruned := window_enforce(&ctx, budget, alloc, atomic_tool_pairing = true)
	testing.expect(t, pruned > 0, "deve ter podado mensagens")

	// Verifica invariante agêntica: NUNCA deve existir call_pair_99 em tool sem assistant, ou assistant sem tool
	has_asst_call := false
	has_tool_res := false
	for m in ctx.messages {
		if m.role == "assistant" && len(m.tool_calls) > 0 {
			for tc in m.tool_calls {
				if tc.id == "call_pair_99" {
					has_asst_call = true
				}
			}
		}
		if m.role == "tool" && m.tool_call_id == "call_pair_99" {
			has_tool_res = true
		}
	}

	testing.expect_value(t, has_asst_call, has_tool_res) // Ambos true ou ambos false (sempre em par atômico!)
}

@(test)
test_differentiated_decay :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load("data/test_vocab.bpe")
	testing.expect(t, tok_ok, "falha ao carregar vocab")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	request_arena_init(&arena)
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)

	// Cria contexto com 3 mensagens
	push_message(&ctx, &tok, "user", "mensagem 0")
	push_message(&ctx, &tok, "tool", "mensagem 1")
	push_message(&ctx, &tok, "user", "query")

	// Ranquear com lambda_tool = 0.35 e lambda_user = 0.15
	rank_messages(&ctx, 2, alloc, lambda = 0.15, tool_lambda = 0.35)

	// Msg 0 (user, dt = 2): e^(-0.15 * 2) = e^(-0.30) ~ 0.7408
	// Msg 1 (tool, dt = 1): e^(-0.35 * 1) = e^(-0.35) ~ 0.7046
	testing.expect(t, ctx.scores[1].recency_weight < 0.72, "recency da tool deve sofrer atenuacao acelerada")
}

@(test)
test_serialize_toon_agent :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load("data/test_vocab.bpe")
	testing.expect(t, tok_ok, "falha ao carregar vocab")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	request_arena_init(&arena)
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	ctx := chat_context_init(alloc)

	push_message(&ctx, &tok, "user", "inicie a tarefa")

	calls1 := make([]Tool_Call, 1, alloc)
	calls1[0] = Tool_Call{
		id       = "call_991",
		type     = "function",
		function = Tool_Call_Function{name = "read_file", arguments = "config.yaml"},
	}
	push_message(&ctx, &tok, "assistant", "", tool_calls = calls1)
	push_message(&ctx, &tok, "tool", "Config lines 1-20", tool_call_id = "call_991", name = "read_file")

	calls2 := make([]Tool_Call, 1, alloc)
	calls2[0] = Tool_Call{
		id       = "call_992",
		type     = "function",
		function = Tool_Call_Function{name = "execute_cmd", arguments = "status"},
	}
	push_message(&ctx, &tok, "assistant", "", tool_calls = calls2)
	push_message(&ctx, &tok, "tool", "Status: 0 Success", tool_call_id = "call_992", name = "execute_cmd")

	toon_agent := serialize_toon_agent(&ctx, alloc)

	testing.expect(t, strings.contains(toon_agent, "messages[3]{role,content}:"), "tabela de mensagens esperada")
	testing.expect(t, strings.contains(toon_agent, "tools_history[2]{id,name,output}:"), "tabela de tools esperada")
	testing.expect(t, strings.contains(toon_agent, "call_991,read_file,Config lines 1-20"), "call 991 formatada")
	testing.expect(t, strings.contains(toon_agent, "call_992,execute_cmd,Status: 0 Success"), "call 992 formatada")
}

@(test)
test_write_native_message_json :: proc(t: ^testing.T) {
	arena: Request_Arena
	request_arena_init(&arena)
	defer request_arena_destroy(&arena)
	alloc := request_arena_allocator(&arena)

	calls := make([]Tool_Call, 1, alloc)
	calls[0] = Tool_Call{
		id       = "call_test",
		type     = "function",
		function = Tool_Call_Function{name = "calculator", arguments = `{"op":"add"}`},
	}
	m := Message{
		role       = "assistant",
		tool_calls = calls,
	}

	b := strings.builder_make(alloc)
	write_native_message_json(&b, &m)
	json_str := strings.to_string(b)

	testing.expect(t, strings.contains(json_str, `"role":"assistant"`), "role assistant")
	testing.expect(t, strings.contains(json_str, `"tool_calls":`), "tool_calls presente")
	testing.expect(t, strings.contains(json_str, `"id":"call_test"`), "id presente")
	testing.expect(t, strings.contains(json_str, `"calculator"`), "nome da funcao presente")
}

@(test)
test_react_10_turn_simulation :: proc(t: ^testing.T) {
	tok, tok_ok := tokenizer_load("data/test_vocab.bpe")
	testing.expect(t, tok_ok, "falha ao carregar vocab")
	defer tokenizer_destroy(&tok)

	arena: Request_Arena
	err := request_arena_init(&arena)
	testing.expect(t, err == nil, "falha ao inicializar arena")
	defer request_arena_destroy(&arena)

	alloc := request_arena_allocator(&arena)
	ctx := chat_context_init(alloc)

	// Simula um loop ReAct de 10 turnos completos com o Hermes Agent
	// Turno 0: Prompt do sistema (âncora)
	push_message(&ctx, &tok, "system", "Voce e um agente autonomo SRE especializado em Kubernetes.")

	// Turno 1: Requisição do usuário
	push_message(&ctx, &tok, "user", "Investigue o crash no pod api-gateway e restaure o servico.")

	// Turnos 2 a 10: Pares de tool_calls (assistant) e tool outputs (tool)
	tool_names := [9]string{
		"kubectl_get_pods",
		"kubectl_logs",
		"kubectl_describe_pod",
		"read_config_map",
		"patch_deployment",
		"kubectl_rollout_status",
		"curl_healthcheck",
		"run_smoke_tests",
		"slack_notify",
	}

	for name, step in tool_names {
		call_id := fmt.tprintf("call_step_%d", step + 1)
		args := fmt.tprintf(`{"target":"cluster-prod","step":%d}`, step + 1)

		calls := make([]Tool_Call, 1, alloc)
		calls[0] = Tool_Call{
			id       = call_id,
			type     = "function",
			function = Tool_Call_Function{name = name, arguments = args},
		}
		push_message(&ctx, &tok, "assistant", "", tool_calls = calls)

		// Gera saída de ferramenta (algumas pequenas, outras grandes para acionar truncamento)
		raw_output: string
		if step == 1 {
			// Simula logs com repetições que precisam de truncamento
			log_b := strings.builder_make(alloc)
			for j in 0..<150 {
				fmt.sbprintf(&log_b, "2026-09-13T10:00:%02d ERROR connection refused to db:5432 api-gateway retry=%d\n", j % 60, j)
			}
			raw_output = strings.to_string(log_b)
		} else if step == 6 || step == 7 {
			raw_output = fmt.tprintf("api-gateway conexao banco restaurada com sucesso em %s step %d", name, step + 1)
		} else {
			raw_output = fmt.tprintf("Success output for %s: cluster status OK after step %d", name, step + 1)
		}

		// Trunca a saída se passar do limite de ferramenta
		truncated := truncate_tool_output(raw_output, 100, &tok, alloc)
		push_message(&ctx, &tok, "tool", truncated, tool_call_id = call_id, name = name)
	}

	// Turno final: Resposta conclusiva do assistente (âncora final)
	push_message(&ctx, &tok, "assistant", "O problema de conexao com o banco foi corrigido e o deployment api-gateway esta saudavel.")

	total_msgs := len(ctx.messages)
	testing.expect(t, total_msgs == 21, "deve ter 21 mensagens (system + user + 9*(asst+tool) + final asst)")

	total_before := total_tokens(&ctx)
	testing.expect(t, total_before > 0, "total deve ser positivo")

	// Mede o tempo de processamento do ciclo: ranking BM25 com decaimento acelerado + poda atômica em pares
	start_time := time.tick_now()

	// BM25 com decaimento acelerado para tools (lambda_tool = 0.35)
	rank_messages(&ctx, len(ctx.messages) - 1, alloc, tool_lambda = 0.35)

	// Poda atômica com orçamento restrito (força eliminação de ferramentas mais antigas)
	budget: u32 = 500
	pruned := window_enforce(&ctx, budget, alloc, atomic_tool_pairing = true)
	testing.expect(t, pruned > 0, "deve ter podado ferramentas antigas")

	elapsed := time.tick_since(start_time)
	elapsed_us := time.duration_microseconds(elapsed)

	// Validação de performance: ciclo deve ser sub-milissegundo (< 500µs)
	testing.expect(t, elapsed_us < 500, fmt.tprintf("tempo de poda e ranking deve ser < 500us, medido: %d us", elapsed_us))

	// Invariantes agênticos fundamentais:
	// 1. Orçamento respeitado
	tokens_after := total_tokens(&ctx)
	testing.expect(t, tokens_after <= budget, fmt.tprintf("tokens apos poda (%d) deve ser <= budget (%d)", tokens_after, budget))

	// 2. Âncoras preservadas
	testing.expect(t, ctx.messages[0].role == "system", "mensagem 0 deve ser system")
	testing.expect(t, ctx.messages[len(ctx.messages) - 1].role == "assistant", "ultima mensagem deve ser a conclusao")

	// 3. ZERO ORFÃOS: para cada tool message sobrevivente, seu tool_call deve existir, e vice-versa
	tool_ids_in_tools := make(map[string]bool, alloc)
	tool_ids_in_calls := make(map[string]bool, alloc)

	for m in ctx.messages {
		if m.role == "tool" {
			tool_ids_in_tools[m.tool_call_id] = true
		}
		if len(m.tool_calls) > 0 {
			for tc in m.tool_calls {
				tool_ids_in_calls[tc.id] = true
			}
		}
	}

	for tid in tool_ids_in_tools {
		testing.expect(t, tool_ids_in_calls[tid] == true, fmt.tprintf("tool_call_id '%s' em tool sem assistant correspondente", tid))
	}
	for cid in tool_ids_in_calls {
		testing.expect(t, tool_ids_in_tools[cid] == true, fmt.tprintf("tool call '%s' em assistant sem tool correspondente", cid))
	}

	// 4. Teste de serialização agêntica TOON com o contexto podado
	toon_out := serialize_toon_agent(&ctx, alloc)
	testing.expect(t, strings.contains(toon_out, "messages["), "tabela messages presente no TOON")
	testing.expect(t, strings.contains(toon_out, "tools_history["), "tabela tools_history presente no TOON")
}

