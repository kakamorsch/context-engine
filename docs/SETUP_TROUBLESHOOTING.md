# Guia de Instalação, Integração (`agy` & `kimi`) e Troubleshooting

Este documento registra as dificuldades reais encontradas durante a instalação em ambiente Linux sem `sudo` e na integração em produção com **Kimi Code (`kimi`)** e **Google Antigravity (`agy`)**, junto com as soluções definitivas adotadas no projeto.

---

## 1. Compilação em Linux sem `clang` ou sem `libcurl-dev`

### Problema A — `Could not spawn subprocess: clang: No such file or directory`
O compilador Odin invoca `clang` como driver do linker por padrão no Linux. Em máquinas onde apenas `gcc` está instalado (e sem acesso `sudo` para instalar `clang`), o build falha na etapa de linkagem.

**Solução sem `sudo` (shim temporário para `gcc`):**
```sh
mkdir -p /tmp/ce-linkbin
ln -sf "$(which gcc)" /tmp/ce-linkbin/clang
PATH="/tmp/ce-linkbin:$PATH" odin build . -out:context-engine -o:speed
rm -rf /tmp/ce-linkbin
```

### Problema B — Linkagem com `-lcurl` falha sem `libcurl4-openssl-dev`
Muitos sistemas Linux possuem a biblioteca de runtime (`libcurl.so.4`), mas não o symlink de desenvolvimento (`libcurl.so`) que o linker procura ao resolver `system:curl`.

**Solução sem `sudo`:**
```sh
mkdir -p ~/.local/lib
ln -sf /usr/lib/x86_64-linux-gnu/libcurl.so.4 ~/.local/lib/libcurl.so
odin build . -out:context-engine -o:speed -extra-linker-flags:"-L$HOME/.local/lib"
```

---

## 2. Instalação Global e Resolução de `vocab.bpe`

### Problema
Ao copiar o binário para `~/.local/bin/context-engine` e executá-lo a partir de outros diretórios (via `systemd`, shell ou hooks), o caminho padrão relativo `data/vocab.bpe` não era encontrado.

### Solução no projeto
O `main.odin` agora resolve o vocabulário BPE na seguinte ordem de prioridade:
1. Flag `-vocab <caminho>` ou variável `VOCAB_PATH`.
2. `./data/vocab.bpe` (quando executado da raiz do repositório).
3. `~/.local/share/context-engine/vocab.bpe` (instalação global).

**Passos de instalação global:**
```sh
mkdir -p ~/.local/bin ~/.local/share/context-engine
cp -f context-engine ~/.local/bin/context-engine
chmod 755 ~/.local/bin/context-engine
cp -f data/vocab.bpe ~/.local/share/context-engine/vocab.bpe
```

---

## 3. Integração com Kimi Code CLI (`kimi` v2.9+)

### Dificuldades encontradas
1. **Novo diretório de configuração (`~/.kimi-code/config.toml`)**: versões recentes do Kimi Code migraram de `~/.kimi/config.toml` para `~/.kimi-code/config.toml` (ou `$KIMI_CODE_HOME/config.toml`). Além disso, definir apenas `KIMI_BASE_URL` no ambiente não sobrescreve o `base_url` explícito do provider gerenciado `managed:kimi-code`.
2. **Preservação do OAuth gerenciado**: sobrescrever o `base_url` diretamente em `[providers."managed:kimi-code"]` pode interferir na sincronização automática de modelos/credenciais OAuth.
   - **Solução**: declarar um provider separado `[providers.context-engine]` com `type = "kimi"`, `base_url = "http://127.0.0.1:18080/v1"` e reutilizar o mesmo bloco OAuth (`[providers.context-engine.oauth]` com `storage = "file"` e `key = "oauth/kimi-code"`), mantendo `managed:kimi-code` intacto como fallback (`kimi -m kimi-code/k3.1-pro`).
