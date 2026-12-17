---
name: banco-e-rpc
description: Banco Supabase do Janus — migrations (aditiva × destrutiva, backup-gate, wrapper db:migrate), RPCs SECURITY DEFINER com app.exigir_acesso inline, RBAC/RLS, timeouts por role, fuso, schemas (analytics não exposto; espelho Monde × upload), as duas credenciais de MÁQUINA (`verificador`/`ingestor`, allowlist derivada do código, identidade por login + custom_access_token_hook) e verificação REST pós-push. Use SEMPRE que for criar ou alterar migration/RPC, investigar erro de banco (timeout 57014, PGRST, permissão), decidir de qual fonte um dado vem, criar/rotacionar credencial de máquina, ou reusar uma RPC existente (MEÇA a semântica antes).
---

# Banco e RPC — Janus (Supabase/Postgres)

> **Nota cruzada D-12.** O checklist do agente `revisor-db` (`.claude/agents/revisor-db.md`)
> espelha INLINE — por decisão deliberada, não descuido — as regras de RBAC/timeout/coalesce
> desta skill: banco é o domínio em que uma skill que não dispara custa mais caro que a
> duplicação. Sempre que uma convenção de banco mudar aqui, atualizar **esta skill E o
> `revisor-db`** juntos — isso é item do ritual `/fechamento-versao`. Divergência entre os
> dois é bug de documentação, não escolha de estilo.

Esta skill cobre TUDO que envolve o banco Supabase/Postgres do Janus: como aplicar
migrations com segurança, como uma RPC nova deve nascer (RBAC, grants, timeout), de qual
schema/fonte um dado realmente vem, e como verificar que uma RPC funciona de verdade antes
de dar por encerrado.

---

## 1. Comandos e o wrapper `db:migrate`

```bash
npx supabase migration list           # inspecionar local vs remote (READ-ONLY, seguro)
npm run db:migrate -- --aditiva       # backup-gate (rede) → db push AUTOMÁTICO
npm run db:migrate -- --destrutiva    # backup-gate (rede) → db push COM CONFIRMAÇÃO HUMANA
```

O CLI do Supabase não está instalado globalmente — sempre `npx supabase ...`, nunca
`supabase ...` puro.

### CLI do Supabase FIXADO em `supabase@2.122.1` (v6.5.0)

O `npx supabase` sem versão resolve a mais recente. Em nov/2026 saiu a **3.0.0** (major), que quebrou o gate: recusa
o `supabase/config.toml` (`[inbucket]` virou `[local_smtp]`), exige `--read-only` em `db query` de leitura e pede
consentimento em comando de produção rodado por agente. O wrapper (`scripts/db-gate/migrate.mjs`, constante `CLI`)
fixa a 2.122.1 — use a MESMA versão nos comandos manuais (`npx supabase@2.122.1 db query --linked …`). Subir para
a v3 é patch próprio (config.toml + flags), nunca no meio de uma aplicação.

### `db push` aplica TODO o conjunto PENDENTE, não só a migration que você escreveu

**Custou caro (v5.2.0):** a v5.2.0 dropou as bases antigas do Fluxo de Caixa sem querer ao
aplicar um fix aditivo, porque uma migration de `DROP` estava pendente na pasta
`supabase/migrations/` — o `--aditiva` **não bloqueia** uma destrutiva que esteja no pending;
ele só decide se a CONFIRMAÇÃO é automática, não o que é varrido. O backup pré-push salvou a
recuperabilidade, mas a barreira "destrutiva só com humano" foi furada por essa via.

**Regra:** nunca escrever a migration destrutiva dentro de `supabase/migrations/` antes da
hora de efetivamente rodar `--destrutiva`. Se precisar preparar o SQL destrutivo com
antecedência, guardá-lo **fora** dessa pasta até o momento de aplicar.

### Produção direta, sem staging — o backup-gate é a rede real

`--linked` aplica direto em PRODUÇÃO — não existe staging separado, só `.env.local`. Uma
migration ruim vai direto para produção, sem rede de proteção estrutural.

Branching do Supabase foi avaliado e **descartado** (investigação 2026-06-13): o branch
efêmero nasce sem dado de produção — pega erro de *schema*, não perda de *dado* (que é o
risco real aqui: `dim_data` de range fixo, timeout de 3s, N+1 por volume) — e a promoção no
merge roda direto em prod sem re-validação. `supabase start` local depende de Docker, ausente
no WSL2.

**O wrapper `npm run db:migrate` (`scripts/db-gate/`, ADR-0116) roda o backup-gate ANTES do
push — é uma REDE de recuperação, não uma autorização.** Ele:
1. Gera o backup-do-dia em `~/wt-finance-backups/AAAA-MM-DD-<label>/`.
2. Checa **completude** (todas as tabelas vivas de produção presentes, count conferido).
3. Restaura um **subconjunto-chave** num schema descartável e compara **produção × restaurado**
   (count + checksum).
4. **Vermelho aborta** — o push simplesmente não acontece.

O gate garante **recuperação**, não **prevenção**: uma migration equivocada ainda muda
produção, mas dá para restaurar do backup-do-dia. Runbook completo:
`docs/runbooks/db-backup-gate-runbook.md`. (Restore-test do conjunto COMPLETO é follow-up; o
spot atual é o núcleo que já existe.)

Ao testar escrita em produção (ex.: commit de import de teste), usar dados com nomes
distintos e deletar logo em seguida.

### Aditiva × destrutiva — a fronteira que decide o regime

**ADITIVA / retrocompatível** — `CREATE`, `ADD COLUMN` anulável, RPC nova, índice novo,
`GRANT`/`REVOKE`, validação que só acrescenta a um array de `erros`. Regime **autônomo, sem
confirmação humana**: `npm run db:migrate -- --aditiva` (gate como rede) + **declaração
prévia no header da migration** (o que ela faz; por que é aditiva/retrocompatível com a
`main` viva; que não escreve em dado pré-existente).

**DESTRUTIVA** — `DROP`, `TRUNCATE`, `ALTER` que remove/reescreve coluna ou dado,
`UPDATE`/`DELETE` em dado já existente. **Continua exigindo confirmação humana** antes do
`db push`. `npm run db:migrate -- --destrutiva` roda o backup-gate como rede e **mantém a
confirmação** — não auto-confirma. O gate é rede, não autorização de autonomia destrutiva
(isso só mudaria com o restore-test COMPLETO, ainda follow-up).

⚠️ **O DML de uma destrutiva fica no TOP-LEVEL; `DO $$` só para guardas.** O classificador do
gate (`scripts/db-gate/classificar.mjs`) excisa todo corpo dollar-quoted, inclusive o de um `DO`,
então um patch com o `UPDATE`/`DELETE` dentro de `DO` sai classificado como **aditivo**. Ele seria
aplicado por qualquer `--aditiva` seguinte se ficasse esquecido em `migrations/`. Antes de entregar,
confira: `classificarSql(<arquivo>)` tem de dar `destrutiva`. O retrato do estado "antes" vai numa
tabela temporária, lida pelo `DO` de reconciliação. (v6.4.2, achado do `revisor-db`; formato da 0251.)

**Antes de qualquer DROP, verificar consumidores reais** — grep no app **e** em
`supabase/seed/`, mais uma auditoria cética. A classificação de "órfão" vinda do briefing NÃO
basta: na v4.17.1, o briefing mandava dropar `truncate_dynamic_tables`/`inserir_lote_raw` e a
auto-auditoria descobriu que `npm run seed` ainda as consumia — só `admin_definir_usuario_ativo`
era de fato órfã. `DROP` é destrutivo: exige confirmação + reversibilidade documentada (corpo
salvo na migration de origem).

(Atualização v6.0.1: essa dupla deixou de ter dono depois que o `seed` migrou para o contrato de
ingestão v1 — a migration destrutiva **0286** as apaga, junto do resto do caminho legado; skill
`ingestao-planilhas` §5.)

**Guard de efetividade de uma destrutiva — por ASSINATURA e com as assinaturas PROVADAS antes**
(v6.0.1, 0286). `DROP FUNCTION IF EXISTS f(tipos_errados)` é no-op silencioso; o guard no fim da
migration (padrão 0270) fecha isso — mas: (1) compare por `to_regprocedure('schema.f(tipos)')`, não
por `proname`, quando há sobrecarga (a 0286 dropava `promover_carga_vendas()` e mantinha a
`(jsonb, uuid)`; por nome o guard reprovaria a sobrevivente certa); (2) `to_regprocedure` devolve
NULL tanto para "não existe" quanto para string que não casa com nada — um erro de digitação num alvo
passa o guard ANTES e DEPOIS do DROP. **Antes de entregar a destrutiva, resolva TODAS as assinaturas
do guard (alvos e contrapeso) no catálogo e exija zero NULL.** E ensaie o corpo inteiro em transação
revertida (`BEGIN` → corpo → `ROLLBACK`, `lock_timeout` curto), conferindo depois do `ROLLBACK` que os
alvos voltaram. **Sonda/allowlist que lista o objeto que sai:** a chave só sai DEPOIS do DROP — objeto
vivo fora de uma lista fechada reprova, entrada sem objeto é inofensiva.

### A confirmação destrutiva vive no WRAPPER, e EOF ABORTA (ADR-0131)

`migrate.mjs` pede a confirmação ele mesmo — não delega mais ao prompt nativo do `db push`
(cujo default em modo headless prosseguia, ou seja, era *fail-open*; a segurança dependia do
harness em volta, não do próprio comando). Em stdin **não-TTY/EOF** (headless, pipe, CI, ou um
agente rodando o comando), o wrapper **aborta antes do gate** — EOF nunca confirma.

Consequência prática: **um agente não consegue aplicar uma migration destrutiva** (sem TTY →
abort automático). Só um humano num terminal interativo consegue confirmar e aplicar.

A **classificação** "destrutiva" vem de `scripts/db-gate/classificar.mjs`, que usa um
**tokenizer** (excisa comentários, strings e corpos `$$...$$`, casando só o nível **top-level**
do SQL) — não mais regex sobre texto cru. Isso significa: DML dentro do **corpo** de um
`CREATE FUNCTION` não é mais falso-positivo; `DROP FUNCTION` vira **warn** (é troca de
assinatura, não perda de dado); `DROP`/`TRUNCATE`/`ALTER ... DROP`/`UPDATE`/`DELETE`
top-level e qualquer ambiguidade do tokenizer classificam como **destrutiva** — falha
fechada. A sonda que prova isso é `scripts/db-gate/classificar.test.mjs` (roda dentro de
`npm test`).

---

## 2. Schemas e de onde os dados realmente vêm

### `analytics` NÃO é exposto pela API REST

O `config.toml` do Supabase expõe só `["public", "graphql_public"]`. Tabelas do schema
`analytics` **não são acessíveis** via `.schema('analytics').from(...)` — isso retorna
`PGRST106`. **Regra:** todo acesso a tabela de `analytics` passa por RPC `SECURITY DEFINER`
no schema `public`. (Descoberto na v4.6; é o mesmo padrão para qualquer schema não-exposto.)

