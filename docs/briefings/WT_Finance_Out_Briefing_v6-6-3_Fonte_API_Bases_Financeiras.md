# Out-briefing — v6.6.3 · Fonte API, etapa 3: bases financeiras

**PATCH** da série "Fonte API" · **PR #323** (draft) · Branch `feat/v6-6-3-fonte-api-bases-financeiras` · Base `main` (a v6.6.2
mergeou em 11/12, PR #322) · Briefing `docs/briefings/briefing-v6-6-3-fonte-api-bases-financeiras.md` · Migrations **0319 a
0325**, todas aditivas e **APLICADAS** (0319–0324 em 11/12; 0325 em 14/12 às 09:21 UTC, backup-gate verde) · ADR-**0188** ·
Banco na **0325**, livre **0326**; ADR livre **0189**.

## 1. Origem

Terceira etapa da série "Fonte API" (decidida pelo Yan em 03/12): as cinco bases financeiras (Movimentação, Em aberto,
Contas a receber, Centro de custo e Operação) passam a poder vir do espelho de contas da v6.6.2 em vez do upload. Rota A.
O briefing nasceu como proposta em 10/12 e foi aprovado em 11/12, quando o Yan respondeu D1–D10 (§4-bis do briefing, que
vale sobre o §4); depois vieram a D11 (comissões) e a D12 (aberta).

Decisões do Yan que mandaram no escopo:
- **D1:** Fase A (sombra) das cinco bases + o mecanismo da chave, com **todas as chaves desligadas** (`upload`). Nenhuma
  tela muda. Ligar uma base é ato do Yan, fora de versão.
- **D2:** critério para ligar = **2 semanas** de conferência diária sem divergência real nova **e** fato-sombra igual ao
  do upload ao centavo nos meses fechados; os 12 permanentes da Movimentação ficam numa lista nominal que não conta.
  (Muda o protocolo da série, de ~4 para 2 semanas.)
- **D3:** carimbo "Atualizado às HH:MM · API Monde" atrás da chave. **D4:** recalcular a cada tick (o custo foi medido, e
  a cadência ficou horária; a escolha definitiva volta ao Yan). **D5:** foto diária de Contas a receber. **D6:** só o nome
  da pessoa. **D7:** "Sem operação" contada, sem alarme. **D8:** Welcome igual (nenhuma base filtra).
- **D9 (respondida em 11/12): estender** o espelho a 10/2022–12/2023 para as contas que o robô cita. **D10:** o desempate
  das 69 contas é o que o robô faz — medido, o robô não desempata (uma linha por lançamento × venda). **D11:** comissões
  em "Sem operação" até o Monde expor a venda em cada comissão (pedido ao Monde é do Yan). **D12 (aberta):** quais
  operações a base de Operação deve conter.

## 2. Entregue

| Missão | Commit | O quê |
|---|---|---|
| M1 | `808411c3`, `fe5d5233`, `31f93822`, `1f54246d` | Briefing-proposta (10/12), evidência medida e briefing aprovado com D1–D10 (11/12) |
| M2 | `a4dd701f`, `63d58942`, `fd6768f3` | Validação briefing × repo e sondagem só `GET` (§8 do briefing); D9 = estender; D11 |
| M3 | `38a879f8`, `2de63b40` | **0319**: 13 tabelas `monde.sb_*`, 4 RPCs `service_role` (nomes, regenerar, conferir, gravar). Desenho no §9 do briefing |
| M4a | `f7b6f490` | **0320**: o tick de contas alimenta a sombra (nomes, filas de movimentos e de pessoas, memória de tentativa) |
| M4b | `d74fc5ff` | **0321**: carga avulsa das contas de 2022–2023 que o robô cita (modo `contas-anterior`, D9) |
| M4c | `d06fc70f` | **0322**: sombra de Operação, `sb_venda_operacao` e fila de vendas ausentes (passo no tick) |
| M5 | `47a25433` | **0323**: `monde_sb_conferir_operacao`, `monde_sb_prova`, `monde_sb_saude`, `_gravar` ampliada, 2 jobs `pg_cron` (depois inativados na M6a); `conferencia-sombra.ts` e alarmes de estado |
| M6a | `06189fee` | **0324**: projeção estreita `sb_conta`/`sb_venda`, ciclo horário `monde_sb_ciclo`, conferência diária |
| M6b + M6c | `de7385ab` (código e patch), `82173181` (aplicação) | **0325**: chave por base, cópias `api_*`, promoção com guarda "encolheu", `monde_sb_pode_ligar`, `monde_sb_fonte_definir`, `fonte_bases()`; carimbo D3 e script `fonte-base.mjs` |
| M7 | `a232a1be` e este fechamento | Medição real sombra × upload (§5), revisão de fechamento, gates, docs |

Os demais commits da versão são docs do WORKING-CONTEXT (`5095f313`, `0ba8d03c`, `eb68ec7f`, `15cf3b69`, `6d418c76`,
`b52f48c9`, `e7eafb3c`, `af9f544e`, `e5203ae0`).

