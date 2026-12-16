package engine

import "core:mem"
import "core:strings"
import "core:sync"

// ============================================================================
// Fase 12 — Prompt Caching Estável (`Prefix_Cache` & Cache-Friendly Framing)
//
// Problema resolvido: re-serializar o histórico em um único bloco TOON e podar
// mensagens a cada turno muda os bytes iniciais do payload, invalidando o KV
// Prompt Cache dos provedores upstream (Anthropic 0,1x read / 1,25x write,
// OpenAI, DeepSeek, MiniMax).
//
// Solução (Prefixo Imutável + Checkpoints em Lote com Histerese):
//   1. Abaixo do orçamento: emite mensagens nativas byte-a-byte idênticas aos
//      turnos anteriores (~100% KV cache hit + outputs de tools já filtrados).
//   2. Ao estourar o orçamento: compacta o histórico antigo em LOTE até 60% do
//      budget num bloco TOON congelado ("checkpoint"), guardado no Prefix_Cache.
//   3. Nos N turnos seguintes (enquanto checkpoint + cauda <= budget): reutiliza
//      o checkpoint EXATO byte-a-byte + cauda nativa crescente -> ~90%-96% de
//      KV Prompt Cache hit sem nunca ultrapassar a janela!
// ============================================================================

DEFAULT_PREFIX_SESSIONS :: 128
DEFAULT_COMPACT_RATIO :: f32(0.60)

Prefix_Session :: struct {
	occupied:             bool,
	s_h1:                 u64,
	s_h2:                 u64,
	// Checkpoint congelado (válido se has_checkpoint == true)
	has_checkpoint:       bool,
	checkpoint_end_index: int,    // índice exclusivo coberto pelo checkpoint
	checkpoint_end_h1:    u64,    // fingerprint de messages[checkpoint_end_index - 1]
	checkpoint_end_h2:    u64,
	checkpoint_toon:      string, // string TOON imutável (alocada em cache.allocator)
	checkpoint_tokens:    u32,
	// Sequência emitida no turno anterior para medir `prefix_stable_tokens` exato
	last_emitted_hashes:  []u64,
	last_emitted_tokens:  []u32,
}

Prefix_Cache :: struct {
	mu:                 sync.Mutex,
	sessions:           []Prefix_Session,
	mask:               u64,
	allocator:          mem.Allocator,
	checkpoint_reuses:  u64,
	checkpoint_creates: u64,
}

Cache_Friendly_Result :: struct {
	out_messages:         []Message,
	tokens_sent:          u32,
	tokens_pruned:        u32,
	prefix_stable_tokens: u32,
	checkpoint_reused:    bool,
	checkpoint_created:   bool,
}

prefix_cache_init :: proc(capacity := DEFAULT_PREFIX_SESSIONS, allocator := context.allocator) -> Prefix_Cache {
	cap_pow2 := next_pow2_int(capacity)
	return Prefix_Cache{
		sessions  = make([]Prefix_Session, cap_pow2, allocator),
		mask      = u64(cap_pow2 - 1),
		allocator = allocator,
	}
}

@(private)
prefix_session_free :: proc(s: ^Prefix_Session, alloc: mem.Allocator) {
	if !s.occupied {
		return
	}
	if len(s.checkpoint_toon) > 0 {
		delete(s.checkpoint_toon, alloc)
	}
	if len(s.last_emitted_hashes) > 0 {
		delete(s.last_emitted_hashes, alloc)
	}
	if len(s.last_emitted_tokens) > 0 {
		delete(s.last_emitted_tokens, alloc)
	}
	s^ = {}
}

prefix_cache_destroy :: proc(pc: ^Prefix_Cache) {
	if pc == nil || len(pc.sessions) == 0 {
		return
	}
	for &s in pc.sessions {
		prefix_session_free(&s, pc.allocator)
	}
	delete(pc.sessions, pc.allocator)
	pc^ = {}
}

prefix_cache_stats :: proc(pc: ^Prefix_Cache) -> (reuses, creates: u64) {
	if pc == nil {
		return 0, 0
	}
	sync.mutex_guard(&pc.mu)
	return pc.checkpoint_reuses, pc.checkpoint_creates
}

