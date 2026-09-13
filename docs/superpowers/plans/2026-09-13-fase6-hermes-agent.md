# Fase 6 — Hermes Agent Integration & Tool-Loop Optimization — Plano de Implementação

> **Meta:** Otimizar o Context Engine para loops agênticos (ex.: Hermes Agent, ReAct), prevenindo a explosão de tokens de saídas brutas de ferramentas, garantindo a integridade de pares `tool_calls` <-> `tool` e estendendo a serialização TOON com preservação de schemas de ferramentas.

**Arquitetura DOD:**
- Mensagens de agente em layout contíguo com metadados zero-copy (`role: "tool"`, `tool_call_id`, `name`, `tool_calls`).
- Preservação exata do bloco raiz `tools: [...]` para o upstream sem re-serialização.
- Poda atômica em pares (`atomic_tool_pairing`) para evitar erros 400 por orfandade.
- Decaimento acelerado de saídas antigas de ferramentas ($\lambda_{\text{tool}} = 0.35$).
- Truncamento head/tail in-place para tool outputs gigantes (> 1024 tokens).
- Perfil `-mode agent` e compatibilidade com cross-compilação `linux_arm64`.

## Tasks

- [x] **Task 1: Schema Ingestion (Roles tool/assistant + calls) & Preservação de Tools**
  - Expansão de `Message` e `Chat_Message_Input` com `tool_call_id`, `name`, `tool_calls`
  - Extração zero-copy de `tools: [...]` do payload JSON original para despacho upstream
  - Atualização de `push_message` para suportar metadados agênticos
  - Testes unitários em `src/engine/agent_test.odin`

- [x] **Task 2: Heurística de Poda Agêntica & Integridade de Pares**
  - Truncamento head/tail in-place para saídas de ferramentas (`max_tool_output_tokens`)
  - Decaimento temporal diferenciado em `rank_messages` ($\lambda_{\text{tool}} = 0.35$)
  - Poda atômica (`atomic_tool_pairing`) em `window_enforce`: remoção conjunta de `tool_calls` e seus resultados `tool`
  - Testes em `src/engine/agent_test.odin`

- [x] **Task 3: Extensão TOON para Histórico de Ferramentas**
  - Suporte ao formato `tools_history[N]{id,name,output}` no `serialize_toon`
  - Formato híbrido/compatível para modelos que exigem tool calls nativos
  - Testes de serialização agêntica em `src/engine/agent_test.odin`

- [x] **Task 4: Perfil Hermes Agent (`-mode agent`) & Target ARM64**
  - Flag `-mode agent` e suporte a env `CE_MODE=agent`
  - Parametrização dinâmica de `max_tool_output_tokens`, `tool_recency_decay` e `atomic_tool_pairing`
  - Script e validação de cross-compilação para `linux_arm64`

- [x] **Task 5: Validação E2E com Ciclo ReAct Simulado e Documentação**
  - Bateria de testes de 10 turnos com chamadas consecutivas de ferramentas
  - Validação de ausência de orfandade de IDs
  - Medição de latência (< 0.5ms) sob payload agêntico
  - Atualização do `README.md` e fechamento do status em `AGENTS.md`
