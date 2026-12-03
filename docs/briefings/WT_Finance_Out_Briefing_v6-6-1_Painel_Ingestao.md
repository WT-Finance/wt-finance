# Out-briefing — v6.6.1 · Log de Ingestão volta a abrir

**PATCH** (Rota C) · Branch `fix/v6-6-1-painel-ingestao`, empilhada sobre `docs/pos-merge-v6-6-0` (PR #319). Base: o
merge da v6.6.0 (`dff62763`). Sem migration (banco segue na **0311**, livre **0312**) · sem ADR (livre **0187**).

## 1. Escopo pedido

O Yan reportou em 03/12, antes de mergear o #319, que a tela **Log de Ingestão** (`/admin/ingestao`) mostrava "Não
foi possível carregar o painel de ingestão. Recarregue a página." (print na conversa).

## 2. Causa (reproduzida com o dado real)

- `ingestao_painel()` em produção respondia **HTTP 200**. O que recusava o retorno era o `parseRpc` do front, com o
  issue `execucoes.2.processo`: *expected one of "monde-incremental"|"monde-reconciliacao"|"cdi-mensal"|"ingestao-vigia"*.
- `src/lib/schemas-rpc.ts` (`ingestaoExecucaoSchema.processo`) tinha uma **cópia literal** da lista de processos com os
  4 anteriores à v6.6.0. A v6.6.0 atualizou as outras quatro cópias (os 2 CHECKs e o array de
  `ingestao_execucao_abrir` na 0311, e `PROCESSOS_AGENDADOS` em `execucao.ts`), e o teste de paridade da 0311 comparava
  só essas quatro.
- Gatilho: a 1ª execução de `monde-vendas-produto` em produção (03/12 14:52:02), logo depois da ativação dos crons. A
  linha `em_curso` já basta para derrubar o painel inteiro. Nem o gate nem o fechamento da v6.6.0 viram isso: até a
  ativação não existia nenhuma linha com o nome novo (o contrato vivo em `rpc-contrato.test.ts` passou por isso).
- **Alcance:** só a tela. O vigia (`ingestao-vigia`, `ok` às 15:00), a carga de Vendas pela API (1º tick `ok`), o
  incremental e os alarmes não leem `ingestao_painel()` e seguiram funcionando.

## 3. Correção

- `src/lib/schemas-rpc.ts`: `processo` da execução passa a ser **`z.string()`**. A 1ª versão do patch derivava o enum
  da constante (`z.enum(PROCESSOS_AGENDADOS)`); o `revisor` apontou que isso só fecha o caso de hoje, e a troca veio
  da revisão (§5). Num **rollback de deploy** (banco com linhas de um processo mais novo que o código), o painel
  cairia de novo, e esta é a tela que se abre quando algo deu errado. O front só **rotula** o processo, não decide
  nada por ele. A validade é do CHECK `ingestao_execucao_processo_valido`.
- `src/lib/ingestao/processos.ts` (novo, módulo **puro**): `PROCESSOS_AGENDADOS` + `ProcessoAgendado`, a fonte única
  do lado TS, importável pela UI e pelos testes sem arrastar o `server-only` de `execucao.ts`.
- `src/lib/ingestao/execucao.ts`: reexporta a constante e o tipo (os chamadores existentes não mudam).
- `src/components/admin/ingestao/tipos.ts`: `ROTULO_PROCESSO: Record<ProcessoAgendado, string>` (processo sem rótulo
  reprova no `tsc`); `rotuloProcesso` mantém o fallback para o nome cru.
- `src/components/admin/ingestao/execucoes-tabela.tsx`: usa `rotuloProcesso(e.processo)`, uma rota só de rótulo, em vez
  de indexar o mapa direto.
- `src/lib/ingestao/bases-paridade.test.ts`: importa do módulo puro (sai o `vi.mock('server-only')`) e ganha um caso
  que faz `safeParse` de um painel com uma execução de **cada** processo **e** de um processo desconhecido (tem de
  passar). Confere também que todo processo conhecido tem rótulo amigável e que o desconhecido mostra o nome cru.

## 4. Verificação

- **Payload real de produção:** `ingestao_painel` via REST com service_role (leitura pura), passado pelo schema. Antes
  do patch: `PARSE FALHOU` em `execucoes.2.processo`. Depois: **`PARSE OK`** (100 execuções, 11 expectativas).
- Gates: ver §6.
- Não foi possível conferir a tela logada: a sessão não tem login no Janus, e o `verificador-visual` também não. 🔴 O
  Yan confere depois do deploy, recarregando `/admin/ingestao`.

## 5. Parecer da revisão

### `revisor` — APROVADO COM RESSALVAS (nenhum CRÍTICO nem ALTO)

Revisou a 1ª versão do patch (enum derivado). Confirmou:
- o bundle client está seguro (`processos.ts` é puro, sem ciclo com `execucao.ts`);
- o tipo inferido e os consumidores estão corretos;
- o teste reprovaria a versão defeituosa;
- **não sobrou outra cópia fechada que quebre**. A varredura de `src/` cobriu os enums de `schemas-rpc.ts` (status de
  carga e de execução não mudaram na v6.6.0; `tipo` de alarme e `alvo` de expectativa já são texto), `ROTULO_ALARME`
  e os 3 `switch` do template com `vendas_api_divergencia`, o reenvio em `alarme.ts` e a rota do Monde tipada por
  `ProcessoAgendado`.

**MÉDIOs, os dois endereçados:**
1. `execucoes-tabela.tsx:54` indexava `ROTULO_PROCESSO[e.processo] ?? e.processo`, com o `??` morto para o compilador.
   → Passou a usar `rotuloProcesso()`.
2. `schemas-rpc.ts`: o `z.enum`, mesmo derivado, continuava sendo um portão do painel inteiro, e uma descasada de
   ordem de deploy derrubaria a tela de novo. → **Endereçado**: o campo virou texto (§3). Decisão técnica de robustez
   da tela de observabilidade (rollback de deploy é cenário real), dentro do escopo do defeito.

**BAIXOs:**
- `processos.ts` só com `as const`: ok, o tipo deriva dele.
- Alinhamento cosmético em `tipos.ts`: não mexido (o diff fica mínimo).
- O e-mail de `processo_sem_resultado` (`template.ts:782/804`) mostra o nome técnico do processo, não o rótulo.
  Cosmético e pré-existente, registrado e fora do escopo.

As correções da revisão foram auto-auditadas depois (regra do core). `schemas-rpc.ts` não importa mais nada além de
`zod`; o único consumidor de `IngestaoExecucao['processo']` passa por `rotuloProcesso`; o teste reprova as duas formas
do defeito (enum literal sem os novos, e enum que recusa desconhecido); `tsc`/`lint` limpos; o payload real de
produção faz parse.

Fica registrado, fora do escopo: os outros enums fechados de leitura do painel (`status` de execução e de carga) têm a
mesma classe de risco em rollback, se algum dia ganharem valor novo. Hoje não ganharam.

## 6. Gates

- `npx tsc --noEmit` ✓ · `npm run lint` ✓ (zero warning) · `npm run build` ✓.
- `npm test` completo: 2.963 passando e 6 pulados, com **2 vermelhos que não eram do patch e foram corrigidos nele**:
  1. **`rpc-contrato` › `ingestao_painel`:** fixava *"as 9 expectativas semeadas pela 0280"*, mas a 0311 criou mais 2.
     Estava **vermelho desde a aplicação da 0311** (03/12 ~14:30). Depois de aplicá-la rodei só o drift e a paridade,
     não o contrato. Lacuna minha na v6.6.0, fechada aqui: o teste espera 11 e confere as 2 novas por `alvo`. O mesmo
     caso faz o parse do **retorno real** do painel; teria pegado a tela quebrada se tivesse rodado depois das 14:52, e
     com o patch passa.
  2. **`schema-baseline`:** drift `cron.monde-vendas-{produto,conferencia}.active: false → true`, que é a ativação dos
     crons às 14:44, mudança operacional prevista. Baseline regenerado; o diff são só essas duas flags.
- Depois das correções, os 3 arquivos juntos (`schema-baseline`, `rpc-contrato`, `bases-paridade`) passaram, **286/286**.
  Numa rodada intermediária, os casos de Gastos de Marketing do `rpc-contrato` falharam e passaram isolados (29/29),
  o mesmo padrão de contenção já registrado (`57014` com o banco ocupado; aqui, o tick das 15:15).
- Vermelhos esperados, pré-existentes: os 2 oráculos de ingestão sem fixture (`demonstrativo-cru`,
  `contas-receber-cru-24`).

## 7. Advisor

Orquestrador: nenhuma consulta (regra da Carta). `revisor`: ver a linha `Advisor:` do parecer.

## 8. Aprendizado (régua de 5 destinos)

1. **Enforcement mecânico:** o teste prende a tolerância do schema (processo desconhecido passa) e a constante ↔ CHECK
   do banco; o `Record<ProcessoAgendado, string>` exige rótulo no `tsc`. Esta classe de defeito, para processos, está
   fechada por máquina.
2. **Skill `contrato-rpc-front` §4c, item 6:** o schema Zod de LEITURA é ponto de decisão e o pior deles (derruba o
   payload inteiro, e só com a 1ª linha real, ou num rollback). Receita: valor que o front só rotula vira `z.string()`
   com rótulo de fallback; `z.enum` só quando o front decide pelo valor, derivado de módulo puro e com `safeParse` de
   cada valor.

## 9. Pendências

- 🔴 **Yan:** mergear #319 (pós-merge da v6.6.0) e este PR, em qualquer ordem (este é empilhado sobre o #319). Depois
  do deploy, recarregar `/admin/ingestao`.
- Pós-merge deste patch: reconciliar a data da entrada 6.6.1 do CHANGELOG_DIRETORIA (autoria 15:06) ao horário real do
  merge.
- Herdadas da v6.6.0 (WORKING-CONTEXT): ligar a expectativa da conferência depois de 04/12 13:30; medir as exportações
  por dia no Histórico do Monde; limpeza da raiz/worktree.

## 10. Arquivos

`src/lib/ingestao/processos.ts` (novo), `src/lib/ingestao/execucao.ts`, `src/lib/schemas-rpc.ts`,
`src/components/admin/ingestao/tipos.ts`, `src/components/admin/ingestao/execucoes-tabela.tsx`,
`src/lib/ingestao/bases-paridade.test.ts`, `src/lib/rpc-contrato.test.ts`, `supabase/baseline/schema-v6.json`, `package.json`,
`package-lock.json`, `CHANGELOG.md`, `src/data/changelog-diretoria.ts`, `.claude/skills/contrato-rpc-front/SKILL.md`,
`docs/WORKING-CONTEXT.md`, este out-briefing.