// Fingerprint 128-bit de uma mensagem completa (role + content + metadados de tool).
@(private)
message_fingerprint_128 :: proc(m: ^Message) -> (h1, h2: u64) {
	a, b := fingerprint_128(m.content)
	ra, rb := fingerprint_128(m.role)
	a ~= ra * 0x9E3779B97F4A7C15
	b ~= rb * 0xbf58476d1ce4e5b9
	if len(m.tool_call_id) > 0 {
		ta, tb := fingerprint_128(m.tool_call_id)
		a ~= ta * 0x94d049bb133111eb
		b ~= tb * 0x517cc1b727220a95
	}
	if len(m.name) > 0 {
		na, nb := fingerprint_128(m.name)
		a ~= na * 0x2545F4914F6CDD1D
		b ~= nb * 0x9E3779B97F4A7C15
	}
	for tc in m.tool_calls {
		ia, ib := fingerprint_128(tc.id)
		fa, fb := fingerprint_128(tc.function.name)
		aa, ab := fingerprint_128(tc.function.arguments)
		a ~= (ia ~ fa ~ aa) * 0x9E3779B97F4A7C15
		b ~= (ib ~ fb ~ ab) * 0xbf58476d1ce4e5b9
	}
	return a, b
}

// Identidade da sessão a partir das 1-2 primeiras mensagens (system + primeira msg).
@(private)
session_fingerprint_128 :: proc(messages: []Message) -> (h1, h2: u64) {
	if len(messages) == 0 {
		return 0, 0
	}
	h1, h2 = message_fingerprint_128(&messages[0])
	if len(messages) >= 2 {
		a2, b2 := message_fingerprint_128(&messages[1])
		h1 ~= a2 * 0x517cc1b727220a95
		h2 ~= b2 * 0x94d049bb133111eb
	}
	return h1, h2
}

// Encontra índice seguro de início da cauda nativa preservando o conjunto de trabalho
// recente (até `tail_cap` tokens, mínimo 2 mensagens) sem deixar `role: "tool"` órfão
// no começo da cauda. Evita amnésia mid-turn quando o agente lê vários arquivos antes
// de produzir a resposta final.
@(private)
find_safe_tail_start :: proc(messages: []Message, scores: []Message_Score, start_after_system: int, tail_cap: u32) -> int {
	n := len(messages)
	if n <= start_after_system + 2 {
		return start_after_system
	}
	// Começa garantindo ao menos as 2 últimas mensagens (alinhadas fora de `role: "tool"`).
	tail_start := n - 2
	for tail_start > start_after_system && messages[tail_start].role == "tool" {
		tail_start -= 1
	}

	// Expande a cauda para trás dentro do limite `tail_cap` preservando leituras recentes
	// do turno ativo, mantendo ao menos 2 mensagens antigas para formar o checkpoint.
	acc: u32 = 0
	for i in tail_start ..< n {
		acc += scores[i].token_count
	}
	min_old_keep := start_after_system + 2
	for tail_start > min_old_keep {
		cand := tail_start - 1
		// Recua o grupo atômico inteiro caso `cand` seja `role: "tool"`
		for cand > min_old_keep && messages[cand].role == "tool" {
			cand -= 1
		}
		group_toks: u32 = 0
		for i in cand ..< tail_start {
			group_toks += scores[i].token_count
		}
		if acc + group_toks > tail_cap {
			break
		}
		acc += group_toks
		tail_start = cand
	}
	return tail_start
}

