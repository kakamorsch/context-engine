package engine

import "core:mem"
import "core:strings"
import "core:sync"

// ============================================================================
// Fase 9 — Cache Incremental de Tokenização & Term_Stats (`Message_Cache`)
//
// Em loops ReAct / sessões longas via proxy HTTP stateless, o turno T reenvia
// todas as mensagens 0..T-1 idênticas + apenas 1..2 mensagens novas.
// Este cache de tamanho limitado (tabela plana direta power-of-two, zero
// ponteiros encadeados) memoriza `token_count` e `Term_Stats` (BPE + índice
// lexical normalizado + entity_salience) indexados por fingerprint de 128 bits
// + comprimento. Em cache hit, evita 100% do BPE, extração lexical e radix
// sort — trazendo até o cenário "pesado" (100 msgs / 200KB) para < 1 ms.
// ============================================================================

DEFAULT_CACHE_CAPACITY :: 2048

Cache_Entry :: struct {
	occupied:        bool,
	h1:              u64,
	h2:              u64,
	byte_len:        u32,
	token_count:     u32,
	ids:             []u32,
	counts:          []u32,
	total:           u32,
	norm_ids:        []u32,
	norm_counts:     []u32,
	norm_total:      u32,
	entity_salience: f32,
}

Message_Cache :: struct {
	mu:        sync.Mutex, // protege acessos concorrentes no proxy multi-thread (Fase 10)
	entries:   []Cache_Entry,
	mask:      u64,
	allocator: mem.Allocator,
	hits:      u64,
	misses:    u64,
	evictions: u64,
}

// Segundo hash independente (64-bit FNV/SplitMix) para fingerprint de 128 bits.
@(private)
fingerprint_128 :: proc(s: string) -> (h1: u64, h2: u64) {
	a: u64 = 14695981039346656037
	b: u64 = 0x9E3779B97F4A7C15
	for i in 0 ..< len(s) {
		c := u64(s[i])
		a ~= c
		a *= 1099511628211
		b = ((b << 5) + b) ~ (c + 0x517cc1b727220a95)
	}
	// Finalização avalanche em b
	b ~= b >> 30
	b *= 0xbf58476d1ce4e5b9
	b ~= b >> 27
	b *= 0x94d049bb133111eb
	b ~= b >> 31
	return a, b
}

@(private)
next_pow2_int :: proc(v: int) -> int {
	n := 16
	for n < v {
		n <<= 1
	}
	return n
}

// Inicializa um Message_Cache de capacidade fixa (arredondada para potência de 2).
// Vive no escopo do daemon/sessão (fora da Request_Arena), com memória estritamente limitada.
message_cache_init :: proc(capacity := DEFAULT_CACHE_CAPACITY, allocator := context.allocator) -> Message_Cache {
	cap_pow2 := next_pow2_int(capacity)
	return Message_Cache{
		entries   = make([]Cache_Entry, cap_pow2, allocator),
		mask      = u64(cap_pow2 - 1),
		allocator = allocator,
	}
}

@(private)
cache_entry_free :: proc(e: ^Cache_Entry, alloc: mem.Allocator) {
	if !e.occupied {
		return
	}
	if len(e.ids) > 0 {
		delete(e.ids, alloc)
	}
	if len(e.counts) > 0 {
		delete(e.counts, alloc)
	}
	if len(e.norm_ids) > 0 {
		delete(e.norm_ids, alloc)
	}
	if len(e.norm_counts) > 0 {
		delete(e.norm_counts, alloc)
	}
	e^ = {}
}

// Libera toda a memória do cache (no shutdown do processo ou fim dos testes).
message_cache_destroy :: proc(c: ^Message_Cache) {
	if len(c.entries) == 0 {
		return
	}
	for &e in c.entries {
		cache_entry_free(&e, c.allocator)
	}
	delete(c.entries, c.allocator)
	c^ = {}
}

// Snapshot thread-safe dos contadores do cache (para GET /stats).
message_cache_stats :: proc(c: ^Message_Cache) -> (hits, misses, evictions: u64) {
	if c == nil {
		return 0, 0, 0
	}
	sync.mutex_guard(&c.mu)
	return c.hits, c.misses, c.evictions
}

