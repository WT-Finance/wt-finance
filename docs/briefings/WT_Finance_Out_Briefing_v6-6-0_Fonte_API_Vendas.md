# Out-briefing — v6.6.0 · Fonte API, etapa 1: Vendas pela API do Monde

**MINOR** · **PR #318** (draft) · Branch `feat/v6-6-0-fonte-api-vendas` · Base `fda75220` (merge do #313, roteiro da série) · Briefing
`docs/briefings/briefing-v6-6-0-fonte-api-vendas.md` · Migration **0310** (aditiva, **APLICADA em 03/12 13:02**) ·
Migration **0311** (destrutiva; nasceu em `supabase/patches/`, movida para `supabase/migrations/` em 03/12 14:27;
**APLICADA pelo Yan em TTY em 03/12**, entre 14:27 e 14:34) · ADR-**0186** · Banco na **0311**, livre **0312**; ADR
livre **0187**.

## 1. Origem

Série "Fonte API", decidida pelo Yan em 03/12 a partir do estudo do PR #313: as bases que hoje chegam por
planilha passam, uma a uma, a ser montadas pela API oficial do Monde, primeiro **em paralelo** e conferidas,
depois trocando a fonte das telas. Esta é a etapa 1 (Vendas por produto). Decisões firmes do briefing §1:
base paralela, conferência diária venda a venda ao centavo com a regra da mesma janela de tempo, nenhuma tela
muda de fonte, incremental do espelho por `updated_since`, `visas` no transform. Rota A; o pedido do Yan na
abertura foi "valide o plano/briefing com o advisor e siga de forma autônoma".

## 2. Entregue

| Missão | Commit | O quê |
|---|---|---|
| M1 | `e79c4cfe` | Briefing |
| M2–M4 | `c747637f` | 0310 (5 tabelas, view, 7 RPCs, 2 crons inativos) + patch 0311 + ADR-0186; cliente (`listarAlteradasDesde`, `relatorioVendasPorProduto`); transform do relatório (raw por allowlist, setor pelo classificador do upload); carga por faixas de dias; conferência + alarme de estado `vendas_api_divergencia` (template, reenvio do vigia, rótulos) |
| M5 + rota | `fe0c28ba` | Incremental do espelho por `updated_since` (`varrerAlteradas`); `visas`; modos `vendas-produto` e `vendas-conferencia` na rota (mesmo lock do espelho; modo desconhecido → 400); 0310 aplicada; baseline e `database.ts` |
| Revisão | `16b4a83b` | Achados MÉDIOS do `revisor` (§6) |
| M6 / fechamento | `69d30f08`, `6fd143af` | Carga inicial real + paridade (§4), gates, CHANGELOGs, bump 6.6.0, este out-briefing, WORKING-CONTEXT |

**Como funciona, em uma linha por peça** (o detalhe é o ADR-0186):
- **Descoberta:** `/sales?updated_since=<checkpoint − 5 min>&status=opened,closed,canceled`, instante gravado ANTES
  da 1ª página, checkpoint só avança com a listagem completa; marca pendente o dia novo de cada venda **e** os dias
  em que ela já tem linha.
- **Leitura:** faixas de dias contíguos dentro de um mês civil, mais recente primeiro, sob orçamento; cada faixa é
  substituída atomicamente (`monde_vp_substituir_intervalo`). Releitura mensal completa no 1º tick de cada mês.
- **Conferência:** `monde_vp_conferir` por número de venda; "em trânsito" se a venda pode ter sido editada depois
  da exportação do upload (`alterada_ate ≥ exportação − 5 min`, onde `alterada_ate` é o LIMITE SUPERIOR do instante
  da edição); o resto é "real" e abre o alarme; resolve só com comparação completa.

## 3. Banco

- **0310** aplicada por `npm run db:migrate -- --aditiva` em 03/12 13:02 (backup-gate **VERDE**: 95/95 tabelas,
  restore-test 3/3 — `fato_venda` 30.847, `dim_operacao_weddings` 238, `rbac_usuarios` 48). Classificador: aditiva.