3. **HTTP 400 `invalid_json` no turno 2 (tool calls multi-turno)**:
   - O Kimi Code v2.9+ envia `messages[].content` como **array de blocos** (`[{"type":"text","text":"..."}]`) em mensagens `role: "tool"`.
   - Modelos com `thinking` ativo (ex.: `k3.1-pro`) exigem preservação de `reasoning_content` nas mensagens `assistant` com `tool_calls`.
   - Para manter o Context Caching da Moonshot e compatibilidade com a Coding API, também é necessário encaminhar `prompt_cache_key`, `thinking`, `reasoning_effort`, `max_completion_tokens` e os headers `User-Agent` e `X-Msh-*`.
   - **Solução no projeto**: suporte nativo implementado em `src/engine/server.odin`, `context.odin`, `cache.odin` e `serialize.odin` (com teste de regressão em `phase12_test.odin`).
4. **Conflito com porta `8080`**: em máquinas de desenvolvimento, `8080` frequentemente colide com servidores locais. Recomenda-se uma porta dedicada (ex.: `18080`) gerenciada via `systemd --user`.

### Exemplo de serviço `systemd --user` (`~/.config/systemd/user/context-engine-kimi.service`)
```ini
[Unit]
Description=Context Engine HTTP Proxy for Kimi Code (agent + cache-friendly)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=%h/.local/bin/context-engine serve -mode agent -cache-friendly -compact-ratio 0.65 -port 18080 -budget 48000 -max-tool-tokens 2048 -model k3.1-pro -tee-dir /tmp/ce-tee -vocab %h/.local/share/context-engine/vocab.bpe -upstream https://api.kimi.com/coding/v1/chat/completions
Restart=on-failure
RestartSec=2

[Install]
WantedBy=default.target
```

Ativação:
```sh
systemctl --user daemon-reload
systemctl --user enable --now context-engine-kimi.service
curl http://127.0.0.1:18080/health
```

---

## 4. Integração com Google Antigravity (`agy`)

### Dificuldades encontradas
1. **Sem suporte a proxy HTTP OpenAI-compatible**: o `agy` comunica-se diretamente com o backend proprietário do Google Antigravity/Gemini e não expõe `base_url` OpenAI `/v1/chat/completions`. Por isso, a integração correta é via **hook `PreToolUse`** em `~/.gemini/config/hooks.json` (interceptando comandos verbosos de `run_command` via `context-engine run`) + regra opcional em `~/.gemini/config/rules/context-engine.md`.
2. **Armadilha crítica no contrato `PreToolUse` (`print("{}")` causa `deny`)**:
   - No contrato protojson do Antigravity, o campo `decision` é obrigatório quando um objeto JSON é emitido em `stdout`.
   - Emitir `{}` (JSON vazio sem `decision`) em comandos que não devem ser filtrados faz o `agy` interpretar como `DECISION_UNSPECIFIED` e **bloquear o comando** (`tool call denied by pre-tool hook`).
   - **Solução no projeto**: `ce-agy-hook.sh` (gerado por `context-engine init -target agy -g`) encerra com `exit 0` e **stdout completamente vazio** nos casos de pass-through, emitindo `{"decision": "allow", "overwrite": {"CommandLine": ...}}` apenas quando reescreve um comando da lista `NOISY_PREFIXES`.
3. **Segurança em comandos mutáveis**: `terraform apply` foi removido da lista `NOISY_PREFIXES` auto-aprovada para não contornar confirmações interativas de infraestrutura.

### Instalação rápida do hook no `agy`
```sh
context-engine init -target agy -g -tee-dir /tmp/ce-tee
mkdir -p ~/.gemini/config/rules
cp ~/.local/share/context-engine/integrations/agy/hooks.json ~/.gemini/config/hooks.json
cp ~/.local/share/context-engine/integrations/agy/context-engine.md ~/.gemini/config/rules/context-engine.md
```