### Fonte de produção das vendas: espelho Monde × upload (fallback dormente) — v5.1.4/ADR-0151

Desde a v5.1.4 a fonte das vendas pode ser **virada** do upload de Excel para o **espelho
Monde** (`monde.mv_vendas_diarias`) por **REPOINT reversível** (migration 0181). As 7 funções
**PURA-mv**:

- `get_executiva_kpis__nucleo`
- `metas_ritmo_diario`
- `get_tendencia_margem__nucleo`
- `get_decomposicao_variacao__nucleo`
- `get_historico_12m_setores__nucleo`
- `get_mix_setor__nucleo`
- `get_historico_mensal__nucleo`

leem o Monde via **views-compat** (`monde.mv_vendas_diarias_compat`, com `setor_macro_id`; e
`monde.mv_vendas_mensais`). O **fato do upload é INTOCADO** — o rollback é o bloco `DOWN` da
migration 0181 (repoint de volta a `analytics.*`), **nunca** restauração de dado; o upload
vira **fallback dormente**, não removido.

**Exceção que importa:** `get_mix_produto`/`get_cagr` **NÃO viraram** — continuam lendo
`fato_venda` DIRETO (precisam de breakdown por produto / anos completos), então seguem no
upload até o *fato* do Monde existir com essa granularidade (escopo futuro). Metas ≡
Performance por construção (mesma `get_executiva_kpis`); a definição de receita/margem não
mudou (o diagnóstico da virada provou paridade ~99% ao centavo; o delta residual é currency
que some pós-flip). Sincronização agendada por **`pg_cron`+`pg_net` a cada ~15min** (migration
0182, secrets no Vault) chamando `/api/monde/ingest?mode=incremental`; o Cron da Vercel ficou
dormente/redundante. **O flip em si é aplicado pelo Yan** (gate: comunicação à diretoria antes
de aplicar; a migration NÃO se auto-aplica). O espelho Monde foi ingerido na v5.1.2 (schema
`monde`); a paridade de receita foi provada no diagnóstico da virada.

Ao decidir "de onde vem esse número", primeiro pergunte: é uma das 7 PURA-mv (veio do Monde,
via view-compat) ou é `get_mix_produto`/`get_cagr`/algo de Weddings operacional (ainda upload)?

**De onde o espelho lê (v6.2.0, ADR-0181): API OFICIAL do Monde v3** (`web.monde.com.br/api/v3`,
`MONDE_V3_API_KEY`). A `monde-data` do TTARS, que a v5.x consumia, foi desligada em 02/10/2026 (410).
Três fatos da v3 que custaram uma investigação e mandam no desenho: (1) a lista **não filtra por data**
e vem ordenada por **criação** — corte de varredura é por `created_at`, nunca por `sale_date`; (2) não
há "alterado desde" — quem decide o que reler é o índice `monde.venda_cabecalho` (0290); (3) **1
chamada a cada 1,3 s** — toda rota trabalha sob orçamento e deixa o resto na fila. Venda cancelada só
vem com `status=opened,closed,canceled` — sem isso a cura apaga canceladas.

**Mudou a transformação do espelho? Suba `VERSAO_TRANSFORM`** (`src/lib/monde/transform.ts`,
v5.12.0). O `monde_ingest_promover` só reescreve venda cujo `raw_hash` muda — corrigir a
transformação, sozinho, **não alcança nada já espelhado**, porque o `raw` do Monde é o mesmo. O
hash gravado é `<sha256 do JSON canônico do payload>#t<versão>` (até a v6.1.x o hash da origem vinha
pronto do TTARS): subir a versão faz cada venda que passar de novo pela ingestão divergir UMA vez
(incremental = criadas há 7 dias + revisita da janela; reconciliação = 3 últimos meses; meses mais
velhos, só por `?mode=window`, que força a releitura e é resumível). Antes de subir, meça o que a regra nova grava nos meses
que vão ser reescritos contra o que já está lá — reescrever pode também **degradar** linha boa.
E a API é de terceiro: ela muda campo **sem aviso** (em jun/2026 `description` virou "Outros" três
meses antes da remoção anunciada), então o que a resposta traz em `campos_que_saem` é agenda, não
garantia.

### `dim_data` tem range fixo — FK em `fato_venda`

`analytics.fato_venda.data_venda` tem FK para `analytics.dim_data(data)`, semeada com range
**fixo** (era 2024–2030; estendida para 2022–2030 na migration 0100). Subir Vendas com datas
FORA do range faz `transform_raw_to_analytics` abortar em `fato_venda_data_venda_fkey`.

**Pior (caminho legado, antes da v6.0.0):** o upload rodava `truncate_dynamic_tables` (CASCADE)
**ANTES** do transform — se o transform falhasse, `fato_venda` ficava **VAZIA em produção** (os
dados crus sobreviviam em `raw.vendas_excel`, então nada se perdia de verdade, mas a base ficava
inconsistente até recuperar). **Desde a v6.0.0** a promoção de Vendas é `promover_carga_vendas`
`(jsonb, uuid)` numa transação única (staging → validação → swap) — se a validação de data
reprovar, nada é gravado e a base viva não é tocada; o sintoma abaixo (erro de FK ligado à
`dim_data`) e a recuperação continuam valendo do mesmo jeito.

**Regra de recuperação (sem re-upload):** estender `dim_data` com uma migration
(`generate_series` + mesma derivação do seed `0002`, `ON CONFLICT (data) DO NOTHING`) e então
rodar, nessa ordem: `transform_raw_to_analytics` → `regenerar_dim_operacao_weddings` →
`refresh_all_materialized_views`. (Descoberto em mai/2026, migration 0100.) Esse mesmo sintoma
aparece na skill `ingestao-planilhas` do lado do upload — é o mesmo erro visto pela ponta do
app.

---

## 3. Performance: timeout por role e fuso horário

### `statement_timeout` por role — o PostgREST aplica o rolconfig a CADA requisição

Os roles têm timeout DIFERENTE, vindo do `rolconfig` (`ALTER ROLE ... SET
statement_timeout`): `anon`=3s, `authenticated`=8s, `service_role`=**0 (sem limite), e só
porque a migration 0145 setou isso EXPLICITAMENTE** (ADR-0122). Uma RPC que ultrapasse o
limite do seu role estoura `57014 canceling statement due to statement timeout` → vira
HTTP 500 na UI ou erro de carga.

**Como funciona (não é automático):** `SET ROLE` sozinho **não** aplica o rolconfig do
papel-alvo (testado). É o **PostgREST que aplica o rolconfig do papel da requisição a cada
chamada** — é assim que `anon`=3s / `authenticated`=8s realmente valem. Se o rolconfig do
papel **não** define `statement_timeout`, cai no default do banco (**120s**).

**Custou caro:** o `service_role` ficou com rolconfig nulo → cargas pesadas via
`getAdminClient` herdaram 120s, e `promover_carga_vendas` estourou (v4.20.1, fix migration
0145).

**Regras práticas:**
- Toda RPC consumida pela UI roda como **`authenticated`** (8s) — validar contra ESSE
  limite, não só com service role (que hoje não tem limite). Atenção especial a N+1 (função
  escalar por linha numa RPC de listagem) e a casts em coluna de JOIN que impedem uso de
  índice — ambos pioram com o volume. (Custou caro: `contar_convidados_operacao` ×
  ~140 operações após o backfill 0100; fix migration 0101.)
- **O timer é armado no statement EXTERNO do PostgREST e não dá para desarmá-lo de dentro da
  função** (testado: nem `SET statement_timeout=0` como atributo da função, nem `SET LOCAL`
  no corpo, afetam o statement em curso). Uma RPC de carga pesada (service_role) só escapa do
  timeout pelo **rolconfig do role** — nunca por código dentro da função. Mudou o timeout de
  um role? Rodar `NOTIFY pgrst, 'reload config'`.

Esse orçamento de 8s também está no checklist do `revisor-db` (é um dos itens espelhados
inline, ver nota D-12 no topo).

### Fuso: app roles em `America/Sao_Paulo`; `postgres` (migrations) em UTC

A sessão **padrão** do Postgres/Supabase é UTC, mas os papéis que o PostgREST usa por
requisição — `anon`/`authenticated`/`service_role` — têm `timezone = 'America/Sao_Paulo'` no
rolconfig (migration **0152**, ADR-0125). Como o PostgREST aplica o rolconfig do papel a cada
chamada (mesmo mecanismo do `statement_timeout` acima), em **toda RPC do app**
`CURRENT_DATE`/`now()::date`/`date_trunc('month', CURRENT_DATE)` já refletem o "hoje" de São
Paulo — uma RPC nova ganha isso de graça, sem precisar de `AT TIME ZONE` explícito.

Antes da 0152 era UTC, e o "hoje" adiantava um dia a partir de ~21h de SP (sintoma real: a
projeção do Gerencial começava em "amanhã" — fix pontual na migration 0151, depois sistêmico
na 0152).

**Exceção que importa:** `postgres` **NÃO** foi alterado — **migrations rodam como `postgres`,
em UTC**. Se uma migration precisar do "hoje" de SP num `UPDATE`/backfill/`generate_series`, usar
`(now() AT TIME ZONE 'America/Sao_Paulo')::date` explícito — `CURRENT_DATE` cru dentro de uma
migration ainda é UTC.

**`npm run seed` deixou de estar nessa exceção desde a v6.0.1.** O seed não abre mais conexão
direta com o Postgres (não usa `SUPABASE_DB_URL`); ele chama `processarCarga` pelo mesmo caminho
de RPC que a rota `/api/ingestao/{base}` usa — como app role (`ingestor`), em fuso **SP**, igual a
qualquer chamada do app. Só migration continua em UTC.

Para **exibição** de `timestamptz` no app a regra de sempre continua valendo:
`fmtDataSP`/`Intl` com `timeZone`, nunca split de string — o fuso do role muda só o **offset**
do ISO retornado, não o instante em si. (Ver skill `ui-design-system` para o lado da exibição.)

---

## 4. RBAC e RLS do lado do banco

Login obrigatório via Supabase Auth. Autorização é **RBAC dinâmico por área**
(`app.rbac_*`; 11 áreas; granular por setor em Performance). Enforcement em 4 camadas — a
camada de RPC/banco é a que esta skill cobre; guards de página/API/action (`requireArea*`,
`proxy.ts`) e o fluxo de senha provisória/troca no 1º acesso ficam na skill
`contrato-rpc-front`.

### RPC exposta = sempre `SECURITY DEFINER` + `app.exigir_acesso` — dois padrões coexistem

**Toda RPC de leitura exposta é `SECURITY DEFINER` e checa `app.exigir_acesso(<áreas>)` antes
de tocar em qualquer dado.**

- **Wrapper + `__nucleo`** — função pública `SECURITY DEFINER` que chama `exigir_acesso` e
  delega para `<fn>__nucleo` (service-role-only). É o molde da migration **0121**, um
  **retrofit** para preservar a assinatura de RPCs que já existiam e já tinham consumidores
  antes do RBAC dinâmico chegar. **Não é o molde para função nova** — é legado de retrofit.
