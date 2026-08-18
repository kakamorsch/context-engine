package engine

import "core:mem"

// Message representa uma mensagem individual no histórico, de forma plana.
// `role` e `content` são slices zero-copy: apontam para strings estáticas
// ou para buffers que vivem na arena da requisição. Nunca são copiados.
Message :: struct {
	role:    string,
	content: string,
}

// Message_Score guarda as estatísticas de peso de uma mensagem na janela
// de contexto. `statistical_score` e `recency_weight` são preenchidos pelo
// motor de relevância (Fase 2); aqui ficam zerados.
Message_Score :: struct {
	msg_index:         int,
	statistical_score: f32, // Relevância via BM25 local (Fase 2)
	recency_weight:    f32, // Multiplicador de proximidade temporal (Fase 2)
	token_count:       u32, // Contagem exata de tokens pós-BPE
}

// Chat_Context é o contexto completo de um ciclo de vida. Os arrays dinâmicos
// crescem dentro da arena da requisição, mantendo layout contíguo e
// localidade de cache, sem fragmentação de heap.
Chat_Context :: struct {
	messages: [dynamic]Message,
	scores:   [dynamic]Message_Score,
}

// Inicializa um Chat_Context vazio cujos arrays vivem no allocator dado
// (na prática, sempre o allocator da arena da requisição).
chat_context_init :: proc(allocator: mem.Allocator, capacity_hint := 16) -> Chat_Context {
	return Chat_Context{
		messages = make([dynamic]Message, 0, capacity_hint, allocator),
		scores   = make([dynamic]Message_Score, 0, capacity_hint, allocator),
	}
}

// Adiciona uma mensagem ao contexto, zero-copy: `role` e `content` são
// armazenados como slices do buffer original — o chamador garante que eles
// vivem na arena da requisição ou são strings estáticas.
// O `Message_Score` correspondente recebe a contagem exata de tokens via BPE.
push_message :: proc(ctx: ^Chat_Context, tok: ^Tokenizer, role, content: string) {
	append(&ctx.messages, Message{role = role, content = content})
	append(&ctx.scores, Message_Score{
		msg_index         = len(ctx.messages) - 1,
		statistical_score = 0,
		recency_weight    = 0,
		token_count       = count_tokens(tok, content),
	})
}

// Soma dos token_count de todas as mensagens. É a base para a decisão da
// sliding window com âncora (Fase 2).
total_tokens :: proc(ctx: ^Chat_Context) -> u32 {
	total: u32
	for s in ctx.scores {
		total += s.token_count
	}
	return total
}