// Consulta o cache. Em hit, copia os arrays compactos de Term_Stats para a
// Request_Arena (custo ~0.1µs, imune a colisões de slot intra-requisição).
message_cache_lookup :: proc(
	c: ^Message_Cache,
	effective_content: string,
	arena_alloc: mem.Allocator,
) -> (token_count: u32, ts: Term_Stats, hit: bool) {
	if c == nil || len(c.entries) == 0 {
		return 0, {}, false
	}
	h1, h2 := fingerprint_128(effective_content)
	blen := u32(len(effective_content))

	sync.mutex_guard(&c.mu)
	slot := &c.entries[h1 & c.mask]

	if slot.occupied && slot.h1 == h1 && slot.h2 == h2 && slot.byte_len == blen {
		c.hits += 1
		ids_copy := make([]u32, len(slot.ids), arena_alloc)
		copy(ids_copy, slot.ids)
		counts_copy := make([]u32, len(slot.counts), arena_alloc)
		copy(counts_copy, slot.counts)

		nids_copy := make([]u32, len(slot.norm_ids), arena_alloc)
		copy(nids_copy, slot.norm_ids)
		ncounts_copy := make([]u32, len(slot.norm_counts), arena_alloc)
		copy(ncounts_copy, slot.norm_counts)

		return slot.token_count, Term_Stats{
			ids             = ids_copy,
			counts          = counts_copy,
			total           = slot.total,
			norm_ids        = nids_copy,
			norm_counts     = ncounts_copy,
			norm_total      = slot.norm_total,
			entity_salience = slot.entity_salience,
		}, true
	}

	c.misses += 1
	return 0, {}, false
}

// Armazena o resultado de tokenização + Term_Stats no slot correspondente.
message_cache_store :: proc(
	c: ^Message_Cache,
	effective_content: string,
	token_count: u32,
	ts: Term_Stats,
) {
	if c == nil || len(c.entries) == 0 {
		return
	}
	h1, h2 := fingerprint_128(effective_content)
	blen := u32(len(effective_content))

	sync.mutex_guard(&c.mu)
	slot := &c.entries[h1 & c.mask]

	if slot.occupied {
		if slot.h1 == h1 && slot.h2 == h2 && slot.byte_len == blen {
			return // já armazenado
		}
		c.evictions += 1
		cache_entry_free(slot, c.allocator)
	}

	ids_owned: []u32
	counts_owned: []u32
	if len(ts.ids) > 0 {
		ids_owned = make([]u32, len(ts.ids), c.allocator)
		copy(ids_owned, ts.ids)
		counts_owned = make([]u32, len(ts.counts), c.allocator)
		copy(counts_owned, ts.counts)
	}

	nids_owned: []u32
	ncounts_owned: []u32
	if len(ts.norm_ids) > 0 {
		nids_owned = make([]u32, len(ts.norm_ids), c.allocator)
		copy(nids_owned, ts.norm_ids)
		ncounts_owned = make([]u32, len(ts.norm_counts), c.allocator)
		copy(ncounts_owned, ts.norm_counts)
	}

	slot^ = Cache_Entry{
		occupied        = true,
		h1              = h1,
		h2              = h2,
		byte_len        = blen,
		token_count     = token_count,
		ids             = ids_owned,
		counts          = counts_owned,
		total           = ts.total,
		norm_ids        = nids_owned,
		norm_counts     = ncounts_owned,
		norm_total      = ts.norm_total,
		entity_salience = ts.entity_salience,
	}
}

// Variante incremental de `push_message`: consulta `cache` antes de rodar BPE
// e construção de `Term_Stats`. Se `cache == nil`, comporta-se identicamente a
// `push_message`. Retorna `cache_hit = true` quando reutilizou o cálculo.
push_message_cached :: proc(
	ctx: ^Chat_Context,
	tok: ^Tokenizer,
	cache: ^Message_Cache,
	role, content: string,
	tool_call_id: string = "",
	name: string = "",
	tool_calls: []Tool_Call = nil,
	reasoning_content: string = "",
) -> (cache_hit: bool) {
	alloc := ctx.messages.allocator
	effective_content := content
	if len(effective_content) == 0 && len(tool_calls) > 0 {
		b := strings.builder_make(alloc)
		for tc in tool_calls {
			strings.write_string(&b, tc.function.name)
			strings.write_byte(&b, ' ')
			strings.write_string(&b, tc.function.arguments)
			strings.write_byte(&b, ' ')
		}
		effective_content = strings.to_string(b)
	}

	tok_count: u32
	ts: Term_Stats
	if cache != nil {
		if c_tok, c_ts, hit := message_cache_lookup(cache, effective_content, alloc); hit {
			tok_count = c_tok
			ts = c_ts
			cache_hit = true
		}
	}

	if !cache_hit {
		tokens := encode(tok, effective_content, alloc)
		tok_count = u32(len(tokens))
		ts = term_stats_build_enriched(tokens, effective_content, alloc)
		if cache != nil {
			message_cache_store(cache, effective_content, tok_count, ts)
		}
	}

	append(&ctx.messages, Message{
		role              = role,
		content           = content,
		name              = name,
		tool_call_id      = tool_call_id,
		tool_calls        = tool_calls,
		reasoning_content = reasoning_content,
	})
	append(&ctx.scores, Message_Score{
		msg_index         = len(ctx.messages) - 1,
		statistical_score = 0,
		recency_weight    = 0,
		token_count       = tok_count,
	})
	append(&ctx.term_stats, ts)
	return cache_hit
}