- **Ensaio em transação revertida** contra produção ANTES de aplicar (`BEGIN` → corpo da 0310 → casos →
  `ROLLBACK`): crons nascem inativos; marcar/pendências; substituir o dia 01/10/2026 com a página real (40 linhas,
  Σ batendo ao centavo com o transform); 4 recusas de payload (linha fora do intervalo, id repetido, chave
  desconhecida, intervalo de um ano); conferência antes e depois de registrar as 4 vendas editadas após a exportação (as 4
  viram "em trânsito"); `monde_vp_status`; `monde_vp_cron_definir(false)`. Resíduo pós-`ROLLBACK`: zero. Único
  artefato do ensaio: dentro de uma transação o `now()` é constante e o JS trunca microssegundos, então a pendência
  do mesmo instante não foi limpa — não acontece fora do ensaio (marcação e leitura em transações diferentes).
- **Pós-aplicação:** `cron.job` com os dois jobs `active=false`; as 7 RPCs executáveis só por `service_role`
  (anon/authenticated recusados).
- **Baseline** regenerado (`ultima_migration` 0310). **`database.ts`:** entraram as 7 RPCs `monde_vp_*` tiradas da
  saída do gerador — o arquivo inteiro NÃO foi regenerado porque o CLI fixado (2.122.1) emite outro formato
  (`Record<PropertyKey, never>`) e o 3.x falha; regenerar tudo traria um diff de formato sem relação com a versão.
  Desvio consciente do item 5 do DoD, registrado aqui.
- **0311 (destrutiva, APLICADA pelo Yan em TTY em 03/12 — nasceu como patch):** alarga os 2 CHECKs fechados do vigia (`ingestao_execucao_processo_valido`,
  `ingestao_expectativa_alvo_valido`) com `monde-vendas-produto` e `monde-vendas-conferencia`, recria
  `ingestao_execucao_abrir` com os 6 processos e cria as 2 expectativas **inativas** (60 min / 30 h). Sem ela o código
  roda igual: `abrirExecucao` devolve `null` (um `console.error` por tick) e o vigia não acompanha os 2 processos.
  **Pré-voo feito em 03/12 (só leitura):** o corpo vivo de `ingestao_execucao_abrir` é **idêntico** ao do patch
  menos os 2 processos novos (comparação byte a byte do `prosrc`; `SECURITY DEFINER`, `search_path=''`, `VOLATILE`
  iguais), e os 2 CHECKs vivos são exatamente os que o patch assume. Até o fechamento, nenhuma migration destrutiva
  ficou em `supabase/migrations/`.
  **Preparada para aplicação em 03/12 14:27 (pedido do Yan):** `git mv` para
  `supabase/migrations/0311_ingestao_processos_vendas_produto.sql` (conteúdo idêntico, numeração conferida em todas
  as branches locais e remotas); `bases-paridade.test.ts` passa a ler a 0311 e agora amarra as QUATRO cópias da lista
  de processos (os 2 CHECKs, o array de `ingestao_execucao_abrir` e `PROCESSOS_AGENDADOS`). O classificador do gate a
  dá como **destrutiva** e `migration list --linked` a mostra como a **única pendente**. **Ensaio contra produção em
  transação revertida — verde:** o corpo vivo conferido de novo; a 0311 rodou em 850 ms com o guard `DO`;
  `ingestao_execucao_abrir` aceitou os 2 processos novos e um antigo e recusou um inventado (`PROCESSO_INVALIDO`); o
  CHECK de execução recusou INSERT direto com processo inválido; o ramo `base` segue recusando `contas-receber` e o
  `ELSE false` segue fechando tipo desconhecido; 2 expectativas inativas (60 min / 30 h); ACL/`SECURITY
  DEFINER`/`search_path` iguais. Depois do `ROLLBACK`, hashes dos 2 CHECKs e da função, ACL e expectativas idênticos
  ao estado anterior. Único rastro: números consumidos da sequência `ingestao.expectativa_id_seq` (buraco
  inofensivo na numeração).
  **Aplicada pelo Yan em TTY (03/12, entre 14:27 e 14:34) e conferida às 14:34:** `migration list --linked` com a
  0311 local = remoto; os 2 CHECKs vivos com os 6 processos (ramo `base` com as mesmas 5 bases, `ELSE false`
  preservado); `ingestao_execucao_abrir` com os 2 nomes novos, ACL só `service_role`, `SECURITY DEFINER`,
  `search_path=''`; 2 expectativas **inativas** (60 min / 30 h); nenhuma execução dos processos novos ainda (crons
  desligados). **Via REST com service_role** o corpo novo executou e recusou um nome inventado (HTTP 400
  `PROCESSO_INVALIDO`, sem gravar — a aceitação dos nomes novos foi provada no ensaio, sem deixar execução órfã em
  produção). Baseline regenerado (`ultima_migration` 0311; diff = só o hash da função e os 2 CHECKs) e teste de
  drift verde.

