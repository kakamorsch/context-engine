# Contribuindo para o Context Engine

Contribuições, relatos de bugs, benchmarks em cargas reais e pull requests são
muito bem-vindos!

## Pré-requisitos

- **Compilador Odin** recente (testado com `dev-2026-10` e `dev-2026-12`).
- **libcurl** instalada no sistema (necessária apenas para link do transporte HTTPS/TLS em `src/engine/http_curl.odin`).
- *(Em sistemas Linux sem `clang` ou sem o symlink `libcurl.so` de desenvolvimento, veja as instruções sem `sudo` em [docs/SETUP_TROUBLESHOOTING.md](docs/SETUP_TROUBLESHOOTING.md).)*

## Executando Testes e Benchmarks

Execute sempre a partir da **raiz do repositório** (os caminhos em `data/` são relativos ao diretório atual):

```sh
# Suíte completa de testes unitários e de integração local (85 testes, memory tracking ativo)
odin test src/engine

# Compilação otimizada do binário
odin build . -out:context-engine -o:speed

# Benchmark completo (latência, serialização, SSE, filtros, cache, eval 12 tarefas e FinOps KV Cache)
odin run bench -o:speed

# Eval ponta a ponta ao vivo contra qualquer endpoint OpenAI-compatible (raw vs classic vs cache_friendly)
CE_EVAL_URL=https://api.minimax.io/v1/chat/completions CE_EVAL_MODEL=MiniMax-M3 CE_EVAL_API_KEY=... \
  python3 scripts/eval_e2e.py --budget 3000
```

Teste opcional de integração HTTPS real (pulado por padrão):

```sh
CE_TEST_HTTPS=1 CE_TEST_URL=https://postman-echo.com/post odin test src/engine \
  -define:ODIN_TEST_NAMES=engine.test_https_integracao_real
```

## Diretrizes de Código (Data-Oriented Design)

O Context Engine mantém invariantes rígidas de performance e simplicidade:

- **Arena por requisição**: toda alocação de um ciclo de requisição deve usar o allocator de `Request_Arena` (`src/engine/memory.odin`). Exceção apenas para estruturas de longa vida no setup do processo (como `Tokenizer`, `Message_Cache`, `Rule_Set`).
- **Zero vazamentos de memória**: o runner `odin test src/engine` ativa tracking de memória por padrão — todo teste deve terminar com zero leaks.
- **Zero-copy**: prefira fatias (`string`/`[]u8`) apontando para buffers originais na arena em vez de cópias intermediárias.
- **Arrays planos**: os arrays de `Chat_Context` (`messages`, `scores`, `term_stats`) são paralelos; qualquer poda ou reordenação deve movê-los juntos.
- **Zero dependências externas**: use apenas `core:*` da stdlib do Odin (única exceção: FFI direto com `system:curl` em `http_curl.odin`; **não** usar `vendor:curl`).
- **Sem `slice.sort` em caminhos quentes de volume**: para ordenação de `[]u32` / `[]Term_Pair` em volume, utilize o radix sort LSD adaptativo de `src/engine/relevance.odin`.
- **Escopo de `defer` em Odin**: lembre-se de que `defer` executa ao fim do **bloco**, não da função.

## Fluxo de Pull Request

1. Crie uma branch descritiva a partir de `master`.
2. Adicione ou atualize testes cobrindo a mudança em `src/engine/*_test.odin`.
3. Garanta que `odin test src/engine` e `odin build . -out:context-engine -o:speed` passem sem erros ou leaks.
4. Se a mudança afetar caminhos quentes (tokenizer, BM25, janela, filtros ou cache), rode `odin run bench -o:speed` e inclua os números antes/depois na descrição do PR.
5. Para ideias de onde contribuir, consulte o [Roadmap](docs/ROADMAP.md).