**Como funciona, em uma linha por peça** (o detalhe é a ADR-0188):
- **Sombra:** `monde_sb_regenerar()` e `monde_sb_regenerar_operacao()` refazem as tabelas `sb_*` a partir do espelho, sem
  escrever nas dimensões, com lock próprio (4017090).
- **Ciclo:** `monde_sb_ciclo()` por `pg_cron` de hora em hora (`14 * * * *`), sobre a projeção estreita; só regenera se o
  espelho mudou.
- **Conferência:** passo diário do modo `contas-conferencia`, com a classificação da v6.6.2 e a lista nominal da D2.
- **Chave:** seletor de leitura por base, toda em `upload`; promoção horária com guarda "encolheu" só para base em `api`.
- **Carimbo:** "Atualizado às HH:MM · API Monde" só com a chave em `api`.

## 3. Banco

Todas as migrations são aditivas; nenhuma destrutiva ficou pendente em `supabase/migrations/`.

- **0319** (11/12, backup-gate verde 116/116, restore-test ok): 13 tabelas `monde.sb_*` (5 derivadas `UNLOGGED`), 4 RPCs.
  Ensaio revertido 21/21; pós-push REST 9/9; 1ª regeneração real 73,5 s. `revisor-db`: aprovada com ressalvas (§6).
- **0320** (11/12): `sb_pendencia_tentativa`, índice parcial em `monde.movimentacao`, filas de movimentos e de pessoas,
  `monde_sb_pendencia_falha`, `monde_sb_nomes_upsert` (REPLACE: item sem a chave `extra` preserva o `extra`),
  `monde_sb_nomes_operacao_relatorio`. Ensaio revertido 24/24; fila de pessoas de ~18 s para ~2,5 s ao ler a sombra.
- **0321** (11/12): `monde_sb_operacao_numeros(p_de, p_ate)` (só números, D6). Ensaio revertido 9/9; REST ok (1.080 em
  0,8 s). Carga D9 concluída em 11/12 às 16:46 UTC: 0 falhas, 0 erros, 0×429; os 1.080 números que o robô cita antes de
  2024 têm conta no espelho (1.080/1.080).
- **0322** (11/12 ~16:23 UTC): `monde.sb_operacao`, `monde_sb_regenerar_operacao()`, `sb_venda_operacao`, fila
  `sb_venda_ausente`. Ensaio revertido 28/29; pós-push 10/10; 1ª regeneração real em 32 s, 41.811 linhas, R$ 142,0 mi
  (itens 35.809; Direto no Fornecedor 4.336 / R$ 51,3 mi; Sem operação 757 / R$ 3,13 mi, das quais 733 comissões / R$ 3,0
  mi); fila de vendas ausentes 854.
- **0323** (11/12, 17:28 UTC; gate verde): 2 jobs `pg_cron` com `statement_timeout` no comando (provado em produção),
  `monde_sb_conferir_operacao`, `monde_sb_prova`, `monde_sb_saude`, `_gravar` ampliada. Ensaio revertido final 48/48.
  `monde_sb_saude` 200, `monde_sb_conferir_operacao` 200 em 6,6 s, `monde_sb_prova` 200 (e 400/22023 com base inválida).
- **0324** (11/12): `monde.sb_conta`/`sb_venda`, `monde_sb_projecao_sincronizar`, `monde_sb_ciclo`, REPLACE das duas
  regenerações lendo a projeção (saída idêntica, por hash), job `monde-sb-ciclo`; os 2 jobs da 0323 ficam inativos.
  Ensaio revertido 2×: 35/35, tabelas da sombra idênticas por hash; pós-push com a projeção igual ao espelho (78.009 /
  31.452) e o corpo executado pela REST com `service_role`.
- **0325** (14/12, **09:21 UTC**, `db:migrate --aditiva`, backup-gate verde 137/137, push só da 0325; o mesmo arquivo
  ensaiado, sha256 `7e29e3a5…2ce53`, movido de `supabase/patches/` para `supabase/migrations/`): chave de fonte, cópias
  `api_*`, visões, `monde_sb_promover`, `monde_sb_pode_ligar`, `monde_sb_fonte_definir`, `fonte_bases()`, REPLACE de
  `regenerar_fluxo_caixa`, `promover_carga_operacao`, `dre_caixa_centro_nucleo` e `get_geral_recebiveis`. Pós-push: REST
  `service_role` 200 nas 4 RPCs; baseline regenerado (só objetos da 0325, sem drift, crons iguais); `rpc-contrato` +
  `schema-baseline` + `credencial-ingestor` 271/271; allowlist derivada do verificador = 66 concedidas.
  **DOWN em `supabase/patches/0325-rollback-corpos-vivos.sql`** (catálogo vivo de 11/12, 7 funções).
- Baseline de schema e `src/types/database.ts` regenerados a cada migration. O `gen types` da CLI fixada 2.122.1
  reformata ~150 linhas do `database.ts` (escreve `Record<PropertyKey, never>`); por isso as 3 RPCs novas da 0325 foram
  escritas no formato do arquivo (nas anteriores, a saída da CLI foi normalizada ao formato da v3).