## 4. Carga inicial e paridade de período longo (M6)

**Carga inicial** — 03/12, 13:07–13:41, pela rota local (`next dev`) contra produção, com as mesmas libs e o mesmo
lock do espelho, em 9 ticks sob orçamento, **sem um erro**: 58 faixas gravadas, a base ficou com **51.044 linhas /
31.039 vendas** (02/01/2023 → 03/12/2026). Cobertura `vp_cobertura_inicio` = 2023-01-01; checkpoint
`vp_updated_since` = 2026-12-03T13:38:32; releitura mensal marcada como feita para 2026-12. Durante a carga a
descoberta já marcou e releu dias alterados (é o regime normal em ação).

**Conferência completa** (03/12 13:49, `monde_vp_conferir` chamada DIRETO via REST — ver abaixo por que não pelo
modo da rota), contra o upload da RPA exportado em **01/12 09:41**:

| Janela | Upload | API | Iguais ao centavo | Em trânsito | **Reais** | Dias pendentes |
|---|---|---|---|---|---|---|
| 02/01/2023 → 01/12/2026 | 30.847 vendas | 30.857 vendas | 30.664 | 211 | **0** | 0 |

**Prova de que as 211 "em trânsito" são edição posterior, e não divergência desculpada por engano:** listei pela
API (só GET) as vendas alteradas desde `2026-12-01T09:36:11` (exportação − 5 min): 654 vendas. As **211 divergentes
estão TODAS nessa lista** — nenhuma sem explicação. Por tipo: 154 só Receitas, 10 Valor e Receitas, 1 só Valor,
28 só na API e 18 só no upload (venda criada, cancelada ou com data/setor trocados depois da exportação — não
abri uma a uma; todas estão na lista de alteradas). A contagem reproduzida por SQL de leitura bate com a da RPC.

**Totais por ano** (mesma janela):

| Ano | Vendas upload × API | Valor Total upload | Δ API − upload | Receitas upload | Δ API − upload |
|---|---|---|---|---|---|
| 2023 | 7.183 × 7.183 | 42.638.905,04 | **0,00** | 5.270.739,74 | **0,00** |
| 2024 | 7.214 × 7.212 | 48.628.114,57 | −9.514,36 | 6.506.515,62 | −7.525,78 |
| 2025 | 9.189 × 9.188 | 59.900.160,27 | −6.599,00 | 8.194.019,34 | −9.922,27 |
| 2026 | 7.261 × 7.274 | 56.057.337,22 | +166.744,57 | 7.638.713,10 | +39.140,50 |

Toda a diferença de 2024–2026 está nas 211 vendas editadas depois da exportação (2023 inteiro bate ao centavo). O
dia 01/10/2026 da sonda repete exato: API 40 linhas / 29 vendas / Σ 147.466,73 / 29.530,81; upload 40 / 29 /
146.895,40 / 31.028,02 (as 4 vendas editadas depois da exportação). **Meta da M6 (0 divergência real, resíduo
explicado venda a venda) atingida.**

**Por que a conferência real NÃO passou pelo modo `vendas-conferencia` da rota:** não há staging — a rota local
escreve em `ingestao.alarme` de produção. Se desse "reais > 0", o incidente de estado (chave fixa) seria aberto,
o e-mail iria para o destino de TESTE do `.env.local` e o incidente ficaria marcado como notificado: quando a
produção apurasse a mesma condição, ninguém de verdade seria avisado. A RPC chamada direto só grava a própria
linha em `monde.vendas_produto_conferencia` (execuções 1 e 2 de 03/12). Lição registrada na skill `banco-e-rpc`.
O caminho do alarme está coberto pelos testes de `conferencia.test.ts` (abrir, não reenviar, envio falho, resolver,
parcial, ilegível) e roda de verdade na 1ª execução do cron depois do deploy.

## 5. Gates

`npm run build` ✓ · `npx tsc --noEmit` ✓ · `npm run lint` ✓ (zero warning) · `npm test`: **2.963 testes passando,
6 pulados**; 2 arquivos do oráculo de ingestão não carregam por **fixture ausente** (pré-existente, nada desta
versão toca: `demonstrativo-cru.xlsx`, B-38; `contas-receber-cru-24.xlsx`). As outras 4 fixtures do oráculo foram
copiadas de `~/projects/arquivo-worktrees-janus/fixtures-ingestao/` e passaram.
⚠️ Na 1ª rodada completa, 13 contratos do `rpc-contrato.test.ts` (Marketing e "Maiores variações" da DRE) caíram em
**57014** (statement timeout) — a suíte rodou junto com a carga inicial e uma conferência de 29 s no mesmo banco.
Com o banco quieto, o arquivo passou inteiro (**250/250**). Contenção, não regressão: nenhuma dessas RPCs é tocada
pela versão. Fica o sinal de que carga pesada concorrente estoura o `statement_timeout` dos roles de leitura.