// ============================================================================
// Fase 12 — Cache de Filtragem/Truncamento de Saídas de Ferramentas
// (`Tool_Filter_Cache`): evita re-executar `count_tokens`, `filter_tool_output`
// e `truncate_tool_output` em outputs de `role: "tool"` repetidos entre turnos
// de loops ReAct, garantindo determinismo byte-a-byte para KV Prompt Caching.
// ============================================================================

Tool_Filter_Entry :: struct {
	occupied:        bool,
	h1:              u64,
	h2:              u64,
	byte_len:        u32,
	max_tool_tokens: int,
	raw_tokens:      u32,
	filtered:        string,
	was_filtered:    bool,
	was_truncated:   bool,
}

Tool_Filter_Cache :: struct {
	mu:        sync.Mutex,
	entries:   []Tool_Filter_Entry,
	mask:      u64,
	allocator: mem.Allocator,
	hits:      u64,
	misses:    u64,
	evictions: u64,
}

tool_filter_cache_init :: proc(capacity := 512, allocator := context.allocator) -> Tool_Filter_Cache {
	cap_pow2 := next_pow2_int(capacity)
	return Tool_Filter_Cache{
		entries   = make([]Tool_Filter_Entry, cap_pow2, allocator),
		mask      = u64(cap_pow2 - 1),
		allocator = allocator,
	}
}

tool_filter_cache_destroy :: proc(c: ^Tool_Filter_Cache) {
	if c == nil || len(c.entries) == 0 {
		return
	}
	for &e in c.entries {
		if e.occupied && len(e.filtered) > 0 {
			delete(e.filtered, c.allocator)
		}
		e = {}
	}
	delete(c.entries, c.allocator)
	c^ = {}
}

@(private)
tool_filter_fingerprint :: proc(raw_content, cmd_hint: string, max_tool_tokens: int) -> (h1, h2: u64) {
	h1, h2 = fingerprint_128(raw_content)
	if len(cmd_hint) > 0 {
		ch1, ch2 := fingerprint_128(cmd_hint)
		h1 ~= ch1 * 0x9E3779B97F4A7C15
		h2 ~= ch2 * 0xbf58476d1ce4e5b9
	}
	h1 ~= u64(max_tool_tokens) * 0x94d049bb133111eb
	return h1, h2
}

tool_filter_cache_lookup :: proc(
	c: ^Tool_Filter_Cache,
	raw_content, cmd_hint: string,
	max_tool_tokens: int,
	arena_alloc: mem.Allocator,
) -> (raw_tokens: u32, filtered: string, was_filtered, was_truncated, hit: bool) {
	if c == nil || len(c.entries) == 0 {
		return 0, "", false, false, false
	}
	h1, h2 := tool_filter_fingerprint(raw_content, cmd_hint, max_tool_tokens)
	blen := u32(len(raw_content))

	sync.mutex_guard(&c.mu)
	slot := &c.entries[h1 & c.mask]
	if slot.occupied && slot.h1 == h1 && slot.h2 == h2 && slot.byte_len == blen && slot.max_tool_tokens == max_tool_tokens {
		c.hits += 1
		cloned := strings.clone(slot.filtered, arena_alloc)
		return slot.raw_tokens, cloned, slot.was_filtered, slot.was_truncated, true
	}
	c.misses += 1
	return 0, "", false, false, false
}

tool_filter_cache_store :: proc(
	c: ^Tool_Filter_Cache,
	raw_content, cmd_hint: string,
	max_tool_tokens: int,
	raw_tokens: u32,
	filtered: string,
	was_filtered, was_truncated: bool,
) {
	if c == nil || len(c.entries) == 0 {
		return
	}
	h1, h2 := tool_filter_fingerprint(raw_content, cmd_hint, max_tool_tokens)
	blen := u32(len(raw_content))

	sync.mutex_guard(&c.mu)
	slot := &c.entries[h1 & c.mask]
	if slot.occupied {
		if slot.h1 == h1 && slot.h2 == h2 && slot.byte_len == blen && slot.max_tool_tokens == max_tool_tokens {
			return
		}
		c.evictions += 1
		if len(slot.filtered) > 0 {
			delete(slot.filtered, c.allocator)
		}
		slot^ = {}
	}

	slot^ = Tool_Filter_Entry{
		occupied        = true,
		h1              = h1,
		h2              = h2,
		byte_len        = blen,
		max_tool_tokens = max_tool_tokens,
		raw_tokens      = raw_tokens,
		filtered        = strings.clone(filtered, c.allocator),
		was_filtered    = was_filtered,
		was_truncated   = was_truncated,
	}
}

tool_filter_cache_stats :: proc(c: ^Tool_Filter_Cache) -> (hits, misses, evictions: u64) {
	if c == nil {
		return 0, 0, 0
	}
	sync.mutex_guard(&c.mu)
	return c.hits, c.misses, c.evictions
}