- **1º ciclo no corpo novo da 0325 (14/12 10:14 UTC):** pg_cron `succeeded`, `sb_ciclo` 62 em 10,2 s, `sem_mudanca`
  (o espelho não mudou na hora, então não regenerou); `monde_sb_saude` 200 em 756 ms logo depois. O ramo de regeneração
  sob o corpo novo só roda no próximo ciclo com espelho alterado — ainda não observado em produção.

## 4. Sondagem e incidente

### 4.1 Sondagem (M2, só `GET`) — o que mandou no desenho

- Movimentação no grão da DRE com a regra da 0318: 100.743 de 100.773 linhas iguais (99,97%); jan–set/2026 fecham ao
  centavo em todas as categorias.
- Operação: o robô é uma linha por lançamento × venda (33.389 pares desde 2024, nenhum com mais de uma operação); a
  operação é a da venda (99,9%); as vendas antigas têm a chave antiga `operation_id` (3.347 de 3.347), sem releitura.
- Linhas sem número do robô (4.642 desde 2024, ≈ R$ 19 mi de cada lado) são pagamentos do cliente direto ao fornecedor,
  reconstruíveis por `payments.vendor` (96%).
- Comissões: o robô copiava a tela "Análise de Operações"; a API não expõe a ligação comissão → venda (reprodução só
  aproximada, 76%). Decidido (D11): "Sem operação" até o Monde trazer o vínculo.
- Custo da D9 medido (~375 linhas no Histórico, uma vez, + ~1.100 detalhes); decidido estender.

### 4.2 Incidente de 11/12 — produção fora do ar com o ensaio v2 da 0325

- **O que aconteceu:** entre ~20:00 e 21:48 UTC de 11/12, o ensaio v2 da 0325 (transação única com as 5 bases) deixou a
  produção fora do ar. A sessão ficou presa no ROLLBACK (cancel e terminate não a tiraram); o PostgREST devolveu
  `PGRST002`, o pooler de sessão esgotou e o `pg_cron` registrou `job startup timeout` em 36 execuções. **O Yan reiniciou
  o banco às 21:48 UTC** e tudo voltou.
- **Causa provável:** I/O esgotado por dois ensaios pesados seguidos (~800 MB de WAL cada). O disco não encheu.
- **Registro no repo:** `e7eafb3c` (ensaio v2 interrompido, cópia lenta, banco lento), `af9f544e` (sessão órfã presa no
  servidor) e `e5203ae0` (incidente resolvido; ensaio da 0325 passa a ser por base).
- **O que mudou no método:** ensaio revertido em produção é **por base, em transação curta, com timeout curto, um por
  vez e fora do horário de uso**. O ensaio v3 (14/12, `ensaio-0325-v3.mjs`) seguiu a regra: 30 s no total, 10/10; aplicar
  custou 0,8 s / 0,7 MB de WAL.
- **Depois do incidente:** a 0325 só foi aplicada em 14/12, depois do ensaio v3. A skill `banco-e-rpc` (§6) recebe o teto
  de tamanho do ensaio revertido (o orquestrador faz).

## 5. Medição real (M7)

14/12/2026, **SÓ LEITURA**, script `m7e-medicao.mjs` (conexão travada `READ ONLY`). São as RPCs de conferência **sem** a
classificação por API (releitura do detalhe e `/logs`), que é do passo diário da rota e só roda depois do merge; rodar a
rota local abriria alarme de produção. Sombra de 14/12 05:14 UTC contra o último upload de cada base.

| Base (grão, janela) | Último upload | Divergências | Já explicadas pelo grão/regra | Soma \|dif.\| |
|---|---|---|---|---|
| Fluxo — Movimentação (número × mês, 01/2024–11/2026) | 11/12 | **31** | 9 lista nominal (D2) + 15 provisórias | R$ 36,3 mil |
| Centro de custo (2026) | **09/11** | 1.073 | 937 no rateio (922 provisórias, R$ 79) + 136 na DRE por centro (agregado) | R$ 338,4 mil (DRE) |
| Contas a receber (título, 2024–2026) | 08/12 | 157 | — (campos: liquidação/vencimento/conferido) | R$ 432,1 mil |
| Operação (número × mês, 10/2022–10/2026) | 24/11 | 1.234 de 23.756 células (94,8% iguais) | 817 provisórias; 1.018 só no upload, 30 só na sombra | — |

**Leitura:**
- Com o upload de 3 dias, o fluxo sobra **7** divergências fora de regra em ~100 mil linhas; é o que a classificação por
  API deve mostrar como alteração depois do upload.
- Centro de custo e Operação estão com upload **velho** (35 e 20 dias): a diferença é dominada pelo que mudou depois, e o
  "só no upload" da Operação inclui as vendas que ainda não estão no espelho (fila de vendas ausentes, ~850 em 11/12).
- Fora do robô (D12): R$ 27,1 Mi em 186 operações. "Sem operação": R$ 3,3 Mi em 767 linhas, contadas e sem alarme
  (D7/D11).
