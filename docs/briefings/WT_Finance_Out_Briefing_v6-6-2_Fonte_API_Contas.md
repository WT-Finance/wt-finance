# Out-briefing — v6.6.2 · Fonte API, etapa 2: espelho de contas do Monde

**PATCH** da série "Fonte API" · **PR #322** (draft) · Branch `feat/v6-6-2-fonte-api-contas` · Base
`367b0735` (merge do #321) · Briefing `docs/briefings/briefing-v6-6-2-fonte-api-contas.md` · Migrations **0312**
(aditiva, APLICADA 04/12), **0313** (aditiva, APLICADA 04/12) e **0314** (destrutiva; nasceu em `supabase/patches/`,
**APLICADA pelo Yan em TTY em 04/12**) · **0315**, **0316**, **0317** e **0318** (aditivas, APLICADAS 11/12 — achados da
conferência real) · ADR-**0187** · Banco na **0318**, livre **0319**; ADR livre **0188**.

## 1. Origem

Segunda etapa da série "Fonte API" (decidida pelo Yan em 03/12): um espelho das contas do Monde — a pagar e a receber,
com categorias, rateio por centro de custo e por empresa, operação, itens de fatura de cartão e movimentações —
alimentado pela API oficial v3, em PARALELO às bases de upload, e conferido contra **Em aberto**, **Movimentação** e
**Contas a receber** (opção "C"). Nenhuma tela troca de fonte. Webhook condicionado à sondagem (decisão "a"). Histórico
desde 01/2024. Meta: 0 divergência real. Rota A. Em 04/12 o Yan escolheu a **cadência A** (4 ticks/h) depois que a
regra de parada 1 do plano disparou (cada página de LISTA vira uma linha no Histórico do Monde).

## 2. Entregue

| Missão | Commit | O quê |
|---|---|---|
| M1 | `8ffc63b3` | Briefing |
| — | `3c857c02` | **0312**: conferência de Vendas 16:30 → 16:20 UTC (no 1º dia saiu `pulado`, colidindo com o incremental do minuto :30) |
| M3 | `0db6034c` | **0313** aplicada (espelho, 20 RPCs `monde_ct_*`, 2 crons inativos) + patch 0314 + ADR-0187 + baseline + `database.ts` |
| M5 | `17665327` | Receptor `POST /api/monde/webhook` (HMAC, dedup, 503 sem segredo), isenção no proxy; dormente até o cadastro |
| M4 + M6 | `816f48cd` | Cliente v3 (contas, movimentos, categorias, `/logs`), transform (allowlist, sinal), carga (modo `contas`), conferência + alarme `contas_api_divergencia` (modo `contas-conferencia`), espera de lock nas duas conferências, processos no TS |
| — | `b9f29f98` | `scripts/monde/cadastrar-webhook.mjs` (ato do Yan pós-deploy; sem `--confirmar` só confere) |
| Revisão 1 | `c220c5a5` | Achados do `revisor` (1 ALTO + MÉDIOs, §6) |
| 0314 | `e91f3a9e` | 0314 aplicada pelo Yan; `git mv`; baseline; paridade de processos (8); contrato do painel (13 expectativas) |
| Revisão 2 | `01f7f3b7` | Achados MÉDIOs da 2ª revisão (§6): pendente com 3 tentativas, fatia que só cresce com folga, régua da releitura por 404, `erroRpcDe` único, disjuntor de FORMATO |
| M7 | `b39c6885`, `9fbb5fa9` | Carga inicial e conferência de Contas a receber (§5); docs |
| Conferência real | `6b46f1b8` | **0315** (o espelho busca o que referencia; passo `referências`) + **0316** (Em aberto sem o título 0,00 sem categoria) |
| Conferência real | `f291362c` | **0317** (referências só de quem cita dentro da janela do histórico) + teste de paridade com `HISTORICO_INICIO_MES` |
| Conferência real | `ec4d5037` | **0318** (Movimentação: fatura multi-movimento na data de liquidação; item que aponta para fatura sai; 0,00 × ausente) |
| M7 | (fechamento) | Conferência real das três bases (§5); docs |

**Como funciona, em uma linha por peça** (o detalhe é o ADR-0187):
- **Carga** (cron `monde-contas`, minutos 10/25/40/55, ≤ 230 s, mesmo lock do espelho): categorias 1×/dia; descoberta
  das liquidadas e emitidas do dia; movimentos do dia 1×/h; varredura retomável das abertas 1×/dia e depois de cada
  carga do Em aberto; histórico desde 01/2024 uma vez; fila de detalhe com prioridade (0 = vivo, 1 = histórico).
- **Conferência** (cron `monde-contas-conferencia`, :05): por carga de upload aplicada; portão por base; releitura do
  detalhe das divergentes; classes atrasada / em trânsito / real / não classificada; alarme de ESTADO por base.
- **Webhook**: só SINAL (fila + alteração pontual); o corpo nunca é dado.

## 3. Banco

- **0312** (aditiva, aplicada 04/12 com backup-gate verde; `revisor-db` aprovou): `cron.alter_job` da conferência de
  Vendas para `20 16 * * *` UTC (13:20 BRT). Motivo medido: a 1ª conferência (04/12 13:30:02) saiu `pulado` —
  o `monde-incremental` (*/15) disparou no mesmo segundo e segurou o lock 46 s; o minuto 30 colidiria todo dia.
- **0313** (aditiva, aplicada 04/12 ~19:10 UTC; backup-gate verde): 15 tabelas + 3 auxiliares no schema `monde` (RLS +
  REVOKE), 20 RPCs `monde_ct_*` SECURITY DEFINER só `service_role`, 2 crons **inativos**. `revisor-db` antes de aplicar:
  0 CRÍTICO/ALTO; MÉDIOs M1–M7 e B1 corrigidos ANTES de aplicar (§6). **Ensaio em transação revertida contra produção:
  75/75 casos ok** (`~/projects/relatorios-janus/sonda-v6-6-2/ensaio-0313.mjs`). Pós-aplicação: RPCs pela REST com
  service_role; baseline regenerado; `database.ts` com as 20 entradas novas tiradas do gerador (mesmo desvio consciente
  da v6.6.0: o CLI fixado emite outro formato e regenerar o arquivo inteiro traria diff sem relação com a versão).
- **0314** (destrutiva por classificação — recria os 2 CHECKs do vigia e `ingestao_execucao_abrir`): processos
  `monde-contas` e `monde-contas-conferencia`; expectativas novas INATIVAS (60 min / 3 h); `ingestao_vigia_estado` deixa
  de contar `pulado` como sinal de vida para as duas CONFERÊNCIAS. Ensaio revertido 11/11. **B7** antes da aplicação: o
  corpo vivo de `ingestao_execucao_abrir` era idêntico ao da 0311 (`b7-execucao-abrir.mjs`). **Aplicada pelo Yan em
  TTY em 04/12**; conferência pós-aplicação só leitura (`verifica-0314.mjs`): 0 falhas (schema_migrations, os 2 CHECKs,
  a função, as 2 expectativas inativas, a exceção do vigia, ACL só service_role, REST devolvendo as expectativas novas).
  Baseline: diff = exatamente os 4 objetos da 0314 + `ultima_migration`.
- **0315** (aditiva, aplicada 11/12 03:05 UTC; gate verde): tabela `monde.conta_referencia_ausente` (memória de tentativa,
  RLS + REVOKE) + `monde_ct_referencias_pendentes(p_limite)` (sincroniza e ESCOLHE, não marca) +
  `monde_ct_referencias_tentadas(p_ids)` (marca só o consultado). Ensaio revertido 23/23 (`ensaio-0315.mjs`); REST ok;
  `database.ts` com as 2 entradas novas.
- **0316** (aditiva, mesma aplicação): `monde_ct_conferir` com o corpo da 0313 (conferido idêntico ao vivo) + 1 predicado no
  Em aberto (`valor_final IS DISTINCT FROM 0 OR com categoria`).
- **0317** (aditiva, 11/12 03:58 UTC): `monde_ct_referencias_pendentes` com o corpo da 0315 + 3 predicados de janela
  (`v_desde = 2024-01-01`). Ensaio revertido 15/15; REST ok (84 contas / 381 movimentos; anon 401).
- **0318** (aditiva, 11/12 05:20 UTC): `monde_ct_conferir` com o corpo da 0316 (conferido idêntico ao vivo,
  `m7-conferir-drift-0316.mjs`) + 3 mudanças no ramo da Movimentação (§5). Ensaio revertido 10/10 (`ensaio-0318.mjs`); REST
  (`verifica-0318-rest.mjs`): Movimentação 106, Em aberto 171, Contas a receber 77, anon 401.
- A cada uma: baseline regenerado (diff = só os objetos da migration + `ultima_migration`), `rpc-contrato` + drift
  266/266. Na 0318, a 1ª rodada do `rpc-contrato` teve 12 falhas por `57014` (statement timeout) em
  `get_marketing_gastos_resumo` — sem relação com a 0318; o bloco passou 29/29 logo depois e o conjunto inteiro, 266/266.
- Nenhuma migration destrutiva pendente em `supabase/migrations/`.

## 4. Sondagem real (M2, só GET) — o que mandou no desenho

- **Custo:** cada PÁGINA de lista (`/bills`, `/account_movements`, `/bills?number=`) = 1 linha "Consultado(s) N
  registro(s) via API" no Histórico do Monde. Detalhe, `/categories` e `/logs` não geram. → regra de parada 1; o Yan
  escolheu a cadência A (estimativa ~880 linhas/dia + ~3,3 mil páginas de histórico uma vez).
- **Movimentação, dia cheio (25/11):** 322 títulos no arquivo × 287 na API → 284 iguais, **0 diferença de valor**; o
  resíduo foi explicado inteiro (fatura de cartão paga = suas compras no dia do pagamento; movimento em conta de cartão;
  transferências; contas liquidadas em outro dia).
- **Sinal provado por categoria** (284/284). **Cartão no Em aberto provado** (compras abertas são contas `kind=normal`;
  a fatura nunca aparece no arquivo).
- **Contas a receber (venc. 10/12 × carga de 26/11 16:04):** 59 iguais, 21 divergentes → 17 em trânsito (alteradas depois
  do upload, pelo `/logs?resource_id=`) + 4 só na planilha que `/bills?number=` não acha (provável exclusão).
- **Webhook:** `bills.changed/deleted` assináveis pela credencial; nenhum cadastrado. `/logs?resource_id=` dá a hora da
  edição; `/logs?kind=deletion` traz nome de pessoa e não traz o número → exclusão só se prova pelo espelho (404).
- **Achado fora do escopo:** a credencial do Monde usada pelo Janus ("Tiago") tem OUTRO consumidor — ~180 páginas/h de
  `/sales` com filtro `status=canceled` a ~1 página/s, que nenhum código do Janus faz. Sem credencial própria, o custo
  no Histórico não se mede por consumidor.

## 5. Carga inicial e conferência real (M7)

**Durações medidas antes de ligar crons (B2 do revisor-db, 2 dias de produção):** `monde-incremental` p50 27 s / p95
231 s; `monde-vendas-produto` p50 1 s / p95 9 s / máx 32 s; `monde-reconciliacao` p50 205 s / máx 232 s. O slot do
contas (:10, ≤ 230 s) termina antes do incremental do :15. A conferência de contas (:05) colide com a reconciliação de
06:05 UTC: espera 60 s e sai `pulado` (que para conferência não é sinal); a das 07:05 roda.

**Carga inicial** — pela rota LOCAL da worktree contra produção (precedente da v6.6.0), com o laço
`~/projects/relatorios-janus/sonda-v6-6-2/m7-carga.mjs`: só dispara `?mode=contas` em janela sem cron de produção
(respeita :00/:07 mod 15, 06:05/06:20/06:35 e 16:20 UTC) e com o lock LIDO livre, para nunca roubar o tick do
incremental ou do vendas-produto. O modo `contas` não abre alarme (só grava execução; a expectativa está inativa).
- 1º tick (04/12 20:22 UTC): 230 s, 181 chamadas, 0×429, 0 erro; 84 páginas de lista (60 da varredura das abertas, 20 do
  histórico, descoberta), 94 detalhes, 135 categorias; 4.118 contas no espelho; fila p0 3.024 / p1 1.000.
- Tamanho: o histórico lista ~1.000 liquidadas por mês → ~80 mil contas; a ~2 ticks por 15 min, **~3 dias** até drenar.
- **Pausa 04/12 22:34 → 07/12 ~12:10 UTC** (o PC precisou ser desligado): o laço saiu limpo pelo `m7-PARAR` depois do
  tick 14 (0 erro, 0×429 em todos); trava livre e nenhuma execução aberta conferidas antes de desligar e de novo na
  retomada. Estado na pausa: 18.118 contas (2.558 com detalhe), fila p0 9.344 / p1 6.216, histórico em 2024-05. Nada se
  perde — cursor e fila vivem no banco —, e o prazo de ~3 dias corre só com a máquina ligada.
- **Pausas e quedas** (todas sem perda — cursor e fila vivem no banco):
  - 07/12 20:26 → 08/12 11:48 UTC: PC desligado sem aviso, **entre** dois ticks (trava sem linha, nenhuma execução aberta).
  - 08/12 20:00 → 21:20 UTC: pausa limpa pelo `m7-PARAR`.
  - **09/12 06:30 UTC: o PC reiniciou NO MEIO de um tick.** Efeito em produção: a trava ficou presa até o TTL (15 min) e
    três processos saíram `pulado` por `lock_ocupado` — reconciliação das 06:35 (mês 2026-10), vendas-produto 06:37 e
    incremental 06:45; tudo `ok` de 06:52 em diante, **0 alarme**. A execução `monde-contas` daquele tick ficou **órfã**
    (`em_curso` sem fim): o vigia só avalia `ok`/`pulado`, então não alarma; aparece "em curso" no painel. Não foi fechada
    (escrita em registro de produção) — pendência do Yan (§9).
  - 10/12 10:45 → 11:56 UTC: pausa limpa pelo `m7-PARAR`.
- **Números finais (04/12 20:22 → 10/12 21:34 UTC, 480 ticks):** **83.844 chamadas à API, 0×429**; **76.709 detalhes de
  conta** lidos, 673 contas excluídas (404); 65.785 movimentos; tick médio de 229 s. Espelho final: **76.379 contas,
  76.265 com detalhe** (a diferença são as excluídas), listas do histórico concluídas em 09/12 03:52 UTC.
- **Depois da carga, até a conferência (10/12 21:37 → 11/12 04:25 UTC): 79 ticks a mais, todos 200** — 56 até o portão
  (varredura nova das abertas pedida por `ct_pedido_abertas`, porque o RPA subiu Em aberto e Movimentação 33 min depois da
  varredura diária; 3.259 movimentos soltos drenados), 14 da 1ª drenagem de referências (0315, parada pelo fecho transitivo) e
  9 da 2ª (0317). 5.303 chamadas, 469 páginas de lista (a varredura das abertas e a releitura de 8 dias), **0×429**.
- **Erros: 2 ticks em 480, ambos de rede, passageiros e sem perda** — 09/12 05:11 (`[monde:bill] falha de rede` depois das
  retentativas do cliente) e 09/12 14:25 (`RPC monde_ct_contas_detalhe_upsert falhou` sem SQLSTATE nem identificador =
  `fetch` do supabase-js falhou ou resposta não-JSON do gateway). No segundo, o 1º lote de 20 foi gravado, o 2º falhou e a
  etapa da fila parou com orçamento sobrando; o tick seguinte releu as mesmas contas da frente da fila sem erro (não é
  payload). Melhoria BAIXA registrada (§10): erro de RPC sem SQLSTATE derruba a etapa da fila inteira.
- **Páginas de lista = linhas no Histórico do Monde** (detalhe, `/logs` e `/categories` não contam — §4): 6.304 no total,
  das quais **4.062 do histórico (uma vez)** e 1.160 das varreduras das abertas. Por dia (UTC, carga local a ~8 ticks/h):
  04/12 645 · 07/12 1.680 · 08/12 2.165 · 09/12 1.234 · 10/12 580 (já sem histórico). **Regime depois do histórico:**
  descoberta = 2 páginas por tick (p50; p95 3; média 2,2) + varredura diária completa das abertas = 227 páginas. Na
  cadência A de produção (4 ticks/h) isso dá **~208 + 227 ≈ 435 linhas/dia**, mais as buscas por número da conferência
  (teto 20 por execução, só para número que o espelho não conhece) — abaixo das ~880/dia estimadas no plano.

**Leitura antecipada (fase 1 SÓ LEITURA, `monde_ct_conferir` via REST, 04/12 20:54 UTC — portão ainda vermelho):**
- **Em aberto** (upload de 03/12 15:25 × varredura completa das abertas iniciada em 04/12 17:22): 11.621 títulos no
  upload × 11.673 na API → **11.565 iguais (99,5%)**, 149 divergentes (93 só na API, 41 só no upload, 15 de valor) — com
  mais de 24 h entre o upload e a varredura, o perfil é de contas criadas, liquidadas ou editadas depois do upload; a
  classificação (`/logs`) vem com a fila drenada.
- Movimentação (1.048 dias da janela ainda sem leitura) e Contas a receber (liquidadas do histórico ainda não listadas):
  sem leitura útil até o histórico avançar.
- Script: `~/projects/relatorios-janus/sonda-v6-6-2/m7-conferir.mjs` (retorno integral em JSON ao lado, sem nome).

**Conferência real (fase 1 SÓ LEITURA `monde_ct_conferir` via REST + classificação fora da rota).** Rodar o modo
`contas-conferencia` local contra produção abriria o alarme pelo ambiente local (lição da v6.6.0: alarme de estado aberto
local engole a notificação de produção). A classificação replica a regra da rota sem gravar
(`~/projects/relatorios-janus/sonda-v6-6-2/m7-classificar.mjs`): corte = T_upload − 5 min; prova do espelho
(`conta_alteracao`) → `/logs?resource_id=` de cada conta (insertion/edition/deletion/custom; não gera linha no Histórico)
→ número que o espelho não conhece: `/bills?number=` (lista, teto 60). Sem prova ⇒ real.

| Base | Upload (T_upload) | Títulos upload × API | Iguais | Divergentes | Em trânsito | Real |
|---|---|---|---|---|---|---|
| **Contas a receber** | 08/12 14:07 BRT (card manual) | 37.180 × 37.214 | 37.150 (99,92%) | 77 (47 só API, 13 só upload, 17 valor) | **77** (52 por `/logs`, 25 pela prova do espelho) | **0** |
| **Em aberto** | 10/12 09:49 BRT (RPA) | 11.202 × 11.132 | 11.071 | 171 (40 só API, 110 só upload, 21 valor) | **170** (por `/logs`) | 1 resíduo declarado (231115) |
| **Movimentação** | 10/12 09:49 BRT (RPA) | 60.158 × 60.244 | 60.148 | 106 (87 só API, 10 só upload, 9 valor) | **87** (86 por `/logs`, 1 criada depois do corte) | 1 atrasada + 6 lacuna D + **12 permanentes** (abaixo) |

Leitura final de 11/12 05:22 UTC, **depois da 0318**, com o portão verde nas três (fila vazia, 0 movimento solto, varredura
das abertas iniciada depois do T_upload, histórico concluído); classificação de 05:36 (359 chamadas, das quais 8 buscas por
número = 8 linhas no Histórico). Contas a receber já tinha saído 57/57 em trânsito na 1ª leitura (10/12 21:35); a diferença
para 77 é só o tempo passado desde o upload de 08/12.

**Como a Movimentação chegou a 106** — cada passo é uma correção da própria versão (§3, ADR-0187, adendo):
- **11/12 01:54 — 685 divergentes** (portão verde pela 1ª vez): 557 "reais" e 128 não classificadas na classificação offline.
  Causas: o resíduo de fatura multi-movimento (407 linhas) e três lacunas do espelho — **A** compras citadas por item de
  fatura de 2024 mas liquidadas antes de 2024 (97 contas); **B** conta criada depois com data retroativa, citada por movimento
  (4); **C** vínculo conta → movimento ausente de `monde.movimentacao` (749).
- **0315 + 0316 (03:05) e 0317 (03:58)** — o espelho busca o que referencia, só a partir de quem cita dentro da janela.
  Drenagem pelo laço local `--ate-referencias`: 9 ticks, 0 erro, 0×429, de 84 contas / 381 movimentos ausentes até 0 entregáveis
  ("FIM — referências sem entrega" às 04:25). **04:26 — 523 divergentes**: as lacunas A/B/C fecharam; sobravam o resíduo (407)
  e 29 casos explicados um a um.
- **0318 (05:20)** — a fatura multi-movimento passa a sair como o arquivo a mostra (compras na data de liquidação), o item que
  aponta para outra fatura sai, e 0,00 × ausente não é divergência. **106 divergentes**, nenhuma nova.

**Os 19 que não são em trânsito, conta a conta** (só leitura; o detalhe e o `/logs` não geram linha no Histórico):
- **1 atrasada — 78200** (04/12, −4.628,89 no upload): o detalhe do espelho é de 07/12 (2.628,89); a API **hoje** tem 4.628,89 e
  um movimento novo — a conta mudou entre 07/12 e a exportação. Em produção a conferência relê o detalhe da divergente antes de
  classificar e ela sai **atrasada** (sem alarme). É exatamente a métrica de frescor do espelho; o webhook a fecharia na hora.
- **6 da lacuna D** — 231045 e 231046 (23/10), 230976 (02/12), 230960, 230972 e 230969 (0,04 a 0,40): existem na API e o espelho
  não as tem — contas criadas depois com data retroativa além da folga da descoberta. Em produção a busca por número (teto 20 por
  execução) as traz; por um ciclo podem sair atrasadas ou reais. Resíduo declarado (ADR-0187, adendo, c).
- **12 permanentes** — a conta existe, não há alteração depois do corte e a divergência não muda com o tempo:
  - **9 de centavos** em compras de cartão de 2024–2025 (135813 ×3, 149597, 149716, 160096, 162313, 176530-2 ×2):
    Σ|Δ| = **R$ 0,13** (8 de R$ 0,01 e uma de R$ 0,05). O cartão cobra o valor exato do item e o arquivo, que sai em linhas por
    categoria, arredonda cada pedaço.
  - **230034** (2 linhas): o arquivo põe o pagamento em 27/11 (a liquidação) e a API o movimento em 30/11 (mesmo valor, −6.714,69).
    É o único caso em 141 contas de um movimento com data do movimento ≠ liquidação em que o arquivo usa a liquidação (130 usam
    a data do movimento).
  - **158111** (28/10/2024, −247,86): compra paga por uma fatura (158112) que por sua vez foi paga dentro de outra fatura
    (150205); o movimento é de cartão e sai da Movimentação, e o arquivo mostra a compra no dia da liquidação.
  Com os crons ligados, **esses 12 abririam o alarme da Movimentação na 1ª conferência e ele nunca resolveria**. Tolerância de
  centavos e aceite de resíduo são **decisão de produto** (a conferência de Vendas compara ao centavo) — proposta no §9.

**Em aberto — 231115** (30/11, −4.620,00, só no upload): o número não existe mais na API — excluído depois da exportação; o log
de exclusão não traz o número, então não há prova de hora. Sai "real" até o próximo upload, que já não o traz. Resíduo declarado.

**Em aberto e Movimentação — portão vermelho na 1ª leitura (10/12 21:35 UTC), por desenho:** o RPA subiu as duas bases em
10/12 às 09:49 BRT, **33 min depois** do início da varredura diária das abertas (09:16 BRT) — o Em aberto exige varredura
iniciada depois do T_upload. A Movimentação acusou **3.259 movimentos soltos sem detalhe**: o passo que os lê só roda com
folga de orçamento, e a carga inicial nunca teve folga (fila cheia em todo tick). Resolução sem código novo: o pedido de
varredura que a própria rota grava (`ct_pedido_abertas`, chave `ct_*` do controle do espelho, via RPC) e o laço local
seguindo até o portão fechar (60 soltos por tick ≈ 7 h). Prévia com o portão vermelho, só para ordem de grandeza: Em aberto
11.202 × 11.171, 11.133 iguais, 102 divergentes; Movimentação 60.158 × 59.620, 59.538 iguais, 691 divergentes.

### Gates de fechamento (11/12, depois da 0318)
`rm -rf .next` + `npm run build` ok · `npx tsc --noEmit` limpo · `npm run lint` limpo · `npm test`: **3.171 verdes**; o único
arquivo vermelho é `oraculo-demonstrativo` (fixture perdida, §10). Em 2 de 4 rodadas do dia o bloco de Marketing do
`rpc-contrato` caiu inteiro por `57014` (statement timeout) em `get_marketing_gastos_resumo` — RPC que só lê
`financeiro.fato_fluxo` e `raw.lancamentos_movimentacao` (nada do espelho); nas outras 2 passou 29/29 (§10).

### Gates (04/12, depois das correções da 2ª revisão)
`npm run build` ok (com `rm -rf .next` antes, porque o `next dev` da carga rodou na worktree) · `npx tsc --noEmit` limpo ·
`npm run lint` limpo · `npm test`: **3.136 testes verdes**; o único arquivo vermelho é `oraculo-demonstrativo` (fixture
perdida, §10). `rpc-contrato.test.ts` inteiro verde depois da 0314. Smoke: a carga real (ticks pela rota local contra
produção, 0 erro, 0×429) é o smoke da rota `contas`; o webhook tem os testes de assinatura/dedup e entra no build.

## 6. Parecer da revisão

### `revisor-db` — 0312 (aprovada) e 0313 + patch 0314 (APROVADA, 0 CRÍTICO/ALTO, antes de aplicar)
Corrigidos antes de aplicar a 0313: **M1** contador e limpeza de `contas_divergencia` só com portão verde; **M2**
`conta_alteracao` mescla (maior início, maior fim, fonte do maior início); **M3** prova de lista só se a varredura
completa anterior viu a conta com hash, fim = now(); **M4** `conta_fila.sinal_em` + `p_lido_antes_de` (aviso entre o GET e
o upsert não se perde); **M5** conta com ≥ 5 falhas vai ao fim da prioridade e sai do portão em `fila_com_falha`; **M6**
`fila_prioridade_1` no portão; **M7** `movimentos_multi_conta` informado; **B1** poda de divergência parada 90 d.
Pendências levadas ao TS e fechadas: M8 (conferência sem nada a fazer conclui `ok`, só lock = `pulado`), B2 (durações
medidas, §5), B3 (teste de allowlist do `raw`), B7 (corpo vivo conferido). **Registrado, não corrigido — B5:**
`monde_ct_conferencia_gravar` não é idempotente — uma repetição após timeout do cliente soma 2 no contador de
execuções sem prova da carga; efeito: uma divergência sem prova pode virar real uma execução antes.

### `revisor` (M4 + M6, sobre `816f48cd`) — 0 CRÍTICO, 1 ALTO, 6 MÉDIO, 4 BAIXO → corrigidos em `c220c5a5`
- **ALTO** — decisão de alarme perdida: a carga ficava `completa` e a execução seguinte não reavaliava. Corrigido: a
  decisão não aplicada fica em `ct_alarme_pendente:<base>` e é reaplicada antes do próximo conferir; `resolverIncidente`
  devolve boolean.
- MÉDIOs corrigidos: erro de FORMATO no detalhe vira falha só da conta; descoberta com fatia adaptativa; movimento solto
  com 404 relê o dia (≤ 2/tick); pedido de releitura de movimentos estreito (1º..último dia da amostra); `semProva` no
  e-mail. BAIXOs: eco de erro de banco na carga (`ErroRpc`), número nulo, base validada no alarme.
- **MANTIDOS (decisão registrada):** MÉDIO 1 — "não classificada vira real na 3ª execução" vale também quando a causa é
  falha de API: é a regra do plano/ADR; o e-mail separa esses "sem prova" — **decisão de produto do Yan** (§9).
  MÉDIO 6 — a fila do histórico segura as três bases durante a carga inicial: deliberado (§5).

### `revisor` (correções de `c220c5a5`) — APROVADO COM RESSALVAS, 0 CRÍTICO/ALTO
Os 7 itens fecham o achado de origem. Resíduos e tratamento:
- **M1** decisão perdida se a ação de alarme E a gravação do pendente falham juntas → gravação do pendente com até 3
  tentativas e recuo curto; resíduo (queda de banco mais longa que as tentativas) registrado no ADR-0187.
- **M2** fatia da descoberta oscilava 1↔2 → só cresce se a projeção de páginas couber no teto.
- **M3** releitura de dia por 404 com folga de 20 s (o dia custa até ~39 s) → mesma régua de orçamento dos passos que listam.
- **M4** a conferência ainda ecoava `message` do banco → mesma forma de erro da carga (código + identificador).
- **B2** disjuntor: 3 erros de FORMATO seguidos param a fila no tick. **B5** texto dos "sem prova" no e-mail.
- **Registrados (BAIXO):** B1 pendente ilegível só sai à mão (o log diz; pendente `abrir` velho pode gerar um e-mail
  "aberto" seguido de resolução); B3 dia com movimento 404 que a lista ainda traz é relido todo tick (≤ 2 dias); B4 pedido
  de movimentos com ≥ 400 dias é recusado e o portão segue vermelho; B6 Fase A sem lock (abrir/resolver idempotentes).
- **Fora do escopo (pré-existente, v6.6.0):** o alarme `vendas_api_divergencia` tem a mesma janela de decisão perdida e
  não usa o retorno de `resolverIncidente`; reavalia todo dia (atraso ≤ 1 dia). O boolean novo permite o mesmo conserto
  num patch.

### Correções da conferência real (0315–0318)
- **`revisor-db` 0315/0316** (2 rodadas): 0315 APROVADA; 0316 aprovada depois de trocar `<> 0` por `IS DISTINCT FROM 0`
  (valor nulo não pode sair da comparação).
- **`revisor` 0315** (2 rodadas): ALTO — o passo `referências` podia consumir o orçamento reservado da fila → não consome
  `RESERVA_PARA_FILA_MS`; MÉDIOs corrigidos (lote não gravado não conta tentativa; 4xx persistente é do item). Corrigido por
  mim depois da 2ª rodada, com testes: erro 4xx persistente não trava os itens de trás (poison pill).
- **`revisor-db` 0317**: APROVADA COM RESSALVAS — MÉDIO: a data da janela no SQL e `HISTORICO_INICIO_MES` no TS andam
  juntas → teste de paridade em `carga.test.ts`; MÉDIO: `ausentes` muda de significado → só alimenta resumo e log.
- **`revisor-db` 0318** (2 rodadas): APROVADA COM RESSALVAS, depois APROVADA. BAIXOS aplicados: soma NULL do lado presente
  não conta como zero (sem o `COALESCE` a linha sumiria das duas contagens); limite da soma líquida declarado; comentário
  da unificação de datas; a regra "item → fatura" se apoia na medição de 11/12 (registrada no ADR).

### `verificador-visual`
N/A — a versão não toca tela (o rótulo novo em `/admin/ingestao` vem de `ROTULO_PROCESSO`/`ROTULO_ALARME`, coberto pelo
teste de paridade do painel).

## 7. Advisor

| Agente | Consultas | Mudou o rumo |
|---|---|---|
| Orquestrador | validação do plano (03–04/12) | sim — varreduras retomáveis (as ~253 páginas das abertas não cabem em 230 s) e portão por base |
| implementador M3 (banco) | 1 (momento 3) | sim — `ct_prova` do cartão, REVOKE dos auxiliares, header da 0314, desempate do `DISTINCT ON` |
| implementador M5 (webhook) | 0 | — |
| implementador M4 (carga) | 2 (momentos 1 e 3) | sim — hash só de campos normalizados, dia com erro não avança, reserva de 60 s para a fila |
| implementador M6 (conferência) | 1 (momento 3) | sim — cache por conta e por número no teto de API |
| implementadores das correções (2 rodadas) | 0 | — |
| revisor, revisor-db, exploradores | 0 | — |

Custo: pendência do Yan (`/usage` é comando humano e não separa por agente).

## 8. Divergências briefing × repo (decididas no plano, registradas)

1. **Unidade da Movimentação = título × data de movimentação** (o arquivo é por movimento e corta parcelas pela janela).
2. **Hora da alteração** sem feed: webhook (`occurred_at`), intervalo de varredura e `/logs?resource_id=` só das divergentes.
3. **Carimbo de Contas a receber** = hora do upload (card manual), não da exportação — folga maior no "em trânsito".
4. **Numeração:** o briefing previa aditiva 0312 + destrutiva 0313; a 0312 virou o horário da conferência de Vendas,
   então o espelho é a **0313** e o vigia a **0314**.
5. **Releitura do detalhe das divergentes** antes de classificar (nova classe "atrasada", sem alarme) substituiu a
   varredura de a-receber (~750 páginas por carga) que o plano previa.

## 9. 🔴 Pendências do Yan

1. **Credencial PRÓPRIA só-leitura do Monde para o Janus (com Webhooks)** — na Vercel e no `.env.local` ANTES do deploy;
   a atual tem outro consumidor (§4). O webhook pertence à credencial que o cadastra.
2. **Merge** do PR (nunca pelo agente). Deploy automático.
3. **OK para ligar** os crons — **depois da decisão do item 10** — (`SELECT public.monde_ct_cron_definir(true);`) e, depois do 1º tick ok, as expectativas
   (`ingestao_expectativa_definir('monde-contas', true)`; a da conferência depois da 1ª conferência `ok`). Se o laço local
   da carga inicial ainda estiver rodando, ele sai antes (`touch ~/projects/relatorios-janus/sonda-v6-6-2/m7-PARAR`).
4. **Cadastrar o webhook** depois do deploy, com `MONDE_WEBHOOK_SECRET` na Vercel + redeploy:
   `node scripts/monde/cadastrar-webhook.mjs --url https://<domínio>/api/monde/webhook` (só confere) e, com tudo ok,
   `--confirmar`.
5. **Decidir** a regra "não classificada vira real na 3ª execução sem prova" (inclusive por falha de API) — hoje vale e o
   e-mail separa os "sem prova".
6. **Identificar o outro consumidor** da credencial atual (§4).
7. ✅ **Conferência de Vendas — alerta LIGADO em 07/12 ~09:07 BRT** (pedido do Yan em 04/12, condicionado à 1ª `ok`):
   as conferências de 05/12 e 06/12 às 13:20 saíram `ok` sem colidir com a trava (0 reais, 30.871 iguais, 16 em trânsito);
   `ligar-conferencia.mjs --ligar` pela RPC `ingestao_expectativa_definir`, expectativa relida ativa (tolerância 30 h).
8. Ciência das linhas no Histórico do Monde (cadência A + histórico uma vez); 28 alertas do Dependabot abertos no repo.
9. **Execução órfã de 09/12 06:30:37 UTC** (`monde-contas`, `em_curso` sem fim — o PC reiniciou no meio do tick, §5). Não
   alarma; aparece "em curso" no painel. Fechar é escrita em registro de produção: se quiser, pela RPC
   `ingestao_execucao_concluir` com status `erro` e o motivo "máquina reiniciada no meio do tick".
10. **Decidir o alarme da Movimentação ANTES de ligar os crons** (§5: 12 divergências permanentes e explicadas que o abririam
   na 1ª conferência, sem resolver). Proposta — nenhuma implementada:
   - **(a) Tolerância de centavos só na Movimentação:** |Δ| ≤ R$ 0,05 por (número, dia) conta como igual. Cobre as 9 de
     parcelas de cartão (Σ R$ 0,13). A de Vendas segue ao centavo. **Recomendo.**
   - **(b) Aceite explícito de resíduo:** uma lista curta de chaves aceitas (número|dia + motivo), mantida por migration, que a
     conferência informa sem alarmar. Cobre 230034 e 158111 e o que vier de igual natureza. **Recomendo** — é auditável e não
     esconde nada novo.
   - (c) Alternativa a (b): alarmar só divergência datada nos últimos N dias antes do upload — mais simples, mas não cobre o
     230034 (novembro) e esconderia regressão antiga.
   - (d) Deixar como está: o alarme abre e fica aberto; o e-mail lista os 12 a cada upload.
   Com (a)+(b), a Movimentação de hoje fecharia com **0 real**. É um patch pequeno (SQL da conferência + teste); pode entrar
   neste PR antes do merge ou num patch antes de ligar os crons.
11. **Lacuna D** (conta criada com data retroativa além da folga da descoberta — 6 casos hoje): o webhook fecha; sem ele, a busca
   por número da conferência as traz um ciclo depois. Alternativa com custo: releitura diária de 30 dias por liquidação
   (~120 linhas/dia no Histórico). Decisão sua.

## 10. Fora desta versão (registrado)

- Conferência de Centro de custo e Operação (o espelho já guarda rateio e operação) — patch seguinte, sem reler histórico.
- Trocar a fonte de qualquer tela — depois de ~4 semanas de paridade.
- Pendente de alarme na conferência de Vendas (§6, fora do escopo).
- Fixtures do oráculo: a worktree nasce sem elas (git-ignored). Repostas pelo manifest
  (`JANUS_ANEXOS_DIRS=~/projects/arquivo-worktrees-janus/fixtures-ingestao node scripts/ingestao/fixtures.mjs`, sha256
  conferido: 16 ok). Segue vermelho só `oraculo-demonstrativo` — o `demonstrativo-cru.xlsx` se perdeu na remoção da worktree
  da v6.0.0 (registrado na skill `pos-merge`); pré-existente. O teste falha por ENOENT em vez de se pular nomeando a
  fixture, contra o que diz o README do arquivo — achado para um patch de teste.
- Escrita/conciliação pela API do Monde (trilha própria).
- **BAIXO — erro de RPC sem SQLSTATE derruba a etapa da fila inteira** (§5, 09/12 14:25): `gravarLote` só trata
  orçamento/erro do Monde; uma falha de rede no upsert para o tick com orçamento sobrando. Uma retentativa curta só para erro
  sem código pouparia ~150 detalhes por ocorrência. Não corrigido: fora do escopo, sem perda (a fila não remove antes de gravar).
- **`rpc-contrato` de Marketing intermitente** (11/12): `get_marketing_gastos_resumo` estourou o statement timeout (`57014`)
  em 2 de 4 rodadas, derrubando os 12 testes do bloco (o `beforeAll` carrega as 3 RPCs). Pré-existente e sem relação com o
  espelho; vale medir o tempo da RPC no front (memória: o 500 só pelo front costuma ser o timeout do role).
- **Movimentos soltos depois da carga inicial:** o passo g só roda com folga de orçamento e a carga inicial nunca tem folga —
  com os crons ligados, os ~3,3 mil soltos do histórico drenariam a 60 por tick (≈ 14 h a 4 ticks/h) e o portão da
  Movimentação ficaria vermelho até lá. Aqui foram drenados pelo laço local antes do deploy; registrar para a próxima carga
  inicial de espelho.

## 11. Arquivos

Banco: `supabase/migrations/0312_monde_vendas_conferencia_horario.sql`, `0313_monde_contas.sql`,
`0314_ingestao_processos_contas.sql`, `0315_monde_contas_referencias.sql`, `0316_monde_contas_conferir_sem_categoria.sql`,
`0317_monde_contas_referencias_janela.sql`, `0318_monde_contas_conferir_fatura_liquidacao.sql`; `supabase/baseline/schema-v6.json`; `src/types/database.ts`.
Código: `src/lib/monde/client.ts`, `src/lib/monde/contas/{schemas,transform,carga,conferencia,api-conferencia}.ts`,
`src/app/api/monde/ingest/route.ts`, `src/app/api/monde/webhook/route.ts`, `src/proxy.ts`, `src/lib/email/template.ts`,
`src/lib/ingestao/{alarme,vigia,processos}.ts`, `src/components/admin/ingestao/tipos.ts`, `scripts/monde/cadastrar-webhook.mjs`.
Testes: `client.test.ts`, `contas/{transform,carga,conferencia,api-conferencia}.test.ts`, fixture
`contas/__fixtures__/conta-detalhe-sintetica.json` (sintética, sem nome), `webhook/route.test.ts`, `alarme.test.ts`,
`bases-paridade.test.ts`, `rpc-contrato.test.ts`, `cdi/serie-sgs.test.ts`.
Docs: ADR-0187, briefing, este out-briefing, `CHANGELOG.md`, `src/data/changelog-diretoria.ts`, `docs/WORKING-CONTEXT.md`.
