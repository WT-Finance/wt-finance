# WORKING-CONTEXT — Janus

> **O que é este arquivo.** O estado **agora**: o que está em voo, o que está bloqueado, o que uma
> sessão nova precisa saber antes de tocar em qualquer coisa. O hook `contexto-sessao` o injeta no
> começo de toda sessão.
>
> **Regra de manutenção: item resolvido SAI.** Isto não é log. O histórico por versão vive no git e
> nos out-briefings de `docs/briefings/`; o aprendizado permanente vai para `CLAUDE.md` ou para uma
> skill, pela régua de 5 destinos. Como o sistema funciona é `docs/estado-do-projeto.md`; o que
> ficou para a v6 é `docs/backlog-v6.md`.

Última atualização: 2026-12-11 (v6.6.3: **M6a concluída — 0324 APLICADA**; M6b/M6c commitadas com a **0325 PRONTA e NÃO aplicada** em `supabase/patches/`; PR #323 draft. Antes: pós-merge da v6.6.2 — PR #322 mergeado às 08:40; crons de contas ligados às 08:55).

---

## Em produção — v6.6.2 "Fonte API, etapa 2: espelho de contas do Monde" (PR #322, mergeado 11/12 às 08:40)

Briefing `docs/briefings/briefing-v6-6-2-fonte-api-contas.md` · out-briefing
`docs/briefings/WT_Finance_Out_Briefing_v6-6-2_Fonte_API_Contas.md` · ADR-0187. Migrations **0312**–**0318** TODAS
APLICADAS (0314 destrutiva, pelo Yan em TTY em 04/12; 0315–0318 aditivas em 11/12, achados da conferência real).
Banco na **0323** (da v6.6.3), livre **0324**. ADR livre **0188**.

- Espelho PARALELO de contas (`monde.conta` e filhos, `movimentacao`, `categoria`) conferido contra Em aberto,
  Movimentação e Contas a receber; nenhuma tela troca de fonte. Webhook `bills.*` construído e DORMENTE até o cadastro.
  Crons `monde-contas` e `monde-contas-conferencia` **INATIVOS** (ato do Yan).
- **Carga inicial CONCLUÍDA** (04/12 → 10/12, rota local; 76.379 contas, 83.844 chamadas, 0×429, 2 erros de rede sem perda).
  Laço local, `next dev` e check-ins PARADOS em 11/12 05:30 UTC; trava livre, nenhuma execução aberta.
- **Conferência real (11/12, portão verde nas três, só leitura):** Contas a receber 77/77 em trânsito; Em aberto 170 em
  trânsito + 231115 (excluído depois da exportação, resíduo declarado); Movimentação 106 = 87 em trânsito + 1 atrasada +
  6 lacuna D + **12 permanentes explicados** (9 centavos de parcela de cartão, Σ R$ 0,13; 230034; 158111).
- **Decisões do Yan (11/12):** alarme da Movimentação **fica como está** — abre na 1ª conferência completa com os 12
  permanentes, manda um e-mail e fica aberto (divergência nova na Movimentação só aparece no registro/painel, sem e-mail);
  regra da 3ª execução **mantida**; lacuna D **fecha com o webhook**; execução órfã de 09/12 **fechada como erro** (11/12).
- **Crons de contas LIGADOS em 11/12 às 08:55 BRT** (`monde_ct_cron_definir(true)` pela REST, relido ATIVO; baseline
  regenerado). Decisão do Yan: seguir com a credencial ATUAL (a mesma de outro consumidor) — credencial própria fica para
  depois. **Esperado:** o alarme da Movimentação abre na 1ª conferência completa (12 permanentes, decisão de 11/12).
- 1ª conferência em produção (11/12 09:05 BRT, `ok`): as três bases saíram **parciais** (teto de consultas por execução →
  não classificadas, reclassificadas nas próximas). **Alarme `contas_api_divergencia` do Em aberto ABERTO** (e-mail 09:06)
  por 1 real = **231115**, o título excluído no Monde depois da exportação de 10/12 (resíduo já registrado: sem prova pela
  API). Resolve na 1ª conferência completa depois do próximo upload do Em aberto. O da Movimentação deve abrir quando os 12
  permanentes forem classificados.
- 1º tick de carga em produção 11/12 09:10 BRT `ok` (22 s, 14 chamadas, 0×429). **Expectativas LIGADAS** em 11/12 ~09:15 BRT
  (`monde-contas` 60 min, `monde-contas-conferencia` 3 h), relidas ativas.
- **Webhook ATIVO desde 11/12 09:2x BRT** — id `1b18e1f6-8e96-4a0c-b8d3-875eda17ce65` (`bills.changed`, `bills.deleted`),
  URL `https://wt-janus.vercel.app/api/monde/webhook`, segredo na Vercel (Production) + redeploy pelo Yan. 1ª entrega
  09:29 BRT: entregue na 1ª tentativa (200), gravada em `monde.conta_webhook_entrega` e enfileirada (motivo `webhook`).
  O cadastro só passou depois de corrigir a Idempotency-Key do script para UUID v4 (a API recusou hex com 400).
  **Preso à credencial ATUAL (compartilhada):** ao trocar pela credencial própria, cadastrar de novo com ela e remover
  este (o Monde desativa após 10 entregas esgotadas seguidas).

## Em voo — v6.6.3 "Fonte API, etapa 3: bases financeiras" (PR #323, draft, base `main`; branch `feat/v6-6-3-fonte-api-bases-financeiras`)

Briefing **APROVADO em 11/12**: o Yan decidiu D1–D10 (§4-bis do briefing, que vale sobre o §4). Escopo = Fase A (sombra)
das cinco bases + chave por base, **todas desligadas**; nenhuma tela muda; ligar é ato do Yan fora de versão, depois de
**2 semanas** de conferência sem real nova + fato-sombra igual ao centavo nos meses fechados (D2 — muda o protocolo da
série de ~4 para 2 semanas; os 12 permanentes da Movimentação numa lista nominal que não conta). `origin/main` mesclado na
branch em 11/12. Worktree `.claude/worktrees/feat-v6-6-3-fonte-api-bases-financeiras`. **0319 a 0323
APLICADAS em 11/12** (todas aditivas) e **0324 APLICADA em 11/12** (M6a). Banco na **0324**; a **0325** está pronta em
`supabase/patches/` (NÃO aplicada). ADR livre **0188**.

- **Validação briefing × repo e M2 feitas em 11/12** (briefing §8): Movimentação com a regra da 0318 fecha jan–set/2026 ao
  centavo por categoria; o robô de Operação reparte por lançamento × venda (sem desempate); releitura das vendas antigas
  desnecessária (chave antiga `operation_id`); linhas sem número do robô = pagamento direto ao fornecedor (96%
  reconstruível); conferências novas em tabelas próprias (sem destrutiva).
- **D9 respondida (11/12): estender** o espelho a 10/2022–12/2023 para as contas que o robô cita.
- **D11 (11/12): comissões em "Sem operação"** (contadas, sem alarme) até o Monde trazer a venda em cada comissão da conta
  (briefing §8, item 8). 🔴 **Yan:** enviar ao Monde o pedido (texto redigido na sessão de 11/12).
- **M3 em curso (11/12):** desenho técnico no briefing §9 (commit `38a879f8`). Regras medidas: Em aberto 98,3% no grão da
  dimensão; a conta bancária da Movimentação é a **do movimento** (a lista da API não a traz) ⇒ a M4 lê o detalhe dos
  ~61,7 mil movimentos desde 2024 em fila no tick (sem linha no Histórico); até lá a linha sai **provisória**.
- **0319 APLICADA (11/12, commit `2de63b40`)**: 13 tabelas `monde.sb_*` + 4 RPCs service_role (`monde_sb_nomes_upsert`,
  `monde_sb_regenerar`, `monde_sb_conferir`, `monde_sb_conferencia_gravar`); `revisor-db` aprovou com ressalvas (MÉDIOs
  corrigidos antes; BAIXOs B-1/B-3/B-4/B-5/B-6 vão ao out-briefing — briefing §9.4). A sombra JÁ ESTÁ POVOADA em produção
  (1ª regeneração 73,5 s, nomes carregados à mão pelo `pos-push-0319.mjs`); nada a regenera sozinho ainda.
  **Regeneração 1×/dia por `pg_cron` direto no banco (M5)** — ~75–100 s não cabem no gateway HTTP; o custo por tick fica
  para a M6. Conferências hoje: fluxo 20, centro 1.058 (defasagem do upload de 23/11), CR 117 divergentes — sem
  classificação até a M5.
- **M4 concluída (11/12, briefing §10):** M4a — o tick de contas alimenta a sombra (nomes, fila de detalhe dos movimentos
  para a conta bancária real; 0320, commit `f7b6f490`); M4b — carga avulsa D9 das contas de 10/2022–12/2023 que o robô
  cita (0321, modo `contas-anterior`, commit `d74fc5ff`); M4c — sombra de Operação (0322, commit `d06fc70f`): 1ª
  regeneração 32 s, 41.811 linhas, R$ 142,0 mi; operação igual em 99,96% e valor em 98,6% dos pares casados; Direto no
  Fornecedor 98,1%; fila de **854 vendas ausentes** do espelho de vendas, que o tick drena (20/tick) **só depois do merge**.
- **Carga D9 CONCLUÍDA (11/12, 16:46 UTC):** 0 falhas/erros/429; os 1.080 números que o robô cita antes de 2024 têm
  conta no espelho (1.080/1.080). `next dev` parado; nenhum processo local de pé.
- **M5 concluída (11/12, commit `47a25433`, briefing §11–§11.2) — 0323 APLICADA 17:28 UTC:**
  - **Regenerações:** 2 jobs `pg_cron` direto no banco, `monde-sb-regenerar` às 13 e `-operacao` às 19 (horas 3,4,5
    UTC), com guarda "já regenerou hoje (SP)". **Substituídos pela M6a:** ficaram INATIVOS; quem regenera é o ciclo
    horário da 0324 (escreve só nas tabelas-sombra).
  - **Conferência:** passo novo do modo `contas-conferencia` (`conferencia-sombra.ts`). Confere as 4 bases, classifica e
    prova pelo banco e pela Fase B. Abre alarmes de estado `sombra_api`. **Só roda depois do merge.**
  - **Regra de valor do robô na Operação** (medida): conta avulsa/fatura pelo valor original, conta de venda pelo
    final. Resíduo da Operação: 45 números para a Fase B.
  - **Gates:** `revisor-db` e `revisor` em 2 rodadas, ALTOs corrigidos; ensaio revertido 48/48; tsc/lint ok;
    `npm test` 3.252/3.252 asserções; os 6 arquivos de oráculo falham por fixture xlsx ausente (pré-existente, ambiente);
    build ok.
- **M6a concluída (11/12, commit `06189fee`) — 0324 APLICADA:** projeção estreita `monde.sb_conta`/`sb_venda` + ciclo
  `monde_sb_ciclo` em **pg_cron horário `14 * * * *`** (D4: o quente mediu 46–54 s contra teto de 30 s ⇒ horário, registrar
  ao Yan); os 2 jobs diários da 0323 ficaram **inativos**; conferência da sombra passou a critério diário (SP). 1º ciclo
  horário em produção: 20:14 UTC de 11/12 (conferir em `monde.sb_ciclo`).
- **M6b + M6c commitadas (11/12) com a 0325 NÃO APLICADA** (a máquina precisou desligar antes da janela de aplicar):
  - `supabase/patches/0325_monde_fonte_chave_promocao.sql` (sha256 `7e29e3a5…2ce53`): chave de fonte por base (toda em
    `upload`), cópias `monde.api_*`, promoção com guarda "encolheu", `monde_sb_pode_ligar`, `monde_sb_fonte_definir`,
    `fonte_bases()`. `revisor-db` 2 rodadas: C1 (pg_safeupdate: `DELETE ... WHERE true`), A1 (lock 4017001 na dimensão de
    Weddings), A2 (`LOCK ... NOWAIT` das cruas antes do 4017050) e os MÉDIOs corrigidos; re-revisão APROVADA COM RESSALVAS.
    DOWN em `supabase/patches/0325-rollback-corpos-vivos.sql` (catálogo vivo de 11/12, 7 funções).
  - Ensaio revertido v1: 61/69 (as falhas eram do próprio ensaio + DRE por centro em api medida em transação inchada).
    **v2 INTERROMPIDO (cancelado por mim às 20:03 UTC)**: a metade upload passou inteira (A1 ok, saídas idênticas,
    dimensão vivo×novo idêntica, DRE centro upload 2,9/1,3 s), mas a ligação da Movimentação ficou **19 min ativa no
    `INSERT INTO monde.api_movimentacao ... FROM monde.sb_movimentacao`** (107 mil linhas; na v1 a ligação INTEIRA levou
    81 s). Ao mesmo tempo o banco estava lento: conexão em 9 s e o pooler de sessão ESGOTADO (`ECHECKOUTTIMEOUT`); o
    cancelamento só passou pelo pooler de transação (porta 6543). Suspeita principal: I/O do disco estrangulado depois da
    escrita pesada da v1 (~800 MB de WAL) — não defeito do SQL. Log: `~/projects/relatorios-janus/sonda-v6-6-3/ensaio-0325-v2.log`.
  - TS: alarme `promocao_encolheu:<base>` (conferencia-sombra/template/alarme), script `scripts/monde/fonte-base.mjs`,
    carimbo D3 (`fonte-bases*.ts`, `UltimaAtualizacao` modo api, 5 bases nas telas). `revisor` APROVADO (só BAIXOs,
    corrigidos). Unit 528/528, tsc/lint ok. **Até a 0325 ser aplicada:** o caso `fonte_bases` do `rpc-contrato` reprova
    e as telas logam `[RPC fonte_bases]` e caem em upload (render idêntico) — **aplicar a 0325 ANTES do merge**.
- **RETOMADA (próxima sessão), nesta ordem:**
  0. ✅ **INCIDENTE de 11/12 — PRODUÇÃO FORA DO AR ~20:00→21:48 UTC, causado pelo ensaio v2 da 0325 (RESOLVIDO):** a
     sessão do ensaio (pid 887482) ficou presa no ROLLBACK e não caiu nem com `pg_cancel_backend`/`pg_terminate_backend`;
     o banco degradou até parar de atender (PostgREST `PGRST002`, pooler de sessão esgotado, `pg_cron` com
     `job startup timeout` em 36 execuções de 20:00 a 21:45). **O Yan reiniciou o banco às 21:48 UTC**; às 21:57 tudo
     normal (Auth 200 em 0,45 s, RPC 200 em 0,15 s, conexão direta 0,3 s, `ensaio_vivo` 0, lock 4017090 livre; ticks de
     21:52/21:55 ok). Disco NÃO encheu (banco 991 MB, WAL 1 GB) ⇒ causa provável: **orçamento de I/O de disco esgotado**
     por dois ensaios revertidos pesados seguidos (~800 MB de WAL cada, transação de 20+ min). Ninguém gravou nada.
     **Consequência para o método:** ensaio da 0325 NUNCA mais numa transação única com as 5 bases — dividir por base,
     uma transação curta por vez, à noite, conferindo o I/O no painel antes e depois; e registrar no out-briefing + skill
     `banco-e-rpc` (§6, contrato do ensaio revertido ganha teto de tamanho) no fechamento.
  1. **Antes de reensaiar, a lentidão do ensaio v2:** conferir no painel do Supabase (Reports → Database/Disk IO) se o I/O
     esgotou o crédito de burst às ~19:50 UTC de 11/12 e se o pooler voltou ao normal; medir a cópia isolada
     (`INSERT ... SELECT` de `sb_movimentacao` numa tabela temporária, transação revertida) com o banco quieto. Só então
     rodar o ensaio v2 INTEIRO de novo (`ensaio-0325.mjs`), em horário sem uso (noite), e ler: M1, M2, ANALYZE, M3 e a
     DRE por centro api × upload nas mesmas condições. **Custo real da promoção é ponto de decisão do Yan (D4)** se a
     cópia for de fato lenta.
  2. Conferir numeração (`ls supabase/migrations/ ../*/supabase/migrations/ | tail`) e `git mv` a 0325 de
     `supabase/patches/` para `supabase/migrations/` (sha256 igual ao acima).
  3. `node ~/projects/relatorios-janus/sonda-v6-6-3/ensaio-0325-mini.mjs supabase/migrations/0325_…sql` (fora do :14).
  4. `npm run db:migrate -- --aditiva` logo depois de um tick de contas (:10/:25/:40/:55) e longe do :14.
  5. `npm run db:baseline`; gerar tipos e conferir `fonte_bases: { Args: never; Returns: Json }` em `database.ts`; REST
     service_role: `fonte_bases`, `monde_sb_promover` (= `sem_api`), `monde_sb_pode_ligar`, `monde_sb_saude`;
     `rpc-contrato` (caso `fonte_bases`); `derivar-allowlist.mjs` confere o GRANT do verificador.
  6. Commit "0325 APLICADA" + push; `verificador-visual` do carimbo (com tudo em upload = idêntico); fechar M6 e ir à **M7**.
- **Registros da M6 para o out-briefing/Yan:** cadência horária (D4) e custo com as 5 em api (ciclo ~290 s e ~290 MB de
  WAL quando tudo muda — medido em transação revertida); upload de Movimentação/Em aberto/Operação pode cair em 55P03 se
  cair na janela da promoção horária (só com base em api) — refazer; `sb_promocao` sem poda; alarme de `contas_novas` e de
  `pulado` persistente pendentes (hoje só no log); M2 tira a saída de emergência de CR/Centro com crua vazia;
  `sb_upload_linhas` lê a crua com espera; fotos de CR podem ficar fora de sincronia com promoção `encolheu`/`pulado`;
  `pode_ligar('lancamentos-aberto')` também exige a sombra `fluxo` (mais estrito que o §12.4; revisor-db M7).
  **Produto (Yan):** régua de atraso no modo api; formatos mistos de carimbo; "Caixa" da Geral = espelho mais antigo de
  Movimentação e Em aberto (o §12.2 dizia "segue a Movimentação"); o carimbo mostra `espelho_ate`; `anos_com_centro` em api.

  Depois vem a **M7**: medição real, revisores e `/fechamento-versao`.
- 🔴 **D12 — Yan:** quais operações a base deve conter? O robô copia só 229 desde 2024; a API mostra ~190 a mais
  (Weddings, Lazer, Corporativo) — briefing §9.2. Até a resposta, a sombra calcula todas.
- 🔴 **Escopo da D11 — Yan:** a sombra põe em "Sem operação" TODAS as comissões (679 contas, R$ 2,81 mi desde 2024);
  as que o robô cita são 274 (R$ 0,89 mi). A API não separa uma da outra — briefing §10.5.
- Achados de 10/12: Movimentação no grão número×dia×categoria 99,3% igual; Centro de custo 98,5%; Operação depende de reler
  o detalhe das vendas antigas (a carga inicial do espelho de vendas não tem `operation`); Aberto + Movimentação alimentam
  juntas o `fato_fluxo` e as junções são por NOME. A 0318 da v6.6.2 já dá a regra da fatura paga em mais de um movimento.

---

## Em produção — v6.6.1 "Log de Ingestão volta a abrir" (PR #320, mergeado 03/12 às 15:27)

Out-briefing `docs/briefings/WT_Finance_Out_Briefing_v6-6-1_Painel_Ingestao.md`. Sem migration, sem ADR.

- `/admin/ingestao` caiu às 14:52 de 03/12, com a 1ª execução de `monde-vendas-produto`: o schema Zod do painel tinha
  uma cópia literal da lista de processos com só os 4 antigos e recusava o painel inteiro. Só a tela foi afetada; o
  vigia, a carga e os alarmes não leem o painel. Correção: `processo` vira texto com rótulo de fallback, e a fonte
  única fica em `src/lib/ingestao/processos.ts`. Verificado com o payload REAL de produção.
- 🔴 **Yan:** recarregar `/admin/ingestao` (o deploy do merge `d9b4cdaa` é a v6.6.1; a sessão não tem login para
  conferir a tela).

---

## Em produção — v6.6.0 "Fonte API, etapa 1: Vendas pela API do Monde" (PR #318, mergeado 03/12 às 14:42)

Out-briefing `docs/briefings/WT_Finance_Out_Briefing_v6-6-0_Fonte_API_Vendas.md` · ADR-0186. Migration **0310
APLICADA** (03/12, aditiva) · **0311** (destrutiva, só CHECKs do vigia) **APLICADA** pelo Yan em TTY (03/12, entre
14:27 e 14:34; conferida no catálogo e via REST; baseline regenerado). Banco na **0311**, livre **0312**. ADR livre
**0187**.

- Base de Vendas paralela pela API (`monde.vendas_produto_*`), carregada por inteiro (2023→hoje) em 03/12 a partir
  da worktree; conferência diária venda a venda contra o upload com alarme `vendas_api_divergencia`. **Paridade
  medida em 03/12: 30.664 vendas iguais ao centavo, 211 em trânsito (todas editadas no Monde após a exportação),
  0 reais.** Contagem regressiva de ~4 semanas de paridade antes de trocar telas começa quando o cron ligar. Nenhuma tela
  troca de fonte. Incremental do espelho passa a usar `updated_since`.
- ✅ **Crons LIGADOS em 03/12 às 14:44** (`monde_vp_cron_definir(true)`, ~1 h depois do checkpoint de 13:38 — longe
  do teto de 100 páginas da descoberta): `monde-vendas-produto` (minutos 7/22/37/52) e `monde-vendas-conferencia`
  (16:30 UTC = 13:30 BRT; a 1ª conferência agendada é 04/12). A contagem de ~4 semanas de paridade começa aqui.
- ✅ **1º tick em produção — 03/12 14:52:02, `ok`, 31,7 s:** descoberta completa (19 vendas alteradas, 1 página,
  checkpoint 13:38 → 14:52:02), 16 dias marcados, 14 faixas / **20 páginas do relatório** / 662 linhas relidas
  (o `carga.paginas` = 21 do resultado inclui a página da descoberta), zero erro, zero
  pendência, lock liberado; execução registrada no vigia (a 0311 em ação).
- Expectativas do vigia (criadas inativas pela 0311): `monde-vendas-produto` **LIGADA** em 03/12 14:55 (60 min, após
  o 1º tick). `monde-vendas-conferencia` **LIGADA em 07/12 ~09:07 BRT**: a 1ª conferência (04/12 13:30) saiu `pulado`
  por colidir com o incremental; a 0312 (v6.6.2) a moveu para **13:20 BRT**, e as de 05/12 e 06/12 saíram `ok` (0 reais,
  30.871 iguais, 16 em trânsito) — veredito "PODE LIGAR" do `ligar-conferencia.mjs`, expectativa relida ativa (30 h).
- 🟡 **Medir as exportações reais no Histórico do Monde** (1 por página do relatório): a estimativa de 80–90/dia
  supunha cada dia alterado lido UMA vez por dia; com 4 ticks/h, um dia editado o dia inteiro (hoje, por exemplo) é
  relido a cada tick — o 1º tick sozinho fez 20 (o 2º, 3; o 3º, 0). Conferir em 04/12. O `carga.paginas` SOMA as
  páginas da descoberta (`/sales`, que não conta no Histórico) com as do relatório; por isso a conta subtrai:
  `SELECT sum((resultado->'carga'->>'paginas')::int - (resultado->'carga'->'descoberta'->>'paginas')::int) FROM
  ingestao.execucao WHERE processo = 'monde-vendas-produto' AND iniciado_em >= '2026-12-04 00:00-03' AND
  iniciado_em < '2026-12-05 00:00-03';` — se incomodar, a cadência é decisão do Yan (o cron é `7,22,37,52 * * * *`).
- 🔴 **Yan:** credencial do Monde só-leitura (se ainda não trocou); ciência das exportações no Histórico do Monde;
  upload de Vendas da RPA parado desde 01/12 (alarme aberto). Lista completa no §9 do out-briefing.
- 🔴 **Yan, limpeza na raiz** (depois de mergear o PR de docs deste pós-merge): `git pull --ff-only`;
  `git worktree unlock` + `git worktree remove --force` da worktree `feat-v6-6-0-fonte-api-vendas` (também usada
  pela v6.6.1); apagar as branches `feat/v6-6-0-fonte-api-vendas`, `docs/pos-merge-v6-6-0`,
  `fix/v6-6-1-painel-ingestao` e `docs/pos-merge-v6-6-1`. As 17 fixtures git-ignored da worktree têm cópia
  idêntica (sha256 conferido em 03/12) em `~/projects/arquivo-worktrees-janus/`.
- Série seguinte: **v6.6.2** (espelho de contas + avaliar webhooks — o número v6.6.1 foi usado pelo patch do Log de
  Ingestão), ~4 semanas de paridade antes de trocar telas.

---

## Em produção — v6.5.3 "Solicitações: data limite, moeda e notas" + % no Registro de Antecipações (PR #316, mergeado 26/11 às 16:42)

Out-briefing `docs/briefings/WT_Finance_Out_Briefing_v6-5-3_Solicitacoes.md` · ADR-0185. Migration **0309
APLICADA** (26/11, aditiva). Banco na **0309**, livre **0310**. ADR livre **0186**.

- Bug do Safari (Data limite vazia com cara de preenchida) corrigido: prazo nasce em hoje+3 corridos; erro aponta o campo.
- Moeda R$/US$/€ nos campos de valor (tela, Exportar, API externa com `{valor, moeda}`); seção **Notas** no drawer
  (linha do tempo + comentários + e-mail); coluna **%** (taxa ÷ antecipado) no Registro de Antecipações.
- 🔴 **Yan, agora que está no ar:** conferir no Safari do Mac (roteiro no §7 do out-briefing; o `verificador-visual`
  não rodou — sessão sem login); avisar a usuária do print e os integradores da API (moeda opcional).
- 🔴 Dependabot: 26 alertas na `main` (2 críticos) — abrir patch de segurança.

---

## Em produção — v6.5.2 "Faturamento Corporativo: Cadastro de clientes alinhado à planilha oficial" (PR #312, mergeado 25/11 às 16:39)

Out-briefing: `docs/briefings/WT_Finance_Out_Briefing_v6-5-2_Cadastro_Clientes.md`. Migration **0307 APLICADA**
(10/11, aditiva). Mergeada depois da v6.5.1 (a `main` entrou na branch por commit de merge). Banco na **0308**, livre
**0309**. ADR livre **0185**.

- Situação **Eventual** (recebe e-mail de fatura como Ativo), coluna **Contrato** ✓/✗, **tela cheia** no Cadastro.
- Import do Cadastro acha a aba pelo cabeçalho e normaliza juros/multa ("1% ao mês" → `1%`) — a planilha oficial
  importa direto, sem preparação. Linha de total do Monde ignorada no Faturamento.
- 🔴 **Yan, agora que está no ar:** reimportar `Faturamento Clientes - Corporativo.xlsx` (OneDrive) em Faturamento
  Corp → Cadastro → Importar — só isso grava os 28 Eventuais e o Contrato dos 249 (a 0307 não escreve dado). A EXCOM
  passa à linha da planilha (vencimento 10/20/30, 2%/2%, e-mails da controladoria), como você decidiu.
- Filtro de situação do Cadastro abre em **"Todos"** (era "Toda", abrindo em "Ativo") — decidido pelo Yan.
- 🔴 **Yan, limpeza na raiz** (depois de mergear o PR de docs deste pós-merge): `git pull --ff-only`; remover as worktrees
  `fix+v6-5-2-cliente-eventual` e `atualiza-pr-312` e as branches `fix/v6-5-2-cliente-eventual`, `atualiza-312` e
  `docs/pos-merge-v6-5-2` (fixtures da worktree já conferidas no arquivo, sha idêntico).

---

## Em produção — v6.5.1 "DRE de caixa por centro de custo" (PR #311, mergeado 25/11 às 16:17)

Out-briefing: `docs/briefings/WT_Finance_Out_Briefing_v6-5-1_DRE_Caixa_Centro_Custo.md` (o §4.1 lista os ajustes pedidos no PR) ·
ADR-0184 (com adendo do rateio do CSC).

- **Base nova de ingestão** "Lançamentos por Centro de Custo" (7ª base): carregar **no mesmo dia** da de Lançamentos por
  Categoria (movimentação), relatório com todos os grupos abertos. Fixtures de 06/11 arquivadas em
  `~/projects/arquivo-worktrees-janus/fixtures-ingestao/` (`centro-custo-cru-2026-11-06.xlsx`, `movimentacao-cru-2026-11-06.xlsx`).
- **Card "Demonstrativo de Resultado por Centro de Custo"** abaixo da DRE de caixa da Empresa: pills CSC/Trips/Weddings/
  Corporativo marcáveis juntas + "Todos" (abre em Consolidado); antecipações atribuídas a quem precisou do caixa.
- **Rateio do CSC** (pill "Rateio" + drawer): reparte só o CSC entre Trips/Weddings/Corporativo por grupo ou categoria;
  ligado = há rateio salvo (pill âmbar, CSC apagado, coluna CSC some; o Total segue fechando com a Empresa); desligar =
  Limpar + Aplicar. Quem vê a DRE edita; um conjunto para todos os períodos.
- **Banco:** 0304, 0305 (destrutiva, Yan em TTY), 0306 e 0308 APLICADAS; a 0307 é da v6.5.2 (#312) e entrou idêntica.
  Banco na **0308**, livre **0309**. ADR livre **0185**.
- **Desempenho:** a página faz UMA leitura pesada por centro (`get_dre_caixa_centro_rateio`); duas em paralelo estouravam o
  `statement_timeout` de 8 s. Se o erro "Não foi possível carregar a DRE por centro de custo" voltar em pico, o próximo
  passo é buscar a DRE por centro depois do carregamento inicial.

> 🔴 **Yan:**
>
> 1. **Rateio de teste em PRODUÇÃO** (24/11: 131 categorias com 33,33/33,33/33,34). Se era só teste: drawer › Limpar › Aplicar.
> 2. Lançar no Monde as taxas de antecipação pendentes (o valor não aparece mais no card); conferências do briefing §10;
>    mostrar à diretoria.

---

## Em produção — v6.5.0 "Financeiro · Geral v2" (PR #308, mergeado 05/11 às 17:25)

Out-briefing: `docs/briefings/WT_Finance_Out_Briefing_v6-5-0_Financeiro_Geral_v2.md`.

- `/financeiro/geral` em cinco seções: Vendas (casca) · Recebíveis e inadimplência · Perdas e prejuízos · Antecipações ·
  Cartões de crédito (casca). Custos financeiros e Prazos médios saíram; a carga do Aberto não grava mais a foto de prazos.
  Antecipações e o "Prejuízo Mensal" ficam fixos no ano corrente e nos dois anteriores; as pills de Perdas e prejuízos
  (nascem só com o ano corrente) valem só para "Prejuízo por Pessoa". Despesas de Marketing também fixa em 3 anos.
- Padrões novos (skills/DS): carimbo de atualização SÓ no topo, uma linha por fonte; tabela simples padrão A; Δ
  favorável em `text-positive` em card branco.
- Migrations **0301** (26/10) e **0302** (05/11) **APLICADAS** (aditivas) e **0303 APLICADA** (05/11, destrutiva, pelo
  Yan em TTY após o deploy): saíram as RPCs de custos/prazos, `registrar_foto_prazos`, `geral_prazo_calcular`, a série
  `geral_prazo_foto` (6 fotos exportadas em `~/projects/arquivo-worktrees-janus/v6-5-0-gate2/`) e `geral_fin_grupo`; as
  chaves antigas de recebíveis/prejuízos foram podadas. Banco na **0303**, livre **0304**. ADR livre **0184** (Emenda 1
  do ADR-0183). O commit da aplicação (contrato sem `RPCS_GERAL_APOSENTADAS`, baseline, `database.ts`) é o PR #310.
  Rollback do app para v6.4.x agora exige voltar o banco antes (DOWN no header da 0303).
- CLI do Supabase **fixado em 2.122.1** no wrapper do gate (a 3.0.0 quebra o push). Subir para a v3 é patch próprio.

> 🔴 **Yan:**
>
> 1. Mergear o **#309** (este) e o **#310** (commit da 0303).
> 2. Conferir no ar e **mostrar à diretoria** (out-briefing §6.2); anotar o que ela pedir.
> 3. Limpeza na raiz, depois dos dois merges: `git pull --ff-only`; remover a worktree da v6.5.0
>    (`git worktree remove .claude/worktrees/feat-v6-5-0-financeiro-geral-v2 --force && git worktree prune`) e as
>    branches `feat/v6-5-0-financeiro-geral-v2`, `docs/pos-merge-v6-5-0` e `chore/v6-5-0-0303`.

---

## Em produção — v6.4.2 "Ajustes em Despesas de Marketing e na DRE de caixa" (PR #306, mergeado 26/10 às 10:40)

Out-briefing: `docs/briefings/WT_Finance_Out_Briefing_v6-4-2_Ajustes_Marketing_DRE.md`.

- Despesas de Marketing mora em **`/marketing/despesas`**; `/marketing/gastos` só redireciona (com a query). A área,
  as RPCs e os componentes seguem `gastos`.
- Os 3 gráficos de barras de Marketing usam **eixo invertido** (a despesa sobe; o rótulo segue negativo).
- DRE de caixa: o grupo **`IMOB` foi dissolvido no `INV`** (decisão do Yan; cabeçalho `INV_H` mantém o rótulo;
  Emenda 2 do ADR-0168). Migration **0300 APLICADA em 26/10** pelo Yan em TTY, depois do merge (o #306 foi
  mergeado antes da aplicação, sem quebrar nada). O oráculo deu OK: `INV_H`, `RAIR` e `REX` ficaram iguais ao
  centavo. Banco na **0300**, livre **0301**. ADR livre **0184**.

> 🔴 **Yan:**
>
> 1. Conferir no ar: as barras de Marketing subindo, o redirect com `?anos=`, e a DRE de caixa sem a linha de
>    imobilizados (as 3 categorias dentro de Investimentos).
> 2. Avisar a gerente de controladoria de que o subgrupo próprio do imobilizado (decidido com ela na v5.7.0) deixou
>    de existir.
> 3. Limpeza na raiz: remover as worktrees da v6.4.1 e da v6.4.2 e as branches (comandos no fim do roteiro do
>    pós-merge).

---

## Em produção — v6.4.1 "Antecipações em âmbar no Fluxo de Caixa Mensal" (PR #305, mergeado 15/10 às 16:46)

O gráfico "Fluxo de Caixa Mensal" mostra, em âmbar, o **líquido** antecipado de cada mês dentro das entradas
efetivadas, segundo o registro de antecipações.

- Migration **0299 APLICADA** em 15/10 (aditiva: RPC `get_fluxo_antecipacoes_mensal()`, gate
  `financeiro/fluxo-caixa`, só o líquido).
- Out-briefing: `docs/briefings/WT_Finance_Out_Briefing_v6-4-1_Antecipacoes_Fluxo.md`.
- O `COMMENT ON FUNCTION` da 0299 ainda cita `antecipado`. O corpo está certo e travado por contrato; corrigir
  na próxima migration que tocar a função.

> 🔴 **Yan:**
>
> 1. A worktree e a branch da v6.4.1 saem na mesma limpeza da v6.4.2 (acima). A data da diretoria já foi reconciliada.
> 2. Conferir no ar: abr/26 com R$ 700,3 mil em âmbar dentro de R$ 7,21 mi; tooltip "das quais antecipação"; a legenda.
> 3. Decidir se mantém o âmbar `--warning`, cujo contraste contra o verde fica abaixo de 3:1 (out-briefing §7.3).

---

## Em produção — v6.4.0 "Financeiro · Geral" (PR #303, mergeado 15/10 às 16:11)

Página `/financeiro/geral` (faixa de 5 indicadores + Recebíveis, Antecipações, Perdas e prejuízos, Custos
financeiros, Prazos médios), base nova **contas a receber** (upload manual, N arquivos por faixa de vencimento) e
**registro de antecipações** sob o diário (38 linhas históricas carregadas).

- Migrations **0295–0298 APLICADAS** em 15/10. A 0298 (CHECKs de base, destrutiva) foi aplicada pelo Yan em TTY.
  ADR-0183.
- Out-briefing: `docs/briefings/WT_Finance_Out_Briefing_v6-4-0_Financeiro_Geral.md`.

> 🔴 **Yan — próximos passos:**
>
> 1. Primeira carga pelo card "Contas a receber", com os 2 arquivos juntos. Esperado: 21 inadimplentes / R$ 199.767,74.
> 2. Conferência no preview (roteiro no out-briefing §6).
> 3. Decisões registradas no out-briefing §6.4: retenção das fotos, desfazer de terceiro, trava otimista,
>    gestão sem leitura, posição da subaba.
> 4. Avisar quem mantém a planilha de antecipações que ela se aposenta.

---

## Em produção — v6.3.1 "Solicitações: exportar todas para Excel" (PR #300, mergeado 13/10 às 11:32)

Botão "Exportar" na página de Solicitações (gestão, área `solicitacoes`) → `GET /api/solicitacoes/exportar`
devolve `.xlsx` com TODAS as solicitações (abas Todas / uma por tipo / Anexos / Sobre). Sem migration, sem RPC
nova (banco segue na **0294**, livre **0295**; ADR livre **0183**). Out-briefing
`docs/briefings/WT_Finance_Out_Briefing_v6-3-1_Exportar_Solicitacoes.md`.

> 🔴 **Yan — conferência no ar** (roteiro no out-briefing §5): com usuário de gestão em "Minha caixa", Exportar
> traz TODAS as solicitações; sem gestão, o botão não aparece e `/api/solicitacoes/exportar` dá 403.
> 🔴 **Yan — sincronizar a raiz e remover a worktree da v6.3.1** (a sessão não alcança o checkout compartilhado,
> protocolo D5), **depois de mergear o PR de docs deste pós-merge** (`docs/pos-merge-v6-3-1`). Nada a salvar: a
> branch não tem commit fora do main e as fixtures git-ignoradas da worktree são idênticas às do arquivo de resgate.
> ```bash
> cd ~/projects/wt-finance && git pull --ff-only
> git worktree remove .claude/worktrees/feat-v6-3-1-exportar-solicitacoes --force
> git worktree prune
> git branch -D feat/v6-3-1-exportar-solicitacoes docs/pos-merge-v6-3-1
> ```

## Em produção — v6.3.0 "Despesas de Marketing" (PR #299, mergeado 13/10 às 11:08)

Seção nova **Marketing** na sidebar → `/marketing/gastos` (`/marketing/despesas` a partir da v6.4.2), área própria `marketing/gastos` (Administrador,
Financeiro, Máquina · verificação). Despesas **pagas** do bloco MKT da DRE de caixa, lido do mapa vivo — o
total da página **é** a linha "(-) Despesas Marketing" (ADR-0182; paridade provada e coberta em
`rpc-contrato.test.ts`). Card "Proporção sobre a Receita Bruta" = o % de Marketing da grade da DRE
(**competência**), via `get_marketing_proporcao_receita` (só o %, nunca a receita absoluta).
**Migrations 0292 (08/10) e 0293 (09/10) APLICADAS** (aditivas, backup-gate verde) e **0294 (13/10, destrutiva — só o rótulo "Despesas", aplicada pelo Yan em TTY)** — banco na **0294**,
livre **0295**; ADR livre **0183**. Out-briefing `docs/briefings/WT_Finance_Out_Briefing_v6-3-0_Gastos_Marketing.md`;
medição `docs/auditoria/v6-3-0-m0-marketing.md`.

> Decidido pelo Yan (08–09/10, não re-propor): despesa **negativa** como na DRE; sem filtro de setor; sem
> conta bancária; carimbo vigente sem "· parcial"; mapa vivo sem exceção (Endomarketing/Feiras fora);
> texto "Despesas" (rota/área/RPCs mantêm `gastos`; o rótulo da área no editor de roles virou "Despesas"
> na 0294); sem "Dados de…", sem aviso de cartão, sem seleção de mês; subtítulo "Detalhamento das despesas
> de marketing"; pills de ano com seleção múltipla (sem limite — os anos da base; abre com os 3 anos até o
> corrente); card total com uma linha por ano + Acumulado (Δ% vs o ano de baixo no mesmo recorte); card
> de proporção (igual à DRE, competência, visível a todos com a área — o % permite estimar a receita,
> aceito); "Despesas mensais" jan–dez com barra por ano + painel Total; tabela "Por categoria" com anos
> expansíveis por mês (Total + % do ano presos na rolagem) e "Por fornecedor" com um bloco por ano
> (Valor + %); seção "Lançamentos" e Exportar **removidos**.
> 🔴 **Yan — produto:** criar a role/usuário da gestora (só `marketing/gastos`) se ainda não criou;
> conferir no ar e mostrar à gestora (anotar o que ela pedir — insumo da próxima versão da seção).

## Em produção — v6.2.3 "Vendas por Produto: venda sem Setor deixa de derrubar a carga" (PR #297, mergeado 08/10 às 11:34)

O Monde deixa a venda sem Setor até a forma de pagamento ser informada; a guarda de `validar_carga_staging`
recusava a carga INTEIRA ("setor=«∅»"). **Migration 0291 APLICADA em 08/10** (aditiva, backup-gate verde):
a linha sem setor fica no cru e sai de `analytics.vendas_excel_para_fato` (some de fato/Weddings/Vendas em
Aberto até vir com setor), com AVISO na conferência e na aplicação; carga em que NENHUMA linha passa
reprova (achado ALTO do `revisor-db`). Banco na **0291**, livre **0292**; baseline regenerado. Out-briefing
`docs/briefings/WT_Finance_Out_Briefing_v6-2-3_Vendas_Sem_Setor.md`.

> Decidido pelo Yan em 08/10: "ignorar" confirmado, **sem** limiar percentual, **sem** alarme de venda
> presa sem setor (out-briefing §6) — não re-propor.
> 🔴 **Yan — prova real pendente:** re-subir o export de Vendas que quebrou (ou esperar a próxima RPA) e
> ver a carga passar com o aviso nomeando a venda sem setor.
> 🔴 **Yan — sincronizar a raiz e remover a worktree da v6.2.3** (a sessão não alcança o checkout
> compartilhado, protocolo D5), **depois de mergear o PR de docs deste pós-merge** (`docs/pos-merge-v6-2-3`,
> que mora na mesma worktree). Nada gitignorado a salvar: as fixtures são cópias de
> `~/projects/arquivo-worktrees-janus/fixtures-ingestao/`. Da raiz (`/home/yan-wt/projects/wt-finance`):
> ```bash
> git pull --ff-only
> git worktree unlock .claude/worktrees/fix-v6-2-3-vendas-sem-setor 2>/dev/null
> git worktree remove .claude/worktrees/fix-v6-2-3-vendas-sem-setor --force
> git worktree prune
> git branch -D fix/v6-2-3-vendas-sem-setor docs/pos-merge-v6-2-3
> ```

---

## Em produção — v6.2.2 "Segurança: alertas do Dependabot" (PR #295, mergeado 06/10 às 13:30)

Só dependências: `sharp` 0.35.5 (#59), `source-map-js` 1.2.2 (#56), `smol-toml` 1.9.0 (#57); **`depcheck`
removido** (decisão do Yan — `sprintf-js` #58 não tem correção e só vinha por ele) e `knip.json` →
`knip.jsonc` (o knip@6 recusava a config; B-40 fechado). `npm audit` fica com 5 high de uma cadeia só —
`braces` via `eslint-config-next`, sem correção publicada, lint local: **risco aceito pelo Yan**. Out-briefing
`docs/briefings/WT_Finance_Out_Briefing_v6-2-2_Seguranca_Deps.md`.

> Alertas #56–#59 **fechados** pelo GitHub às 13:31 (conferido no pós-merge).
> **Toda sessão nova:** a ferramenta de dependência não usada é o `knip` (`npx knip`); o `depcheck` não
> existe mais.

## Em produção — v6.2.1 "Solicitações: anexo e valor" (PR #293, mergeado 06/10 às 12:23)

Patch sem migration. Valor `1.234,56` (ou campo obrigatório vazio) era recusado na abertura, a recusa
**apagava os anexos já enviados** e o reenvio criava a solicitação apontando para binários inexistentes —
**25 de 141 anexos** perdidos (12/08–05/10). Agora: anexos sobrevivem à recusa, promoção por cópia,
valor pt-BR normalizado no envio + prévia no campo, erro diz o campo, anexo perdido aparece como
"Arquivo indisponível". Spec `docs/briefings/spec-v6-2-1-solicitacoes-anexo-e-valor.md`; out-briefing
`docs/briefings/WT_Finance_Out_Briefing_v6-2-1_Solicitacoes_Anexo_Valor.md`.

> 🔴 **Yan — conferência visual** (a sessão não faz: login real + Playwright em background): abrir uma
> solicitação com moeda `1.234,56` e um anexo; forçar uma recusa (campo obrigatório vazio), corrigir,
> reenviar e baixar o anexo; abrir #2400 ou #2401 e clicar no anexo perdido.
> 🔴 **Yan — avisar os solicitantes das 5 em andamento** com anexo perdido (#920, #2307, #2400 abertas;
> #2192, #2401 aprovadas) — a lista completa dos 25 está no out-briefing §6.
> 🔴 **Yan — após o deploy, na 1ª abertura real com anexo:** procurar `[solicitacoes] #` nos logs da Vercel.
> Nenhuma linha = caminho feliz ok; `não promovido` = o `storage.copy` precisa de olhar (o anexo baixa de
> `tmp/`, mas acumularia lá sem ninguém ver — o padrão que este patch fecha).
> **Toda sessão nova:** anexo da abertura nasce em `tmp/` e é promovido por **cópia** (não `move`); órfãos em
> `tmp/` são esperados e não têm coleta (backlog).

## Em produção — v6.2.0 "Espelho Monde na API oficial v3" (PR #291, mergeado 05/10 às 13:55)

O espelho Monde lê direto de `web.monde.com.br/api/v3` (`MONDE_V3_API_KEY`) desde o deploy de 08bff57 — a
`monde-data` do TTARS foi desligada em 02/10. Migration 0290, ADR-0181, out-briefing
`docs/briefings/WT_Finance_Out_Briefing_v6-2-0_Monde_API_v3.md`.

**Conferido no ar (05/10, 1º tick às 14:00, pela sessão):** HTTP 200, sem 410/429; varredura de 4 páginas até o
corte; 106 vendas lidas → 105 espelhadas, 1 Welcome, **0 erro**; 53 inseridas + 52 atualizadas; parou por
orçamento (esperado — o resto drena nos ticks seguintes). `monde_ingest_status`: `max_data` = 2026-10-05,
30.073 vendas (eram 30.020 em 01/10), `ultima_sincronizacao` 14:03.

> **Esperado nas primeiras ~24 h:** a revisita relê as ~2.600 vendas da janela de 3 meses e cada uma ganha
> `raw_hash` novo — milhares de `atualizadas`, mv atualizada a cada tick; a 1ª reconciliação pode concluir como
> `erro` ("apuração adiada — venda na fila") enquanto a fila drena. Não é incidente.
> 🔴 **Yan — amanhã (06/10) depois das 06:35:** conferir que o alarme `monde-reconciliacao` do vigia fechou e
> que o tripwire de `monde_ingest_status` tem o mês reconciliado com `conta_fecha=true` e `sobrando=0`.
> (`monde-incremental` fecha sozinho no vigia das 14:15 de 05/10.)
> 🔴 **Yan — confirmar que `EMAIL_MODO=real` em produção foi intencional** (vale também para faturas) e, se
> quiser, remover `MONDE_API_URL`/`MONDE_API_KEY` da Vercel (nada mais as lê).
> **Toda sessão nova:** a lista da v3 vem por **criação** (`created_at` desc) e não filtra por data — nunca
> cortar varredura por `sale_date` (ADR-0181, skill `banco-e-rpc` §2).

---

## Em produção — v6.1.3 "Instruções de upload em cada card" (PR #289, mergeado 05/10 às 12:07)

Botão "Ver instruções" nos seis cards de `/admin/ingestao/upload` (texto em
`src/lib/ingestao/instrucoes-upload.ts`, colunas pinadas no parser do servidor por sonda) e correção da
linha "Colunas obrigatórias" do card, errada em 5 de 6 bases desde a v6.0.0. Out-briefing
`docs/briefings/WT_Finance_Out_Briefing_v6-1-3_Instrucoes_Upload.md`. Sem migration, sem ADR.

> 🔴 **Yan — ditar o "onde no Monde"** (menu/filtros/período) de Vendas por produto, Lançamentos por
> Categoria (movimentação e venc. em aberto), Demonstrativo de Resultado e Pessoas — o repo não documenta;
> o campo `ondeNoMonde` ficou vazio de propósito (lista no §6 do out-briefing). Operação não tem caminho
> manual (é o CSV do robô) — decidir se o card deve dizer mais.
> 🔴 **Yan — conferência visual no ar** (§5 do out-briefing; a sessão não tem login), se ainda não feita:
> abrir/fechar o painel de 2–3 cards em `/admin/ingestao/upload`.
> 🔴 **Yan — sincronizar a raiz e remover a worktree da v6.1.3** (a sessão não alcança o checkout
> compartilhado, protocolo D5), **depois de mergear o PR de docs deste pós-merge** (`docs/pos-merge-v6-1-3`,
> que mora na mesma worktree). Nada gitignorado a salvar: as fixtures da worktree são cópias de
> `~/projects/arquivo-worktrees-janus/fixtures-ingestao/`. Da raiz (`/home/yan-wt/projects/wt-finance`):
> ```bash
> git pull --ff-only
> git worktree remove .claude/worktrees/feat-v6-1-3-instrucoes-upload --force
> git worktree prune
> git branch -D feat/v6-1-3-instrucoes-upload docs/pos-merge-v6-1-3
> ```

---

## Em produção — v6.1.2 "Segurança: alertas do Dependabot" (PR #287, mergeado 01/10 às 14:50)

`next` 16.3.4 → 16.3.8 (alerta #54 crítico, RCE em `next/og`; o app não usa `next/og`) e `brace-expansion`
corrigido nas 3 cópias transitivas (#51–#53). Só `package.json`/lockfile; `npm audit` = 0; suíte igual à da
v6.1.1. Out-briefing `docs/briefings/WT_Finance_Out_Briefing_v6-1-2_Seguranca_Deps.md`. Sem migration.

> 🔴 **Yan — no ar:** um login real + uma tela com dados (ex.: DRE). O smoke de `next start` só provou o
> ramo não autenticado do `proxy.ts`.

---

## Em produção — v6.1.1 "Ajustes de navegação, cabeçalho de Performance e Exportar do DRE" (PR #285, mergeado 01/10 às 14:27)

Out-briefing `docs/briefings/WT_Finance_Out_Briefing_v6-1-1_Ajustes_Navegacao_DRE.md`; ADR-0180. Grupos
"Ingestão de Dados" e "API Externa" (Configuração + Documentação) na sidebar (Upload agora em
`/admin/ingestao/upload`; `/admin/uploads` redireciona), Sincronização Monde no Log, cabeçalho de
Performance alinhado, botão Exportar (xlsx) no DRE. **Migration 0289 aplicada** (01/10): área RBAC
`api-externa` (Administrador e Financeiro). Banco na 0289, livre 0290; ADR livre 0181. Janela da 0289
conferida no merge: nenhuma role com `solicitacoes` ficou sem `api-externa`.

> 🔴 **Yan — conferência visual** das telas que não vieram por print (sidebar Ingestão, card Monde no Log,
> cabeçalho de Performance, Exportar + planilha) e **decidir a guarda anti-fórmula** do Exportar
> (apóstrofo visível em rótulo que começa com `= + - @`).
> 🔴 **Yan — EBITDA** no DRE por Competência adiado (sem conta de D&A no plano; proposta `LOP − FIN`).
> ℹ️ Próximo patch: split de `puladas[].ids` ("a|b") no cliente da RPA.

---

## Em produção — v6.1.0 "Entrega das RPAs" (PR #283, mergeado 29/09 às 14:41)

Out-briefing `docs/briefings/WT_Finance_Out_Briefing_v6-1-0_Entrega_RPA.md`; ADR-0179. Cliente de entrega
`scripts/rpa/entregar-ingestao.ps1` (PAD chama com uma linha), quatro chaves por RPA (`rpa-vendas` 265,
`rpa-lancamentos` 266, `rpa-operacao` 267, `rpa-demonstrativo` 268 — runbook `docs/runbooks/chaves-rpa-runbook.md`),
errata 4 do contrato. **Migrations 0287 e 0288 JÁ APLICADAS** (aditivas, compatíveis com o código v6.0.1).
**GATE etapa 1 feito em 29/09:** as cinco bases aplicadas pelo robô (`rpa-pad`, chave certa, checksums
fechando) e a chave de Operação recusada em Vendas (403).

> ✅ **GATE etapa 2 provado em 30/09** (carga `32cc194b`, `rpa-operacao`): `operacoes_removidas = []` medido,
> 3 puladas por "nome ambíguo" com alarme enviado, 239 operações antes — registro completo no §5b do
> out-briefing da v6.1.0. O 403 da API de Solicitações e o 422 de origem não rodaram ao vivo (só teste).
> 🔴 **Yan — corrigir no Monde os cadastros duplicados** das 3 puladas (Darlene e Adnan, Giovana e Victor,
> Paula e Fernando) para que os casamentos reais voltem à carteira.

> 🔴 **Yan — conferir com a gerente a mudança de 2025 no Demonstrativo** (alarme `ano_fechado_alterado` de
> 29/09 17:28 UTC): mesmas 1.248 linhas, Σ de R$ 470.395,76 para R$ 469.600,56 (−R$ 795,20) — lançamento de
> competência 2025 que mudou no Monde.

> ℹ️ As 201 linhas da Darlene e Adnan já saíram da produção (carga de 29/09 pelo card já foi o CSV da RPA).

---

## Em produção — v6.0.1 "Seeds no caminho único + destrutiva do legado" (PR #281, mergeado 28/09 às 12:40)

Out-briefing: `docs/briefings/WT_Finance_Out_Briefing_v6-0-1_Seeds_Destrutiva.md`. O `npm run seed` é
cliente do contrato de ingestão v1 (default CONFERÊNCIA; `--aplicar` substitui a base em produção) e a
destrutiva **0286** (aplicada pelo Yan em TTY em 28/09, antes do merge) apagou as 12 funções do caminho
legado e `audit.ingestao_log`. Banco e `main` voltaram a concordar. **Não verificado:** `npm run seed --
--aplicar` nunca rodou ponta a ponta — a 1ª execução real é do Yan e dispara os alarmes de carga.

> 🔴 **Yan — uma fixture do oráculo se perdeu: `demonstrativo-cru.xlsx` de 21/09.** `tests/fixtures/ingestao/`
> é gitignorado (Vendas cru tem CPF/CNPJ) e só existia na worktree da v6.0.0, removida no pós-merge. Em
> 28/09 a sessão recompôs 11 das 13 conferindo o sha256 do manifesto: os crus de Vendas, Movimentação,
> Aberto e Operação vieram do bucket `ingestao-cru` (cargas da M9, 25/09) e os tratados, das pastas do
> Windows. Faltam o **Demonstrativo cru** (o export de 21/09 foi sobrescrito e não foi carregado pelo
> card) e a `Lista de Operações.csv` (auxiliar; sem ela 6 casos do oráculo de Operação ficam `skipped`).
> Efeito: `oraculo-demonstrativo.test.ts` falha com ENOENT — o `describe.skipIf(AUSENTES…)` não protege,
> porque o corpo do `describe` lê o arquivo na coleta. Saídas: achar o anexo de 21/09 (e-mail, OneDrive)
> e rodar `JANUS_ANEXOS_DIRS=… node scripts/ingestao/fixtures.mjs`, ou decidir trocar o manifesto do
> Demonstrativo para o export de 28/09 (o que está em produção hoje).
> **As 11 recompostas estão salvas FORA do repo** em `~/projects/arquivo-worktrees-janus/fixtures-ingestao/`
> (sha256 conferido contra o manifesto em 28/09). Numa worktree nova:
> `JANUS_ANEXOS_DIRS=~/projects/arquivo-worktrees-janus/fixtures-ingestao node scripts/ingestao/fixtures.mjs`
> — funciona a partir da v6.1.0, quando o script passou a achar também pelo nome canônico. Antes dela, a
> instrução falhava ("13 faltando"): o script só procurava pelo nome de origem do export.

---

## v6.0.0 "Fundação da ingestão" (PR #279, mergeado 28/09 às 09:43) — o que ela deixou em aberto

Tudo o que a versão fez, provou e decidiu: out-briefing
`docs/briefings/WT_Finance_Out_Briefing_v6-0-0_Fundacao_Ingestao.md` e anexos `docs/briefings/anexo-v6-0-0-*.md`.
Deploy conferido em 28/09: `/api/ingestao/{vigia,retencao}` respondem 401 sem credencial,
`/api/ingestao/{base}/upload-url` responde 405 a GET, `/admin/ingestao` pede login. O log de execução já
grava em produção (1ª execução `ok` do `monde-incremental` às 12:45 UTC, dois minutos depois do merge).

**Pós-merge feito em 28/09:**
- ✅ Cron **`ingestao-vigia` LIGADO** (`ingestao_vigia_definir(true)` → HTTP 200; `cron.job.active = true`).
- ✅ Expectativa **`monde-incremental` LIGADA** (tinha execução OK; tolerância 45 min).
- ✅ **1ª rodada do vigia em produção: 28/09 13:00:03 UTC, `ok`**, 288 ms, 9 expectativas avaliadas, zero
  alarme; `pg_cron` = `succeeded`. Prova ponta a ponta de que o cron chama a rota e grava resultado.
- ✅ Expectativa **`ingestao-vigia` LIGADA** logo depois (quem vigia o vigia; tolerância 45 min).
- ✅ Limpeza do cru **simulada em produção**: 0 expirados, 0 órfãos (as cópias órfãs de 24/09 só vencem os
  7 dias em 01/10). O cron `ingestao-retencao` **segue DESLIGADO** — ligar é decisão do Yan (apaga arquivo).
- ✅ Baseline de schema regenerado (única diferença: `cron.ingestao-vigia.active false → true`).
- ✅ Data do changelog da diretoria reconciliada ao merge real (28/09 09:43).

> 🔴 **Pós-merge da v6.0.0 — o que falta, e de quem:**
> 1. ✅ Worktree da v6.0.0 removida (conferido em 28/09).
> 2. **Yan — confirmar `SUPABASE_INGESTOR_SENHA` no ambiente Production da Vercel.** Sem ela a carga
>    LANÇA por desenho (fail-closed). A sessão não consegue ler as envs (403).
> 3. ✅ Aberto e Operação recarregados no mesmo dia pelo card (28/09 13:46 e 13:50 UTC), junto das outras três bases.
> 4. ✅ Expectativa `monde-reconciliacao` LIGADA em 29/09 (três execuções `ok` no dia; tolerância 30 h).
>    **Sessão, a partir de 03/10:** ligar `cdi-mensal` depois da 1ª execução OK (`ingestao_expectativa_definir`
>    com `p_alvo`, `p_ativo`, `p_tolerancia`). As das bases, depois da 1ª execução AUTOMÁTICA das RPAs
>    (o agendamento ainda não existe — fora da v6.1.0).
> 5. **Yan decide — ligar a limpeza do cru** (`SELECT cron.alter_job((SELECT jobid FROM cron.job WHERE
>    jobname = 'ingestao-retencao'), active := true);`, como `postgres`). A partir de 01/10 ela apaga as
>    cópias órfãs e, a partir de 25/12, os crus de mais de 3 meses. Depois de ligar: `npm run db:baseline`.
> 6. ✅ v6.0.1 aberta — ver "Em voo" acima. (O out-briefing da v6.0.0 dizia que `truncate_dynamic_tables`
>    ficaria fora por causa do seed; o seed migrou na própria v6.0.1, e ela entra na 0286.)

> 🔴 **Decisões e conversas do Yan que a v6.0.0 deixou** (detalhe no out-briefing §12; backlog B-31 a B-36):
> cartas de crédito com vencimento 2049 (convenção de "sem prazo"? — com a gerente) · pipeline de
> Weddings órfão (`venda_n` agora preenchido daria R$ 49,1 Mi) · os dois avisos do cruzamento de Operação
> (1 × 86) · guarda de data de Vendas ainda cobra Welcome · idempotência por chave com `carga_id` novo ·
> aposentar/portar Pessoas (fecha o invariante 3) · pedido 8.2 ao fornecedor do Monde · comunicar à
> liderança a cadência diária e a reapresentação de histórico · o `<select id>` da página de operações ·
> os 571 lançamentos em duas operações e os "Reembolsos" divergentes, com a gerente.

> 🔴 **Pós-merge da v5.12.0 — falta um ato do Yan:**
> 1. ✅ **Junho reprocessado em 24/09** (janela manual: 670 lidas · 652 atualizadas · 0 erros).
>    Conferido no banco: **5 contratos**, 178/178 itens com hash `#t2`.
> 2. **Conferir em 25/09**, depois da reconciliação das 03h (que cobre jul–set), o Comparativo de Metas (Weddings):
>    "Meta de Assessorias" de jun · jul · ago · set deve mostrar **5 · 4 · 2 · 4**. Consulta de
>    conferência no out-briefing da v5.12.0, §5.

> 🔴 **Pendência do Yan, uma só, herdada da v5.11.0:** decidir se `PRIORIDADE_INICIAL`
> (`src/lib/auth/areas.ts`) passa a incluir as áreas da Estante. Hoje um colaborador cujo **único**
> acesso fosse `gestao-pessoas/estante` veria o item na sidebar mas cairia em `/sem-acesso` ao abrir
> `/`. O buraco é **pré-existente** — Inventário, Acervo e `solicitacoes/basico` têm o mesmo —, mas a
> Estante é o primeiro módulo com cara de "única área do colaborador comum". Mexer ali altera o
> redirect inicial de TODA a plataforma, por isso ficou para decisão, não para autonomia.

> 🔴 **Decisão aberta: ambiente de teste próprio.** O gatilho da skill `banco-e-rpc` §6 foi
> **tocado** na v5.11.0 — são agora **cinco** arquivos de teste que escrevem em produção (quatro em
> transação revertida — o último, `promover-carga-checksum.test.ts`, da v6.0.0/M5 — + a exceção commitada da API externa). O caso novo reforça o argumento a
> favor do ambiente próprio em vez de enfraquecê-lo: as travas de permissão da Estante só são
> testáveis por conexão direta assumindo identidade JWT, porque o `service_role` faz bypass do
> `exigir_acesso`. Um ambiente com usuários controlados resolveria sem tocar produção.

**O `npm audit` do repositório está em ZERO vulnerabilidades** — as três últimas versões foram
patches de segurança encadeados: v5.9.7 (`next`), v5.10.1 (`vitest`/`esbuild`) e v5.10.2
(`nodemailer`). Não há dívida de CVE aberta.

---

## Verdade atual

| | |
|---|---|
| Produção | **v6.6.1** (PR #320, mergeado 03/12 às 15:27, merge `d9b4cdaa`) · v6.6.0 (PR #318, 03/12 às 14:42) |
| Última migration aplicada | **0311** (v6.6.0 — vigia aceita os 2 processos de Vendas da API, destrutiva, aplicada pelo Yan em TTY, 03/12) · 0310 (base de Vendas pela API, aditiva, 03/12) · próxima livre: **0312** |
| Último ADR | **0186** (v6.6.0 — Vendas pela API do Monde em paralelo) · próximo livre: **0187** |
| Suíte | **2.964 verdes + 6 skipped**, 162 arquivos (v6.6.0 com a 0311, 03/12); vermelhos esperados: 2 oráculos de ingestão sem fixture (`demonstrativo-cru`, B-38; `contas-receber-cru-24`). Contratos do `rpc-contrato` dão 57014 se a suíte rodar junto com carga pesada no banco |

A v5 está encerrada: auditada, triada e limpa. O que ficou para a v6 está em `docs/backlog-v6.md` (30 itens); como o sistema funciona, em `docs/estado-do-projeto.md`.

---

## ✅ Incidente de 10/09 (306.261 linhas zeradas) — encerrado

As dez tabelas foram repovoadas pelo upload manual em 21/09 (decisão do Yan: não pelo restore) e as
cinco cargas da v6.0.0 em 25/09 confirmaram as contagens. A lição está na skill `banco-e-rpc`: num
banco em que a RPC é a superfície de escrita, disparar uma função sem saber o que ela faz é executar
comando arbitrário. O script de restore não executado segue em `supabase/patches/` como referência.

---

## Pendências do Yan

> **Fechado na v5.10.0, não reabrir** (detalhe no out-briefing
> `docs/briefings/WT_Finance_Out_Briefing_v5-10-0_Limpeza_Fechamento_V5.md`): os **atos humanos 1 e
> 2** — a terceira camada de permissões existe e está no repositório (9 `deny` no settings global,
> 23 `allow` + o hook `protecao-git-add` no do projeto, bateria de 31 casos) · o
> `.claude/settings.json` da raiz, que estava com **JSON inválido desde 28/07** · as **conferências
> visuais** represadas da v5.3.x à v5.9.5 · as duas **comunicações à liderança** (critério da DRE de
> 19/08 e o tripwire da v5.4.5).
>
> **Ato 3 (E5): nada a aplicar** — `superpowers@superpowers-marketplace` 5.1.0 já está `✘ disabled`
> e não carrega desde 28/07. O custo always-on é de ~688 tokens; o que dói é o disparo em bloco
> (~50 mil somando as 14 skills), e isso é **mandato do plugin**, não duplicação. Vira **decisão de
> custo** sua: medir numa sessão nova e, se o bloco disparar, pagar ou
> `claude plugin disable superpowers@claude-plugins-official`. **Não remova a marketplace** — o
> `episodic-memory` vem dela e está habilitado. Enquanto a decisão não sai,
> `docs/harness/sonda-disparo.md` fica.

**Lição que vale guardar:** config só vale depois de `JSON.parse` **mais** exercício ao vivo. Um
settings que não parseia não avisa — ele simplesmente não vale, e leva junto os hooks declarados
nele. Foi o que aconteceu na raiz por seis semanas.

**Decisões abertas:**
- Commit órfão `b869bb9` (relatório delta DRE×Monde + errata), só em
  `origin/docs/investigacao-dre-competencia-monde`: PR próprio ou descarte?
- Conceder a área `financeiro/dre` às roles no editor de acessos — sem isso, só admin vê a aba.
- Conferir o Resumo Executivo contra a planilha da controladoria.
- Licença da **Avenir LT Std**: os 5 `.otf` são baixáveis por visitante anônimo desde a isenção do
  matcher. Não é falha de auth (fonte de página pública sempre é alcançável) — é conferir os termos
  da licença comercial (ADR-0039). Limitar exige subsetting/`woff2`, não voltar a quebrar a fonte no
  login.
- Produto, na DRE: centavos na barra; 3 blocos do seed em CAIXA ALTA (ajuste é no editor da
  estrutura, não em código); vencidos em aberto no Total do ano; convenção do Δ% do Consolidado.
- **Faturamento roda em MODO TESTE.** O flip para produção é decisão sua (dupla trava construída).
- Metas por Vendedor — próxima capacidade planejada, escopo a confirmar.
- **% Rec no Cadastro de Metas:** alvos nascem vazios e os cards mostram "—" até serem digitados.

**Higiene de repositório — PODADA em 10/09** (autorizada pelo Yan): saíram **120 branches remotas**
e **33 locais**, todas já mergeadas no `main`; remoto foi de 137 para 17 refs, local de 41 para 8.
Removidas também as worktrees `docs+pos-merge-v5-9-6` e `fix+v5-9-7-next-cve` (zero commits fora do
`main`). Nenhum commit se perdeu: tudo o que saiu já estava no `main`.

O que **sobrou de propósito** e por quê:

| ref | por que ficou |
|---|---|
| `docs/investigacao-dre-competencia-monde` | guarda o commit órfão `b869bb9` — **decisão sua**: PR próprio ou descarte |
| `docs/pauta-provedor-monde` | pauta a levar ao provedor do Monde; desbloqueia o Scope B |
| `feat/v5-4-4-metas-subsetor-weddings` | é o PR #213, fechado no Bloco 5. A **worktree local ficou**: tem 16 commits fora do `main`, e a regra da casa é não remover worktree com trabalho não-mergeado. As RPCs que ela chamava já não existem (0270), então a branch não aplica — mas a decisão de descartá-la é sua |
| `fix/v5-4-4-agendamento-pos-merge`, `fix/upload-lancamentos-vercel-limit`, `fix/kpi-color-dropdown-label` | não-mergeadas; conferir se têm algo vivo antes de apagar |
| `test/rebrand-janus-sidebar` | superada pela v4.40.0, mas não-mergeada — descarte é decisão sua |
| `feat/v3-5-m1/m2/m3`, `feature/v3-4-6`, `feat/v4-2`, `revert/v4-auth-para-v3-3` | de maio, era v3/v4; candidatas óbvias a descarte |
| `vercel/install-vercel-speed-insights-9x2sex`, `worktree-docs+investigacao-coercao-milhar` | resíduo de bot e de nomenclatura antiga |

🔴 **O checkout raiz continua atrasado — precisa de `git pull --ff-only`, agora até a v5.10.3
(`main@ec112be`).** Não dá para fazer daqui: a sessão é isolada na worktree e o harness recusa
`git -C` apontando para o checkout compartilhado (protocolo D5 — não se contorna). Comandos prontos,
para rodar **da raiz**:

```bash
cd /home/yan-wt/projects/wt-finance
git pull --ff-only
git worktree remove .claude/worktrees/feat-v5-10-3-role-verificador --force
git worktree prune
git branch -d feat/v5-10-3-role-verificador
```

⚠️ Se o `pull` abortar por colisão de untracked em `docs/briefings/briefing-v5-10-3-*.md`, é o
modo de falha conhecido (o briefing untracked da raiz virou rastreado no merge): conferir que são
idênticos com `git show origin/main:<caminho> | diff - <caminho>`, **mover** para fora do repo — e
só então puxar. Nunca `reset`.

---

## Bloqueios vigentes

- **Validação do `allow` em sessão CLI interativa** (residual da v5.3.2): confirmar que
  `npm run lint` e `db:migrate -- --aditiva` passam sem consulta ao classificador na primeira
  sessão interativa. A validação headless já foi exercitada.
- **Sem CI.** Os gates são disciplina local (item B-16 do backlog v6).
- **Dependabot:** 26 alertas no branch default (2 critical, 3 high, 20 moderate, 1 low — push de 03/12) — triagem pendente. A
  rotina está declarada em `docs/estado-do-projeto.md` §10.

---

## Dívidas técnicas conhecidas (fora do backlog v6)

- **`financeiro.dre_comp_map` está órfã de leitura** desde a `0260`: o de-para vivo é
  `dre_comp_par`. Não foi removida porque `DROP` é destrutivo, e ela ainda é fonte do seed inicial
  e alvo do teste de paridade contra os anexos. Removê-la numa destrutiva futura.
- **`resolverPeriodoCompleto`** (`src/lib/periodo.ts`) não ancora em `hojeSP()`: com runtime em UTC,
  "Este mês/ano" vira antes da hora (~21h SP). Transversal — Fluxo de Caixa e DRE.
- **`financeiro/posicao-projetado.tsx`** pode migrar para o primitivo
  `components/shared/slider-horizonte.tsx` (extraído na v5.4.2 com a mesma geometria). Hoje são
  duas cópias; migração incremental, quando a tela for tocada.
- Consolidação das 3 pills de período (`PeriodoFilterPillsUrl` → `PILL_FILTRO`).
- Casos de contrato faltando: `solicitar_acesso_admin`, `monde_ingest_status`.
- Restore-test **completo** do backup-gate (follow-up do ADR-0116) · `CRON_SECRET` constant-time.
- **Saúde da sincronização do Monde:** o tripwire mensal da v5.4.4 pega espelho divergindo da API,
  mas **mês fora da janela de 3 meses da reconciliação continua descoberto**.

---

## Scope B (aposentar o upload de Vendas) — leia os dois relatórios

Está inteiro no backlog v6 (**B-25/26/27**), mas o resumo evita redescobrir:

- `docs/investigacoes/2026-08-04-scope-b-item-level-e-pessoas.md` — item-level **é** repontável (a
  premissa do "subconjunto do Excel" foi refutada: a regra é `status='active'`, e espelho ≡
  raw-ativo em 28.450/28.450 vendas ao centavo). **Duas exceções:** `get_prejuizos` não tem paridade
  (a receita por item do espelho é *alocação* do `total_revenue`, então perda dentro de venda
  lucrativa some) e `get_pipeline_weddings` precisa de um de-para `operation_id → nome` que a API só
  cobre em 17%. **Pessoas não troca de fonte:** `people` expõe 5 dos 17 campos e nenhum de
  endereço/fiscal.
- `docs/investigacoes/2026-08-04-metas-subsetor-e-de-para-monde.md` §4 — o de-para de produto
  **medido**: repontar hoje casaria só 46% do faturamento de Weddings; 4 regras de `kind` cobrem
  57%, e a curadoria real são ~22 descrições.

⚠️ **Os dois números parecem discordar e não discordam — medem coisas diferentes.** Os 46%/57% são
cobertura por `product_kind` **sozinho**, e por kind só se resolvem os 5 tipos que mapeiam 1:1 — em
Weddings, `others` concentra R$ 23,9 Mi (~42%) e o kind não diz qual categoria é. O `CASE` do outro
relatório usa **kind + descrição**, e para `others`/`operations` a descrição **já é** a categoria do
Excel, casando item a item em 9.419 pares. Quem for repontar precisa das duas pernas.

**Desbloqueio:** pedir **receita por produto** ao provedor do Monde.

**Enquanto isso: NÃO parar o upload.** `monde.*` é a fonte viva das telas executivas e de Metas,
mas Weddings, `get_mix_produto` e `get_cagr` ainda vêm do upload.

---

## Cuidados que uma sessão nova precisa saber AGORA

- **Verificação visual em background: use o MCP do Chrome (`claude-in-chrome`), não o
  `verificador-visual`.** O MCP do Playwright **não sobe** em sessão de background/headless — o
  agente volta com "NÃO VERIFICADO" por falta das ferramentas `browser_*`, e não fabricar é o
  comportamento certo dele. O caminho provado (estreou na v5.5.0 e pegou 2 defeitos que
  tsc/lint/build/744 testes deixaram passar, um deles só visível no hover): o orquestrador sobe o
  `next dev`, abre `localhost:3000` no Chrome real e navega, faz zoom, arrasta slider e passa o
  mouse. **Limite duro: o agente não faz login** — a sessão tem de já existir no Chrome. Em sessão
  interativa, preferir o agente `verificador-visual`.
- **`revisor` sempre, `revisor-db` se houver migration ou RPC**, antes dos gates de fechamento.
  Não é formalidade: cada um já pegou um ALTO real.
- **RPC que já existe pode ter a semântica errada — MEÇA antes de reusar.** Dois números lado a
  lado na mesma tela são um caso de contrato.
- **`src/types/database.ts` é GERADO** (ADR-0173). RPC nova ou alterada ⇒ regenerar e commitar
  junto do bump. Não crie helper de tipagem frouxa novo; os que existem são legado vivo.
- **A DRE tem dois recortes independentes na mesma seção** (o `?ano=` da tabela e as pills da
  Decomposição) — é de propósito. **A estrutura da DRE é DADO** (`dre_bloco`/`dre_categoria_map`;
  Receita Bruta é `RB_H`/`tipo:'blocoH'`, não `'tot'`), e o diário/undo é genérico (molde
  `dre_estrutura_*`, migration 0206).
- ✅ **A terceira camada está ATIVA desde 13/09** (v5.10.0): 9 `deny` no `~/.claude/settings.json`
  global (incluindo `supabase db push` cru, que fura o backup-gate) e 23 `allow` + os hooks no
  `.claude/settings.json` do projeto, que é **versionado** — e por isso vale em toda worktree, ao
  contrário do `settings.local.json`, que é git-ignored e por diretório (foi essa diferença que
  negou dois comandos legítimos em 10/09). `deny` vence `allow` em qualquer nível, e hook
  `PreToolUse` roda **antes** do fluxo de permissão. Bloqueio inesperado → **protocolo D5**.
- **Hooks ativos:** `protecao-config` (6 alvos, incluindo o settings global), **`protecao-git-add`**
  (stage cego), `gate-stop`, `contexto-sessao`.