- **O critério D2 (2 semanas de conferência limpa) começa a contar no merge**, quando o passo diário passa a classificar
  e gravar; `monde_sb_pode_ligar` hoje responde `pode: false` (0 dias de conferência).

Medidas anteriores que sustentam a leitura: conferências reais pós-0319 (fluxo 20, centro 1.058, Contas a receber 117
divergentes, antes de qualquer classificação); Movimentação no grão do ensaio da 0319: 100.748 de 100.773 linhas iguais ao
centavo e 8 a até 2 centavos; Operação (ensaio da 0322): operação igual em 99,96% e valor igual em 98,6% dos pares
casados, Direto no Fornecedor 98,1% das linhas do robô iguais (R$ 36,6 de 37,9 mi).

**Custo (medido em transação revertida, para a decisão D4 do Yan):**
- Custo por upload com a chave em `upload`: corpo novo de `regenerar_fluxo_caixa` em 22,9 s / 113 MB de WAL, dos quais o
  `DELETE` no lugar do `TRUNCATE` é 2,5 s / 16,8 MB.
- Ciclo com as 5 bases em `api`: ~290 s e ~290 MB de WAL por hora, quando tudo muda. Ciclo quente sem promoção: 46–54 s
  (contra 68+43 s antes da projeção estreita), acima do teto de 30 s da D4; por isso a cadência é horária.

## 6. Gates, conferência visual e revisão de fechamento

### Gates (fechamento)
14/12, na worktree, depois das correções da revisão de fechamento e do bump (2ª rodada; `rm -rf .next` antes):
- `npm run build` ✅ · `npx tsc --noEmit` ✅ · `npm run lint` ✅ (sem warning).
- `npm test`: **3.296/3.296 asserções verdes**; 165 de 171 arquivos. Os **6 arquivos de oráculo**
  (`oraculo-{centro-custo,contas-receber,demonstrativo,lancamentos,operacao,vendas}.test.ts`) não carregam: `ENOENT`
  nas fixtures xlsx de `tests/fixtures/ingestao/`, que são git-ignored (dado real) e **não existem nesta máquina — nem no
  checkout raiz**. Ambiente, não código; esses oráculos ficam **não verificados** nesta versão.
- 1ª rodada (antes das correções): o mesmo, mais a sonda C1 reprovando (`scripts/monde/fonte-base.mjs` não declarado —
  tratada, ver "Revisão de fechamento").

### Conferência visual
**Não rodou** — sessão sem credencial de login no Janus (mesmo caso da v6.5.2, v6.5.3 e v6.6.1), e todas as telas
afetadas exigem sessão. Com toda chave em `upload` o render tem de ser idêntico ao da `main`: isso está coberto por
teste (`carimbos-fonte.test.ts`, `fonte-bases*.test.ts`) e pelo `revisor` (foco 1, sem diferença). 🔴 **Yan, no preview:**
abrir DRE, Fluxo de Caixa, Financeiro · Geral, Marketing · Despesas, Performance · Weddings e o painel de upload e
conferir que o carimbo de atualização é o de sempre (nenhum "· API Monde").

### Revisão de fechamento
**`revisor` (conjunto da versão, 14/12) — APROVADO COM RESSALVAS: 0 CRÍTICO, 0 ALTO, 3 MÉDIO, 4 BAIXO.** Foco 1
respondido: **nenhuma diferença de render, número ou erro com toda chave em `upload`**; a única diferença no modo upload
é 1 RPC a mais (`fonte_bases`) por página, em paralelo, com queda para `upload` em qualquer falha.
- **M1 — corrigido.** Os e-mails do alarme `sombra_api` diziam "Efeito nas telas: nenhum" e "Nenhuma tela mudou", o que
  fica falso com a base em `api`; e "o esperado é uma por dia" estava errado desde o ciclo horário (0324). O texto agora
  vale nos dois estados da chave ("nenhum enquanto a base estiver em upload; se estiver em API Monde, …", com a
  consequência de cada motivo).
- **M2 — corrigido (fail-open).** `promocao` ausente ou malformada em `monde_sb_saude` era lida como "toda base voltou a
  upload" e RESOLVIA o alarme `promocao_encolheu` aberto. Agora: chave ausente/não-lista ou item sem base ⇒ ilegível (não
  abre nem resolve nada, `console.error`); item malformado de uma base ⇒ só o alarme dela fica intocado; `[]` continua
  resolvendo. 4 testes novos em `conferencia-sombra.test.ts`.
- **M3 — registrado, sem mudança de código.** Enquanto houver fila da sombra (~61,7 mil movimentos), o tick `contas`
  vai até o orçamento de 230 s com o lock do espelho. O mapa de minutos do ADR-0187 já dá essa janela (contas
  10/25/40/55 termina até :13:50; incremental 0/15/30/45, vendas-produto 7/22/37/52, conferência :05, ciclo :14 no banco
  com lock próprio), conferido no baseline. 🔴 Conferir depois do merge: duração dos ticks `monde-contas` e taxa de
  `pulado` do incremental em `ingestao.execucao` enquanto a fila drena.
