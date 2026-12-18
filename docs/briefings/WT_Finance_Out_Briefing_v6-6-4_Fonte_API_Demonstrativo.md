# Out-briefing — v6.6.4 · Fonte API, etapa 4: Demonstrativo remontado

**PATCH** da série "Fonte API".
- **PR:** #328 (draft).
- **Branch:** `feat/v6-6-4-fonte-api-demonstrativo`, base `main` (a v6.6.3 mergeou em 16/12, PR #323; o briefing veio no PR #327).
- **Briefing:** `docs/briefings/briefing-v6-6-4-fonte-api-demonstrativo.md` (APROVADO 17/12).
- **Spec:** `docs/specs/v6-6-4-m4-m6-desenho.md`.
- **Migrations:** **0326 a 0330**, todas aditivas e **APLICADAS** em 17/12 (backup-gate verde nas três rodadas).
- **ADR:** **0189**.
- **Numeração:** banco na **0330**, livre **0331**; ADR livre **0190**.

## 1. Origem

Quarta etapa da série "Fonte API" (decidida pelo Yan em 03/12). O Demonstrativo por competência, que alimenta a DRE por competência e a proporção da receita em Marketing, passa a poder vir da API do Monde em vez do upload. É Rota A: estudo de 24/11 (`docs/investigacoes/2026-11-24-demonstrativo-via-api-monde.md`), briefing aprovado em 17/12 com as decisões D1–D9 (§4-bis).

Decisões do Yan que mandaram no escopo:
- **D1:** toda a Fase A com a chave **desligada** (`upload`), mais a correção da regra `itens` da sombra de Operação (decisão de 16/12). Nenhuma tela muda. Ligar é ato do Yan, fora desta versão.
- **D2:** critério para ligar = 2 semanas sem divergência real nova + meses fechados ao centavo. A lista nominal não conta. Sem tolerância em R$.
- **D3:** 2024–2025 também pela API. **Leitura confirmada pelo Yan em 17/12:** as diferenças desses anos entram na lista nominal com o valor medido, mesmo sem causa; de 2026 em diante, só com causa.
- **D4:** carimbo com o texto de hoje. **D5:** par novo vai para bandeja + e-mail. **D6:** "ano fechado alterado" apurado 1×/dia. **D8:** sem filtro de empresa. **D9:** renumeração aceita.
- **D7:** leituras horárias. **Resposta de 17/12:** reembolsos com a passada **dividida pelos ticks** (cursor guardado), sem cron próprio.

## 2. Entregue

| Missão | Commits | O quê |
|---|---|---|
| Abertura | `2ebc4f14` | Validação briefing × repo (§9) e plano aprovado |
| M2 | `ea38dc98`, `c849bbe4` | Sondagem só `GET` (`docs/investigacoes/2026-12-17-v6-6-4-m2-sondagem-demonstrativo.md`); respostas D7/D3 |
| M3 | `9984f829`, `d3db8ebb` | **0326**: regra `itens` da sombra de Operação |
| M4 | `aa4b24bd`, `05c1b872`, `3af02510` | Spec e **0327**: sombra de três blocos, espelhos próprios, conferência, promoção, costuras da chave |
| M5 | `ae36e7e3` | Leituras (vendas com cancelados + `/refunds` com cursor) como passo do tick **vendas-produto** |
| M6 | `f08d1afe`, `734fb7db`, `bb5570cd` | **0328** (visão de fonte + 5 leitores) e TS (conferência diária, bandeja/e-mail, 6ª base) |
| Revisão | `f35207ed`, `33b81a3a` | Achados do `revisor` no TS |
| M7 | `c5def8c3`, `17bebe3d`, `6c8ec8c1`, `72f0aecf` | Carga real, reembolso sem emissão, **0329** (corte no dia) e **0330** (lista nominal D3) |
| Fechamento | `06ed21f3`, `9819acef` + este | ADR-0189, versão 6.6.4, CHANGELOGs, out-briefing, WORKING-CONTEXT |

**Execução técnica da D7 (o Yan precisa saber):** o texto da opção falava em dividir a passada "pelos ticks de contas".
- O passo roda no tick **vendas-produto** (minutos 7/22/37/52), que hoje usa 5–35 s de 230.
- O tick de contas está no teto (mediana 215 s) até a fila da sombra drenar (~22/12).
- Assim a passada é horária desde já, com a mesma decisão: dividida em ticks, sem cron próprio.
- O passo tem cliente próprio, com prazo em ~110 s do início do tick (cabe nos 120 s do `pg_net`) e ritmo da API compartilhado.
- Detalhe na spec §1.3.

## 3. Banco

Todas aditivas, aplicadas pelo `npm run db:migrate -- --aditiva` (backup-gate verde). A cada uma: baseline regenerado com o diff restrito aos objetos da migration, e `schema-baseline` 16/16.

- **0326** (14:51 UTC): `monde_sb_regenerar_operacao`, só o valor do ramo `itens`.
  - Conferida no ciclo das 15:14: exatamente os 14 pares mudaram (2 entraram na sombra: 38.242 → 38.244 linhas) e as outras 5 regras ficaram idênticas.
  - Conta 144291: 66.275,22 → 10.268,10.
  - DOWN: `supabase/patches/0326-rollback-corpo-vivo.sql`.
- **0327** (15:42 UTC): sombra `monde.sb_demonstrativo` e tabelas de apoio (regras, grupos, espelhos `dem_venda_produto`/`dem_reembolso`, pendências com semente de 1.082 dias, `api_demonstrativo`, lista nominal, soma por ano).
  - 9 RPCs `service_role`, 3 funções internas sem EXECUTE, gatilho de espelho das pendências da v6.6.0 e cron `monde-sb-demonstrativo` (minuto 44).
  - Costuras em `monde_sb_fonte_definir`, `monde_sb_pode_ligar` (agora **falha fechada** para todas as bases), `fonte_bases` e `monde_sb_conferencia_gravar`.
  - Ensaio revertido: categorias 3.088/3.130 chaves ao centavo.
  - Pós-push: catálogo, 17 sondas REST (5 negativas), `pode_ligar` das 5 bases antigas idêntico antes × depois.
  - DOWN: `supabase/patches/0327-down-sombra-demonstrativo.sql` (destrutivo, só humano).
- **0328** (15:47 UTC): `monde.vw_fonte_demonstrativo` (`UNION ALL` com filtro pela chave), `financeiro.vw_dre_competencia` e 4 leitores repontados (`get_dre_competencia_mensal`, `get_marketing_proporcao_receita`, `dre_comp_estrutura`, `provisionar_dre_comp_par__nucleo`).
  - Ensaio revertido: 8/8 saídas de conteúdo igual. A `dre_comp_estrutura` só reordenou as chaves do `json_object_agg`.
  - EXPLAIN: ramo da API *never executed*, 77 ms.
  - DOWN: `supabase/patches/0328-down-visao-fonte-demonstrativo.sql`, com guarda (recusa com a chave fora de `upload`). Aplicar antes do DOWN da 0327.
- **0329** (19:18 UTC): o mês corrente corta no dia (ver §5). Os corpos vêm do catálogo vivo, mais as linhas marcadas `0329` e os COMMENTs.
  - Logo após o push, regeneração pelo REST (revisor-db M-1).
  - DOWN: `supabase/patches/0329-rollback-corpos-vivos.sql`.
- **0330** (19:18 UTC): semente da lista nominal, 34 linhas, Σ −18.174,99, origem `d3_2024_2025`. Só nomes de linha do Demonstrativo e valores.
- Tipos: `src/types/database.ts` ganhou as 9 RPCs novas (só as entradas novas; o CLI 2.x gera outro formato). 0329 e 0330 não mudam assinatura.
- **Nenhuma migration destrutiva** nesta versão nem pendente em `supabase/migrations/`.

## 4. Sondagem (M2, só `GET`)

- **Bloco da venda:** precisa dos produtos **cancelados**. Só ativos dá 2/9 linhas; com cancelados, 27/27 ao centavo (set–nov/2026). O transform da v6.6.0 recusa venda cancelada, então foi preciso espelho próprio (ampliar o CHECK de `situacao` seria destrutivo).
- **Reembolsos:** 111/111 (01/2024–12/2026), cliente e fornecedor separados pelo sinal, mês pela emissão. `/refunds` não tem filtro incremental: 208 páginas por passada.
- **Categorias:** 3.052/3.134 com a regra congelada do estudo. Mais **6 regras por tipo de conta**, validadas fora da amostra: 2024–25 de 61 para 30 resíduos, 2026 de 21 para 12. O grupo sai de (descrição, natureza), porque Welcome Labs são duas categorias homônimas.
- **Custo:** a trava da API ficou ocupada, na mediana, 1.068 s por hora (máximo 1.598). Não havia janela contínua para uma passada inteira de reembolsos, o que levou à D7.

## 5. Medição real (M7)

**Carga local com o código real da M5.**
- **Como rodou:** com `tsx`, a trava `monde_ingest_claim` e só em janela de pelo menos 95 s antes do próximo cron que usa a API. O executor ficou fora do repo.
- **Vendas:** pendências zeradas, 40.713 produtos.
- **Reembolsos:** a passada **travou** na página 3 num item com `issue_date: null`. Na sondagem, 89 de 10.388 vêm assim (88 de cliente).
  - O Demonstrativo não os conta: excluí-los dá 107/108 mês × linha contra o upload; pelo vencimento, 92/108.
  - Corrigido em `c5def8c3` + `33b81a3a`: o item fica fora e é contado em `sem_emissao`.
  - Depois disso, a passada fechou às 19:02 UTC: 10.298 itens vistos, 0 removidos, situação ok.
  - Em produção, o defeito teria travado a passada e aberto `parada:demonstrativo` em 28 h. Falha alta, não silenciosa.

**Primeira medição (regeneração completa, upload das 18:53 UTC):** 79 reais, 38 deles em **dez/2026**. Nas 8 maiores linhas, a diferença é exatamente o valor das contas com **emissão futura**:

| Linha | Diferença (R$) |
|---|---|
| Salário | 68.894,35 |
| Prestadores PJ (RH) | 71.166,66 |
| DAS | 28.923,75 |
| Distribuição | 30.000 |
| Pró-Labore | 17.363 |
| VR | 15.320 |
| Anúncios | 12.610,24 |
| Desconto INSS | 10.962,28 |

O upload é exportado com emissão até o **dia** da exportação:
- **Corte em 17/12:** 56/58 linhas iguais em dez/2026.
- **Corte em 16/12:** 50/58.

Daí a **0329**: a sombra corta no dia, e o intervalo entre o dia da exportação e o da regeneração vira trânsito. Sem ela, o alarme abriria todo dia e a D2 nunca fecharia.

**Depois da 0329 + 0330** (conferência real em produção, 19:18 UTC; igual ao ensaio revertido):

| Recorte | Real | Em trânsito | Lista nominal |
|---|---|---|---|
| 2024–2025 | 0 | 0 | 34 |
| 2026, meses fechados | **6** | 2 (Desconto de mai e jul: dias de venda pendentes) | 0 |
| dez/2026 (mês em curso) | 0 | 2 | 0 |

**Os 6 reais de 2026, sem causa** (Σ|dif| ≈ R$ 2 mil):

| Mês | Linha | Upload → sombra | Observação |
|---|---|---|---|
| set | Acréscimos Cobrados | 1.241,58 → 2.353,81 (+1.112,23) | A diferença é a soma exata de 2 faturas de cliente de natureza débito (as 4 de crédito somam o upload). A regra "débito fica fora" **não** se sustenta: aparece em 18 meses e nos outros bate. |
| mar | Reembolso / Carta de Crédito | 0 → −857,00 | Uma conta `sale_payment` (liquidada em 03/11) sem regra que a exclua. |
| abr | Acréscimos Cobrados | 0 → 26,32 | Uma fatura de cliente de natureza débito. |
| set | Prejuízos | −36.248,28 → −36.246,28 (+2,00) | — |
| jun | Desconto (venda) | −1.094.286,40 → −1.094.287,98 (−1,58) | — |
| mar | Diferença Apuração de Baixas C | 1,26 → 1,27 (+0,01) | — |

Pela D3, os 6 **não** entram na lista nominal. O alarme `divergencia:demonstrativo` vai abrir na 1ª conferência depois do deploy e ficar aberto, e a D2 não fecha enquanto o Yan não decidir cada um (ver §10).

## 6. Gates, conferência visual e revisão

### Gates (fechamento)
- `npx tsc --noEmit` ✓ · `npm run lint` ✓ (sem warnings novos) · testes do Demonstrativo 58/58.
- `npm run build` ✓ (19:27 UTC, depois do último TS).
- **`npm test` final (17/12, 19:35 UTC, depois do último TS):** **3.451 verdes**, 6 pulados, **1 arquivo vermelho**,
  `oraculo-demonstrativo.test.ts` (ENOENT: a fixture `demonstrativo-cru.xlsx` está perdida desde a v6.0.0; já existia).
  `rpc-contrato` inteiro verde.
- **Rodadas anteriores do dia (instáveis sob carga):** a das 18:55 e a das 19:29 tiveram **57014** (statement timeout de 8 s
  do role). As RPCs foram `get_marketing_gastos_resumo` (bloco de Marketing, 12 testes, derrubados pelo `beforeAll`) e
  `get_geral_prejuizos`, mais 2 do Rendimento do float e 1 do `schema-baseline`.
  - Essas RPCs leem `fato_fluxo` e `raw.lancamentos_movimentacao`, que nenhuma migration desta versão toca (o baseline
    mostra só os hashes dos objetos da versão).
  - Isolados, passaram 33/33 (duas vezes) e 16/16, e a rodada final passou inteira.
  - O mesmo já estava registrado na v6.6.2 (2 de 4 rodadas).
- `schema-baseline` 16/16 (banco = baseline em 0330).

### Conferência visual
**N/A.** Nenhum componente ou página mudou (só rota de ingestão, bibliotecas, e-mail, tipos e changelog). Com a chave em `upload`, o render é idêntico.

## 7. Parecer da revisão

### `revisor-db` — 0327 (aprovada com ressalvas, sem CRÍTICO/ALTO)
Corrigidos antes do push:
- **M-1:** a pendência `inicial` fica marcada até ser lida.
- **M-2/B-1:** `completa` passa a exigir pendência ≤ 12 h e projeção `sb_conta` ≤ 3 h.
- **M-3:** a conferência só olha a janela da sombra.
- **B-3:** guarda no DOWN da 0328.
- **B-4:** `fechar_passada` exige páginas.
- **B-7:** CTEs `MATERIALIZED`.
- **B-8:** tipos de reembolso fixos.

Registrados:
- **B-2:** `substituir` aceita `[]` sobre intervalo populado, mesma semântica da v6.6.0. O TS protege.
- **B-5:** o contador de passada vive no TS. Perder o controle dá "encolheu" perpétuo (fail-closed).
- **B-6:** erro no ciclo não deixa linha no log, só `cron.job_run_details` e o alarme de parada (28 h).
- **B-9:** a chave da conferência leva grupo|descrição (nome de categoria, não de pessoa).
- **B-10:** funções novas sem `exigir_acesso` inline, padrão v6.6.x, só GRANT `service_role`.

### `revisor-db` — 0328 (APROVADA)

### `revisor` — TS das M5/M6 (aprovado com ressalvas)
Corrigidos em `f35207ed`:
- **M1:** o prazo do passo limita também as repetições (cliente próprio, ritmo compartilhado).
- **M2:** erro da conferência do Demonstrativo vira status `erro` no tick.
- **M3:** reembolso repetido deduplicado, vale o último.
- **M4:** erro de conteúdo numa faixa pula a faixa e não derruba o passo nem os reembolsos.
- **M5:** monetário presente e inválido = erro; comissão nula em produto ativo = erro.
- **B1:** `pulado` da conferência tratado.

Registrados:
- **B2:** a D6 regrava a foto antes de o alarme confirmar. Falha de banco nesse instante perde o alarme.
- **B3:** faixa maior que o orçamento do tick nunca avança. Improvável, com ~30 páginas por mês.
- **B4:** passada que encolheu avança o número.
- **B5:** o corpo do e-mail diz "a carga do Demonstrativo trouxe". Cosmético.
- **B6:** `toNum` BR/US em string de 3 casas. A API manda número JSON.

### `revisor-db` — 0329 (aprovada com ressalvas) e 0330 (APROVADA); patch de volta APROVADO
- **M-1:** até o cron, a sombra guardada é a antiga. Virou passo de aplicação e foi feito: regeneração pelo REST logo após o push.
- **M-2:** as 2 linhas que sobravam no corte simples. Respondido pelo ensaio com a conferência nova: dez/2026 0 real. Header corrigido.
- **B-5:** COMMENT desatualizado. Reescrito na própria 0329.
- **B-3 (registrado):** `v_dia_up` é o dia da carga − 30 min, não o da exportação. Exportação às 23:50 com carga após meia-noite dá falso real por um dia. Raro; o upload não guarda a hora da exportação.
- **B-4 (registrado):** upload parado há dias alarga o intervalo de trânsito e pode esconder divergência das datas recentes. O carimbo `ultima_completa_em` e o alarme de upload atrasado cobrem.

### `revisor` — `c5def8c3`, reembolso sem emissão (aprovado com ressalvas)
Todos corrigidos em `33b81a3a`:
- **MÉDIO:** `issue_date` vazia ou só espaços travaria de novo. Agora conta como ausente (+ teste).
- **BAIXO:** a emissão é olhada antes de tipo e valor.
- **BAIXO:** id repetido com a última ocorrência sem emissão tira a anterior.

Registrado: não há limiar de alarme se `sem_emissao` explodir.

### Auto-auditoria do orquestrador (depois das correções)
- **Briefing × realidade:** as decisões D1–D9 foram cumpridas como respondidas, com a D7 executada no tick vendas-produto (§2).
- **Erros do próprio briefing:** o excesso da regra `itens` é R$ 53.946,46 medido, não R$ 59.354,96 (§9). O "mês parcial pela regra de hoje" só fecha com o corte no dia da 0329.
- **Código das correções:** relido depois de cada rodada de revisão (diff de `33b81a3a`; a 0329 contra o catálogo vivo).

## 8. Advisor

- **Orquestrador:** não consultou o advisor nesta versão.
- **Retornos desta sessão:** `revisor-db` (0329/0330) e `revisor` (`c5def8c3`) disseram "Advisor: nenhuma".
- **Retornos das rodadas anteriores:** revisor-db 0327/0328, revisor M5/M6, implementador e exploradores. Não foram preservados, porque a sessão foi compactada. O quadro por agente não é reconstruído aqui.
- **Custo:** pendência do Yan (`/usage` é comando humano e não separa por agente).

## 9. Divergências briefing × repo e decisões técnicas que o desenho mudou

1. **Quatro leitores leem o upload direto**, além de `vw_dre_competencia`. A chave virou uma visão de fonte por baixo (molde `monde.vw_fonte_*` da 0325), com os cinco repontados. `status_demonstrativo_competencia`, `ingestao_soma_por_ano` e a promoção da carga seguem no upload, porque medem o arquivo.
2. **Processo novo no vigia exigiria patch destrutivo** (CHECKs da 0311/0314). As leituras viraram passo de um tick que já existe (D7, §2).
3. **Espelhos próprios** para venda com cancelados e reembolsos, sem tocar na v6.6.0.
4. **`monde.sb_promover_bases` tem o "5" cravado:** o Demonstrativo ganhou promoção própria, sob o lock 4017010 por try-lock, com `DELETE … WHERE`.
5. **`monde_sb_pode_ligar` dava `pode = true` para base sem critério:** agora falha fechada para todas.
6. **Excesso da regra `itens`:** o briefing dizia R$ 59.354,96; o medido nas 5 contas que o robô tem é R$ 53.946,46.
7. **E-mail de par novo:** hoje sai 1 por carga com a contagem somada. Com a chave em `api`, sai 1 por regeneração que achar par novo, na prática uma vez por par.
8. **Mês corrente (0329):** o briefing não dizia que o upload corta no dia da exportação. Sem o corte, a sombra levaria lançamentos de data futura e o mês corrente mudaria ao ligar a chave. Com o corte, ele fica como o de hoje ("regra de hoje" da D4).
9. **Reembolso sem `issue_date`:** fora do espelho (medido, §5).
10. **Fixtures ausentes:** `demonstrativo-cru.xlsx` (vermelho conhecido) e `operacao-lista.csv` (oráculo pulado).

## 10. 🔴 Pendências do Yan

1. 🔴 **Merge do PR.** O deploy liga as leituras no tick de Vendas por produto e a conferência diária no `contas-conferencia`; o critério D2 começa a contar daí. Depois do merge, rodar `/pos-merge`.
2. 🔴 **Os 6 reais de 2026 (tabela do §5).** Para cada um: uma causa (vira regra, ou item da lista nominal com origem `causa`) ou outra decisão. Enquanto ficarem sem causa, o alarme `divergencia:demonstrativo` abre na 1ª conferência pós-deploy e fica aberto (alarme de estado só notifica ao abrir), e `monde_sb_pode_ligar('demonstrativo-competencia')` reprova.
3. 🔴 **Ligar a chave** depois das 2 semanas da D2: conferir com `node scripts/monde/fonte-base.mjs --base demonstrativo-competencia` (só lê) e ligar com `--aplicar --base demonstrativo-competencia --fonte api`. É ato do Yan, fora de versão.
4. **Custo do tick de Vendas por produto:** passa a segurar a trava da API por até ~110 s a cada 15 min (era 5–35 s), porque a passada de reembolsos quase sempre tem trabalho.
5. **`rpc-contrato` com 57014** em `get_marketing_gastos_resumo` e agora `get_geral_prejuizos`, no limite dos 8 s sob carga. Antigo; vale medir no front (500 só pelo front costuma ser o timeout do role).
6. **Raiz atrasada:** `git pull --ff-only` no checkout raiz.
7. **Dependabot:** 32 alertas (eram 26).

## 11. Fora desta versão (registros técnicos)

- Os BAIXOs registrados do §7.
- Com a chave em `api`, os alarmes calculados pelo arquivo (ano fechado) seguem disparando junto do D6 pela API. Desligar os do upload é da v7.0.0.
- **Caso-limite aceito:** venda só com produtos cancelados cuja data de venda muda não marca o dia antigo (a v6.6.0 não tem linha dela). A releitura mensal corrige.
- **Prejuízos e Taxa do Cartão do dia corrente** nascem na liquidação. No mês corrente aparecem como trânsito quando a conta muda depois do corte.

## 12. Arquivos

**Banco:**
- `supabase/migrations/0326_monde_sb_operacao_regra_itens.sql`
- `0327_monde_sombra_demonstrativo.sql`
- `0328_monde_fonte_demonstrativo_leitores.sql`
- `0329_monde_dem_corte_no_dia.sql`
- `0330_monde_dem_lista_nominal_d3.sql`
- `supabase/patches/0326-rollback-corpo-vivo.sql`, `0327-down-sombra-demonstrativo.sql`, `0328-down-visao-fonte-demonstrativo.sql`, `0329-rollback-corpos-vivos.sql`
- `supabase/baseline/schema-v6.json`

**Código:**
- `src/lib/monde/demonstrativo/{transform,carga,conferencia}.ts` (+ testes)
- `src/lib/monde/client.ts` (+ teste)
- `src/app/api/monde/ingest/route.ts`
- `src/lib/monde/contas/conferencia-sombra.ts` (+ teste)
- `src/lib/ingestao/fonte-bases.ts` (+ teste)
- `src/lib/ingestao/alarme.ts`
- `src/lib/email/template.ts`
- `src/types/database.ts`
- `scripts/monde/fonte-base.mjs`

**Docs e versão:**
- `docs/adr/0189-demonstrativo-competencia-pela-api-chave-fonte.md`
- `docs/specs/v6-6-4-m4-m6-desenho.md`
- `docs/investigacoes/2026-12-17-v6-6-4-m2-sondagem-demonstrativo.md`
- `docs/WORKING-CONTEXT.md`
- `CHANGELOG.md`, `src/data/changelog-diretoria.ts`
- `package.json`, `package-lock.json` (6.6.4)

Medições e executores locais fora do repo (`~/projects/relatorios-janus/sonda-v6-6-4/`), sem nome de pessoa no que foi commitado.