- **Padrão INLINE** — desde a v4.29 (migrations 0160–0165), é o padrão para **RPC NOVA**:
  `PERFORM app.exigir_acesso(ARRAY[...])` como **primeira linha do próprio corpo** da função,
  sem indireção a `__nucleo`, mantendo explícitos `REVOKE EXECUTE ... FROM PUBLIC, anon` /
  `GRANT EXECUTE ... TO authenticated, service_role`. Exemplos: `acervo_listar`/
  `acervo_criar`/`acervo_doc_path` (0165), `importar_clientes_corp`/`listar_clientes_corp`
  (0164). RPC com `p_setor` deriva a área via `app.areas_do_setor`.

### `anon`/`authenticated` ganham EXECUTE em função nova por default — nunca contar com isso

O Supabase dá `anon`/`authenticated` EXECUTE em função nova por *default privileges*, mesmo
com `REVOKE ... FROM PUBLIC` explícito na própria função. **Custou caro:** as 72 funções do
projeto tinham `anon` mesmo com esse revoke (incluindo `truncate_dynamic_tables`) — a migration
0122 corrigiu isso com `ALTER DEFAULT PRIVILEGES ... REVOKE EXECUTE ... FROM anon,
authenticated`. **Regra:** todo `GRANT EXECUTE` é explícito; nunca contar com o default do
Postgres/Supabase.

### RLS é deny-by-default e NÃO-permissivo

RLS está ligado em todas as tabelas dos 6 schemas do projeto, sem nenhuma policy `USING true`
(a migration 0123 removeu as herdadas). Como o app nunca acessa tabela direto (zero `.from()`
no código), RLS hoje não afeta o caminho real (que é via RPC, e o owner `postgres` ignora
RLS) — mas uma policy permissiva seria um furo latente. Manter a camada de RLS também fechada,
mesmo sem uso direto.

### `coalesce(..., false)` em predicado com coluna anulável — NULL não é negação

`coluna = auth.uid()` retorna **NULL** (não `false`) quando `coluna` é NULL — exemplo real:
`destinatario_user_id = uid` numa solicitação atribuída a uma ROLE (onde `user_id` é nulo por
natureza). Numa cadeia `OR`, `false OR NULL = NULL`; e `IF NOT <expr nula> THEN RAISE` **não
dispara** (`NOT NULL = NULL`, que não é `true`) — então o `RAISE` de negação é pulado, e isso
é **vazamento de permissão** (um terceiro vê ou age sobre algo que não deveria).

Uma cláusula `WHERE` tolera isso (NULL simplesmente exclui a linha), mas um predicado
booleano usado em `IF` ou uma função `RETURNS boolean` **não tolera** — precisa do
`coalesce`.

**Regra:** toda comparação de permissão envolvendo coluna anulável vai em
`coalesce(<comparação>, false)`; funções de visibilidade retornam boolean estrito, nunca
NULL. **Custou caro:** vazamento em `pode_ver_solic`/`sou_atendente`, pego pela auto-auditoria
adversarial (v4.16.0, fix migration 0129) — foi a auditoria direto na RPC, não a UI, que
pegou o problema. Este item também está espelhado inline no checklist do `revisor-db`.

### Janela anônima ENCERRADA (v4.17.0/M1, ADR-0114)

`anon` não executa **nenhuma** RPC de dado — `REVOKE EXECUTE` em tudo de `public`/`app`
**exceto `solicitar_acesso`** (auto-cadastro, com rate-limit). `exigir_acesso` nega `anon`
SEMPRE (o ramo "anon passa quando o enforcement está OFF" foi removido) e só libera contexto
**sem JWT** se `session_user` for um superusuário real (migrations/seed/`db query` rodando
como `postgres`) — a requisição anônima do PostgREST chega sem claims, e era exatamente esse
o furo (fail-open) antes do M1. Toda RPC consumida pela UI roda como `authenticated`. RPC ou
grant novo nasce **sem** `anon` (é o efeito combinado da 0122 + essa limpeza). Não reabrir
`anon` para nenhuma RPC nova.

### Duas credenciais de MÁQUINA: `verificador` (só leitura) e `ingestor` (aplica) — allowlist DERIVADA, nunca por volatilidade (v6.0.0, ADR-0175)

O incidente de 10/09/2026 (varredura de **verificação** com `SUPABASE_SERVICE_ROLE_KEY` chamou uma
RPC de `TRUNCATE` e zerou 306.261 linhas) mostrou que uma credencial que só verifica e uma que aplica
não podem ser a mesma chave — a barreira não pode ser "quem digita o comando sabe o que faz".

- **`verificador`** (0273): role NOLOGIN concedida a `authenticator`, nasce **sem EXECUTE** em função
  nenhuma (`REVOKE` explícito + `ALTER DEFAULT PRIVILEGES`) e recebe EXECUTE só na **allowlist
  derivada do código que a usa** — `scripts/credencial/derivar-allowlist.mjs` lê `rpc-contrato.test.ts`
  e os scripts de medição, resolve cada nome no catálogo vivo por assinatura e emite o `GRANT`.
  **Nunca por volatilidade**: `public` tem ~191 funções `VOLATILE` (é o default de quem não declarou
  nada) e há leitores puros entre elas — filtrar por `provolatile` quebraria a suíte sem medir
  segurança nenhuma.
- **`ingestor`** (0274): mesma anatomia para a escrita — allowlist = só `promover_carga_*` +
  `limpar_staging_*`/`inserir_lote_staging_*`/`validar_carga_*` das bases migradas (nem leitura, nem
  `truncar_*`).
- **Identidade de máquina = LOGIN + Custom Access Token Hook (0275), não JWT assinado localmente.** O
  projeto está no regime novo de chaves do Supabase (API keys `sb_publishable_`/`sb_secret_`, JWKS só
  com ES256 gerido pela plataforma) — um HS256 com o secret legado é recusado (`PGRST301: No suitable
  key`), o que invalidou a decisão original do briefing v6.0.0 (JWT de validade longa fixo). O caminho
  que funciona: um usuário de máquina (`verificador@janus.interno`/`ingestor@janus.interno`, ativo,
  com role RBAC própria) faz **login** com senha (`SUPABASE_VERIFICADOR_SENHA`/
  `SUPABASE_INGESTOR_SENHA`), o Auth emite um token ES256 de validade curta, e
  `public.custom_access_token_hook` troca o claim `role` pelo papel do Postgres — só para esse
  usuário. Registrar o hook no Dashboard é ato humano, uma vez.
- **`app.exigir_acesso` não muda.** O JWT de máquina passa pelo MESMO caminho de usuário (RBAC de
  área + `ativo`) — são duas camadas independentes: ter o `GRANT` não basta sem a área; ter a área
  não basta sem o `GRANT`.
- **RPC nova entra num caso de contrato ⇒ rodar `derivar-allowlist.mjs` e colar o `GRANT` numa
  migration aditiva.** Sem isso a função nasce fora da allowlist e o caso reprova com
  `PERMISSAO_NEGADA` — é o fail-closed desejado, não um bug.
- Detalhe completo, allowlist inicial e alternativas descartadas: ADR-0175 e
  `docs/runbooks/credenciais-maquina-runbook.md`.

### `EXCEPTION WHEN OTHERS` é quase sempre amplo demais

Ao escrever uma promoção atômica que precisa tolerar um erro ESPERADO, a tentação é `EXCEPTION WHEN
OTHERS` — e isso também engole um bug real como se fosse o aviso intermitente esperado. **Nomeie a
exceção específica** (ex.: `WHEN insufficient_privilege`, código `42501`): só assim o catch fica
estreito o bastante para servir de prova, e um ensaio em transação revertida sem identidade JWT (onde
`exigir_acesso` sempre levanta `42501`) mostra o catch disparando pelo motivo CERTO, não por
"qualquer coisa". Achado da v6.0.0/M5 (`promover_carga_vendas`): o catch amplo teria escondido para
sempre um erro de verdade dentro da função, em vez de só o aviso de permissão que ele deveria tolerar.

### `check-then-insert` não é idempotência, e empate sem desempate em `DISTINCT ON` não é seguro

Uma RPC que "olha se já existe, e se não existir insere" (dedupe por `x-ingestao-idempotencia`,
abertura de alarme) não é idempotente sob concorrência: em READ COMMITTED, duas chamadas quase
simultâneas passam as duas pelo `check` antes de qualquer `INSERT`, e a segunda esbarra na
constraint e vira 500 — exatamente no caso em que a idempotência existia para servir. A correção é
`INSERT ... ON CONFLICT DO NOTHING/UPDATE` (ou tratar `unique_violation` no corpo), nunca um
`SELECT` separado do `INSERT`. Achado da v6.0.0 (M4; corrigido de novo na 0280/M6 para
`ingestao_alarme_abrir`).

Do mesmo jeito, `DISTINCT ON (chave) ... ORDER BY a, b` que empata em `a` e `b` deixa a escolha da
linha a critério do PLANO de execução — que pode mudar com um `VACUUM`/`ANALYZE`, sem nenhuma
mudança de dado. A v6.0.0 mediu **zero** ambiguidade nos dados reais de Lançamentos por Operação,
mas nada no schema impede que apareça amanhã: feche todo `DISTINCT ON`/`ORDER BY` com uma coluna que
nunca empata (id, ou `criado_em` + id) — não confie em "não vi empate na amostra de hoje".

### O "antes" que decide um alarme mora DENTRO da RPC que muda o dado — e volta no replay (v6.1.0, 0288)

Um diff "antes × depois" que dispara alarme (operação removida, ano fechado alterado) **não pode ler o
"antes" numa chamada separada, antes da RPC que troca o dado**. Com retentativa idempotente (mesmo
`carga_id`), a sequência "promoção commita → processo morre antes de alarmar → cliente repete" faz a
2ª tentativa ler o "antes" já como a base NOVA: o diff dá vazio e o alarme some — exatamente no caso em
que ele existia. Duas cargas intercaladas (lock de carga por processo) abrem o mesmo buraco.

**Regra:** capture o "antes" **dentro** da RPC que muda, depois do advisory lock e do replay por
idempotência e antes do primeiro `TRUNCATE`/`UPDATE`, e devolva-o no resultado que já é guardado para
o replay (`ingestao.promocao`) — a retentativa recebe o "antes" ORIGINAL. Para a conferência (que não
muda nada), a leitura prévia vale; use a MESMA função nos dois caminhos, para não haver duas cópias do
SQL divergindo. E "não consegui medir" é `null` com aviso, **nunca** lista vazia. Achado ALTO do
`revisor` na v6.1.0 (`operacoes_antes` de `promover_carga_operacao`); o `somaPorAno` das cinco bases
ainda lê fora — backlog.

### Alarme de ESTADO disparado da máquina local engole o alarme de produção (v6.6.0)