- **B1 — registrado.** Sem timeout próprio na leitura de `fonte_bases` (5 linhas indexadas; limite real = 8 s do
  `authenticated`).
- **B2 — registrado.** Erro do passo da sombra marca a execução `monde-contas-conferencia` (processo vigiado da v6.6.2)
  como `erro`; 403 em `/accounts`/`/cost_centers` marca `monde-contas` como `erro` 1× a cada 120 min. A conferência do
  espelho é gravada antes, então não se perde nada.
- **B3 — corrigido** (comentário do modo `contas-conferencia` na rota). **B4 — corrigido** (`dataHoraSP` usa o helper
  único `fmtDataHoraSP`; saída idêntica, meia-noite em `00:MM`).

**`revisor-db` (0319–0325, 14/12) — APROVADA: 0 CRÍTICO, 0 ALTO, 0 MÉDIO.**
- **Reordenação NOWAIT → 4017050 da 0325:** sem ciclo de espera — todo lock tomado enquanto outro é segurado é `try` ou
  `NOWAIT`; `EXCEPTION WHEN lock_not_available` estreito; falha na 2ª tabela libera a 1ª (subtransação).
- **Varredura pg_safeupdate nas 7 migrations:** todo `DELETE`/`UPDATE` alcançável pelo PostgREST tem `WHERE`
  (`regenerar_fluxo_caixa`, `derivar_fato_lancamento_operacao`, `regenerar_dim_operacao_weddings`, `sb_copiar_base` com
  `WHERE true`; `dre_caixa_centro_nucleo` com `USING … WHERE`). Só por pg_cron: `monde_sb_ciclo` e o que ele chama.
- BAIXOs, todos registrados (fechar qualquer um pede migration nova, e o efeito é recusa limpa ou `55P03` num ato
  humano): `sb_upload_linhas` lê a crua COM espera antes do `NOWAIT` (troca de chave atrás de um upload espera ou dá
  `55P03` em vez de `recusado`); a retenção do ACCESS SHARE das cruas até o fim da transação do ciclo não está no header —
  um upload de Movimentação/Em aberto que cair nessa janela leva `55P03` em 10 s (raro, só com base em `api`, dentro do
  risco aceito); o motivo da recusa em `fonte_definir` vira `promocao_pulado` (o detalhe segue em
  `promocao.bases[0].motivo`); deadlock entre uploads simultâneos de Movimentação × Em aberto **anterior** à versão (0278),
  resolvido por `lock_timeout`/detector — nem pior nem melhor; numeração a reconferir no merge; o `GRANT` de
  `fonte_bases` ao `verificador` foi à mão (a próxima rodada de `derivar-allowlist.mjs` deve emiti-lo igual).

**Sonda C1 (`sonda-credencial.test.ts`) — reprovou no 1º gate e foi tratada:** `scripts/monde/fonte-base.mjs` lê a
chave de serviço. Declarado em `PONTOS_DECLARADOS` com motivo (ato administrativo do Yan; `monde_sb_fonte_definir` só
para `service_role`; o script só usa a chave nas 3 RPCs da chave de fonte) e registrado no ADR-0188.

### Registros de gates por missão (das mensagens de commit)
- M4a: `tsc`, `lint` e 421 testes de `src/lib/monde` + `schema-baseline` verdes. M4b: 416 testes. M5: 472 testes da área
  (depois 3.252 asserções no `npm test`; build ok; 6 arquivos de oráculo falham por fixture xlsx ausente na worktree,
  pré-existente e de ambiente). M6b/M6c: unit 528/528, `tsc` e `lint` ok; `rpc-contrato` + `schema-baseline` +
  `credencial-ingestor` 271/271 depois da 0325.

## 7. Parecer da revisão

Só estão listadas as rodadas que as fontes (briefing, WORKING-CONTEXT e mensagens de commit) registram.

### `revisor-db` — 0319 (aprovada com ressalvas, sem CRÍTICO/ALTO)
Os cinco MÉDIOs foram corrigidos **antes** de aplicar: **M-1** teto de espera nos locks (TRUNCATE 5 s ⇒ `pulado`/
`tabela_em_uso`; conferência espera 30 s ⇒ `55P03`); **M-2** categoria ausente de `monde.categoria` não some (LEFT JOIN,
contada em `avisos`); **M-3** foto diária de CR guarda `sem_detalhe` e é refeita enquanto houver; **M-4** avisos
`abertas_sem_detalhe` e `aberto_sem_valor_final`; **M-5** `_gravar` serializada (lock 4017091).
Registrados, sem correção: **B-1** a regra do rateio-sombra difere da viva (soma × máximo; peso por |valor| entre contas)
— a conferência de centro mede o efeito; **B-3** o CHECK de `sb_fonte` aceita só `upload|api` (a validação de "pode ligar"
é da RPC da M6); **B-4** a conferência não classifica (o TS classifica, fail-closed); **B-5** retenção de `sb_cr_foto`,
`sb_regeneracao` e `sb_conferencia` (§9); **B-6** passos leem retratos de instantes diferentes (cosmético).