Casos novos: `vendas-produto/transform.test.ts` (fixture real anonimizada; PII fora do `raw`; guardas de data,
id repetido, commission), `carga.test.ts` (descoberta por cursor com folga, checkpoint só no fim, teto de páginas,
orçamento no meio da descoberta e da faixa, cabeçalho inválido, guardas que abortam a faixa, contagem e somas
gravadas pelo banco conferidas em centavos), `conferencia.test.ts` (decisão do alarme,
allowlist da amostra, e-mail, reenvio pelo vigia), `client.test.ts` (queries novas), `ingest.test.ts`
(`varrerAlteradas`, `porAlteracao`), `transform.test.ts` (`visas`).

## 6. Parecer da revisão

### `revisor-db` (0310 + patch 0311) — APROVADA COM RESSALVAS (antes de aplicar)

Sem CRÍTICO/ALTO. Os 8 pontos pedidos (atomicidade da substituição, `monde_vp_conferir`, faixas, fuso, segurança,
crons, 0311, gate/classificador/sonda) OK. MÉDIOS:
- **M1** header dizia que a releitura mensal marca "o mês"; o código marca toda a cobertura → **header e ADR
  corrigidos** para dizer a verdade (~900 exportações por mês; ciência do Yan no briefing §6). Comportamento mantido:
  é a rede de segurança que o briefing pede.
- **M2** substituição sem teto de largura (`[]` num intervalo enorme apagaria a base) → **teto de 32 dias**
  (`INTERVALO_GRANDE_DEMAIS`) antes de aplicar.
- **M3** chave de coluna opcional renomeada viraria `NULL` em silêncio (o caso grave: `setor_macro` some da view) →
  **chave desconhecida recusada** (`CHAVE_DESCONHECIDA`, citando posição e chave).
- **M4** `venda_numero integer` × `sale_number` sem garantia de ser numérico → **mantido**, com medição: os 4.117
  cabeçalhos do espelho e todas as linhas carregadas são inteiros de até 5 dígitos. Número não inteiro falharia
  FECHADO (erro na faixa/descoberta, com o identificador no log), não em silêncio. Risco residual registrado.
- **M5** `database.ts` e baseline → feitos (ver §3).
BAIXOS B1–B7 (snapshot de `t_upload`, desempate do `DISTINCT ON`, `date_trunc` com fuso, dois relógios, mensagem de
cast, reaplicação inativaria cron ligado, guard da ACL no patch): aceitos como estão — nenhum altera resultado nas
condições reais; B2 e B3 são cosméticos, B6 só vale se alguém reaplicar a 0310 à mão.

### `revisor` (TS + integração TS×SQL) — APROVADO COM RESSALVAS

Sem CRÍTICO/ALTO; os 13 itens do checklist (nada escreve no upload, só GET e chave no servidor, orçamento/429,
falha não apaga base, PII, regra "em trânsito", reconciliação intacta, fuso, setor, contrato TS×SQL, rota, `visas`,
vigia) sem achado. MÉDIOS, **corrigidos em `16b4a83b`**:
- `dias_pendentes` ausente/malformado virava `0` e autorizaria resolver o alarme com comparação incompleta → agora
  torna o retorno ilegível (não abre nem resolve) + teste.
- Linha inválida persistente na listagem de alteradas trava o checkpoint (falha alta — o marcador de atraso do /metas
  acende —, mas sem dizer qual venda) → o aviso cita até 10 linhas recusadas (id/número/data/criação) + teste; o
  ADR-0186 registra que é ação de operador. Na base nova a descoberta já abortava com o identificador no erro.
BAIXOS: comentário do literal do alarme e topo da rota (desatualizado sobre `updated_since`) **corrigidos**. Ficam
registrados, sem mudança:
- dois relógios (app × banco) na limpeza de pendência — o SQL tolera 2 min; atraso só gera releitura;
- toda venda listada é invalidada a cada tick (com a folga de 5 min, uma venda alterada é relida em até 2 ticks);
- acoplamento `ingest.ts` → `vendas-produto/carga.ts` pelos helpers de fuso (mover para `monde/tempo.ts` quando
  a série mexer de novo nesses arquivos);
