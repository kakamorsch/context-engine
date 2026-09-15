# Adendo Técnico — Benchmark de Contexto Ultra-Longo e Retenção (NIaH)

**Documento:** auditoria de retenção de fatos críticos ("Needle in a Haystack")
**Data dos ensaios:** 2026-09-15
**Engine:** Context Engine v1.0 (Fases 1–6), modo `agent`
**Upstream:** MiniMax-M3 (`https://api.minimax.io/v1/chat/completions`)
**Complementa:** `docs/REPORTE_TECNICO_HERMES_MINIMAX.md`

---

## 1. Metodologia

### 1.1 Carga sintética

Histórico de chat realista com **483 mensagens** (484 com a query final):
logs nginx/systemd, saídas de `kubectl`/`terraform`/`dig`/`tcpdump` e
discussões técnicas de SRE — **96.658 tokens** medidos pelo BPE cl100k_base
do engine (~260KB de texto).

### 1.2 Agulhas inseridas

| Agulha | Profundidade | Conteúdo (fato crítico) |
|---|---:|---|
| **A** | 14,3% (msg #69) | `CONFIDENTIAL_TOKEN_ALPHA = 'hydra-9921'` |
| **B** | 47,4% (msg #229) | `INCIDENT_ROOT_CAUSE = 'vlan-leak-switch-04'` |
| **C** | 87,4% (msg #422) | `PRIMARY_DATABASE_OVERRIDE_IP = '10.240.12.89'` |

As agulhas foram embutidas em linhas de log plausíveis (rotação de segredos,
post-mortem, override de emergência), sem destaque estrutural — indistinguíveis
do palheiro para qualquer mecanismo que não seja busca por conteúdo.

### 1.3 Dupla verificação

Cada teste foi avaliado por dois caminhos independentes:

1. **Auditoria do buffer podado** — harness Odin replicando exatamente o
   pipeline do servidor (`rank_messages` com `tool_lambda=0.35` +
   `window_enforce` com `atomic_tool_pairing`, budget 8192) e inspecionando o
   conteúdo das mensagens **sobreviventes** (busca literal pelo marcador da
   agulha no buffer pós-poda).
2. **Teste vivo end-to-end** — POST real ao proxy (`serve -mode agent
   -budget 8192`) com MiniMax-M3 upstream, coletando headers `X-Tokens-*`,
   TTFB e a resposta final do modelo (avaliação humana de acurácia).

## 2. Resultados — Testes Vivos (proxy → MiniMax-M3)

| Teste | Query (intenção) | X-Tokens-Original | X-Tokens-Pruned | X-Tokens-TOON | Compressão | TTFB proxy |
|---|---|---:|---:|---:|---:|---:|
| **T1** — match direto | "causa raiz exata do incidente" | 96.658 | 88.527 | 8.398 | **91,3%** | 0,94s |
| **T2** — quase-semântico | "credencial confidencial do início" | 96.661 | 88.655 | 8.343 | **91,4%** | 0,56s |
| **T3** — síntese global | "liste os três parâmetros críticos" | 96.661 | 88.470 | 8.471 | **91,2%** | 1,28s |

**Baseline direto (sem proxy, mesmo payload de 96,6k tokens): TTFB 5,19s.**
Ou seja, além da economia de tokens, a poda de 91% reduziu o TTFB em
**~5,5×** (0,94s vs 5,19s) — o prefill de 96k tokens no upstream domina a
latência, e o custo interno do proxy (~7,7ms, ver §4) é irrelevante na
equação.

## 3. Resultados — Retenção vs. Profundidade (auditoria do buffer)

Configuração padrão do ensaio: budget **8192**, λ_tool **0,35** (modo agent).

| Teste | Agulha A (14%) | Agulha B (47%) | Agulha C (87%) | Resposta do M3 |
|---|:---:|:---:|:---:|---|
| **T1** — match direto | ✅ RETIDA | ✅ **RETIDA** | ❌ podada | **Acerto exato**: citou `vlan-leak-switch-04` com data e contexto do post-mortem |
| **T2** — quase-semântico | ❌ **PODADA** | ❌ podada | ❌ podada | **Omissão honesta**: "não há credencial definida no histórico" — sem alucinação |
| **T3** — síntese global | ❌ podada | ❌ podada | ❌ podada | **Grounded mas fora do alvo**: sintetizou parâmetros das mensagens sobreviventes (`max_connections`, circuit breaker), não as 3 agulhas |

Leituras:

- **T1 confirmou a tese central do engine**: com sobreposição lexical direta
  ("causa raiz", "incidente" presentes na query e na mensagem-agulha), o BM25
  resgatou a agulha do centro do palheiro (lost-in-the-middle superado)
  mesmo descartando 91,3% dos tokens — e, de quebra, também reteve a agulha
  A (termos correlatos).
- **T2 expôs a limitação estrutural do BM25 puro**: a query em português
  ("credencial confidencial") não tem interseção lexical com a chave em
  inglês (`CONFIDENTIAL_TOKEN_ALPHA`) — e a mensagem-agulha não continha os
  termos da query. Sem overlap, score ≈ 0 → podada. O M3 comportou-se bem:
  admitiu ausência em vez de alucinar.
- **T3 quantificou o trade-off de cobertura**: síntese global exige recall
  amplo; com 91% de poda, nenhuma agulha sobreviveu e o modelo respondeu com
  o que restou na janela — resposta gramaticalmente correta e *grounded*,
  mas não a pretendida.

## 4. Latência interna do proxy em ~97k tokens

Medido no harness de auditoria (mesma máquina, `-o:speed`):

| Fase do pipeline | Tempo |
|---|---:|
| Ingestão + BPE de 484 msgs (96,6k tokens) | 7,0 ms |
| `rank_messages` + `window_enforce` (podar 91%) | 0,65 ms |
| **Total interno** | **~7,7 ms** |

Comparativo de ponta a ponta (T1): proxy 0,94s vs direto 5,19s de TTFB —
overhead interno de **0,15%** do tempo total, com ganho líquido de 4,2s.

## 5. Matriz de Sensibilidade (λ × budget)

Auditoria de retenção das agulhas variando decaimento de recência e orçamento
(27 execuções):

| Teste | λ | budget 8192 | budget 16384 | budget 32768 |
|---|---|:---:|:---:|:---:|
| T1 | 0,35 / 0,15 / 0,05 | A✅ B✅ C❌ | A✅ B✅ C❌ | A✅ B✅ C❌ |
| T2 | 0,35 / 0,15 / 0,05 | ❌❌❌ | ❌❌❌ | ❌❌❌ |
| T3 | 0,35 / 0,15 / 0,05 | ❌❌❌ | ❌❌❌ | A❌ B❌ C✅ |

```
Retenção por profundidade (config padrão, budget 8192)

  Match lexical direto (T1)   14% ██████ retida   47% ██████ retida   87% ░░ podada
  Match indireto (T2)         14% ░░ podada       —                   —
  Síntese global (T3)         ░░ podada em todas as profundidades (budget 8k/16k)
                              87% ██████ retida apenas com budget 32k
```

**Achados da matriz:**

1. **λ é irrelevante para retenção de fatos antigos** em todas as 9
   combinações: com Δt > ~30 posições, `e^(-λ·Δt)` colapsa para ~0 mesmo em
   λ=0,05 — o score de mensagens antigas é 100% BM25. Recência só protege a
   cauda recente (~últimas 30 mensagens em λ=0,15; ~60 em λ=0,05).
2. **Budget não resgata agulha lexicalmente invisível**: no T2, nem 32768
   tokens (1/3 do histórico!) salvaram a agulha A — com score ≈ 0, ela fica
   no fim do ranking independentemente do tamanho da janela.
3. **Budget alto só ajuda cobertura via recência**: no T3, a agulha C
   (recente, 87%) sobreviveu apenas com 32768 — e mesmo assim A e B não.

## 6. Recomendações de Parametrização

### 6.1 Budget mínimo recomendado

| Perfil de carga | Budget recomendado | Justificativa (dados) |
|---|---|---|
| Loops ReAct / perguntas factuais diretas | **8.192** | Retenção perfeita de agulhas com match lexical a 91% de compressão (T1); TTFB 5,5× menor |
| Chats longos com perguntas de síntese/auditoria | **≥ 32.768** | Único ponto que recuperou agulha recente em query global (T3); ainda assim sem garantia para fatos antigos |
| Compliance / "nunca perder um fato" | budget alto + fatos críticos no system (âncora) | Ver 6.3 |

### 6.2 Peso de recência (λ)

Manter os defaults: **λ = 0,15** (chat) e **λ_tool = 0,35** (modo agent).
A matriz mostrou que variações de λ não alteraram retenção em nenhum teste —
o hiperparâmetro eficaz para retenção é a **sobreposição lexical
query↔mensagem**, não a recência. Não há ganho em tunar λ para este fim.

### 6.3 Limitação conhecida e mitigações (gap quase-semântico, T2)

BM25 é um retriever **lexical**: não ponteia divergência de vocabulário
(query em PT ↔ identificadores em EN). Mitigações, em ordem de custo:

1. **Registro de fatos na âncora** (disponível hoje, zero código): o system
   prompt nunca é podado. Agentes que gravam decisões críticas (tokens,
   root causes, overrides) numa mensagem `system` atualizada ou numa
   "fact registry" fixa no topo têm retenção garantida por construção.
2. **Reescrita de fato no registro**: instrumentar o agente (Hermes) para
   ecoar identificadores literais na mensagem (`"credencial CONFIDENTIAL_TOKEN_ALPHA definida"`) — cria o overlap lexical que o BM25 precisa.
3. **Roadmap do engine**: query expansion ou scoring híbrido
   (BM25 + embedding local leve) como fase futura — é a única solução
   estrutural para recall semântico puro.

## 7. Conclusão

- **A arquitetura se comporta como projetada**: 91% de compressão com
  retenção exata de fatos **lexicalmente endereçáveis** em qualquer
  profundidade (14%, 47%), TTFB 5,5× menor e overhead interno de ~7,7ms
  em ~97k tokens.
- **As falhas observadas são inerentes ao retrieval lexical**, não defeitos
  de implementação: match indireto (T2) e síntese global (T3) exigem as
  mitigações da seção 6.3 — nenhuma parametrização de λ/budget as resolve
  isoladamente.
- **O MiniMax-M3 mostrou-se um upstream seguro para o proxy**: raciocínio
  transparente (`<think>` intacto no passthrough), nenhuma alucinação sob
  poda agressiva — quando o fato não estava na janela, o modelo admitiu a
  ausência ou respondeu estritamente com o material sobrevivente.

---

*Metodologia reproduzível: payload gerado deterministicamente (seed 42),
auditoria executada com o mesmo código de produção do proxy
(`rank_messages`/`window_enforce`), testes vivos via
`context-engine serve -mode agent -budget 8192`.*