### `revisor-db` — 0320 (aprovada com ressalvas)
O MÉDIO (aplicar fora do tick) foi atendido; o BAIXO do header foi corrigido.

### `revisor` — tick de contas / M4a (aprovado com ressalvas)
Dois MÉDIOs (lote recusado repetindo a cada tick sem tentativa) corrigidos com teste.

### `revisor-db` — 0321 (APROVADA)
Aprovada sem ressalvas registradas nas fontes (ensaio revertido 9/9).

### `revisor-db` — 0322 (aprovada com ressalvas, sem CRÍTICO/ALTO)
Corrigido antes de aplicar: `direto_fornecedor` em `abs()` (o robô não tem valor negativo — 0 em 43.867 linhas; a direção
é o tipo), flag `sob` sem NULL, nota do DOWN (`sb_venda_operacao` guarda leitura da API) e aviso novo `contas_sem_detalhe`.
Requisitos levados à M5/M6: a conferência/promoção reprova se a regeneração "encolher"; o cron da Operação não pode
coincidir com o da `monde_sb_regenerar` (mesmo lock) nem cair em minuto múltiplo de 15.

### `revisor` — tick de vendas ausentes e carga D9 / M4b+M4c
- **ALTO (corrigido):** na carga D9 (`contas-anterior`), falha de detalhe sumia; agora a página com falha **não avança o
  estado** e devolve erro (fail-closed); estado inválido vira erro em vez de recomeçar de 10/2022 calado.
- **MÉDIOs (corrigidos):** o passo de vendas ausentes lê também a chave antiga `operation_id` (como o SQL) e grava o nome
  da operação ANTES da venda (nome que falha deixa a venda na fila, com tentativa).

### `revisor-db` — 0323, 2 rodadas
- **1ª rodada:** ALTO — o `statement_timeout` no comando do cron (provado em produção: PG 17.6, `cron.use_background_workers
  = off`). Correções pedidas pela revisão e pelo ensaio: casar operação por id, `provisoria` por número com venda pendente,
  teto POR GRÃO, contador zera na resolução, só a tentativa conta para a 3ª execução (`prova_tentada`), `nao_classificada`
  não rebaixa um `real`, `reais_sem_prova` no retorno, DOWN na ordem certa.
- **2ª rodada (contexto limpo):** aprovada com ressalvas, sem CRÍTICO/ALTO. MÉDIOs fechados: `valor` nulo cai em
  `valor_final` (`COALESCE`); linha do upload sem `operacao_id` só contada (`upload_sem_operacao_id`).

### `revisor` — TS da M5, 2 rodadas
- **1ª rodada:** ALTO — reprova que falha não vira `real`; `t_upload` mudou no meio ⇒ base `pulado`; prazo da Fase B
  limitado ao `maxDuration`; falha por base; o aviso `linhas_venda_sem_operacao` sai do "encolheu".
- **2ª rodada:** aprovado com ressalvas. ALTO — `prova_tentada` só com resposta LEGÍVEL (senão `real` falso e mudo).
  MÉDIOs: exceção ao aplicar o alarme depois do `gravar` vai ao pendente; `t_upload` do conferir da Operação amarrado ao da
  prova; pendente `abrir` com mais de 26 h é descartado.
- **MÉDIO/BAIXO registrados sem correção (§9):** `promovidas` conta repetição de chave no lote; a foto de CR das 00:13 SP
  não é refeita no mesmo dia; nas bases da 0319 o `monde_sb_conferir` não devolve `t_upload`; item sem número nunca é
  promovido; a retentativa das 05:13 depois de conferência às 04:05 torna a base devida de novo no dia; espelho lido antes
  do upload com `/logs` limpo conta como tentativa (mesma regra da v6.6.2); `monde_sb_conferir_operacao` leva 7–11 s frio
  (`monde.conta`/`conta_item` sem índice em `venda_id`; cabe no `maxDuration`); o ensaio consumiu ids de `sb_conferencia`
  (sequência não volta no ROLLBACK).

### 0324 (M6a)
As fontes registram ensaio revertido 2× (35/35) e prova por hash, mas **não citam rodada de revisor-db nem de revisor
específica da 0324**.

### `revisor-db` — 0325, 2 rodadas (aprovada com ressalvas)
- **C1 (corrigido):** pg_safeupdate no `authenticator` — `DELETE` sem `WHERE` quebra via PostgREST; o corpo usa
  `DELETE ... WHERE true`.
- **A1 (corrigido):** lock 4017001 na dimensão de Weddings. **A2 (corrigido):** `LOCK ... NOWAIT` das cruas antes do lock
  4017050.
- **MÉDIOs/BAIXOs corrigidos:** M1, M2, M3, M4, M7, M8, B2; `ANALYZE` das cópias; `GRANT` de `fonte_bases` ao verificador.
- **Registrado sem correção (M7 do revisor-db):** `pode_ligar('lancamentos-aberto')` também exige a sombra `fluxo` (mais
  estrito que o §12.4 do briefing).

