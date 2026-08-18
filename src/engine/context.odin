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
// de contexto. `statistical_score` (BM25 normalizado) e `recency_weight`
// (decaimento exponencial) são preenchidos por `rank_messages` a cada turno.
Message_Score :: struct {
	msg_index:         int,
	statistical_score: f32, // Relevância via BM25 local
	recency_weight:    f32, // Multiplicador de proximidade temporal
	token_count:       u32, // Contagem exata de tokens pós-BPE
}

// Chat_Context é o contexto completo de um ciclo de vida. Os arrays dinâmicos
// crescem dentro da arena da requisição, mantendo layout contíguo e
// localidade de cache, sem fragmentação de heap. Os três arrays são paralelos
// (mesmo índice = mesma mensagem) e `window_enforce` os compacta juntos.
Chat_Context :: struct {
	messages:   [dynamic]Message,
	scores:     [dynamic]Message_Score,
	term_stats: [dynamic]Term_Stats, // TF cacheado por mensagem (Fase 2)
}

// Inicializa um Chat_Context vazio cujos arrays vivem no allocator dado
// (na prática, sempre o allocator da arena da requisição).
chat_context_init :: proc(allocator: mem.Allocator, capacity_hint := 16) -> Chat_Context {
	return Chat_Context{
		messages   = make([dynamic]Message, 0, capacity_hint, allocator),
		scores     = make([dynamic]Message_Score, 0, capacity_hint, allocator),
		term_stats = make([dynamic]Term_Stats, 0, capacity_hint, allocator),
	}
}

// Adiciona uma mensagem ao contexto, zero-copy: `role` e `content` são
// armazenados como slices do buffer original — o chamador garante que eles
// vivem na arena da requisição ou são strings estáticas.
// Tokeniza UMA vez: os ids alimentam o token_count e o Term_Stats cacheado.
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

// Variante sem tokenização para testes/ingestão de conteúdo já processado.
push_message_raw :: proc(ctx: ^Chat_Context, role, content: string) {
	append(&ctx.messages, Message{role = role, content = content})
	append(&ctx.scores, Message_Score{msg_index = len(ctx.messages) - 1})
	append(&ctx.term_stats, Term_Stats{})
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
