package engine

import "core:mem"
import "core:mem/virtual"

// Request_Arena encapsula a arena de memória de um ciclo de requisição.
//
// Invariante do Context Engine: TODA alocação de uma requisição (strings,
// slices de tokens, arrays dinâmicos de contexto) usa o allocator desta
// arena. Nenhum `new`/`make` com o allocator default fora de setup estático.
// Ao fim do ciclo, `request_arena_destroy` libera tudo em O(1).
Request_Arena :: struct {
	inner: virtual.Arena,
}

// Inicializa uma arena do tipo Growing (blocos encadeados de memória virtual).
request_arena_init :: proc(a: ^Request_Arena, reserved: uint = virtual.DEFAULT_ARENA_GROWING_MINIMUM_BLOCK_SIZE) -> (err: virtual.Allocator_Error) {
	return virtual.arena_init_growing(&a.inner, reserved)
}

// Retorna o allocator da arena para uso em `make`/`new` durante a requisição.
request_arena_allocator :: proc(a: ^Request_Arena) -> mem.Allocator {
	return virtual.arena_allocator(&a.inner)
}

// Reseta a arena mantendo os blocos reservados (reuso entre requisições).
request_arena_reset :: proc(a: ^Request_Arena) {
	virtual.arena_free_all(&a.inner)
}

// Libera todos os blocos da arena em tempo constante. Equivalente ao
// `arena_free_all` do documento de arquitetura; nenhum objeto individual
// precisa (ou pode) ser liberado separadamente.
request_arena_destroy :: proc(a: ^Request_Arena) {
	virtual.arena_destroy(&a.inner)
}