### `revisor` — M6c (carimbo) (APROVADO)
BAIXOs corrigidos. Com toda chave em `upload` o render é idêntico ao de hoje (teste), e falha de leitura de `fonte_bases`
cai em `upload`.

### Revisão de fechamento
Ver a seção 6, "Revisão de fechamento".

## 8. Advisor

O orquestrador **não consultou** o advisor nesta versão. As linhas `Advisor:` dos retornos dos subagentes das sessões
anteriores **não foram preservadas** (a sessão foi compactada), então o quadro por agente (consultas e quantas mudaram o
rumo) **não pode ser reconstruído** e não é inventado aqui. Custo: pendência do Yan (`/usage` é comando humano e não separa
por agente).

## 9. Divergências briefing × repo e decisões técnicas que o desenho mudou

1. **Função e escopo da regeneração:** a função é `public.regenerar_fluxo_caixa()` (não `financeiro.`), roda dentro das
   promoções sob o lock 4017050 e escreve nas dimensões; a sombra **não copia o corpo** (lê as dimensões, grava em tabela
   própria, lock próprio 4017090).
2. **Numeração de migrations:** o espelho é a 0313–0318 (a 0312 é da v6.6.0); a sombra começa na **0319**.
3. **Conferências em tabelas próprias**, em vez de ampliar o CHECK de `base` (seria destrutivo): nenhum patch destrutivo
   nesta versão.
4. **Operação em migration própria (0322)**, depois de fixar a regra; as outras quatro bases ficaram na 0319 (ordem do
   roteiro: Operação é a última a trocar).
5. **Releitura das vendas antigas (§2 do briefing) superada:** a chave antiga `operation_id` casa 3.347 de 3.347.
6. **Cadência (D4):** a proposta era recalcular a cada tick; o ciclo quente mediu 46–54 s contra o teto de 30 s da D4, e a
   cadência ficou **horária** (`14 * * * *`). O §12.2 do briefing ainda descreve minutos 14, 29, 44 e 59; vale o que está
   no banco e nas mensagens de commit.
7. **Regeneração por `pg_cron` direto no banco**, não por rota (~75–100 s não cabem no gateway); os dois jobs diários da
   0323 ficaram inativos com a 0324.
8. **Regra de valor da Operação:** conta avulsa/fatura pelo valor original e conta de venda pelo final (`valor_robo`),
   medida; a hipótese "venda pelo produto da venda" caiu (0 casos).
9. **Venda sem operação não entra** na base de Operação (46,8 mil linhas / R$ 114,8 mi de vendas comuns).
10. **Conta bancária da Movimentação = a do movimento**, lida do detalhe em fila (~61,7 mil movimentos, ~6 dias);
    até lá a linha sai `provisoria`.
11. **Carimbo:** o §12.2 dizia que o "Caixa" da Geral segue a Movimentação; a implementação mostra o espelho mais antigo
    entre Movimentação e Em aberto (registrado como pergunta de produto, §10).
12. **Fixtures xlsx ausentes na worktree** derrubam 6 arquivos de oráculo no `npm test` (pré-existente, ambiente).

## 10. 🔴 Pendências do Yan

1. 🔴 **Painel do Supabase (Reports → Disk IO):** conferir o I/O de 11/12 entre 19:30 e 21:50 UTC (confirma a causa
   provável do incidente).
2. 🔴 **D4 — cadência e custo antes de ligar qualquer base em `api`:** com 5 bases, ~290 s e ~290 MB de WAL por hora;
   medir uma base por vez, em ensaio curto à noite, contra o orçamento de I/O do plano.
3. 🔴 **D12:** quais operações a base de Operação deve conter. O robô copia 229 desde 2024; a API mostra ~190 a mais
   (Weddings, Lazer, Corporativo). Enquanto aberta, `monde_sb_pode_ligar('operacao')` reprova.
4. 🔴 **Escopo da D11 e pedido ao Monde:** a sombra põe em "Sem operação" TODAS as comissões (679 contas, R$ 2,81 mi desde
   2024); as que o robô cita são 274 (R$ 0,89 mi) e a API não separa as duas. O pedido ao Monde (a venda em cada comissão da
   conta) é do Yan.
5. 🔴 **Retenção** de `sb_cr_foto` (~12 mil linhas/dia; depende da retenção da foto de Contas a receber, pendente desde
   a v6.5.0) e de `monde.sb_promocao`. Poda por `DELETE` é destrutiva.
6. 🔴 **Primeiro upload real de Movimentação, Em aberto ou Operação depois de 14/12 09:21 UTC:** conferir `ok` no Log de
   Ingestão. É a prova do corpo novo de `regenerar_fluxo_caixa` sob pg_safeupdate via PostgREST. Se falhar com "DELETE
   requires a WHERE clause", a causa é a 0325 (DOWN em `supabase/patches/0325-rollback-corpos-vivos.sql`).
7. 🔴 **O critério D2 só começa a contar no merge** (o passo diário que classifica e grava só roda depois do deploy);
   ligar qualquer base é ato do Yan, depois das 2 semanas, por `scripts/monde/fonte-base.mjs`.