Não há banco de staging: a rota local fala com `ingestao.alarme` de PRODUÇÃO. Um caminho que abre incidente de
estado (chave fixa — ex.: `vendas_api_divergencia`, modo `vendas-conferencia`) rodado local abre o incidente
real, manda o e-mail pelo `.env.local` (modo teste → `EMAIL_TESTE_DESTINO`) e o marca **notificado**. Quando a
produção apurar a mesma condição, `abrirIncidente` devolve `novo:false` e **ninguém de verdade é avisado**; sem
destino de teste, o incidente fica pendente e o vigia de produção é que reenvia. Para medir localmente, chame a
RPC de apuração direto (ela só grava o próprio log) e decida o alarme olhando o resultado — nunca pelo modo da
rota que alarma.

### Kill switch é emergência, não mais compatibilidade

`app.config.auth_enforcement` + `admin_set_enforcement` permanecem como alavanca de
**emergência** (runbook `docs/runbooks/v4-13-auth-runbook.md`), mas **não regem mais o
caminho anon** (o M1 removeu esse ramo). Anti-lockout vive nas RPCs `admin_*` — não dá para
se auto-desativar nem para tirar o próprio acesso a `admin/acessos`.

---

## 5. Convenções de migration

- Arquivos: `supabase/migrations/NNNN_nome.sql`, numeração sequencial — **verificar a
  numeração real em `supabase/migrations/`**, nunca confiar na numeração sugerida por
  briefing.
- RPC nova: sempre `SECURITY DEFINER` + `REVOKE EXECUTE ... FROM PUBLIC` + `GRANT EXECUTE ...
  TO service_role` (e `authenticated` quando for consumida pela UI).
- `max_rows = 1000` no PostgREST — é o limite de payload de RPCs/queries. Considerar isso em
  listagens grandes (paginação ou agregação no servidor).
- Subagentes que criam migration recebem o **número exato** do orquestrador e **NÃO aplicam**
  — quem aplica, em lote e sequencialmente, é o orquestrador depois que todas as edições
  terminam.
- **Antes de `DROP` de qualquer objeto, verificar consumidores reais** (grep no app **e** em
  `supabase/seed/`, mais uma auditoria cética). "Órfão" pelo briefing não é garantia — ver o
  precedente da v4.17.1 na seção 1. `DROP` é destrutivo: confirmação + reversibilidade
  documentada (corpo salvo na migration de origem). (A dupla daquele precedente,
  `truncate_dynamic_tables`/`inserir_lote_raw`, virou de fato órfã na v6.0.1 depois que o `seed`
  migrou para o contrato de ingestão v1 — apagada pela 0286.)

### A varredura de orfandade inclui `docs/runbooks/` e `docs/adr/` (v5.10.0)

**Símbolo citado em procedimento de emergência NÃO é órfão.** A prova de orfandade tem de
varrer `docs/runbooks/` e `docs/adr/`, não só código — e o **conteúdo** dos arquivos, não o
nome deles.

**Custou um achado ALTO no Bloco 1 da v5.10.0.** O `export` de `getPool`
(`scripts/db-gate/lib.mjs`) foi removido como órfão: o knip não o via e o grep em
`src`/`scripts`/`supabase`/`package.json`/`.claude`/`CLAUDE.md` voltou vazio. Só que o
procedimento de **restore** do backup-gate tem, dentro de um code-fence,

```js
import { pgCopyIn, getPool, closePool } from './scripts/db-gate/lib.mjs'
```

e chama `getPool().query(...)` para resetar sequências depois de repopular uma tabela
(`docs/runbooks/db-backup-gate-runbook.md:65,71`). Sem o `export`, esse `import` estoura com
`SyntaxError` — e apareceria exatamente no pior momento: alguém recuperando o banco depois de
uma destrutiva dar errado. O `revisor` pegou; o `export` voltou com comentário no próprio
`lib.mjs` dizendo por que ele é público sem ter chamador em código.

A generalização vale para qualquer objeto do banco: uma RPC ou view usada **só** por um
runbook de recuperação, por um ADR como exemplo executável, ou por um passo manual de
onboarding é **viva**. Ferramenta de análise estática não abre Markdown.

### Validar contra o TIPO: ler do SNAPSHOT, nunca da tabela viva

Quando uma RPC precisa saber algo sobre a *definição* de um campo (é obrigatório? qual o
tipo?), a fonte intuitiva é a tabela de definição — e ela é a **errada** se o módulo mantém
snapshot. Definição viva muda; snapshot não. Ler da viva é **fail-open** sempre que a
consulta não achar linha e o código tratar "não sei" como "não".

**Custou caro (v5.9.1).** A regra "não esvaziar campo de anexo obrigatório" consultava
`app.solicitacao_campo`. Só que `solicitacao_anexo.campo_id` é referência **lógica, sem FK**
(0127), `admin_solic_salvar_tipo` faz `DELETE` + re-`INSERT` de **todos** os campos a cada
edição do tipo, e o id é `IDENTITY` (nunca reusado) — então todo anexo de um tipo já editado
tem `campo_id` órfão. `SELECT ... INTO v_obrig` não achava linha, `coalesce(v_obrig, false)`
lia isso como "não é obrigatório", e a trava abria exatamente onde devia fechar.

**Medido antes de corrigir: 9 dos 68 anexos com campo já estavam órfãos, e o snapshot de
todos dizia `obrigatorio: true`** — os casos em que a regra falharia eram justamente os que
ela existia para pegar.

```sql
-- ERRADO: fonte mutável; NOT FOUND vira "não é obrigatório"
SELECT c.obrigatorio INTO v_obrig FROM app.solicitacao_campo c WHERE c.id = v_anexo.campo_id;
IF coalesce(v_obrig, false) THEN ...

-- CERTO: snapshot da instância (ADR-0112: imutável, sobrevive a editar/arquivar o tipo)
SELECT (r->>'obrigatorio')::boolean INTO v_obrig
  FROM jsonb_array_elements(v_sol.respostas) r
 WHERE (r->>'campo_id')::bigint = v_anexo.campo_id AND r->>'tipo_campo' = 'anexo';
IF v_obrig IS NULL OR v_obrig THEN ...   -- e FAIL-CLOSED sob ambiguidade
```

Bônus: o snapshot costuma ser a **mesma fonte que a UI usa** para renderizar, então tela e
banco concordam por construção em vez de por coincidência. Antes de escrever a validação,
pergunte: *isto se lê de algo que muda, ou do retrato que a instância guardou?*

### `CREATE OR REPLACE` se escreve a partir do CATÁLOGO VIVO, nunca da migration de origem

A função que está no banco pode já ter divergido do arquivo que a criou — e o `REPLACE`
sobrescreve o corpo inteiro, então tudo que existia a mais **some em silêncio**: sem erro de
banco, sem erro de build, sem teste vermelho. O sintoma aparece na tela do usuário, como um
campo que parou de vir.

**Custou caro (v5.9.0):** `app.solic_json` foi criada na 0130, mas ganhou a chave `origem`
(plataforma da API externa) na **0217**. Reescrevê-la a partir da 0130 — o arquivo "de origem",
o que a intuição manda abrir — teria apagado o selo "aberta via integração" que o board exibe.

```bash
# a verdade é o catálogo, não o arquivo:
npx supabase db query --linked "SELECT pg_get_functiondef(p.oid) FROM pg_proc p
  JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='app' AND p.proname='solic_json'"
```

Introspecção read-only é exatamente o uso legítimo do `db query` (o que ele NÃO faz é executar
o corpo de uma RPC gated — §6). O mesmo vale para a nota de **`DOWN`** do header: citar a
migration errada como fonte de reversão é induzir a MESMA perda na volta. Liste a **última**
definição de cada função, não a primeira — `grep -l "FUNCTION public.<nome>" supabase/migrations/`
e pegue a de número mais alto.

### Numeração de migration entre BRANCHES PARALELOS é ponto cego estrutural

Conferir `supabase/migrations/` da sua worktree **não basta** quando há outra versão em voo.
Cada árvore, isolada, parece sequencial e correta; a colisão só existe no conjunto — e o modo
de falha é **silencioso**: o CLI identifica a migration pelo **prefixo numérico**, não pelo
nome, então a segunda branch a aplicar tem o arquivo dela tratado como "já aplicado" e
**pulado**, deixando a estrutura ausente em produção sem erro nenhum.

```bash
ls supabase/migrations/ | tail -3
ls ../*/supabase/migrations/ | tail -3    # TODAS as worktrees irmãs
```

**Custou caro (v5.9.0):** a v5.8.0 tinha só a `0255` quando a v5.9.0 começou e avançou para
`0256`/`0257` no meio da implementação — a colisão nasceu depois da checagem. Por isso a
conferência é **imediatamente antes de aplicar**, não no planejamento: a outra branch se move.
Quem aplicar por último renumera. (Achado CRÍTICO do `revisor-db`; candidato a enforcement no
wrapper `db:migrate`, varrendo `.claude/worktrees/*/supabase/migrations/`.)
### Relaxar uma coluna (`DROP NOT NULL`) conta como DESTRUTIVA — e o desenho é que muda (v5.8.0)

O classificador do backup-gate (`scripts/db-gate/classificar.mjs`) casa
`/\bALTER\s+TABLE\b[\s\S]*\bDROP\b/` — **sem distinguir `DROP COLUMN` de `DROP NOT NULL` ou
`DROP CONSTRAINT`**. Qualquer um dos três torna a migration DESTRUTIVA, o que exige confirmação
humana em TTY (ADR-0131) e o agente **não alcança por construção**.

O regex está certo em ser conservador — quem tem de mudar é o desenho, não a rede. **Não
contorne** (é protocolo D5: `db push` cru pula o backup-gate). O caminho autônomo é:

1. **CREATE TABLE nova com a forma certa** (a coluna já anulável, os CHECKs certos);
2. **seed por `INSERT ... SELECT`** a partir da antiga — `INSERT` é aditivo;
3. **repontar a leitura** (`CREATE OR REPLACE VIEW`/`FUNCTION` — aditivos);
4. deixar a antiga **órfã de leitura, sem remover** (`DROP` também é destrutivo) e **registrar
   a dívida**.

Custa uma tabela redundante até uma destrutiva futura, e é barato quando ela é pequena. Na
v5.8.0 foi exatamente isso: `dre_comp_map` nasceu com `sub_chave NOT NULL` (curadoria por
migration, onde todo par tem destino) e o editor precisava do estado "sem destino";
`financeiro.dre_comp_par` nasceu anulável, a leitura repontou, e a antiga ficou como fonte do
seed e alvo do teste de paridade contra os anexos do briefing.

⚠️ Ao repontar por `CREATE OR REPLACE VIEW`, a lista de colunas (nomes, ORDEM e tipos) tem de
ser idêntica, senão o `REPLACE` falha — e **redeclare** `REVOKE`/`GRANT` mesmo sabendo que o
Postgres preserva as ACLs (precedente 0197/0206): o dia em que aquilo virar `DROP`+`CREATE`, o
default privilege do Supabase abre `anon` em silêncio.

### Ampliar a lista de um `CHECK` existente também é DESTRUTIVA — a feature nasce FALHANDO FECHADA (v6.4.0)