- `valorSetor` sem guarda de tipo (a sonda mostrou texto; objeto cairia no fallback do classificador);
- `ErroTransitorio` no meio de uma faixa marca a execução como erro (falhar alto é a intenção; um soluço da API
  aparece no vigia);
- `console.error` por tick até a 0311;
- "em trânsito" pode mascarar uma divergência real de venda editada pouco antes da exportação até o próximo upload
  (lado seguro, por desenho do limite superior — declarado no ADR).

### `verificador-visual`

N/A — a versão não tem tela (só 3 rótulos em `components/admin/ingestao/tipos.ts`).

## 7. Advisor

| Quem | Consultas | Mudaram o rumo |
|---|---|---|
| Orquestrador | 1 — **pedida pelo Yan** ("valide o plano/briefing com o advisor") | 1: crons inativos; substituição apaga também os ids do payload; guardas contra parâmetro ignorado em silêncio; conferência só de dias não pendentes; sonda real de 1 página ANTES da M2 |
| `implementador` M2 | 2 (momentos 1 e 3) | 2: 0311 para `patches/`; guardas fail-closed; `bigserial` nos logs; DOWN do patch no fim; 2 afirmações do ADR sem lastro corrigidas |
| `implementador` M3+M4 | 2 (momentos 1 e 3) | 2: alarme de estado (não de evento); classificador de setor do upload; offsets explícitos; achou um `import type { z }` que quebraria o módulo e um recuo de 5 s que impediria limpar pendências |
| `implementador` M5 | 0 | — |
| `revisor`, `revisor-db` | 0 | — |

🔴 Custo: pendência do Yan (`/usage`; não separa por agente).

**Aprendizado (régua de 5 destinos):**
- Skill `banco-e-rpc` — seção nova: alarme de ESTADO disparado da máquina local engole o alarme de produção (sem
  staging; o incidente fica "notificado" pelo destino de teste). Medir chamando a RPC de apuração direto.
- Skill `contrato-rpc-front` §1 — o `database.ts` commitado está no formato do CLI 3.x; o CLI fixado (2.122.1) emite
  outro formato e o 3.5.0 falhou em 03/12: inserir só as entradas das RPCs novas, nunca commitar diff de formato.
- Nada para o core (CLAUDE.md) nem para enforcement mecânico.

**D-12 (skill `banco-e-rpc` × checklist do `revisor-db`):** a seção nova é sobre como RODAR código que alarma, não
convenção de migration/RPC — o checklist do `revisor-db` fica intocado de propósito.

## 8. Divergências briefing × repo (decididas no plano, registradas)

1. "Migration aditiva" não cobre registrar processos novos no vigia (CHECK fechado) → patch **0311 destrutiva**.
2. Ritmo de 0,7 s do briefing × 1,3 s do cliente → mantido 1,3 s e o MESMO lock do espelho (mesma chave/IP).
3. Situação do upload = situação da VENDA (`sale.status`), não do produto.
4. "Cancelada provada no §3.2" não estava lá → coberto pela doc oficial (`status=…,canceled` na descoberta).
5. **Unidade de releitura = o DIA, não o mês**: medido 166 vendas alteradas/dia em 79 dias de 19 meses; por mês
   seriam ~475 exportações/dia contra as "poucas dezenas" que o briefing supôs; por faixa de dias, ~80–90/dia.
6. M5: o `updated_since` substitui só a varredura por criação do incremental; reconciliação diária, cura e revisita
   de 12 h ficam como rede (a cura depende de ver todos os cabeçalhos do trimestre).
7. Crons da 0310 nascem inativos (a 0310 vai antes do deploy; a rota antiga trataria os modos novos como incremental).
8. O briefing §2 cita, para 01/10/2026, Σ Receitas do upload = **31.020,68**; a view viva do upload (exportação de
   01/12 09:41) dá **31.028,02**, com o mesmo Valor Total (146.895,40) e as mesmas 40 linhas / 29 vendas. A origem
   dos R$ 7,34 no número do estudo não foi investigada (o estudo é anterior e de outra leitura). A conferência desta
   versão usa a view viva, e o dia fecha venda a venda: só as 4 vendas editadas depois da exportação divergem.

## 9. 🔴 Pendências do Yan