8. 🔴 **Merge do PR #323** (nunca pelo agente; deploy automático). Depois: `/pos-merge`.
9. **Decisões de produto registradas para o Yan:** régua de atraso no modo `api`; formatos mistos de carimbo; "Caixa" da
   Geral = espelho mais antigo entre Movimentação e Em aberto; o carimbo mostra `espelho_ate`; `anos_com_centro` em `api`.
10. **Custo do advisor (`/usage`)**, como na v6.6.2.

## 11. Fora desta versão (registros técnicos)

- **Ligar qualquer chave** (Fase B) — ato do Yan, fora de versão, depois do critério D2. Demonstrativo (etapa 4), Pessoas
  (etapa 5) e desligar uploads (v7.0.0) seguem a série.
- **Alarmes não construídos:** `contas_novas` e "pulado" persistente (hoje só no log).
- **Risco 55P03:** upload de Movimentação/Em aberto/Operação durante uma promoção horária pode cair em `55P03` (só com
  base em `api`); refazer o upload.
- **Saída de emergência da M2:** a 0325 tira a saída de emergência de Contas a receber e Centro de custo com crua vazia.
- **`sb_upload_linhas` lê a crua com espera** (leitura bloqueante).
- **Sincronia das fotos de Contas a receber:** podem ficar fora de sincronia com promoção `encolheu`/`pulado`.
- **M7 mais estrita que o §12.4:** `pode_ligar('lancamentos-aberto')` também exige a sombra `fluxo`.
- **`gen types` da CLI fixada 2.122.1** reformata ~150 linhas do `database.ts`; as 3 RPCs novas foram escritas no formato do
  arquivo.
- **Skill `banco-e-rpc` §6:** atualizar com o teto de tamanho do ensaio revertido (o orquestrador faz).
- Índice em `venda_id` de `monde.conta`/`conta_item` (melhora a conferência da Operação, 7–11 s frio).
- Comissões: a 0322 não repartiu por aproximação; fica em "Sem operação" até o Monde expor a venda.

## 12. Arquivos

`git diff --name-status origin/main...HEAD` (mais os dois documentos deste fechamento e os arquivos de fechamento
`CHANGELOG.md`, `src/data/changelog-diretoria.ts` e `package.json`):

- **Modificados (M):** `docs/WORKING-CONTEXT.md`;
  `src/app/admin/ingestao/upload/actions.ts`, `src/app/admin/ingestao/upload/page.tsx`,
  `src/app/api/monde/ingest/route.ts`, `src/app/financeiro/dre/page.tsx`, `src/app/financeiro/fluxo-caixa/page.tsx`,
  `src/app/financeiro/geral/page.tsx`, `src/app/marketing/despesas/page.tsx`, `src/components/admin/ingestao/tipos.ts`,
  `src/components/financeiro/geral/cabecalho-geral.tsx`, `src/components/financeiro/geral/geral-content.tsx`,
  `src/components/marketing/gastos/cabecalho-gastos.tsx`, `src/components/marketing/gastos/gastos-content.tsx`,
  `src/components/metas/ultima-atualizacao.tsx`, `src/components/performance/weddings-content.tsx`,
  `src/lib/email/template.ts`, `src/lib/financeiro-geral/carimbos.ts`, `src/lib/ingestao/alarme.ts`,
  `src/lib/monde/client.ts`, `src/lib/monde/client.test.ts`, `src/lib/monde/contas/carga.ts`,
  `src/lib/monde/contas/carga.test.ts`, `src/lib/monde/contas/conferencia.ts`, `src/lib/monde/contas/transform.ts`,
  `src/lib/monde/contas/transform.test.ts`, `src/lib/rpc-contrato.test.ts`, `src/types/database.ts`,
  `supabase/baseline/schema-v6.json`.
- **Adicionados (A):** `docs/briefings/briefing-v6-6-3-fonte-api-bases-financeiras.md`; `scripts/monde/fonte-base.mjs`;
  `src/lib/financeiro-geral/carimbos-fonte.test.ts`; `src/lib/ingestao/fonte-bases-rpc.ts`;
  `src/lib/ingestao/fonte-bases-servidor.ts`; `src/lib/ingestao/fonte-bases-servidor.test.ts`;
  `src/lib/ingestao/fonte-bases.ts`; `src/lib/ingestao/fonte-bases.test.ts`;
  `src/lib/monde/contas/conferencia-sombra.ts`; `src/lib/monde/contas/conferencia-sombra.test.ts`; as 7 migrations
  `supabase/migrations/0319…0325`; `supabase/patches/0325-rollback-corpos-vivos.sql`.
- **Do fechamento:** `docs/adr/0188-sombra-bases-financeiras-chave-fonte.md`,
  `docs/briefings/WT_Finance_Out_Briefing_v6-6-3_Fonte_API_Bases_Financeiras.md`, `CHANGELOG.md`,
  `src/data/changelog-diretoria.ts`, `package.json`.