Acrescentar um valor a um `CHECK ... IN (...)` (ex.: a sexta base de ingestão em
`ingestao.carga`/`ingestao.promocao`) exige `ALTER TABLE ... DROP CONSTRAINT` + `ADD CONSTRAINT` — o
mesmo regex do classificador da seção acima. Não há como ampliar sem o par. O desenho que fecha:

1. **Tudo o mais é aditivo** e vai na migration normal (tabelas novas, RPCs novas, o ramo novo nas RPCs
   que já aceitam a lista) — aplicada pelo caminho autônomo.
2. **O par `DROP`/`ADD` vai sozinho num patch em `supabase/patches/`** (FORA de `supabase/migrations/`,
   senão o `db push` o empurra junto do pendente — §1), aplicado pelo humano em TTY, com o corpo da
   volta (DOWN) no próprio arquivo.
3. **Até o patch, a funcionalidade falha FECHADA**: a abertura da carga é recusada pelo `CHECK` antigo,
   nada é gravado, as bases anteriores seguem iguais. O header da migration aditiva declara a
   dependência. Precedente: v6.4.0, `supabase/patches/contas_receber_checks_ingestao.sql`.
4. Ao copiar o patch para `migrations/`, o teste que lê a lista por NOME de arquivo
   (`bases-paridade.test.ts`) é reapontado para a migration nova.

### Tabela sob o diário com DESFAZER de exclusão: PK `bigserial`, NUNCA `IDENTITY` (v6.4.0, 0296)

`financeiro.reverter_diario` (0268), no ramo D (desfazer uma EXCLUSÃO), reinsere a linha só com as colunas
de `is_identity = 'NO'`. Com `GENERATED ... AS IDENTITY` o `id` fica de fora: a linha volta com **id
novo**, a entrada D antiga continua "desfazível" (a linha de id antigo segue ausente) e **um segundo
desfazer REINSERE o registro — duplica, e infla todo total**. Com `bigserial` o `id` volta do snapshot e o
segundo desfazer é recusado ("já existe uma linha com o id …"). Provado em ensaio em transação revertida.
Regra: tabela que entra no diário (`fn_diario_alteracoes`) com reversão por `reverter_diario` usa PK
`bigserial` (molde `dre_comp_par`/`gerencial_lancamentos`). Achado do `implementador` na 0296 — o
contrato da spec dizia IDENTITY.

### RPC que devolve `json`: chave NOVA é `CREATE OR REPLACE` aditivo; tirar chave é destrutiva pós-deploy (v6.5.0, 0301/0303)

O front lê o `json` por um Zod `z.object` NÃO estrito, que descarta chave extra. Então **acrescentar** chave
numa RPC viva não quebra o front que está no ar: `CREATE OR REPLACE` com a mesma assinatura, aplicado antes do
merge, sem nome `_v2` que fica para sempre. **Tirar** ou **mudar o sentido** de chave quebra o front no ar
(o Zod recusa a falta) — isso vai numa destrutiva aplicada DEPOIS do deploy, partindo do catálogo vivo.
Prova obrigatória do "nada mudou": ensaio em transação revertida que compara, chave a chave, a saída antes ×
depois (a 0301 fez isso para as 7 leituras da página Geral).

### Série derivada de foto por carga: lacuna quando o DETALHE some, nunca zero (v6.5.0, inv. 8)

`financeiro.contas_receber_foto` (o detalhe por título de cada carga) ainda não tem retenção decidida, e a
evolução semanal de `get_geral_recebiveis` depende dele para o vencido. Regras: (1) número que a foto da carga
já guarda (`contas_receber_foto_carga.inadimplente_*`) sai DALI, imune a poda; (2) a semana cujo detalhe não tem
mais todos os títulos em aberto que a foto contou SAI da série (a UI mostra lacuna), em vez de agregar zero;
(3) antes de ligar qualquer limpeza do detalhe, persistir o agregado semanal (vencido por carga). Achado MÉDIO
do `revisor-db` na 0301: `LEFT JOIN` + `count(…) FILTER` sobre detalhe podado devolve zero com cara de dado.

### Erro de `NOT NULL` (23502) em staging vaza a LINHA INTEIRA no `DETAIL`

Violação de `NOT NULL` devolve `DETAIL: Failing row contains (...)` com **todos os campos da linha** — em
base com dado pessoal, o erro da carga viraria vazamento. A RPC de lote (`inserir_lote_staging_*`) valida
os campos obrigatórios **antes** do `INSERT` e reprova citando só a **posição no lote e o nome do campo**
(`22023`, `LOTE_LINHA_INVALIDA` — 0295), nunca o conteúdo. Vale para qualquer RPC que receba linhas de
arquivo com PII.

### `CHECK` com `CASE` sobre enum: sem `ELSE false` é FAIL-OPEN

Um CHECK que valida "quais campos cada tipo exige" é natural escrever como `CASE tipo WHEN
'a' THEN <predicado> WHEN 'b' THEN … END`. **Sempre fechar em `ELSE false`.**