1. **Credencial do Monde só-leitura, antes do deploy** (briefing §6): a chave atual (`MONDE_V3_API_KEY` na Vercel)
   também GRAVA — é a dos testes de conciliação. Criar uma credencial só de visualizar (inclusive Vendas por Produto,
   "de outros", comissão/receitas e Webhooks), trocar a da Vercel por ela e deixar a que grava só para a
   conciliação. O código só faz GET; a troca separa o rastro no Histórico do Monde e tira o poder de escrita do
   servidor.
2. ✅ **0311 em TTY — FEITO em 03/12** (preparada 14:27, aplicada pelo Yan, conferida e baseline regenerado às
   14:34 — §3).
3. **Mergear** (a 0310 já está aplicada; a rota antiga convive com ela — os crons novos estão desligados).
4. **Depois do deploy, ligar os crons:** `SELECT public.monde_vp_cron_definir(true);` no SQL editor (ou peça à
   sessão). ⚠️ Fazer em até ~2 semanas desta carga: a descoberta parte do checkpoint de hoje e tem teto de 100
   páginas (~5.000 vendas ≈ 15 dias de alterações). Passou disso, cada tick falha alto pelo teto; o conserto é
   recuar o checkpoint (`SELECT public.monde_ingest_control_set('vp_updated_since', '<AAAA-MM-DD>T00:00:00');`
   com a data de ontem) e deixar a releitura mensal cobrir o intervalo.
5. **Ligar as expectativas do vigia** depois da 1ª execução de cada processo em produção (com a 0311 aplicada).
6. **Ciência — Histórico do Monde:** cada página do relatório é uma exportação registrada lá. A carga inicial de
   03/12 gerou cerca de 1,1 mil (piso medido: 1.057), mais 1 página da sonda de 01/10; em regime, ~80–90 por dia, e ~900 na releitura mensal (1º tick de cada mês).
7. **Upload de Vendas parado:** a última carga aplicada pela RPA é de 01/12; o vigia tem aberto "carga esperada não
   chegou" desde 01/12 15:30. A conferência compara contra a última carga aplicada — sem upload novo, ela confere
   contra a de 01/12 (mais divergências "em trânsito", nenhuma falsa "real").
8. **Primeiro incremental do espelho depois do deploy** não tem checkpoint de `updated_since`: olha 7 dias e
   invalida ~2 mil vendas, que a fila de detalhe drena em alguns ticks. Esperado, uma vez só.
9. Fixtures do oráculo de ingestão que seguem faltando (pré-existente): `demonstrativo-cru.xlsx` (B-38) e
   `contas-receber-cru-24.xlsx`.
10. Dependabot: o GitHub reporta 26 alertas na `main` (2 críticos, 3 altos) — fora desta versão; abrir patch de
    segurança.

## 10. Fora desta versão (registrado)

- Trocar as telas para a base da API (depois de ~4 semanas de paridade; versão própria).
- Espelho de contas e bases financeiras (v6.6.1–v6.6.2), Demonstrativo (v6.6.3), Pessoas (v6.6.4), desligar os
  uploads (v7.0.0).
- Webhooks (`sales.changed`) — avaliados na v6.6.1, junto com `bills.changed`.
- Retenção de `monde.vendas_produto_alteracao`/`_leitura`/`_conferencia` — decidir junto das demais bases da série.
- Mover `brasilia`/`recuarMinutos` para um módulo neutro (`monde/tempo.ts`).

## 11. Arquivos

Ver `git diff --stat fda75220..HEAD`. Novos: `supabase/migrations/0310_monde_vendas_produto.sql`,
`supabase/migrations/0311_ingestao_processos_vendas_produto.sql` (nasceu em `supabase/patches/`), `docs/adr/0186-vendas-pela-api-monde-em-paralelo.md`,
`src/lib/monde/vendas-produto/{transform,carga,conferencia}.ts` (+ testes), a fixture anonimizada
`src/lib/monde/__fixtures__/sales-by-products-2026-10-01.json` (pagantes, passageiros, vendedores, fornecedores e
documentos substituídos), o briefing e este out-briefing. Alterados: `client.ts`, `ingest.ts`, `transform.ts`,
`schemas.ts` (+ testes), `route.ts`, `email/template.ts`, `ingestao/alarme.ts`, `ingestao/execucao.ts`,
`admin/ingestao/tipos.ts`, `database.ts`, `schema-v6.json`, CHANGELOGs, `package.json`/`package-lock.json`,
`WORKING-CONTEXT.md` e as skills `banco-e-rpc` e `contrato-rpc-front`.