// Constrói a sequência de mensagens otimizada para KV Prompt Caching:
//   - Preserva prefixo byte-a-byte idêntico entre turnos (nativo abaixo do budget,
//     ou `system + frozen_checkpoint_TOON + cauda nativa` após compactação em lote).
//   - Compacta em lote com histerese (`compact_ratio`, padrão 0,60) somente quando
//     o orçamento estoura, amortizando 1 cache-write em dezenas de cache-reads (0,1x).
//   - Mede `prefix_stable_tokens` exatos comparando com o turno anterior da sessão.
build_cache_friendly_messages :: proc(
	ctx: ^Chat_Context,
	tok: ^Tokenizer,
	pc: ^Prefix_Cache,
	budget: u32,
	allocator: mem.Allocator,
	is_agent_mode := false,
	tool_lambda := RECENCY_LAMBDA,
	atomic_pairing := false,
	entity_boost: f32 = 0.0,
	compact_ratio := DEFAULT_COMPACT_RATIO,
) -> Cache_Friendly_Result {
	n := len(ctx.messages)
	if n == 0 {
		return {}
	}

	has_system := (ctx.messages[0].role == "system")
	start_old := has_system ? 1 : 0
	sys_tokens: u32 = has_system ? ctx.scores[0].token_count : 0
	total_in := total_tokens(ctx)

	s_h1, s_h2 := session_fingerprint_128(ctx.messages[:])

	// 1. Consulta checkpoint congelado existente na sessão (se houver Prefix_Cache)
	saved_has_cp := false
	saved_cp_end := 0
	saved_cp_h1: u64 = 0
	saved_cp_h2: u64 = 0
	saved_cp_toon := ""
	saved_cp_tokens: u32 = 0

	if pc != nil && len(pc.sessions) > 0 {
		sync.mutex_guard(&pc.mu)
		slot := &pc.sessions[s_h1 & pc.mask]
		if slot.occupied && slot.s_h1 == s_h1 && slot.s_h2 == s_h2 && slot.has_checkpoint {
			saved_has_cp = true
			saved_cp_end = slot.checkpoint_end_index
			saved_cp_h1 = slot.checkpoint_end_h1
			saved_cp_h2 = slot.checkpoint_end_h2
			saved_cp_toon = strings.clone(slot.checkpoint_toon, allocator)
			saved_cp_tokens = slot.checkpoint_tokens
		}
	}

	res: Cache_Friendly_Result
	out_msgs := make([dynamic]Message, 0, n + 1, allocator)
	out_toks := make([dynamic]u32, 0, n + 1, allocator)

	// Caso A: Existe checkpoint congelado compatível com o prefixo atual
	if saved_has_cp && saved_cp_end > start_old && saved_cp_end <= n {
		eh1, eh2 := message_fingerprint_128(&ctx.messages[saved_cp_end - 1])
		if eh1 == saved_cp_h1 && eh2 == saved_cp_h2 {
			tail_tokens: u32 = 0
			for i in saved_cp_end ..< n {
				tail_tokens += ctx.scores[i].token_count
			}
			cand_total := sys_tokens + saved_cp_tokens + tail_tokens
			if cand_total <= budget {
				if has_system {
					append(&out_msgs, ctx.messages[0])
					append(&out_toks, ctx.scores[0].token_count)
				}
				append(&out_msgs, Message{role = "user", content = saved_cp_toon})
				append(&out_toks, saved_cp_tokens)
				for i in saved_cp_end ..< n {
					append(&out_msgs, ctx.messages[i])
					append(&out_toks, ctx.scores[i].token_count)
				}
				res.tokens_sent = cand_total
				if total_in > cand_total {
					res.tokens_pruned = total_in - cand_total
				}
				res.checkpoint_reused = true
			}
		}
	}

	// Caso B: Sem checkpoint reutilizável e total cabe no budget -> nativo integral (100% prefix-stable!)
	if len(out_msgs) == 0 && total_in <= budget {
		for i in 0 ..< n {
			append(&out_msgs, ctx.messages[i])
			append(&out_toks, ctx.scores[i].token_count)
		}
		res.tokens_sent = total_in
		res.tokens_pruned = 0
	}

	// Caso C: Estourou o orçamento -> Compactação em LOTE com histerese (alvo = compact_ratio * budget)
	new_cp_end := 0
	new_cp_h1: u64 = 0
	new_cp_h2: u64 = 0
	new_cp_toon := ""
	new_cp_tokens: u32 = 0

	if len(out_msgs) == 0 {
		non_sys := (budget > sys_tokens) ? (budget - sys_tokens) : 0
		tail_cap := u32(f32(non_sys) * 0.45)
		tail_start := find_safe_tail_start(ctx.messages[:], ctx.scores[:], start_old, tail_cap)
		tail_tokens: u32 = 0
		for i in tail_start ..< n {
			tail_tokens += ctx.scores[i].token_count
		}

		// Se houver mensagens antigas suficientes para formar um checkpoint
		if tail_start > start_old {
			ratio := compact_ratio
			if ratio <= 0.1 || ratio > 0.95 {
				ratio = DEFAULT_COMPACT_RATIO
			}
			batch_target := u32(f32(budget) * ratio)
			// Garante um piso saudável para o checkpoint histórico (evita esmagar
			// o checkpoint para ~100 tokens quando a cauda ativa atual é grande),
			// mantendo folga de histerese dentro de 85% do budget para reuso futuro.
			usable_budget := (budget > sys_tokens + tail_tokens + 64) ? (budget - sys_tokens - tail_tokens) : 32
			max_cp_with_headroom := u32(f32(budget) * 0.85)
			cp_cap: u32 = usable_budget
			if max_cp_with_headroom > sys_tokens + tail_tokens + 32 {
				cp_cap = min(cp_cap, max_cp_with_headroom - sys_tokens - tail_tokens)
			} else {
				cp_cap = max(u32(32), usable_budget / 2)
			}
			min_healthy_cp := (budget > sys_tokens) ? ((budget - sys_tokens) / 3) : 32
			cp_budget: u32 = 32
			if batch_target > sys_tokens + tail_tokens + 32 {
				cp_budget = batch_target - sys_tokens - tail_tokens
			}
			if cp_budget < min_healthy_cp {
				cp_budget = min(min_healthy_cp, cp_cap)
			}
			if cp_budget < 32 {
				cp_budget = 32
			}

			// Destilação semântica para o checkpoint histórico:
			// Se o bloco antigo excede `cp_budget`, removemos primeiro saídas brutas
			// antigas de `role: "tool"` (e stubs `assistant` vazios só de `tool_calls`)
			// cujas conclusões já foram sintetizadas nas respostas seguintes do assistente.
			// Como o checkpoint é serializado em TOON (mensagem textual única), isso não
			// gera orfandade de tool_call_id e preserva 100% dos objetivos iniciais e
			// conclusões intermediárias do agente antes de podar qualquer turno humano/assistente.
			old_total_tokens: u32 = 0
			has_conversational := false
			for i in start_old ..< tail_start {
				old_total_tokens += ctx.scores[i].token_count
				m := ctx.messages[i]
				if m.role == "user" || (m.role == "assistant" && len(m.content) > 0) {
					has_conversational = true
				}
			}
			drop_stale_tools := (old_total_tokens > cp_budget) && has_conversational

			// Monta subcontexto [antigas + query] para ranquear por BM25 + podar se ainda exceder
			sub := chat_context_init(allocator, (tail_start - start_old) + 1)
			for i in start_old ..< tail_start {
				m := ctx.messages[i]
				if drop_stale_tools {
					if m.role == "tool" || (m.role == "assistant" && len(m.content) == 0 && len(m.tool_calls) > 0) {
						continue
					}
				}
				append(&sub.messages, m)
				sc := ctx.scores[i]
				sc.msg_index = len(sub.messages) - 1
				append(&sub.scores, sc)
				append(&sub.term_stats, ctx.term_stats[i])
			}
			// Anexa query como âncora temporária para BM25
			q_idx := n - 1
			append(&sub.messages, ctx.messages[q_idx])
			q_sc := ctx.scores[q_idx]
			q_sc.msg_index = len(sub.messages) - 1
			append(&sub.scores, q_sc)
			append(&sub.term_stats, ctx.term_stats[q_idx])

			rank_messages(&sub, len(sub.messages) - 1, allocator, tool_lambda = tool_lambda, entity_boost = entity_boost)
			// Budget do subcontexto inclui os tokens da query âncora (que será removida após a poda).
			// Sempre ancora a 1ª mensagem de usuário (tarefa/objetivo inicial da sessão).
			_ = window_enforce(
				&sub,
				cp_budget + q_sc.token_count,
				allocator,
				atomic_tool_pairing = atomic_pairing && !drop_stale_tools,
				anchor_first_user = true,
			)

			// Remove a query âncora do final de `sub`
			old_surviving := sub.messages[:len(sub.messages) - 1]
			toon_body: string
			if is_agent_mode {
				toon_body = serialize_toon_agent(old_surviving, allocator)
			} else {
				sub_only := Chat_Context{messages = sub.messages}
				resize(&sub_only.messages, len(old_surviving))
				toon_body = serialize_toon(&sub_only, allocator)
			}

			new_cp_toon = strings.concatenate({"[Context Engine Checkpoint]\n", toon_body}, allocator)
			new_cp_tokens = count_tokens(tok, new_cp_toon)
			new_cp_end = tail_start
			new_cp_h1, new_cp_h2 = message_fingerprint_128(&ctx.messages[tail_start - 1])

			if has_system {
				append(&out_msgs, ctx.messages[0])
				append(&out_toks, ctx.scores[0].token_count)
			}
			append(&out_msgs, Message{role = "user", content = new_cp_toon})
			append(&out_toks, new_cp_tokens)
			for i in tail_start ..< n {
				append(&out_msgs, ctx.messages[i])
				append(&out_toks, ctx.scores[i].token_count)
			}

			res.tokens_sent = sys_tokens + new_cp_tokens + tail_tokens
			if total_in > res.tokens_sent {
				res.tokens_pruned = total_in - res.tokens_sent
			}
			res.checkpoint_created = true
		} else {
			// Apenas system + <=2 mensagens: sem espaço para checkpoint, envia nativo
			for i in 0 ..< n {
				append(&out_msgs, ctx.messages[i])
				append(&out_toks, ctx.scores[i].token_count)
			}
			res.tokens_sent = total_in
		}
	}

	res.out_messages = out_msgs[:]

	// 2. Mede prefixo byte-a-byte estável contra o turno anterior e atualiza Prefix_Cache
	cur_hashes := make([]u64, len(out_msgs), allocator)
	for i in 0 ..< len(out_msgs) {
		mh1, mh2 := message_fingerprint_128(&out_msgs[i])
		cur_hashes[i] = mh1 ~ (mh2 * 0x9E3779B97F4A7C15)
	}

	if pc != nil && len(pc.sessions) > 0 {
		sync.mutex_guard(&pc.mu)
		slot := &pc.sessions[s_h1 & pc.mask]
		same_session := slot.occupied && slot.s_h1 == s_h1 && slot.s_h2 == s_h2

		if same_session {
			// Conta tokens iniciais com hash idêntico ao turno anterior
			limit := min(len(cur_hashes), len(slot.last_emitted_hashes))
			for i := 0; i < limit; i += 1 {
				if cur_hashes[i] == slot.last_emitted_hashes[i] {
					res.prefix_stable_tokens += out_toks[i]
				} else {
					break
				}
			}
		} else {
			if slot.occupied {
				prefix_session_free(slot, pc.allocator)
			}
			slot.occupied = true
			slot.s_h1 = s_h1
			slot.s_h2 = s_h2
		}

		if res.checkpoint_reused {
			pc.checkpoint_reuses += 1
		}
		if res.checkpoint_created {
			pc.checkpoint_creates += 1
			if len(slot.checkpoint_toon) > 0 {
				delete(slot.checkpoint_toon, pc.allocator)
			}
			slot.has_checkpoint = true
			slot.checkpoint_end_index = new_cp_end
			slot.checkpoint_end_h1 = new_cp_h1
			slot.checkpoint_end_h2 = new_cp_h2
			slot.checkpoint_toon = strings.clone(new_cp_toon, pc.allocator)
			slot.checkpoint_tokens = new_cp_tokens
		}

		if len(slot.last_emitted_hashes) > 0 {
			delete(slot.last_emitted_hashes, pc.allocator)
		}
		if len(slot.last_emitted_tokens) > 0 {
			delete(slot.last_emitted_tokens, pc.allocator)
		}
		slot.last_emitted_hashes = make([]u64, len(cur_hashes), pc.allocator)
		copy(slot.last_emitted_hashes, cur_hashes)
		slot.last_emitted_tokens = make([]u32, len(out_toks), pc.allocator)
		copy(slot.last_emitted_tokens, out_toks[:])
	}

	return res
}