`CASE` sem `ELSE` devolve **NULL** para um valor que nenhum ramo cobre — e **CHECK que avalia
NULL é considerado SATISFEITO** pelo Postgres (a semântica é "rejeita só quando é
comprovadamente falso"). O resultado: acrescentar um valor ao enum sem escrever o ramo
correspondente faz a constraint **aceitar qualquer combinação** de campos para aquele valor.
A defesa que parecia estar ali some sem erro nenhum.

```sql
CONSTRAINT mov_destino_por_tipo CHECK (
  CASE tipo
    WHEN 'transferencia' THEN area_destino_id IS NOT NULL AND detentor_destino_id IS NOT NULL
    ...
    ELSE false      -- ⬅ tipo novo sem ramo TRAVA o INSERT, em vez de passar batido
  END
)
```

O par que realmente protege é **enum fechado + um ramo por valor + `ELSE false`**. E se o mesmo
contrato viver espelhado no TS (um mapa que decide quais campos o formulário mostra), a paridade
precisa de **teste** lendo o SQL aplicado — comentário "as duas pontas mudam JUNTAS" não reprova
nada. Precedente: v5.6.0, `paridade-sql.test.ts` compara enums, exigência por tipo e mapa de
status derivado contra as migrations `0247`/`0248`.

⚠️ Esse teste lê a migration **por nome de arquivo**. Como migration aplicada é registro
imutável, uma alteração futura do objeto vem numa migration NOVA — e o teste continuaria
aprovando um espelho obsoleto até alguém apontar os caminhos para ela. Deixar o aviso no
próprio teste.

### Migration que muda ESTRUTURA/DADO: prove o invariante ANTES de escrever o SQL

Quando a migration reorganiza dado existente (mover bloco de lugar, fundir agrupadores,
recategorizar), o que autoriza a aplicação é um **invariante**: "tal número não pode mudar".
Três coisas, nesta ordem, e nenhuma delas escreve em produção:

1. **Prove em FORMA FECHADA.** Se a transformação é aritmética, escreva a álgebra. Na v5.7.0:
   `RAIR' = (LL − IMOB) + INV + IMOB = RAIR` ⇒ `ΔREX = 0` — o imobilizado muda de lugar
   *dentro da mesma soma*, e a soma é indiferente à ordem das parcelas.
2. **MEÇA read-only** o estado atual (uma chamada REST por período) e confronte com a
   previsão. Se a álgebra e a medição concordam, o ensaio acabou.
3. **Só então escreva o SQL**, e deixe um script que capture antes/depois e **reprove** se o
   invariante mover (modelo: `scripts/dre-oracle.mjs`).

Isso **dispensa o ensaio em transação revertida** contra produção — que é o reflexo natural
quando não há staging (§1), mas é escrita (ainda que desfeita) para obter uma garantia que
uma leitura já dava. ⚠️ Se o invariante envolve o **período corrente**, ele é alvo móvel (o
previsto amadurece todo dia): só um par antes/depois tirado **no ato da aplicação** prova algo.

### Simule os regexes da migration contra o dado VIVO antes de entregá-la

Migration que faz `UPDATE … WHERE coluna ~ 'regex'` ou `regexp_replace` acerta um conjunto
que **ninguém contou**. Puxe o estado vivo por REST e rode o MESMO regex em script antes de
entregar: quantas linhas casam, quais são, e como cada uma fica depois.

**Custou caro na v5.7.0:** o briefing dizia "os **18** overrides `(-)` perdem o prefixo". São
**12** — os outros 6 eram overrides de *capitalização*, que o próprio briefing mandava manter.
A simulação pegou isso antes de o arquivo ir para o TTY; sem ela, a reconciliação fail-closed
teria abortado a aplicação na frente do humano, ou pior, passado com o conjunto errado.
Vale também para o caminho inverso: confirme que **nenhuma** linha fora do alvo casa.

### Coluna VOLÁTIL numa checagem de conflito: compare sem ela

Checagem de conflito otimista do tipo "a linha ainda está como eu a deixei?" que compara a
linha **inteira** contra um snapshot é frágil sempre que **a própria operação que você vai
fazer altera uma coluna** — carimbo de tempo, token de trava, contador. A classe é "coluna
volátil": ela avança por desenho (BEFORE trigger, `DEFAULT now()`), então dois passos
consecutivos da mesma operação nunca se reconhecem, e o guard reprova o que não é conflito.

**Custou na v5.7.0 e fechou na v5.9.5 (`0268`).** `reverter_diario` (`0206`) percorria o lote
em `ORDER BY id` ASC e comparava `to_jsonb(linha)` inteiro com `dados_depois`. Um lote que
tocava a mesma linha duas vezes (só migrations fazem isso — a `0251`, 43 toques para 38 linhas,
era o único em toda a base) abortava sem reverter nada. Duas camadas, e a segunda só apareceu na
**prova em transação revertida**: (a) ASC conferia primeiro a entrada antiga, cujo `dados_depois`
é um estado intermediário → DESC resolve a ordem; (b) mesmo em DESC, o primeiro passo restaura o
conteúdo mas o BEFORE trigger carimba `atualizado_em` novo, e o segundo passo acusava conflito.
A correção compara `(v_atual - c_volateis) IS DISTINCT FROM (dados_depois - c_volateis)`, com
`c_volateis CONSTANT text[] := ARRAY['atualizado_em']` — **constante única no corpo**, para que a
lista de "o que ignorar" não exista implícita e repetida em três lugares.

Regras que ficam:
- Ao escrever um guard "linha ainda igual?", pergunte **o que a minha própria operação vai mudar
  nessa linha** e tire isso da comparação — e só isso. O que a operação NÃO toca (aqui:
  `atualizado_por` de `patrimonio.ativo`, conteúdo de negócio) fica dentro, senão o guard afrouxa.
- **Veja o guard reprovar antes de corrigi-lo**, com o corpo atual, em transação revertida
  (`pg`, `BEGIN … ROLLBACK`, um `SAVEPOINT` por cenário): guard que não foi visto vermelho não
  vale; e foi essa prova que revelou a camada (b), invisível no raciocínio sobre a ordem.
- **Guarda que deixa de REPROVAR uma linha para IGNORÁ-LA abre o caso-limite "todas ignoradas"**
  (v6.2.3, 0291 — venda sem setor). Com pipeline de substituição completa, carga em que nada sobra
  passa na validação e a promoção esvazia o fato. Junto do afrouxamento vai a guarda "nenhuma linha
  passa no predicado ⇒ reprova" — e o ensaio revertido inclui esse cenário (achado ALTO do `revisor-db`).
- Trocar a ordem de um loop que compara contra snapshot é mudança de **semântica**, não de
  performance: enumere os chamadores que passam array (aqui 6 — DRE caixa/competência e
  Gerencial, `desfazer_lote`/`_linha`) e prove que quem passa um id só é indiferente.
- O teste permanente disso vive em `src/lib/dre/reverter-diario.test.ts` (escreve-e-reverte
  contra produção a cada `npm test`; pulado sem `SUPABASE_DB_URL`). Reprovar a próxima
  `CREATE OR REPLACE` escrita da migration de ORIGEM é o caso "catálogo vivo" dele.

---

## 6. Verificação pós-push

Testar toda RPC nova via REST com a **service role key** antes de considerar pronto:

```bash
curl -s -X POST "https://<project-ref>.supabase.co/rest/v1/rpc/<fn>" \
  -H "apikey: $SVCKEY" -H "Authorization: Bearer $SVCKEY" \
  -H "Content-Type: application/json" -d '{...}'
```

⚠️ Em script, a `NEXT_PUBLIC_SUPABASE_URL` do `.env.local` termina em `/rest/v1/`: monte a base com
`new URL(process.env.NEXT_PUBLIC_SUPABASE_URL).origin`. Concatenar o caminho em cima dela dá `PGRST125`/404 —
que, no meio de um incidente, parece banco fora do ar (v6.6.3, 11/12).

### Migration aplicada ⇒ regenerar o baseline de schema, no MESMO commit (v6.0.0/M8)

`supabase/baseline/schema-v6.json` é o retrato versionado do catálogo de produção nas partes do
projeto (tabelas/colunas/constraints/índices/policies/triggers, views, funções por assinatura com
hash do corpo, as roles `verificador`/`ingestor` com a allowlist efetiva, `cron.job` com hash do
comando, extensões). O teste `schema-baseline` compara o vivo com o arquivo e reprova qualquer
diferença, nomeando-a. Depois de `npm run db:migrate`: `npm run db:baseline` e commitar o JSON
junto da migration — mesma régua do `database.ts` (ADR-0173).

**Não é só migration que muda o retrato.** Operação legítima que altera catálogo por RPC também
exige regenerar na hora: ligar/desligar o vigia (`ingestao_vigia_definir`) ou qualquer cron
(`cron.alter_job`) muda o `active` que o baseline guarda — a ativação da M9 inclusa. Mesma regra:
fez, regenera e commita.

Vermelho no teste tem duas causas, e elas se tratam diferente: (a) migration aplicada (ou cron
ligado) sem regenerar — regenerar; (b) **mudança no banco fora de migration** (SQL editor do Dashboard, `db
query`, função reescrita à mão) — é o drift que o teste existe para pegar; **ler a lista antes de
regenerar**, porque regenerar às cegas aceita a mudança. Schema novo precisa ser declarado na
lista do módulo (`scripts/schema-baseline/snapshot.mjs`), senão o teste reprova — foi uma lista
fixa desatualizada que deixou quatro schemas fora do backup-gate (achado da M8).

Por que JSON e não `supabase db dump --schema-only`: o dump roda num container Docker, e o
arquivo SQL exigiria parsear texto para comparar. As queries de catálogo são as mesmas das
sondas; o dump fica como companheiro legível opcional.

### REST com `service_role` EXECUTA o corpo da RPC — `db query` não substitui isso

A verificação REST com `service_role` **executa de verdade o corpo** da função (o
`service_role` é o ramo *trusted* de `exigir_acesso`) — é isso que pega erro de **runtime**
dentro do corpo. **Introspecção via `npx supabase db query` NÃO substitui essa verificação**:
o `db query` roda num papel sem JWT e não-superusuário, então `exigir_acesso` **nega a
chamada antes do corpo rodar** — e mascara qualquer erro que estivesse lá dentro.

**Custou caro:** `gerencial_historico_lotes` foi para produção com `max(usuario_id)` na
v5.2.1 — o Postgres **não tem `max()`/`min()` para `uuid`** (precisa agregar via `::text`),
mas o smoke feito por `db query` parou no gate de acesso e nunca chegou a executar o corpo; o
erro só apareceu na tela do usuário. Fix na migration 0203. **Regra prática:** para verificar
qualquer agregado dentro de uma RPC gated, execute-a via REST/`service_role`, não só via
introspecção.

### Provar comportamento de RPC que ESCREVE: transação revertida contra produção, com contrato

O caso de contrato normal lê o **catálogo** (`pg_get_functiondef`) e afirma que o texto da
função tem o que deve ter — ele **não vê comportamento**. Quando o defeito só se manifesta
escrevendo (v5.9.5: a coluna volátil de `reverter_diario` era invisível no texto e só apareceu
ao executar a cadeia), é **aceito escrever contra produção dentro de `BEGIN … ROLLBACK`**.
É padrão, não exceção (decisão de método, 10/09/2026) — mas com **contrato obrigatório**:

- **uma transação por caso** (`it`), nunca uma para o arquivo — fixture em `beforeAll` é
  escrita fora de transação;
- `describe.skipIf(!process.env.SUPABASE_DB_URL)` — offline, o gate pula em vez de quebrar;
- **linhas escolhidas dinamicamente** (`SELECT … LIMIT n`), nunca id fixo;
- **chave sintética identificável** no dado escrito — padrão `ZZ_TESTE_<migration>` —, para
  que um resíduo, se um dia sobrar, seja reconhecível e apagável;
- **`SET LOCAL lock_timeout`** na transação: sem isso, duas suítes concorrentes em worktrees
  diferentes **travam** disputando lock de linha até o timeout do runner, em vez de falhar
  rápido (achado MÉDIO do `revisor` na v5.9.5);
- `SAVEPOINT` em volta da chamada que pode falhar, para o erro não derrubar a transação do
  caso antes de você conferir o estado;
- **nenhum `COMMIT`**.

**Extensão do padrão: ensaiar a MIGRATION ainda não aplicada, não só a RPC já viva (v6.0.0/M9,
0285).** Nada impede que a própria transação revertida contenha um `CREATE OR REPLACE FUNCTION` com
o CORPO NOVO — o que a migration ainda não aplicada faria — antes de chamar a função: a chamada
seguinte já exercita a versão corrigida contra o dado real de produção, e o `ROLLBACK` desfaz também
esse `CREATE OR REPLACE`, sem deixar rastro no catálogo. É a forma de achar o PRÓXIMO erro antes do
usuário, em vez de aplicar a correção e torcer. Foi assim que o parser de `NA`/número de parcela da
base Operação (0285) foi validado antes de ir para produção.

**E com o DADO do oráculo carregado na mesma transação (v6.5.1, 0304/0306).** Quando o oráculo é um arquivo
de um dia específico (fixture) e não o que está em produção, carregue-o DENTRO da transação revertida
pelas próprias RPCs de carga (`limpar_` → `inserir_lote_` → `promover_carga_*`, com os adaptadores reais
do app), aplique o corpo da migration ainda não aplicada e só então chame a leitura nova — com
`set_config('request.jwt.claims', '{"role":"service_role"}', true)` para passar o `exigir_acesso`. Na
v6.5.1 isso provou, antes do push, o rateio e a DRE por centro ao centavo contra o protótipo, a paridade
linha a linha com `get_dre_mensal` e o tempo da chamada. Dois cuidados: (1) se a promoção precisa de um
CHECK que só um patch destrutivo amplia, amplie-o DENTRO da transação (o ROLLBACK desfaz) e com
`lock_timeout` curto; (2) **regra que reproduz um protótipo se pina ANTES do SQL**, por engenharia reversa
offline com as mesmas fixtures (a da identificação de antecipações bateu 3.186/3.186 só depois de achar o
desempate por Número e a regra "taxa vai à antecipação mais antiga") — o ensaio confirma, não descobre.

⚠️ **Sequência não volta no `ROLLBACK`.** Um ensaio que INSERE numa tabela de PK `IDENTITY`/`serial` consome
números mesmo revertido. Em tabela cujo id o usuário VÊ (o "Nº" de solicitação), cada rodada abre um buraco na
numeração (v6.5.3: o ensaio da 0309 rodou 4 vezes e a próxima solicitação real pulou números). Rode o ensaio o
mínimo de vezes, ou crie a fixture em tabela sintética, e registre o salto no out-briefing.

🔴 **Ensaio revertido PESADO derrubou a produção (v6.6.3, 11/12/2026).** `ROLLBACK` desfaz o dado, não o custo:
cada linha escrita gera WAL e I/O no disco de produção, que tem orçamento. O ensaio da 0325 copiava as cinco bases
financeiras numa ÚNICA transação (~800 MB de WAL por rodada); duas rodadas seguidas em horário de uso deixaram o
banco lento (conexão 9 s, pooler de sessão esgotado), a sessão do 2º ensaio ficou presa no `ROLLBACK`
(`pg_cancel_backend`/`pg_terminate_backend` não a tiraram) e a produção parou de atender por ~1h48 (PostgREST
`PGRST002`, `pg_cron` com `job startup timeout`), até o restart pelo Yan no painel. O disco não encheu — foi I/O.
Regras para ensaio que ESCREVE volume (cópia/regeneração de base inteira, não o caso de contrato de uma linha):
- **por base, uma transação curta por base** — nunca todas numa só; o que a migration faz junto se prova em partes;
- **`statement_timeout` curto em cada comando** (60–180 s conforme o medido) e
  `idle_in_transaction_session_timeout` (300 s): o ensaio morre sozinho em vez de segurar o banco;
- **um por vez, fora do horário de uso**, e só depois de ler o custo do anterior (WAL de `pg_current_wal_lsn()`
  antes × depois);
- **se o anterior ainda não sumiu de `pg_stat_activity`, não rode o próximo** — sessão presa no `ROLLBACK` não sai
  por cancel/terminate; com o pooler de sessão cheio, o de transação (porta 6543) ainda entra para olhar;
- o ensaio mede o custo que a função vai ter em produção — registre-o (é insumo de decisão de cadência).
Molde: `~/projects/relatorios-janus/sonda-v6-6-3/ensaio-0325-v3.mjs` (duas transações, 30 s, 10/10).

Referência viva: `src/lib/dre/reverter-diario.test.ts` (0268). **Enforcement:**
`src/lib/sonda-teste-escreve-banco.test.ts` — **allowlist**: TODO `src/**/*.test.ts` que obtém o
driver `pg` é alvo e precisa de `BEGIN`/`ROLLBACK`/`lock_timeout`/`skipIf` sem `COMMIT`, a menos
que se declare **somente-leitura** (e prove: sem SQL de escrita, sem `BEGIN`). Não é blacklist de
INSERT/UPDATE porque o texto do teste não mostra o que uma FUNÇÃO grava por dentro —
`SELECT fn_que_grava()` sem transação passaria (achado CRÍTICO do `revisor` na v5.9.6). O que a
sonda **não** vê e fica para o `revisor-db`: chave sintética, `SAVEPOINT`, e se cada escrita está
DENTRO do `BEGIN` (ela prova presença do contrato, não fluxo).

**Exceção conhecida, listada na sonda:** `contrato-api-externa.test.ts` (v5.4.0) testa a API
externa ponta a ponta por HTTP — a fixture precisa estar **commitada** para o PostgREST vê-la, e
é apagada em `afterAll`. Não cabe em transação por desenho; fica visível, não escondida.

**Gatilho de reavaliação:** à **terceira ou quarta RPC** testada assim, reabrir a decisão de
**ambiente de teste próprio** (staging/branching — §1). Este caminho é para quando escrever é a
**única** prova, não para conveniência. A contagem é **mecânica**: a sonda mantém a lista fechada
`ESCREVEM_E_REVERTEM_HOJE` e reprova quando um arquivo novo entra — aí se atualiza esta seção e
se avalia o gatilho.

🔴 **O gatilho FOI TOCADO na v5.11.0 e a decisão está aberta.** Hoje são **cinco**:
`reverter-diario` (0268), `virada-paridade` (0181, v5.1.4), `estante-rpcs` (0271/0272, v5.11.0)
e `promover-carga-checksum` (0278, v6.0.0/M5) em transação revertida, mais `contrato-api-externa`
como exceção commitada.

O 4º entrou com uma justificativa que **não** é conveniência, e é ela que precisa entrar na
reavaliação: por REST com `service_role` as travas de permissão da Estante
(`DEVOLUCAO_DE_OUTRO`, `PERMISSAO_NEGADA`) são **inalcançáveis** — o `service_role` faz bypass do
`exigir_acesso` e `app.uid_jwt()` devolve NULL. A única forma de exercitar o ramo de recusa por
permissão é conexão direta assumindo identidade via `SET LOCAL request.jwt.claims`. Ou seja: o
argumento a favor do ambiente próprio ficou **mais** forte, não menos — um ambiente de teste com
usuários controlados resolveria isso sem escrever em produção.

O 5º (`promover-carga-checksum`, v6.0.0/M5) é o ensaio de `CHECKSUM_FALHOU`/base-intacta que
antes só rodava à mão contra produção — o mesmo caso, agora permanente. O dono do produto optou
por **commitar esta prova** e manter a discussão do ambiente de teste próprio **em aberto**, não
por encerrá-la: o gatilho segue **tocado**, a reavaliação continua pendente, e o argumento do
parágrafo anterior (as travas mais interessantes de testar são as que o `service_role` não
alcança) permanece de pé.

### Quem se conecta por `SUPABASE_DB_URL`: hoje são DOZE, e quem só lê trava a sessão

`SUPABASE_DB_URL` é a conexão **direta** com produção (pooler em session mode, ADR-0119) — fora do
PostgREST, fora de `exigir_acesso`, com o papel dono do banco. Até a v5.10.3 esta seção contava
"três arquivos" (os testes que escrevem) e era lida como se fosse o inventário **da credencial**;
os consumidores reais eram **cinco**, e dois deles não eram teste nem escrita-e-reversão.

⚠️ **Esta tabela já derivou uma vez, em silêncio** (achado da v6.0.0/M5): ficou em "cinco" enquanto
`estante-rpcs.test.ts` entrou na v5.11.0 e `promover-carga-checksum.test.ts` na v6.0.0 — dois
consumidores a mais sem ninguém notar, porque nenhuma sonda conta ESTA lista (a
`sonda-teste-escreve-banco.test.ts` fiscaliza a lista de quem escreve, não este inventário). É a
mesma classe de defeito que a v5.10.3 já registrou: **contagem em prosa deriva**. Quem acrescentar
um consumidor atualiza aqui, e quem ler não deve confiar no número sem conferir.

Como conferir em dez segundos, que é mais barato do que acreditar:
`grep -rl SUPABASE_DB_URL src/ scripts/ supabase/` — descontando as duas sondas, que só VARREM a
string e não abrem conexão. (Esta nota nasceu errando: a primeira correção desta tabela, feita na
M5, escreveu "oito" de cabeça e o grep devolveu nove.)

| Consumidor | Classe |
|---|---|
| `src/lib/dre/reverter-diario.test.ts` | escreve-e-reverte (0268) |
| `src/lib/monde/virada-paridade.test.ts` | escreve-e-reverte (0181) |
| `src/lib/estante/estante-rpcs.test.ts` | escreve-e-reverte (0271/0272, v5.11.0) |
| `src/lib/ingestao/promover-carga-checksum.test.ts` | escreve-e-reverte (0278, v6.0.0/M5) — checksum contra o gravado |
| `src/lib/api-externa/contrato-api-externa.test.ts` | exceção: fixture **commitada**, limpa em `afterAll` |
| `src/lib/rpc-contrato.test.ts` | **somente leitura** (catálogo + `app.areas_do_setor`) |
| `src/lib/ingestao/credencial-ingestor.test.ts` | **somente leitura** (`has_function_privilege` da role `ingestor`) |
| `src/lib/ingestao/sonda-leitores-vendas-excel.test.ts` | **somente leitura**: todo leitor de `raw.vendas_excel` no catálogo está na lista fechada (v6.0.0/M7a, 0283) |
| `src/lib/schema-baseline.test.ts` | **somente leitura**: catálogo vivo × `supabase/baseline/schema-v6.json` (v6.0.0/M8) |
| `scripts/schema-baseline/gerar.mjs` | **somente leitura**: gera o baseline de schema (`npm run db:baseline`, v6.0.0/M8) |
| `scripts/credencial/derivar-allowlist.mjs` | **somente leitura**: resolve nome de RPC em assinatura no catálogo (v6.0.0/M1) |
| `scripts/db-gate/lib.mjs` | infra do backup-gate: `COPY OUT` do backup e `COPY IN` da recuperação |

**Regra (v5.10.3): consumidor de somente leitura abre a conexão travada.** Primeiro comando depois
do `connect()`:

```ts
await c.query('SET SESSION CHARACTERISTICS AS TRANSACTION READ ONLY')
```

Não é documentação de intenção — é o Postgres recusando qualquer escrita naquela conexão
(`cannot execute ... in a read-only transaction`), **inclusive a que uma FUNÇÃO faria por dentro**,
que é precisamente o que a leitura do texto do teste não enxerga (é o mesmo argumento que fez a
sonda ser allowlist, e não blacklist de `INSERT`/`UPDATE`). `CHARACTERISTICS` e não
`SET TRANSACTION`: vale para toda transação implícita da sessão, sem exigir um `BEGIN` — e abrir
`BEGIN` num bloco de leitura contradiria a própria declaração. Precedente: a medição do baseline da
v5.4.5. Infra que escreve por desenho (o backup-gate) não trava — **declara-se**.

**Enforcement das duas coisas:** `src/lib/sonda-teste-escreve-banco.test.ts` também mantém o
inventário de `process.env.SUPABASE_DB_URL` **fechado** — varre `src/`, `scripts/` e `supabase/`, e
cada consumidor tem de estar em uma das quatro listas (`ESCREVEM_E_REVERTEM_HOJE`,
`EXCECOES_CONHECIDAS`, `INFRA_DECLARADA`, `SOMENTE_LEITURA`); quem não escreve-e-reverte e não é
infra declarada precisa da trava. Consumidor novo, ou trava removida, reprova a suíte nomeando o
arquivo. A tabela acima só deriva outra vez se alguém mexer nas duas — que é o ponto: a contagem
deixou de ser prosa.

---

## 7. RPC que "já existe e aceita o parâmetro certo" pode ter a SEMÂNTICA errada

Reuso é a preferência do projeto ("adotar/estender > construir"), mas **granularidade e
assinatura compatíveis não garantem FILTRO compatível**. Antes de reusar uma RPC para um
número que vai aparecer **lado a lado com outro na mesma tela**, a pergunta certa não é "essa
RPC serve?" — é **"ela aplica o MESMO filtro que o número vizinho?"** E isso se responde com
**uma query de verificação**, não lendo a assinatura da função.

**Custou caro (v5.3.1):** `get_decomposicao_categoria` tinha exatamente o par `p_from`/`p_to`
que a tela de Decomposição precisava — e ainda assim **somava `previsto` junto do
`realizado`** (com competência RETROATIVA, porque título vencido em aberto entra pelo
vencimento) e **ignorava o de-para curado** (`dre_categoria_map`, 20 das 130 categorias
re-parenteadas, mais as excluídas). Medido: R$ 4,3 Mi de "previsto" indevido e −R$ 30 mil de
transferência interna dentro da janela em questão. Reusar sem medir teria produzido duas
somas vizinhas na mesma tela, ambas plausíveis, discordando entre si sem explicação — o pior
erro possível num demonstrativo financeiro.

**Corolário:** quando duas RPCs precisam CONCORDAR entre si, essa igualdade vira **caso de
contrato** (`rpc-contrato.test.ts`), não uma nota de rodapé — senão a próxima "otimização" em
uma delas quebra silenciosamente a outra, e isso só aparece na tela do usuário. Ver skill
`contrato-rpc-front` para o lado do teste de contrato.

---

---

## 8. Série de dado EXTERNO: o período corrente costuma vir PARCIAL

Toda série pública de indicador (CDI/SGS do BACEN, e provavelmente qualquer outra) publica o
**período corrente acumulado até hoje**, não fechado. Ingerir isso sem pensar grava um valor que
não é comparável com os anteriores.

**Custou uma migration corretiva (v5.5.0):** o SGS devolveu ago/2026 = **0,21%** — o acumulado de
sete dias corridos, quando o mês fechado vale ~1,15%. O estrago **não ficou no mês corrente**: a
regra de projeção da métrica repetia a **última taxa conhecida** sobre todos os meses futuros,
então o parcial virou a taxa de *todo o futuro* e o indicador projetado inteiro saiu **cinco vezes
menor** — plausível o bastante para ninguém desconfiar olhando a tela.

**Regras:**
- **Descartar o período ainda aberto na ingestão**, e decidir o "hoje" pelo fuso de **São Paulo**,
  não pelo do runtime: em UTC, entre 21h e a meia-noite do último dia do mês, um mês ainda ABERTO
  é lido como fechado (o erro apareceria uma vez por mês, por poucas horas — indetectável).
- **Filtrar TAMBÉM na leitura.** Só a escrita não basta: o dado ruim já gravado só sairia com
  `DELETE` (destrutivo, humano em TTY). Com o filtro na leitura ele fica inerte e se autocorrige
  quando o período fechar. É a mesma lição da v5.4.5 — **filtro de negócio mora na leitura**.
- **Guardar fração decimal, nunca percentual** (`0.0122`, não `1.22`): um `/100` espalhado pelo
  código é a próxima divergência.
- **Guard de faixa não substitui a constante certa.** A série 4392 é o MESMO CDI, anualizado; um
  teto de plausibilidade pega a troca nos níveis de taxa de hoje, mas não pegaria com CDI anual a
  4% a.a. Quem garante a série é a constante documentada.

### 8.1 Sombra × upload: o upload é foto até o DIA da exportação (v6.6.4, 0329)

Uma base reconstruída pela API (as `monde.sb_*`) comparada ao upload tem de **cortar no mesmo dia** que o arquivo.
O Demonstrativo é exportado com emissão **até o dia da exportação**. A sombra ia até o fim do mês e levava as contas
já lançadas com emissão futura (folha, pró-labore, DAS), o que deu 38 divergências "reais" no mês em curso. Medido:
cortando em `emissao <= dia da exportação`, 56/58 iguais; um dia antes, 50/58.

**Regras:**
- A regeneração corta em `<= hoje (SP)`. Assim, ao ligar a chave, o mês corrente fica como o do upload de hoje.
- A conferência trata como **trânsito** a data entre o dia da exportação e o dia da regeneração (`LEAST/GREATEST`
  dos dois dias). Quando os dias coincidem, nada muda.
- Antes de concluir "regra nova", **meça a diferença contra o valor das contas de data futura**: bater ao centavo é a
  prova.

### 8.2 Lista paginada por cursor: um item ruim não pode travar a passada (v6.6.4)

Em lista sem filtro incremental, lida em passadas com cursor (`/refunds`: 208 páginas), um transform que **lança** num
item repete a falha na mesma página a cada tick, **para sempre**. Custou 1,5 h de carga parada: 89 de 10.388 reembolsos
vinham com `issue_date: null`.
- Campo **ausente** (null, vazio, só espaços) cuja semântica é "não conta" sai **contado** (`sem_emissao`), não lança.
  Meça antes qual tratamento bate com o oráculo: aqui, excluir dava 107/108; usar o vencimento, 92/108.
- Olhe esse campo **antes** de validar os demais: o item que nunca conta não pode travar. A detecção de mudança de
  formato continua nos itens que contam.
- Conteúdo **malformado** (presente e inválido) segue lançando: é sinal de mudança de formato.

## 9. `WITH RECURSIVE` não é inlineada — e isso decide onde ela pode ser usada

O planner do Postgres **nunca** inlineia uma CTE recursiva. Consequência prática: uma view
recursiva joinada dentro de uma RPC de listagem **não recebe pushdown de filtro** — ela é
calculada por inteiro em TODA chamada, mesmo quando o `WHERE` externo restringe a uma linha.

Injetar uma numa RPC **já viva em produção** é, portanto, decisão de latência, não de estilo — e
não há como medi-la antes do push, porque não existe staging (§1) nem Postgres local.

**O padrão que resolve isso sem staging (v5.5.0):** **sequenciar a aplicação**.
1. Aplicar primeiro só o que é **superfície 100% nova** (tabela, view, RPCs novas). Risco zero:
   nenhuma tela consome ainda.
2. **Medir contra produção** via REST/service_role, cronometrando a RPC que percorre a estrutura
   nova, e confrontar com o teto do role (§3).
3. Só então aplicar o `CREATE OR REPLACE` que liga aquilo no caminho vivo — com o número livre
   **daquele momento** e o rollback engatilhado.

O arquivo do passo 3 espera **fora de `supabase/migrations/`** (em `supabase/patches/`, sem
número): o `db push` empurra todo o conjunto pendente da pasta, então deixá-lo lá aplicaria os
dois juntos e anularia o sequenciamento — o mesmo mecanismo da regra de destrutiva em §1.

**Medido na v5.5.0:** a view recursiva sozinha custou 1836 ms frio / 418 ms quente (239
operações); a RPC da Lista foi de 2304 → **2660 ms frio** com ela dentro, contra um teto de
8000 ms. Ou seja: a soma ingênua dos dois superestimava (o planner compartilha trabalho), e a
medição evitou tanto o incidente quanto uma otimização desnecessária.

**Materializar é a saída óbvia e tem um custo escondido:** `MATERIALIZED VIEW` **não aceita**
`CREATE OR REPLACE` (v5.4.5), então toda alteração futura da definição vira `DROP`+`CREATE` —
destrutiva, com humano em TTY. Para métrica recém-nascida isso congela a evolução. Se a
materialização for mesmo necessária, manter a **definição** numa view comum e a materializada
como `SELECT * FROM` ela preserva a alterabilidade por REPLACE.

### 9.1 Árvore de fórmulas: expanda em FOLHAS SIGNADAS (v5.8.0)

Quando uma hierarquia guarda a fórmula de cada agregação como referência a outras chaves
(`dre_bloco.formula`, `dre_comp_bloco.formula`), há uma armadilha de ordem: as fórmulas podem
apontar para as **duas direções**. Um cabeçalho referencia os subgrupos que vêm **depois** dele
(`RB_H@10 = RV@20 + REEMB@30`); um totalizador referencia chaves **anteriores**
(`ROL@50 = RB_H@10 + IMP_H@40`). Não existe, portanto, um passe único por `ordem` que resolva
tudo — e "resolver em 2 ou 3 passes conforme o tipo" é frágil, porque amarra o código à forma
atual da árvore, que é DADO.

**O padrão:** uma view que expande cada chave na sua combinação **signada de FOLHAS** (blocos com
`formula IS NULL`, que somam as próprias categorias). Depois disso, o valor de qualquer bloco é
uma combinação linear das folhas, e a expansão depende só da árvore — não do período.

```sql
WITH RECURSIVE termo(raiz, chave, sinal, profundidade) AS (
  SELECT b.chave, b.chave, 1, 0 FROM <arvore> b
  UNION ALL
  SELECT t.raiz, f.ref, t.sinal * f.sinal, t.profundidade + 1
  FROM termo t
  JOIN <arvore> b ON b.chave = t.chave AND b.formula IS NOT NULL
  CROSS JOIN LATERAL (
    SELECT CASE WHEN e.v LIKE '-%' THEN substr(e.v,2) ELSE e.v END,
           CASE WHEN e.v LIKE '-%' THEN -1 ELSE 1 END
    FROM jsonb_array_elements_text(b.formula) AS e(v)
  ) f(ref, sinal)
  WHERE t.profundidade < 24            -- rede contra laço, NÃO validação
)
SELECT t.raiz, t.chave AS folha, sum(t.sinal)::int AS coeficiente
FROM termo t JOIN <arvore> b ON b.chave = t.chave AND b.formula IS NULL
GROUP BY 1, 2
HAVING sum(t.sinal) <> 0;
```

Dois ganhos que valem o padrão:

- **Subtração vira aritmética, não caso especial.** Um termo negativo de algo que já está somado
  dentro do positivo (`REXG = REX − REEMB`, com REEMB dentro do REX) se encontra no mesmo grupo:
  o coeficiente soma `+1 − 1 = 0` e o `HAVING` o descarta.
- **O oráculo fica estrutural.** Se a soma total (`REX`) expande para coeficiente **+1 em cada
  folha** e o conjunto de folhas é exatamente o conjunto de destinos do de-para, então
  `total ≡ Σ(base)` **por construção** — e isso se prova lendo o CSV do seed, antes de escrever
  SQL, em vez de por conferência numérica que quebra a cada re-upload.

⚠️ **O teto de profundidade é rede contra laço infinito, não validação de corretude.** Um ciclo
passa pelo `CREATE VIEW` sem erro e produz coeficientes **PARCIAIS em silêncio**. A aciclicidade
se valida onde a árvore é ESCRITA — no gerador do seed (DFS com marcação) e, quando existir
editor, na gravação. Ver também: a performance de CTE recursiva é o §9 acima; aqui o volume é a
árvore (dezenas de linhas), não o dado.

## 10. HTTP a partir do banco: `pg_net` é ASSÍNCRONO

O projeto tem `pg_cron` e `pg_net` habilitados, e **nenhuma extensão HTTP síncrona**. `pg_net`
**enfileira** a requisição e a resposta cai em `net._http_response` depois — uma função plpgsql
**não consegue** buscar e parsear no mesmo corpo.

Então "o banco busca o dado externo e grava, sem passar pelo app" **não é executável aqui**, por
mais que soe mais limpo. O padrão que roda em produção desde a `0182` é
**`pg_cron` → `net.http_post` → rota interna do Next**, com a rota autenticando por
`CRON_SECRET` e precisando estar isenta no `src/proxy.ts` (senão o request do cron morre em 401
antes do handler — ADR-0153).

E o agendamento **só entra depois do deploy da rota**: `cron.schedule` apontando para rota
inexistente responde 200, e o job aparece **VERDE** em `cron.job_run_details` sem ter feito nada
(v5.4.4).

### Minuto de cron sob o lock do espelho Monde (v6.6.2)

Todo processo que chama a API do Monde disputa o MESMO lock (`monde_ingest_claim`, TTL 900 s) — ele
protege o ritmo da credencial (1 chamada / 1,3 s). O mapa de minutos vigente está no ADR-0187 item 7
(incremental 0/15/30/45 com p95 de 231 s; vendas-produto 7/22/37/52; contas 10/25/40/55; contas-conferência
:05; vendas-conferência 16:20 UTC; reconciliação 06:05/06:20/06:35 UTC). Três regras:
- **Cron novo escolhe minuto LIVRE no mapa e cabe antes do próximo.** Minuto diário múltiplo de 15
  (13:30 BRT, por exemplo) dispara no mesmo segundo que o `*/15` do incremental: a 1ª conferência de Vendas
  saiu `pulado` assim (0312 a moveu). Meça o p95 dos vizinhos em `ingestao.execucao` antes de fixar.
- **Processo que não pode pular (conferência) espera o lock com teto** (60 s, nova tentativa a cada 5 s) e,
  no vigia, `pulado` não é sinal de vida para ele (0314) — senão um conflito diário vira alarme mudo.
- **Carga local supervisionada contra produção** (rota do `next dev` da worktree): disparar só em janela
  sem cron de produção e com o lock LIDO livre (`monde.ingest_control`, chave `ingest_em_curso`) — senão o
  tick do incremental de produção sai `pulado`. Molde: `~/projects/relatorios-janus/sonda-v6-6-2/m7-carga.mjs`.

---

## Ver também

- **`contrato-rpc-front`** — o lado do app que consome a RPC: helper de tipagem frouxa para
  RPC ainda não coberta por `database.ts`, `parseRpc`/schema Zod e por que RPC do Supabase é
  *thenable* (não Promise — `.catch()` nela estoura em runtime).
- **`ingestao-planilhas`** — o erro de `dim_data` (seção 2 acima) aparece primeiro como falha
  de upload; o parser único de Vendas e o pipeline atômico (`limpar_staging_vendas` →
  `inserir_lote_staging` → `validar_carga_staging` → `promover_carga_vendas`) do lado do
  app.
- **`ui-design-system`** — exibição de `timestamptz` sempre via `fmtDataSP`/`Intl` (nunca
  split de string); o fuso do banco (seção 3 acima) só muda o offset do ISO, não como ele deve
  ser mostrado.
