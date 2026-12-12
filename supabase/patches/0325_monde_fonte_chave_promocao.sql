-- ---------------------------------------------------------------------------
-- 0325 — feat(v6.6.3/M6b): Fonte API, etapa 3 — A CHAVE POR BASE PASSA A VALER (todas seguem em `upload`) e a PROMOÇÃO da
--        sombra para as cópias `monde.api_*` que as telas leem quando a chave é `api`. Schema `monde` / `financeiro` /
--        `analytics` / RPCs `public.monde_sb_*` e `public.fonte_bases`. Briefing §12.2 (decisões 4–9) e §12.4.
--
-- A CHAVE É SELETOR DE LEITURA. O upload continua gravando as cruas (fallback dormente) e a conferência continua o comparando;
--   com `api`, as telas leem o que o espelho do Monde produziu (a "sombra"), copiado pela promoção para tabelas LOGGED
--   (`monde.api_*`) — as `sb_*` são UNLOGGED e refeitas por TRUNCATE, não servem de fonte de leitura. Voltar a `upload` é
--   instantâneo: as cruas do upload ficam intactas. COM TODAS AS CHAVES EM `upload`, A SAÍDA DE TODA FUNÇÃO REESCRITA É IDÊNTICA
--   À DE HOJE (provado em ensaio revertido, antes × depois).
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ:
--       1. `monde.sb_fonte_de(text)` (STABLE; base sem linha => 'upload') e `monde.sb_fonte_desde(text)` (data SP da última troca).
--       2. Sete tabelas LOGGED novas (5 cópias + 2 logs): `monde.api_movimentacao`, `api_aberto`, `api_contas_receber`, `api_centro_custo_rateio`,
--          `api_operacao` (formato das `sb_*` correspondentes; RLS sem policy; REVOKE ALL) e os logs `monde.sb_promocao` (base,
--          situacao ok|sem_mudanca|encolheu|pulado, linhas, linhas_antes, hash do conteúdo, espelho_ate, regeneracao_id, detalhe,
--          promovida_em; índice (base, id DESC)) e `monde.sb_fonte_troca` (base, de, para, motivo, forcado, criterio, resultado, em).
--          SEM FK (a promoção do upload faz TRUNCATE ... CASCADE — 0278). `situacao` validada NO CORPO, não por CHECK (ampliar CHECK
--          é destrutivo — skill banco-e-rpc §5).
--       3. Visões SEM grant a anon/authenticated (REVOKE explícito; executam como dono, quem as lê é função SECURITY DEFINER):
--          fonte — `monde.vw_fonte_movimentacao`, `vw_fonte_aberto`, `vw_fonte_operacao` (a crua do upload quando a chave é upload, a
--          cópia `api_*` quando api; `UNION ALL` com filtro `monde.sb_fonte_de('<base>') = '...'` SEM coluna ⇒ one-time filter:
--          o ramo desligado não EXECUTA — mas o planejamento trava em ACCESS SHARE as relações dos DOIS ramos: quem lê a visão
--          espera o TRUNCATE de um upload em curso, mesmo em modo api; ver LOCKS); vigentes — `financeiro.vw_centro_custo_rateio_vigente`, `vw_contas_receber_vigente`,
--          `vw_cr_foto_carga_vigente`, `vw_cr_foto_vigente`. Fotos de Contas a receber em modo api (D5): as do upload com
--          `data_posicao` < data SP da troca (`monde.sb_fonte_desde`) + as fotos diárias do espelho (`sb_cr_foto_dia`/`sb_cr_foto`)
--          com `data_posicao` >= essa data, `carga_id` sintético por data = md5('monde-cr-foto|' || 'AAAA-MM-DD')::uuid.
--       4. `CREATE OR REPLACE` a partir do CATÁLOGO VIVO de 11/12 (cópia versionada em supabase/patches/0325-rollback-corpos-vivos.sql): `public.
--          regenerar_fluxo_caixa()` (cruas -> visões de fonte), `public.promover_carga_operacao(jsonb, uuid)` (a derivação do fato
--          sai para `analytics.derivar_fato_lancamento_operacao()` — mesmo SQL, fonte pela visão, mais o que vinha depois dele: a
--          regeneração da dimensão —; a promoção do upload passa a chamá-la), `analytics.regenerar_dim_operacao_weddings()`,
--          `financeiro.dre_caixa_centro_nucleo(integer, boolean, boolean)` (rateio e `anos_com_centro` pela chave),
--          `public.get_geral_recebiveis()` (posição e fotos pelas visões vigentes), `public.monde_sb_saude()` (só a chave
--          `promocao`) e `public.monde_sb_ciclo()` (corpo da 0324 + a chamada da promoção). ACL/REVOKE/GRANT/COMMENT redeclarados.
--       5. RPCs novas (SECURITY DEFINER, `SET search_path = ''`, REVOKE de PUBLIC/anon/authenticated, GRANT explícito):
--          `public.monde_sb_promover()` e `public.monde_sb_pode_ligar(text)` e `public.monde_sb_fonte_definir(text, text, text,
--          boolean)` (service_role); `public.fonte_bases()` (authenticated + service_role; `app.exigir_acesso(NULL)` inline —
--          qualquer usuário ativo); auxiliares internas `monde.sb_*` sem EXECUTE para ninguém.
--   • ITEM 5 — ESCRITA SEM BLOQUEAR LEITURA (decisão técnica do orquestrador): com chave api a promoção roda a cada ciclo; TRUNCATE
--     toma ACCESS EXCLUSIVE até o commit do ciclo e as telas (role authenticated, timeout de 8 s) cairiam. Por isso passam de
--     TRUNCATE a `DELETE` + `INSERT` (MVCC: o leitor vê o retrato anterior até o commit): as cópias `monde.api_*`,
--     `financeiro.fato_fluxo` (em `regenerar_fluxo_caixa`), `analytics.fato_lancamento_operacao` (na derivação) e
--     `analytics.dim_operacao_weddings` (em `analytics.regenerar_dim_operacao_weddings`).
--       – ESCOLHA PARA `fato_fluxo.id`: o TRUNCATE era `... RESTART IDENTITY`. Grep em `src/`, `supabase/seed/`, `scripts/` e nas
--         migrations: NENHUM consumidor PERSISTE `fato_fluxo.id` (aparece em tabelas temporárias da própria DRE por centro, dentro
--         de uma chamada; `get_marketing_gastos_lancamentos` o devolve como chave de React — `src/lib/marketing/tipos.ts` já
--         declara "renumera a cada carga"; com chave api passa a renumerar a cada promoção; `origem_id` é o id da crua). Mantida a SAÍDA IDÊNTICA (ids recomeçando de 1)
--         com `DELETE` + `ALTER SEQUENCE financeiro.fato_fluxo_id_seq RESTART` na MESMA transação (o RESTART de sequência é
--         transacional — cria novo relfilenode — e não toca a tabela: leitor de `fato_fluxo` não é bloqueado; a sequência só é
--         usada por quem escreve o fato, serializado pelo lock 4017050). O PK não conflita: as linhas antigas foram apagadas pela
--         própria transação (unicidade ignora tupla morta da mesma transação).
--       – AS PROMOÇÕES DO UPLOAD HERDAM A MUDANÇA (é a mesma função): `promover_carga_movimentacao`/`promover_carga_aberto` (via
--         `regenerar_fluxo_caixa`), `promover_carga_operacao` e a promoção de Vendas (via `regenerar_dim_operacao_weddings`) passam a
--         apagar linha a linha em vez de TRUNCATE: mais WAL e tuplas mortas (autovacuum) por promoção, em troca de leitor nunca
--         bloqueado. Nenhum resultado muda.
--   • ITEM 7 — `monde_sb_pode_ligar` implementa o que é DERIVÁVEL do que está gravado, janela de 14 dias SP encerrada ONTEM:
--       sombra (`sb_conferencia`/`sb_divergencia`): (a) conferências `ok` em cada um dos 14 dias; (b) nenhuma divergência `real` fora
--       da lista nominal com `ultima_em` na janela; (c) a última conferência `ok` não truncada, de hoje ou ontem, sem divergência
--       na última execução além de em_transito/lista_nominal. Espelho (`monde.contas_conferencia`, v6.6.2): (d) execução
--       `completa` em cada um dos 14 dias; (e) nenhum `real` (da amostra, fora da lista nominal, mais o que excede a amostra) em
--       execução da janela; (f) a última execução `completa`, de hoje ou ontem, sem nao_classificadas/atrasadas/real fora da lista.
--       Movimentação: 0 linhas `provisoria` na sombra. Operação: reprova com o critério explícito "D12 aberta" (constante
--       `c_d12_aberta`; muda por migration futura). NÃO derivável: "fato-sombra igual ao centavo NOS MESMOS MESES FECHADOS" como
--       critério separado — a conferência da sombra compara fato × sombra por número × mês e reprova qualquer diferença fora de
--       em_transito/lista_nominal (cobre o conteúdo de (b) e (c)), mas não grava o corte "mês fechado" nem a soma ao centavo por
--       mês; esse corte exigiria a conferência passar a gravá-lo. Listado no retorno da missão, não inventado aqui.
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: só objetos NOVOS (tabelas, visões, funções) + `CREATE OR REPLACE` de
--     funções existentes com a MESMA assinatura e o MESMO retorno. Com toda chave em `upload` (estado em que a migration nasce: o
--     seed da 0319), cada visão devolve exatamente a crua de hoje e cada função devolve a saída de hoje; a promoção não faz nada
--     (`monde_sb_promover` sai cedo sem chave api). Chave nova em `monde_sb_saude` (`promocao`, array vazio) é aditiva (Zod de leitura
--     não estrito). NADA aqui escreve em dado pré-existente: nenhum DML top-level, nenhum DROP/TRUNCATE/UPDATE/DELETE/ALTER ... DROP
--     fora de corpo de função (os únicos ALTER top-level são `ENABLE ROW LEVEL SECURITY` das tabelas novas). Os DELETE/ALTER SEQUENCE
--     que existem estão em CORPO de função, só executados por promoção/regeneração (como os TRUNCATE que substituem) e pelas trocas
--     de chave (ato do Yan, script service_role).
--   • RPCs DE MÁQUINA (promover, pode_ligar, fonte_definir): sem `app.exigir_acesso` — proteção é o GRANT (service_role). `fonte_bases`
--     chama `app.exigir_acesso(NULL)` inline. "Hoje" = `(now() AT TIME ZONE 'America/Sao_Paulo')::date` explícito. Sem
--     `EXCEPTION WHEN OTHERS`: erro reverte a transação inteira (o ciclo inclusive).
--   • pg_safeupdate (revisor-db C1): o `authenticator` carrega `safeupdate` (session_preload_libraries), que recusa DELETE sem
--     WHERE em TODA sessão do PostgREST — inclusive dentro de função. Todo DELETE de tabela inteira aqui é `DELETE ... WHERE true`
--     (precedente 0308); sem isso as promoções do upload, que chegam pela rota (service_role via PostgREST), quebrariam com as
--     chaves ainda em upload. O ensaio por conexão direta (postgres) NÃO carrega o safeupdate: a prova é a chamada REST pós-push.
--   • LOCKS (ordem única, a do ciclo): 4017090 (sombra/ciclo, reentrante) -> 4017050 (escritores de fato_fluxo) / 4017040 (base
--     Operação) + 4017001 (dimensão de Weddings), SEMPRE por `pg_try_advisory_xact_lock` (nunca espera): ocupado ⇒ `pulado` SEM
--     copiar (o próximo ciclo refaz) ou, na troca de chave, `recusado`. As promoções do upload tomam 4017020/30/60/70 +
--     4017050/4017040 e nunca 4017090: sem ciclo de espera entre advisory locks. Dois acoplamentos de TABELA (revisor-db):
--       – A2: o upload de Movimentação/Em aberto faz TRUNCATE da crua ANTES de esperar o 4017050, e as visões de fonte travam a crua
--         no planejamento mesmo com a chave em api. Quem vai derivar o fluxo (promoção, volta a upload) trava as duas cruas com
--         `LOCK TABLE ... IN ACCESS SHARE MODE NOWAIT` ANTES de tentar o 4017050: ocupadas ⇒ `pulado`/`recusado`
--         (upload_em_curso), nunca deadlock, e sem lock retido na falha provável. Retenção que resta (aceita): advisory de
--         transação não se solta — 4017050 tomado e derivação adiada, ou 4017040 tomado e 4017001 ocupado, ficam até o fim
--         da transação. E `monde.sb_upload_linhas` (referência da 1ª promoção depois de uma troca; guarda M2) LÊ a crua com
--         espera: com um upload em TRUNCATE, a troca de chave espera o commit dele (sem ciclo de espera). O upload, por sua vez, espera o 4017050 com lock_timeout de 10 s: se cair na janela da promoção horária (dezenas
--         de segundos, só com alguma base em api), falha com 55P03 e é refeito pelo usuário — risco aceito, registrado.
--       – A1: com DELETE + INSERT a dimensão de Weddings deixou de ser serializada pelo ACCESS EXCLUSIVE do TRUNCATE; dois
--         escritores (Vendas × Operação/ciclo) colidiriam na PK. `analytics.regenerar_dim_operacao_weddings` toma o 4017001 (o da
--         Vendas, reentrante para ela; a Vendas nunca espera 4017040/4017090) e a promoção/troca o tentam antes (ocupado ⇒ pulado).
--   • GUARDAS DA PROMOÇÃO: hash igual ⇒ `sem_mudanca` SÓ se a base já teve promoção `ok` HOJE (SP) — a derivação depende de "hoje"
--     (previsto × realizado; "A Receber Futuro"), então a 1ª do dia rederiva (revisor-db M1). "Encolheu" compara com a última
--     promoção ok/sem_mudanca DESDE A ÚLTIMA TROCA DE CHAVE (1ª vez: o upload): voltar a upload e religar é a saída humana para um
--     encolhimento legítimo > 10% (revisor-db M4). Volta a upload com a crua VAZIA ⇒ recusado (revisor-db M2).
--   • CRESCIMENTO E CUSTO (aceitos): `sb_promocao` ganha 1 linha por base api por ciclo que regenerou (≤ 24/dia/base; sem poda —
--     poda por DELETE é destrutiva; retenção registrada no out-briefing). Cópias `api_*` só têm linhas com chave api. Com chave api,
--     cada promoção com mudança reescreve a cópia e o fato (LOGGED, com índices): WAL e tuplas mortas por hora — medidos no ensaio
--     (out-briefing) e deixados ao autovacuum; é o preço de o leitor nunca ser bloqueado.
--   • PÓS-APLICAÇÃO: mudou o catálogo ⇒ regenerar o baseline de schema (`npm run db:baseline`) e `database.ts` no mesmo commit;
--     RPC nova em caso de contrato ⇒ `derivar-allowlist.mjs` (credencial verificador) se for ao `rpc-contrato.test.ts`.
--   • DOWN (manual, destrutivo — comentário `--`): 1º os corpos anteriores (reaplicar o CREATE OR REPLACE + REVOKE/GRANT/COMMENT de
--     cada um a partir do CATÁLOGO VIVO imediatamente antes da 0325, versionado em supabase/patches/0325-rollback-corpos-vivos.sql
--     com ACL e COMMENT — revisor-db M8): regenerar_fluxo_caixa, promover_carga_operacao, analytics.regenerar_dim_operacao_weddings,
--     financeiro.dre_caixa_centro_nucleo, get_geral_recebiveis, monde_sb_saude e monde_sb_ciclo (o da 0324).
--     SÓ DEPOIS (com as chaves em `upload` e `fonte_bases` sem consumidor no front):
--       DROP FUNCTION public.fonte_bases();
--       DROP FUNCTION public.monde_sb_fonte_definir(text, text, text, boolean);
--       DROP FUNCTION public.monde_sb_pode_ligar(text);
--       DROP FUNCTION public.monde_sb_promover();
--       DROP FUNCTION analytics.derivar_fato_lancamento_operacao();
--       DROP FUNCTION monde.sb_promover_bases(text[], boolean, text);
--       DROP FUNCTION monde.sb_copiar_base(text);
--       DROP FUNCTION monde.sb_sombra_resumo(text);
--       DROP FUNCTION monde.sb_upload_linhas(text);
--       DROP FUNCTION monde.sb_espelho_reais_fora(bigint);
--       DROP VIEW financeiro.vw_cr_foto_vigente, financeiro.vw_cr_foto_carga_vigente, financeiro.vw_contas_receber_vigente,
--                 financeiro.vw_centro_custo_rateio_vigente, monde.vw_fonte_operacao, monde.vw_fonte_aberto,
--                 monde.vw_fonte_movimentacao;
--       DROP FUNCTION monde.sb_fonte_desde(text);
--       DROP FUNCTION monde.sb_fonte_de(text);
--       DROP TABLE monde.sb_fonte_troca, monde.sb_promocao, monde.api_operacao, monde.api_centro_custo_rateio,
--                  monde.api_contas_receber, monde.api_aberto, monde.api_movimentacao;
-- ---------------------------------------------------------------------------

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 1. A chave (leitura) e as tabelas novas
-- ═════════════════════════════════════════════════════════════════════════════════════

-- Interna: sem EXECUTE para ninguém. Quem a chama é visão (executa como dono) ou função SECURITY DEFINER do mesmo dono.
CREATE OR REPLACE FUNCTION monde.sb_fonte_de(p_base text)
RETURNS text
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT COALESCE((SELECT f.fonte FROM monde.sb_fonte f WHERE f.base = p_base), 'upload');
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_fonte_de(text) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_fonte_de(text) IS
  'v6.6.3 (M6b): fonte vigente da base (upload | api); base sem linha em monde.sb_fonte => upload. STABLE: nas visoes de fonte aparece como filtro sem coluna (one-time filter). Interna: sem EXECUTE para ninguem.';

CREATE OR REPLACE FUNCTION monde.sb_fonte_desde(p_base text)
RETURNS date
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT (f.alterada_em AT TIME ZONE 'America/Sao_Paulo')::date FROM monde.sb_fonte f WHERE f.base = p_base;
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_fonte_desde(text) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_fonte_desde(text) IS
  'v6.6.3 (M6b): data SP da ultima troca de chave da base (sb_fonte.alterada_em). Corte das fotos de Contas a receber (D5): fotos do upload antes dela, fotos do espelho a partir dela. Interna.';

-- 1.1 Cópias LOGGED que as telas leem quando a chave é `api` (formato das sb_* correspondentes; id copiado, sem serial).
CREATE TABLE IF NOT EXISTS monde.api_movimentacao (
  id                   bigint        PRIMARY KEY,
  numero               text,
  venda_no             bigint,
  emissao              date,
  vencimento           date,
  liquidacao           date,
  data_movimentacao    date,
  pessoa               text,
  descricao            text,
  descricao_categoria  text,
  valor                numeric,
  categoria            text,
  grupo_categoria      text,
  conta                text,
  conta_id             uuid,
  movimento_id         uuid,
  ramo                 text          NOT NULL,
  conta_bancaria_fonte text          NOT NULL,
  provisoria           boolean       NOT NULL,
  conta_bancaria_id    uuid,
  pessoa_id            uuid,
  categoria_id         uuid
);
ALTER TABLE monde.api_movimentacao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.api_movimentacao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.api_movimentacao IS
  'v6.6.3 (M6b): copia LOGGED de monde.sb_movimentacao feita pela promocao (DELETE + INSERT, nunca TRUNCATE) quando a chave lancamentos-movimentacao e api. Lida por monde.vw_fonte_movimentacao. Vazia enquanto a chave estiver em upload. SEM FK.';

CREATE TABLE IF NOT EXISTS monde.api_aberto (
  id                   bigint        PRIMARY KEY,
  numero               text,
  venda_no             bigint,
  emissao              date,
  vencimento           date,
  liquidacao           date,
  pessoa               text,
  descricao            text,
  descricao_categoria  text,
  valor                numeric,
  categoria            text,
  grupo_categoria      text,
  conta                text,
  conta_id             uuid,
  conta_bancaria_id    uuid,
  pessoa_id            uuid,
  categoria_id         uuid
);
ALTER TABLE monde.api_aberto ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.api_aberto FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.api_aberto IS
  'v6.6.3 (M6b): copia LOGGED de monde.sb_aberto (promocao, DELETE + INSERT) quando a chave lancamentos-aberto e api. Lida por monde.vw_fonte_aberto. SEM FK.';

CREATE TABLE IF NOT EXISTS monde.api_contas_receber (
  id                bigint        PRIMARY KEY,
  numero            text          NOT NULL,
  emissao           date,
  pessoa            text,
  descricao         text,
  vencimento        date,
  liquidacao        date,
  valor_final       numeric,
  conferido         text,
  operacao_propria  text,
  conta_id          uuid,
  pessoa_id         uuid
);
ALTER TABLE monde.api_contas_receber ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.api_contas_receber FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.api_contas_receber IS
  'v6.6.3 (M6b): copia LOGGED de monde.sb_contas_receber (promocao, DELETE + INSERT) quando a chave contas-receber e api. Lida por financeiro.vw_contas_receber_vigente. SEM FK.';

CREATE TABLE IF NOT EXISTS monde.api_centro_custo_rateio (
  numero  text    NOT NULL,
  centro  text    NOT NULL,
  peso    numeric NOT NULL,
  PRIMARY KEY (numero, centro)
);
ALTER TABLE monde.api_centro_custo_rateio ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.api_centro_custo_rateio FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.api_centro_custo_rateio IS
  'v6.6.3 (M6b): copia LOGGED de monde.sb_centro_custo_rateio (promocao, DELETE + INSERT) quando a chave lancamentos-centro-custo e api. Lida por financeiro.vw_centro_custo_rateio_vigente. SEM FK.';

CREATE TABLE IF NOT EXISTS monde.api_operacao (
  arquivo_origem     text          NOT NULL DEFAULT 'api',
  linha_origem       integer       NOT NULL,
  lancamento_numero  text,
  venda_numero       text,
  pessoa             text,
  descricao          text,
  liquidacao         date,
  vencimento         date,
  valor              numeric(18,2),
  operacao           text,
  tipo               text,
  operacao_id        text,
  conta_id           uuid,
  venda_id           uuid,
  regra              text          NOT NULL
);
ALTER TABLE monde.api_operacao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.api_operacao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.api_operacao IS
  'v6.6.3 (M6b): copia LOGGED de monde.sb_operacao (promocao, DELETE + INSERT) quando a chave lancamentos-operacao e api. Lida por monde.vw_fonte_operacao (derivacao do fato). SEM FK, sem PK (a sombra tambem nao tem).';

-- 1.2 Logs
CREATE TABLE IF NOT EXISTS monde.sb_promocao (
  id              bigserial    PRIMARY KEY,
  base            text         NOT NULL,
  situacao        text         NOT NULL,                  -- ok | sem_mudanca | encolheu | pulado (validado no corpo)
  linhas          integer      NOT NULL,                  -- linhas da SOMBRA avaliada (ok/sem_mudanca = as da cópia)
  linhas_antes    integer,                                -- referencia: ultima promovida (ok/sem_mudanca) ou, na 1a vez, a do upload
  hash            text,                                   -- md5 do conteudo da sombra (sem id serial): sinal de mudanca
  espelho_ate     timestamptz,                            -- iniciada_em da regeneracao que produziu a sombra promovida
  regeneracao_id  bigint,                                 -- sb_regeneracao (ou sb_regeneracao_operacao, ver detalhe) de origem
  detalhe         jsonb        NOT NULL DEFAULT '{}'::jsonb,
  promovida_em    timestamptz  NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_promocao_base_id ON monde.sb_promocao (base, id DESC);
ALTER TABLE monde.sb_promocao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_promocao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_promocao IS
  'v6.6.3 (M6b): uma linha por base api e por promocao tentada: situacao ok (copiou e derivou) | sem_mudanca (hash igual ao da ultima promovida) | encolheu (sombra zerada ou < 90% da ultima promovida; nada copiado) | pulado (lock de derivacao ocupado; nada copiado). espelho_ate = iniciada_em da regeneracao promovida (carimbo da D3). Sem poda (registrar a retencao).';

CREATE TABLE IF NOT EXISTS monde.sb_fonte_troca (
  id         bigserial    PRIMARY KEY,
  base       text         NOT NULL,
  de         text         NOT NULL,
  para       text         NOT NULL,
  motivo     text,
  forcado    boolean      NOT NULL DEFAULT false,
  criterio   jsonb,
  resultado  jsonb,
  em         timestamptz  NOT NULL DEFAULT clock_timestamp()
);
ALTER TABLE monde.sb_fonte_troca ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_fonte_troca FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_fonte_troca IS
  'v6.6.3 (M6b): cada troca de chave feita por monde_sb_fonte_definir: de, para, motivo, forcado (ligou fora do criterio D2, so com motivo), criterio (saida de monde_sb_pode_ligar) e resultado (a promocao).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 2. Visões de fonte (monde) e visões vigentes (financeiro) — SEM grant a anon/authenticated
--    O filtro pela chave não referencia coluna: o planejador o trata como one-time filter e o ramo desligado não é aberto.
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE VIEW monde.vw_fonte_movimentacao AS
SELECT r.id, r.numero, r.venda_no, r.emissao, r.vencimento, r.liquidacao, r.data_movimentacao,
       r.pessoa, r.descricao, r.valor, r.categoria, r.grupo_categoria, r.conta
  FROM raw.lancamentos_movimentacao r
 WHERE monde.sb_fonte_de('lancamentos-movimentacao') = 'upload'
UNION ALL
SELECT a.id, a.numero, a.venda_no, a.emissao, a.vencimento, a.liquidacao, a.data_movimentacao,
       a.pessoa, a.descricao, a.valor, a.categoria, a.grupo_categoria, a.conta
  FROM monde.api_movimentacao a
 WHERE monde.sb_fonte_de('lancamentos-movimentacao') = 'api';
REVOKE ALL ON monde.vw_fonte_movimentacao FROM PUBLIC, anon, authenticated;
COMMENT ON VIEW monde.vw_fonte_movimentacao IS
  'v6.6.3 (M6b): fonte da Movimentacao para regenerar_fluxo_caixa: raw.lancamentos_movimentacao com a chave em upload, monde.api_movimentacao com api. Colunas = as que o leitor le da crua. Sem grant a anon/authenticated.';

CREATE OR REPLACE VIEW monde.vw_fonte_aberto AS
SELECT r.id, r.numero, r.venda_no, r.emissao, r.vencimento, r.liquidacao,
       r.pessoa, r.descricao, r.valor, r.categoria, r.grupo_categoria, r.conta
  FROM raw.titulos_em_aberto r
 WHERE monde.sb_fonte_de('lancamentos-aberto') = 'upload'
UNION ALL
SELECT a.id, a.numero, a.venda_no, a.emissao, a.vencimento, a.liquidacao,
       a.pessoa, a.descricao, a.valor, a.categoria, a.grupo_categoria, a.conta
  FROM monde.api_aberto a
 WHERE monde.sb_fonte_de('lancamentos-aberto') = 'api';
REVOKE ALL ON monde.vw_fonte_aberto FROM PUBLIC, anon, authenticated;
COMMENT ON VIEW monde.vw_fonte_aberto IS
  'v6.6.3 (M6b): fonte do Em aberto para regenerar_fluxo_caixa: raw.titulos_em_aberto (upload) ou monde.api_aberto (api). Sem grant a anon/authenticated.';

CREATE OR REPLACE VIEW monde.vw_fonte_operacao AS
SELECT r.lancamento_numero, r.venda_numero, r.pessoa, r.descricao, r.liquidacao, r.vencimento,
       r.valor, r.operacao, r.tipo, r.operacao_id
  FROM raw.lancamentos_operacao r
 WHERE monde.sb_fonte_de('lancamentos-operacao') = 'upload'
UNION ALL
SELECT a.lancamento_numero, a.venda_numero, a.pessoa, a.descricao, a.liquidacao, a.vencimento,
       a.valor, a.operacao, a.tipo, a.operacao_id
  FROM monde.api_operacao a
 WHERE monde.sb_fonte_de('lancamentos-operacao') = 'api';
REVOKE ALL ON monde.vw_fonte_operacao FROM PUBLIC, anon, authenticated;
COMMENT ON VIEW monde.vw_fonte_operacao IS
  'v6.6.3 (M6b): fonte da Operacao para analytics.derivar_fato_lancamento_operacao: raw.lancamentos_operacao (upload) ou monde.api_operacao (api). Sem grant a anon/authenticated.';

CREATE OR REPLACE VIEW financeiro.vw_centro_custo_rateio_vigente AS
SELECT r.numero, r.centro, r.peso
  FROM financeiro.centro_custo_rateio r
 WHERE monde.sb_fonte_de('lancamentos-centro-custo') = 'upload'
UNION ALL
SELECT a.numero, a.centro, a.peso
  FROM monde.api_centro_custo_rateio a
 WHERE monde.sb_fonte_de('lancamentos-centro-custo') = 'api';
REVOKE ALL ON financeiro.vw_centro_custo_rateio_vigente FROM PUBLIC, anon, authenticated;
COMMENT ON VIEW financeiro.vw_centro_custo_rateio_vigente IS
  'v6.6.3 (M6b): rateio por centro vigente: financeiro.centro_custo_rateio (upload) ou monde.api_centro_custo_rateio (api). Lida por dre_caixa_centro_nucleo. Sem grant a anon/authenticated.';

CREATE OR REPLACE VIEW financeiro.vw_contas_receber_vigente AS
SELECT r.pessoa, r.vencimento, r.liquidacao, r.valor_final, r.conferido
  FROM raw.contas_receber r
 WHERE monde.sb_fonte_de('contas-receber') = 'upload'
UNION ALL
SELECT a.pessoa, a.vencimento, a.liquidacao, a.valor_final, a.conferido
  FROM monde.api_contas_receber a
 WHERE monde.sb_fonte_de('contas-receber') = 'api';
REVOKE ALL ON financeiro.vw_contas_receber_vigente FROM PUBLIC, anon, authenticated;
COMMENT ON VIEW financeiro.vw_contas_receber_vigente IS
  'v6.6.3 (M6b): posicao atual de Contas a receber: raw.contas_receber (upload) ou monde.api_contas_receber (api). Colunas = as que get_geral_recebiveis le. Sem grant a anon/authenticated.';

-- Fotos (D5). Em modo api: fotos do upload ANTERIORES à data SP da troca + fotos diárias do espelho a partir dela.
CREATE OR REPLACE VIEW financeiro.vw_cr_foto_carga_vigente AS
SELECT c.carga_id, c.data_posicao, c.gravado_em, c.titulos, c.em_aberto,
       c.a_vencer_n, c.a_vencer_valor, c.inadimplente_n, c.inadimplente_valor
  FROM financeiro.contas_receber_foto_carga c
 WHERE monde.sb_fonte_de('contas-receber') = 'upload'
UNION ALL
SELECT c.carga_id, c.data_posicao, c.gravado_em, c.titulos, c.em_aberto,
       c.a_vencer_n, c.a_vencer_valor, c.inadimplente_n, c.inadimplente_valor
  FROM financeiro.contas_receber_foto_carga c
 WHERE monde.sb_fonte_de('contas-receber') = 'api'
   AND c.data_posicao < monde.sb_fonte_desde('contas-receber')
UNION ALL
SELECT md5('monde-cr-foto|' || to_char(d.data_posicao, 'YYYY-MM-DD'))::uuid, d.data_posicao, d.gravado_em, d.titulos, d.em_aberto,
       d.a_vencer_n, d.a_vencer_valor, d.inadimplente_n, d.inadimplente_valor
  FROM monde.sb_cr_foto_dia d
 WHERE monde.sb_fonte_de('contas-receber') = 'api'
   AND d.data_posicao >= monde.sb_fonte_desde('contas-receber');
REVOKE ALL ON financeiro.vw_cr_foto_carga_vigente FROM PUBLIC, anon, authenticated;
COMMENT ON VIEW financeiro.vw_cr_foto_carga_vigente IS
  'v6.6.3 (M6b): fotos por carga de Contas a receber no formato de contas_receber_foto_carga. upload: as do upload. api: as do upload com data_posicao < data SP da troca (monde.sb_fonte_desde) + as diarias do espelho (monde.sb_cr_foto_dia) a partir dela, carga_id sintetico md5(monde-cr-foto|AAAA-MM-DD)::uuid. Sem grant a anon/authenticated.';

CREATE OR REPLACE VIEW financeiro.vw_cr_foto_vigente AS
SELECT f.carga_id, f.numero, f.vencimento, f.liquidacao, f.valor_final, f.conferido
  FROM financeiro.contas_receber_foto f
 WHERE monde.sb_fonte_de('contas-receber') = 'upload'
UNION ALL
SELECT f.carga_id, f.numero, f.vencimento, f.liquidacao, f.valor_final, f.conferido
  FROM financeiro.contas_receber_foto f
  JOIN financeiro.contas_receber_foto_carga c ON c.carga_id = f.carga_id
 WHERE monde.sb_fonte_de('contas-receber') = 'api'
   AND c.data_posicao < monde.sb_fonte_desde('contas-receber')
UNION ALL
SELECT md5('monde-cr-foto|' || to_char(s.data_posicao, 'YYYY-MM-DD'))::uuid, s.numero, s.vencimento, s.liquidacao, s.valor_final, s.conferido
  FROM monde.sb_cr_foto s
 WHERE monde.sb_fonte_de('contas-receber') = 'api'
   AND s.data_posicao >= monde.sb_fonte_desde('contas-receber');
REVOKE ALL ON financeiro.vw_cr_foto_vigente FROM PUBLIC, anon, authenticated;
COMMENT ON VIEW financeiro.vw_cr_foto_vigente IS
  'v6.6.3 (M6b): detalhe por titulo das fotos de Contas a receber no formato de contas_receber_foto (mesma regra de corte por data da vw_cr_foto_carga_vigente; carga_id sintetico por data no ramo api). Sem grant a anon/authenticated.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 3. Derivação de Operação (sai de promover_carga_operacao) e regeneração do fluxo — corpos VIVOS (catálogo de 11/12)
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 3.1 analytics.regenerar_dim_operacao_weddings — corpo vivo; ÚNICA mudança: TRUNCATE -> DELETE (item 5).
CREATE OR REPLACE FUNCTION analytics.regenerar_dim_operacao_weddings()
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_count int;
BEGIN
  -- v6.6.3 (0325): DELETE em vez de TRUNCATE — o leitor (telas de Weddings) nao e bloqueado pelo ACCESS EXCLUSIVE ate o commit.
  -- `WHERE true`: o pg_safeupdate (session_preload_libraries do `authenticator`) recusa DELETE sem WHERE em TODA sessao do
  -- PostgREST, inclusive dentro de funcao — sem ele, a promocao de Vendas/Operacao pela rota quebraria (precedente: 0308).
  -- Lock 4017001 (o da base Vendas, reentrante para ela): o TRUNCATE serializava os escritores da dimensao pelo ACCESS
  -- EXCLUSIVE; com DELETE + INSERT, dois escritores simultaneos (Vendas x Operacao/ciclo) colidiriam na PK `operacao` (23505).
  PERFORM pg_advisory_xact_lock(4017001);
  DELETE FROM analytics.dim_operacao_weddings WHERE true;

  INSERT INTO analytics.dim_operacao_weddings (
    operacao,
    nome_casal,
    data_evento,
    situacao,
    hotel,
    data_venda_contrato,
    faturamento,
    receita_bruta,
    entradas_total,
    saidas_total,
    recebido,
    a_receber,
    pago,
    a_pagar,
    custos_internos,
    margem_bruta_pct,
    margem_liquida_pct,
    atualizado_em
  )
  WITH

  lanc AS (
    SELECT
      operacao,
      SUM(CASE WHEN tipo   = 'Entrada'          THEN valor ELSE 0 END) AS entradas_total,
      SUM(CASE WHEN tipo   = 'Saída'            THEN valor ELSE 0 END) AS saidas_total,
      SUM(CASE WHEN status = 'Entrada'          THEN valor ELSE 0 END) AS recebido,
      SUM(CASE WHEN status = 'A Receber Futuro' THEN valor ELSE 0 END) AS a_receber,
      SUM(CASE WHEN status = 'Saída'            THEN valor ELSE 0 END) AS pago,
      SUM(CASE WHEN status = 'A Pagar Futuro'   THEN valor ELSE 0 END) AS a_pagar
    FROM analytics.fato_lancamento_operacao
    GROUP BY operacao
  ),

  -- data_evento/data_venda_contrato da linha 'Contrato de casamento' (v4.9.1/0110).
  contrato_info AS (
    SELECT DISTINCT ON (r.operacao_propria)
      r.operacao_propria       AS operacao,
      r.data_inicio_evento,
      r.data_venda             AS data_venda_contrato,
      NULLIF(r.fornecedor, '') AS hotel
    FROM analytics.vendas_excel_para_fato r
    WHERE r.produto = 'Contrato de casamento'
      AND r.operacao_propria IS NOT NULL
      AND r.operacao_propria <> ''
    ORDER BY r.operacao_propria, r.id
  ),

  -- v4.9.2: hotel via operacao_propria (fornecedor da hospedagem/pacote da operação).
  -- 'Diárias de Hospedagem' (1) → 'Pacote de Casamento' (2).
  hotel_por_produto AS (
    SELECT DISTINCT ON (r.operacao_propria)
      r.operacao_propria AS operacao,
      r.fornecedor       AS hotel
    FROM analytics.vendas_excel_para_fato r
    WHERE r.operacao_propria IS NOT NULL
      AND r.operacao_propria <> ''
      AND r.produto IN ('Diárias de Hospedagem', 'Pacote de Casamento')
      AND r.fornecedor IS NOT NULL
      AND r.fornecedor <> ''
    ORDER BY r.operacao_propria,
      CASE r.produto
        WHEN 'Diárias de Hospedagem' THEN 1
        WHEN 'Pacote de Casamento'   THEN 2
        ELSE 99
      END,
      r.id
  ),

  -- v4.9.2: faturamento/receita = soma da operação por operacao_propria (todos
  -- os produtos/setores). Substitui o join por venda_n, que contaminava e duplicava.
  vendas_agg AS (
    SELECT
      r.operacao_propria                AS operacao,
      COALESCE(SUM(r.valor_total), 0)   AS faturamento,
      COALESCE(SUM(r.receitas),    0)   AS receita_bruta
    FROM analytics.vendas_excel_para_fato r
    WHERE r.operacao_propria IS NOT NULL
      AND r.operacao_propria <> ''
    GROUP BY r.operacao_propria
  )

  SELECT
    l.operacao,
    analytics.extrair_nome_casal(l.operacao)                                      AS nome_casal,
    ci.data_inicio_evento                                                          AS data_evento,
    CASE
      WHEN ci.data_inicio_evento IS NULL        THEN 'sem_data'
      WHEN ci.data_inicio_evento < CURRENT_DATE THEN 'passado'
      ELSE 'futuro'
    END                                                                            AS situacao,
    COALESCE(ci.hotel, hpb.hotel)                                                  AS hotel,
    ci.data_venda_contrato,
    COALESCE(v.faturamento,   0)                                                   AS faturamento,
    COALESCE(v.receita_bruta, 0)                                                   AS receita_bruta,
    l.entradas_total,
    l.saidas_total,
    l.recebido,
    l.a_receber,
    l.pago,
    l.a_pagar,
    GREATEST(COALESCE(v.receita_bruta, 0) - (l.entradas_total - l.saidas_total), 0)
                                                                                   AS custos_internos,
    CASE WHEN COALESCE(v.faturamento, 0) > 0
      THEN ROUND(COALESCE(v.receita_bruta, 0) / v.faturamento * 100, 1)
      ELSE 0 END                                                                   AS margem_bruta_pct,
    CASE WHEN COALESCE(v.faturamento, 0) > 0
      THEN ROUND((l.entradas_total - l.saidas_total) / v.faturamento * 100, 1)
      ELSE 0 END                                                                   AS margem_liquida_pct,
    now()                                                                          AS atualizado_em

  FROM lanc l
  LEFT JOIN contrato_info    ci  ON ci.operacao  = l.operacao
  LEFT JOIN hotel_por_produto hpb ON hpb.operacao = l.operacao
  LEFT JOIN vendas_agg        v   ON v.operacao   = l.operacao;

  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END $function$;
REVOKE EXECUTE ON FUNCTION analytics.regenerar_dim_operacao_weddings() FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION analytics.regenerar_dim_operacao_weddings() IS
  'Regenera analytics.dim_operacao_weddings a partir dos lançamentos. NÃO é o ponto de entrada do app: o app chama o wrapper public.regenerar_dim_operacao_weddings() (SECURITY DEFINER, GRANT a service_role), que delega para cá. EXECUTE revogado de PUBLIC na 0269 (v5.10.0/D2-010). v6.6.3 (0325): DELETE + INSERT em vez de TRUNCATE (leitor nao bloqueado); mesma saida.';

-- 3.2 analytics.derivar_fato_lancamento_operacao — o SQL de derivação que vivia em promover_carga_operacao, com a fonte pela visão,
--     MAIS o que vinha depois dele (regeneração da dimensão). Devolve as linhas gravadas no fato. Chamam-na a promoção do upload,
--     a promoção da API (monde_sb_promover) e a troca de chave. DELETE em vez de TRUNCATE (item 5).
CREATE OR REPLACE FUNCTION analytics.derivar_fato_lancamento_operacao()
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_hoje  date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;   -- "hoje" SP (skill banco-e-rpc §3)
  v_n     integer;
BEGIN
  -- Deriva o FATO a partir da fonte vigente (visao) — mesmo filtro de lancamentoOperacaoAplicavel (M4): valor,
  -- operação e tipo IN ('Entrada','Saída') são NOT NULL/CHECK em analytics.fato_lancamento_operacao.
  -- status/mes_ano/data_final são DERIVADOS aqui (anexo §6), nunca gravados no raw.
  DELETE FROM analytics.fato_lancamento_operacao WHERE true;   -- `WHERE true`: pg_safeupdate (ver regenerar_dim_operacao_weddings)
  INSERT INTO analytics.fato_lancamento_operacao (
    lancamento_n, venda_n, pessoa, descricao, liquidacao_dt, vencimento_dt, valor, tipo,
    operacao, status, data_final, mes_ano, operacao_id
  )
  SELECT
    CASE WHEN lancamento_numero ~ '^[0-9]+$' THEN lancamento_numero::bigint END,
    CASE WHEN venda_numero ~ '^[0-9]+$' THEN venda_numero::bigint END,
    pessoa,
    descricao,
    liquidacao,
    vencimento,
    valor,
    tipo,
    operacao,
    -- Regra do R (TRUE ~ Tipo): lançamento sem data final nasce com cara de realizado — o
    -- mesmo comportamento que o durável da M4 nomeou.
    CASE
      WHEN coalesce(liquidacao, vencimento) IS NOT NULL
       AND coalesce(liquidacao, vencimento) > v_hoje
       AND tipo = 'Entrada' THEN 'A Receber Futuro'
      WHEN coalesce(liquidacao, vencimento) IS NOT NULL
       AND coalesce(liquidacao, vencimento) > v_hoje
       AND tipo = 'Saída'   THEN 'A Pagar Futuro'
      ELSE tipo
    END,
    coalesce(liquidacao, vencimento),
    CASE WHEN coalesce(liquidacao, vencimento) IS NULL THEN NULL
         ELSE to_char(coalesce(liquidacao, vencimento), 'YYYY-MM') END,
    operacao_id
  FROM monde.vw_fonte_operacao
  WHERE valor IS NOT NULL AND operacao IS NOT NULL AND tipo IN ('Entrada', 'Saída');

  GET DIAGNOSTICS v_n = ROW_COUNT;

  PERFORM public.regenerar_dim_operacao_weddings();

  RETURN v_n;
END;
$fn$;
REVOKE EXECUTE ON FUNCTION analytics.derivar_fato_lancamento_operacao() FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION analytics.derivar_fato_lancamento_operacao() IS
  'v6.6.3 (M6b): deriva analytics.fato_lancamento_operacao (DELETE + INSERT) da fonte vigente da Operacao (monde.vw_fonte_operacao: crua do upload ou api_operacao conforme a chave) e regenera dim_operacao_weddings. Mesmo SQL que vivia em promover_carga_operacao. Devolve as linhas gravadas. Interna: so funcoes SECURITY DEFINER do mesmo dono a chamam (promover_carga_operacao, monde.sb_promover_bases, monde_sb_fonte_definir).';

-- 3.3 public.promover_carga_operacao — corpo vivo (0288); a derivação do fato vira a chamada da função nova.
CREATE OR REPLACE FUNCTION public.promover_carga_operacao(p_checksums jsonb, p_carga_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_existente   jsonb;
  v_total_stg   int;
  v_gravadas    int;
  v_descartadas int;
  v_sem_liq     int;
  v_ausentes    int;
  v_baseline    int := 3; -- baseline conhecido em 21/09/2026 (contrato §4) — ausência ACIMA disto é alarme
  v_avisos      text[] := '{}';
  v_result      jsonb;
  v_antes       jsonb; -- v6.1.0 (0288): o conjunto de operações ANTES, capturado sob o lock
BEGIN
  IF p_carga_id IS NULL THEN
    RAISE EXCEPTION 'CARGA_ID_OBRIGATORIO: promover_carga_operacao exige carga_id' USING ERRCODE = '22023';
  END IF;
  IF p_checksums IS NULL OR jsonb_typeof(p_checksums) <> 'array' THEN
    RAISE EXCEPTION 'CHECKSUMS_OBRIGATORIOS: promover_carga_operacao exige p_checksums (array jsonb — pode ser [], esta base não tem checksum monetário no arquivo)' USING ERRCODE = '22023';
  END IF;

  SET LOCAL lock_timeout = '10s';
  PERFORM pg_advisory_xact_lock(4017040); -- chave própria da base Operação

  SELECT resultado INTO v_existente FROM ingestao.promocao
   WHERE base = 'lancamentos-operacao' AND carga_id = p_carga_id;
  IF FOUND THEN
    RETURN v_existente;
  END IF;

  -- v6.1.0 (0288, achado ALTO do `revisor`): o conjunto {operacao, operacao_id} da base viva é
  -- capturado AQUI — sob o advisory lock e na MESMA transação que vai truncar o fato — e volta no
  -- resultado, que fica em ingestao.promocao e é devolvido no replay. Assim a comparação por
  -- conjunto da errata 4(c) enxerga o "antes" verdadeiro mesmo numa retentativa depois de um
  -- commit cujo retorno se perdeu, e mesmo com duas cargas de Operação intercaladas.
  -- FONTE ÚNICA do "antes": a mesma função que a CONFERÊNCIA lê (0287) — conferência e aplicação
  -- não podem divergir por duas cópias do mesmo SQL (achado MÉDIO do `revisor-db`). SECURITY
  -- DEFINER, roda como dono: o `ingestor` não precisa de EXECUTE nela. Em READ COMMITTED o
  -- statement tira o snapshot DEPOIS do lock acima.
  v_antes := public.ingestao_operacoes_vigentes();

  SELECT count(*) INTO v_total_stg FROM raw.lancamentos_operacao_staging;
  IF v_total_stg = 0 THEN
    RAISE EXCEPTION 'Carga abortada: staging vazia — nada a promover.';
  END IF;

  TRUNCATE raw.lancamentos_operacao RESTART IDENTITY;
  INSERT INTO raw.lancamentos_operacao (
    arquivo_origem, linha_origem, lancamento_numero, venda_numero, pessoa, descricao,
    liquidacao, vencimento, valor, operacao, tipo, operacao_id
  )
  SELECT
    arquivo_origem, linha_origem, lancamento_numero, venda_numero, pessoa, descricao,
    liquidacao, vencimento, valor, operacao, tipo, operacao_id
  FROM raw.lancamentos_operacao_staging;

  -- Esta base não tem checksum monetário no arquivo (contrato §4) — só o cruzamento de
  -- Vencimento, que é ALARME, nunca bloqueio. `vencimento` já foi resolvido pelo SERVIDOR
  -- contra Aberto/Movimentação ANTES do staging (ingestao_vencimentos_por_numero, 0276) — aqui
  -- só se CONTA o que ficou sem vencimento.
  SELECT count(*) INTO v_sem_liq
    FROM raw.lancamentos_operacao WHERE liquidacao IS NULL AND lancamento_numero IS NOT NULL;
  SELECT count(*) INTO v_ausentes
    FROM raw.lancamentos_operacao
   WHERE liquidacao IS NULL AND vencimento IS NULL AND lancamento_numero IS NOT NULL;

  IF v_ausentes > v_baseline THEN
    v_avisos := v_avisos || format(
      'ALARME cruzamento-vencimento: %s lançamento(s) sem liquidação e sem vencimento nas bases vizinhas '
      '(baseline conhecido: %s). Não bloqueia a carga — conferir a raspagem/planilhas de origem.',
      v_ausentes, v_baseline);
  END IF;

  -- v6.6.3 (0325): a derivação do FATO (e a regeneração da dimensão que vinha depois) saiu para
  -- analytics.derivar_fato_lancamento_operacao(), que lê a fonte vigente pela chave (upload: esta crua; api: a cópia da
  -- sombra — a promoção do upload NÃO sobrescreve o fato com o upload quando a Operação está em api). `linhas` segue sendo
  -- o que o UPLOAD gravaria (mesmo filtro, sobre a crua recém-promovida), logo idêntico a hoje com a chave em upload.
  PERFORM analytics.derivar_fato_lancamento_operacao();
  SELECT count(*) INTO v_gravadas
    FROM raw.lancamentos_operacao
   WHERE valor IS NOT NULL AND operacao IS NOT NULL AND tipo IN ('Entrada', 'Saída');

  v_descartadas := v_total_stg - v_gravadas;
  IF v_descartadas > 0 THEN
    v_avisos := v_avisos || format(
      '%s linha(s) do arquivo sem operação, valor ou tipo utilizável (placeholder do scrape ou célula '
      'vazia) não foram gravadas — mesmo critério do parser de cliente anterior.', v_descartadas);
  END IF;

  v_result := jsonb_build_object(
    'linhas', v_gravadas,
    'linhas_descartadas', v_descartadas,
    'cruzamento', jsonb_build_object(
      'sem_liquidacao', v_sem_liq, 'ausentes', v_ausentes, 'baseline_ausentes', v_baseline
    ),
    'avisos', to_jsonb(v_avisos),
    'operacoes_antes', v_antes
  );

  INSERT INTO ingestao.promocao (base, carga_id, resultado)
  VALUES ('lancamentos-operacao', p_carga_id, v_result)
  ON CONFLICT (base, carga_id) DO NOTHING;

  TRUNCATE raw.lancamentos_operacao_staging RESTART IDENTITY;

  RETURN v_result;
END;
$function$;
REVOKE ALL ON FUNCTION public.promover_carga_operacao(jsonb, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.promover_carga_operacao(jsonb, uuid) TO service_role, ingestor;
COMMENT ON FUNCTION public.promover_carga_operacao(jsonb, uuid) IS
  'v6.0.0/M5: promove a staging de Lançamentos por Operação para raw.lancamentos_operacao numa transação única e deriva analytics.fato_lancamento_operacao (status/data_final/mes_ano calculados com "hoje" de São Paulo, anexo §6). Esta base não tem checksum monetário no arquivo (contrato §4) — o cruzamento de Vencimento vira ALARME em avisos, nunca RAISE. Idempotente por (base, carga_id) via ingestao.promocao. v6.1.0: propaga operacao_id (0287) e devolve em "operacoes_antes" o conjunto de operações da base ANTES da troca, capturado sob o lock (0288) — o replay devolve o original. v6.6.3 (0325): a derivação do fato saiu para analytics.derivar_fato_lancamento_operacao() (fonte pela chave; mesma saída com a chave em upload). SEM exigir_acesso no corpo POR DESENHO: RPC de carga, protegida por GRANT — só service_role executa.';

-- 3.4 public.regenerar_fluxo_caixa — corpo vivo; mudanças: as duas cruas -> visões de fonte; TRUNCATE ... RESTART IDENTITY ->
--     DELETE + RESTART transacional da sequência (item 5: leitor do fato não é bloqueado; ids recomeçam de 1, saída idêntica).
CREATE OR REPLACE FUNCTION public.regenerar_fluxo_caixa()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_data_base    date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;  -- "hoje" SP (§3.8)
  v_corte        date := DATE '2028-12-31';                               -- §3.4
  v_contas_novas text[];
  v_realizado_n  int;
  v_previsto_n   int;
  v_excluidos    int;
  v_result       jsonb;
BEGIN
  -- Lista de cartões conhecida (mesma da v1 regenerar_financeiro_lancamentos, ADR-0065/0067):
  -- saída em conta-cartão é excluída do realizado no cômputo (Abordagem B) — a classificação
  -- eh_cartao_credito é o que sustenta isso nos consumidores (M3).
  -- v6.6.3 (0325): as fontes são as VISÕES de fonte (a crua do upload com a chave em upload; a cópia da sombra com api).
  WITH contas_todas AS (
    SELECT DISTINCT conta FROM monde.vw_fonte_movimentacao WHERE conta IS NOT NULL
    UNION
    SELECT DISTINCT conta FROM monde.vw_fonte_aberto       WHERE conta IS NOT NULL
  ),
  novas AS (
    SELECT ct.conta
    FROM contas_todas ct
    WHERE NOT EXISTS (SELECT 1 FROM financeiro.dim_conta_bancaria d WHERE d.conta = ct.conta)
  )
  SELECT array_agg(conta ORDER BY conta) INTO v_contas_novas FROM novas;

  -- 1. Auto-sync dim_conta_bancaria (aditivo; ON CONFLICT preserva classificação manual)
  INSERT INTO financeiro.dim_conta_bancaria (conta, tipo, eh_cartao_credito)
  SELECT
    ct.conta,
    CASE WHEN ct.conta LIKE 'WCLARA - %'
           OR ct.conta IN ('CC ASAAS','CCAB - AA','CCAB - AD','CCAB - VS','CCMV - MC','VISA WT','MASTERCARD WT')
         THEN 'cartao_credito' ELSE 'outro' END,
    CASE WHEN ct.conta LIKE 'WCLARA - %'
           OR ct.conta IN ('CC ASAAS','CCAB - AA','CCAB - AD','CCAB - VS','CCMV - MC','VISA WT','MASTERCARD WT')
         THEN TRUE ELSE FALSE END
  FROM (
    SELECT DISTINCT conta FROM monde.vw_fonte_movimentacao WHERE conta IS NOT NULL
    UNION
    SELECT DISTINCT conta FROM monde.vw_fonte_aberto       WHERE conta IS NOT NULL
  ) ct
  ON CONFLICT (conta) DO NOTHING;

  -- 2. Auto-sync dim_categoria (aditivo; atualiza grupo se mudou).
  --    DEDUP por categoria ANTES do INSERT (DISTINCT ON): as 2 fontes são independentes e
  --    o Monde pode trazer a MESMA categoria com grupo divergente (ou NULL num export e
  --    preenchido no outro) — sem dedup, o ON CONFLICT DO UPDATE atingiria a mesma linha 2×
  --    e abortaria a função ("cannot affect row a second time"). Desempate determinístico:
  --    prefere grupo NÃO-nulo e, entre eles, o maior alfabeticamente.
  INSERT INTO financeiro.dim_categoria (categoria, grupo_categoria)
  SELECT categoria, grupo_categoria
  FROM (
    SELECT DISTINCT ON (categoria)
      categoria,
      COALESCE(grupo_categoria, 'Sem Grupo') AS grupo_categoria
    FROM (
      SELECT categoria, grupo_categoria FROM monde.vw_fonte_movimentacao WHERE categoria IS NOT NULL
      UNION ALL
      SELECT categoria, grupo_categoria FROM monde.vw_fonte_aberto       WHERE categoria IS NOT NULL
    ) src
    ORDER BY categoria, (grupo_categoria IS NULL), grupo_categoria DESC
  ) d
  ON CONFLICT (categoria) DO UPDATE SET grupo_categoria = EXCLUDED.grupo_categoria;

  -- 3. Rebuild fato_fluxo
  -- v6.6.3 (0325): DELETE + RESTART da sequência, em vez de TRUNCATE ... RESTART IDENTITY. O TRUNCATE toma ACCESS EXCLUSIVE até
  -- o commit e derrubaria as telas (authenticated, 8 s) a cada promoção da API; o DELETE é MVCC (o leitor vê o retrato anterior).
  -- O RESTART de sequência é transacional e não toca a tabela: ids recomeçam de 1, como antes (nenhum consumidor persiste o id).
  -- `WHERE true`: o pg_safeupdate do `authenticator` recusa DELETE sem WHERE (as promocoes do upload chegam pelo PostgREST).
  DELETE FROM financeiro.fato_fluxo WHERE true;
  ALTER SEQUENCE financeiro.fato_fluxo_id_seq RESTART;

  -- 3a. REALIZADO — movimentações com data_movimentacao <= data-base
  INSERT INTO financeiro.fato_fluxo (
    origem, origem_id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao,
    pessoa, descricao, valor, categoria_id, conta_bancaria_id, tipo, data_competencia, pos_corte
  )
  SELECT
    'movimentacao', r.id, r.numero, r.venda_no, r.emissao, r.vencimento, r.liquidacao, r.data_movimentacao,
    r.pessoa, r.descricao, r.valor, dc.id, dcb.id,
    'realizado', r.data_movimentacao, (r.data_movimentacao > v_corte)
  FROM monde.vw_fonte_movimentacao r
  LEFT JOIN financeiro.dim_categoria      dc  ON dc.categoria = r.categoria
  LEFT JOIN financeiro.dim_conta_bancaria dcb ON dcb.conta    = r.conta
  WHERE r.data_movimentacao IS NOT NULL
    AND r.data_movimentacao <= v_data_base;
  GET DIAGNOSTICS v_realizado_n = ROW_COUNT;

  -- 3b. PREVISTO (a) — movimentações FUTURAS (data_movimentacao > data-base): vencimento = movimentação (§3.3)
  INSERT INTO financeiro.fato_fluxo (
    origem, origem_id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao,
    pessoa, descricao, valor, categoria_id, conta_bancaria_id, tipo, data_competencia, pos_corte
  )
  SELECT
    'movimentacao', r.id, r.numero, r.venda_no, r.emissao, r.data_movimentacao, r.liquidacao, r.data_movimentacao,
    r.pessoa, r.descricao, r.valor, dc.id, dcb.id,
    'previsto', r.data_movimentacao, (r.data_movimentacao > v_corte)
  FROM monde.vw_fonte_movimentacao r
  LEFT JOIN financeiro.dim_categoria      dc  ON dc.categoria = r.categoria
  LEFT JOIN financeiro.dim_conta_bancaria dcb ON dcb.conta    = r.conta
  WHERE r.data_movimentacao IS NOT NULL
    AND r.data_movimentacao > v_data_base;

  -- 3c. PREVISTO (b) — títulos em aberto, por vencimento
  INSERT INTO financeiro.fato_fluxo (
    origem, origem_id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao,
    pessoa, descricao, valor, categoria_id, conta_bancaria_id, tipo, data_competencia, pos_corte
  )
  SELECT
    'em_aberto', r.id, r.numero, r.venda_no, r.emissao, r.vencimento, r.liquidacao, NULL,
    r.pessoa, r.descricao, r.valor, dc.id, dcb.id,
    'previsto', r.vencimento, (r.vencimento > v_corte)
  FROM monde.vw_fonte_aberto r
  LEFT JOIN financeiro.dim_categoria      dc  ON dc.categoria = r.categoria
  LEFT JOIN financeiro.dim_conta_bancaria dcb ON dcb.conta    = r.conta
  WHERE r.vencimento IS NOT NULL;

  SELECT count(*) INTO v_previsto_n FROM financeiro.fato_fluxo WHERE tipo = 'previsto';

  -- Linhas descartadas por data-eixo nula (aviso, nunca silêncio — invariante 3).
  SELECT (SELECT count(*) FROM monde.vw_fonte_movimentacao WHERE data_movimentacao IS NULL)
       + (SELECT count(*) FROM monde.vw_fonte_aberto        WHERE vencimento        IS NULL)
    INTO v_excluidos;

  v_result := jsonb_build_object(
    'data_base',          to_char(v_data_base, 'YYYY-MM-DD'),
    'realizado_n',        v_realizado_n,
    'previsto_n',         v_previsto_n,
    'futuras_n',          (SELECT count(*) FROM financeiro.fato_fluxo WHERE origem='movimentacao' AND tipo='previsto'),
    'pos_corte_n',        (SELECT count(*) FROM financeiro.fato_fluxo WHERE pos_corte),
    'excluidos_data_nula', v_excluidos,
    'contas_novas',       COALESCE(to_jsonb(v_contas_novas), '[]'::jsonb),
    'contas_novas_n',     COALESCE(array_length(v_contas_novas, 1), 0)
  );
  RETURN v_result;
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.regenerar_fluxo_caixa() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.regenerar_fluxo_caixa() TO service_role;
COMMENT ON FUNCTION public.regenerar_fluxo_caixa() IS
  'Reconstroi financeiro.fato_fluxo (realizado <= hoje SP; movimentacao futura e Em aberto = previsto; pos_corte > 2028-12-31) e faz o auto-sync de dim_conta_bancaria/dim_categoria. v6.6.3 (0325): le as visoes monde.vw_fonte_movimentacao/vw_fonte_aberto (crua do upload ou copia da sombra, conforme a chave por base) e apaga com DELETE + RESTART da sequencia em vez de TRUNCATE (leitor nao bloqueado); mesma saida com a chave em upload. Chamada pelas promocoes do upload (sob o lock 4017050), por monde_sb_promover e por monde_sb_fonte_definir.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 4. Leitores: DRE de caixa por centro e Geral/recebíveis — corpos VIVOS (catálogo de 11/12), fonte pelas visões vigentes
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION financeiro.dre_caixa_centro_nucleo(p_ano integer, p_ajuste boolean, p_rateio boolean)
 RETURNS json
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  -- Regras da identificação (§3.3) — constantes NOMEADAS; mudar é decisão de produto.
  c_janela_antes   CONSTANT int  := 1;                    -- dias ANTES da data do registro
  c_janela_depois  CONSTANT int  := 2;                    -- dias DEPOIS (o Monde registra o dia em que o dinheiro caiu)
  c_grupo_receita  CONSTANT text := 'Receita de Vendas';  -- grupo do Monde dos candidatos (M0/Q4)
  c_cat_taxa       CONSTANT int  := 38;                   -- dim_categoria "Taxa de Antecipação" (M0/Q3)

  v_hoje      date := current_date;
  v_rel       text;
  v_mes       int;
  v_zeros     numeric[] := ARRAY(SELECT 0::numeric FROM generate_series(1, 12));
  e           record;
  c           record;
  b           record;
  v_falta     numeric;
  v_v         numeric;
  v_n         int;
  v_taxa      numeric;
  v_taxa_ids  bigint[];
  v_res       json;
BEGIN
  PERFORM app.exigir_acesso(ARRAY['financeiro/dre']);

  IF p_ano IS NULL OR p_ano < 2000 OR p_ano > 2100 THEN
    RAISE EXCEPTION 'Ano inválido.';
  END IF;
  p_ajuste := coalesce(p_ajuste, true);
  p_rateio := coalesce(p_rateio, false);

  v_rel := CASE
    WHEN p_ano < extract(year FROM v_hoje)::int THEN 'fechado'
    WHEN p_ano = extract(year FROM v_hoje)::int THEN 'corrente'
    ELSE 'futuro'
  END;
  v_mes := CASE WHEN v_rel = 'corrente' THEN extract(month FROM v_hoje)::int END;

  DROP TABLE IF EXISTS _cc_fato, _cc_parte, _cc_usado, _cc_taxa_usada, _cc_receb, _cc_evento,
                       _cc_val, _cc_agg, _cc_cat, _cc_bloco, _cc_rateio;

  -- ── Realizado do ano: a MESMA fonte e o MESMO predicado do Realizado de get_dre_mensal (inv. 2) ──
  CREATE TEMP TABLE _cc_fato ON COMMIT DROP AS
  SELECT f.id, f.numero, f.categoria_id, f.conta_bancaria_id,
         f.data_competencia AS mov, f.vencimento, f.valor,
         extract(month FROM f.data_competencia)::int AS m,
         dc.grupo_categoria AS grupo
    FROM financeiro.fato_fluxo f
    LEFT JOIN financeiro.dim_categoria dc ON dc.id = f.categoria_id
   WHERE f.tipo = 'realizado'
     AND f.data_competencia >= make_date(p_ano, 1, 1)
     AND f.data_competencia <  make_date(p_ano + 1, 1, 1);
  CREATE INDEX ON _cc_fato (conta_bancaria_id, mov);
  CREATE INDEX ON _cc_fato (id);

  -- Cada linha do fato × centro pelo rateio do Número (Σ pesos = 1 por Número, 0304). Sem rateio = Sem centro.
  -- v6.6.3 (0325): o rateio vem da visão vigente (financeiro.centro_custo_rateio com a chave em upload; a cópia da sombra com api).
  CREATE TEMP TABLE _cc_parte ON COMMIT DROP AS
  SELECT f.id, coalesce(r.centro, 'sem_centro') AS centro, coalesce(r.peso, 1::numeric) AS peso
    FROM _cc_fato f
    LEFT JOIN financeiro.vw_centro_custo_rateio_vigente r ON r.numero = f.numero;
  CREATE INDEX ON _cc_parte (id);
  -- ── Rateio do CSC (0308, decisão do Yan no PR #311) ────────────────────────────────────
  -- Só com p_rateio: a parte CSC de cada linha cuja categoria tem rateio vira partes de Trips, Weddings e
  -- Corporativo pelos % (Σ = 100, CHECK da tabela). O % do GRUPO (bloco-folha do mapa) vence o da categoria —
  -- no drawer, grupo preenchido trava as categorias dele. Sem centro e os demais centros NÃO mudam; tudo o que
  -- vem depois soma valor × peso por centro, então árvore, recebíveis e taxa do Monde saem da mesma conta.
  IF p_rateio THEN
    CREATE TEMP TABLE _cc_rateio ON COMMIT DROP AS
    -- Apelidos rgrp/rcat: `b`, `c` e `e` são variáveis record do DECLARE e o PL/pgSQL as resolveria primeiro.
    SELECT mp.categoria_id,
           CASE WHEN rgrp.bloco_chave IS NOT NULL THEN rgrp.pct_trips    ELSE rcat.pct_trips    END AS pct_trips,
           CASE WHEN rgrp.bloco_chave IS NOT NULL THEN rgrp.pct_weddings ELSE rcat.pct_weddings END AS pct_weddings,
           CASE WHEN rgrp.bloco_chave IS NOT NULL THEN rgrp.pct_corp     ELSE rcat.pct_corp     END AS pct_corp
      FROM financeiro.dre_categoria_map mp
      LEFT JOIN financeiro.dre_rateio_csc rgrp ON rgrp.bloco_chave  = mp.bloco_chave
      LEFT JOIN financeiro.dre_rateio_csc rcat ON rcat.categoria_id = mp.categoria_id
     WHERE rgrp.bloco_chave IS NOT NULL OR rcat.categoria_id IS NOT NULL;

    INSERT INTO _cc_parte (id, centro, peso)
    SELECT p.id, x.centro, p.peso * x.pct / 100
      FROM _cc_parte p
      JOIN _cc_fato f    ON f.id = p.id
      JOIN _cc_rateio rc ON rc.categoria_id = f.categoria_id
     CROSS JOIN LATERAL (VALUES ('trips', rc.pct_trips), ('weddings', rc.pct_weddings), ('corp', rc.pct_corp)) AS x(centro, pct)
     WHERE p.centro = 'csc' AND x.pct > 0;

    DELETE FROM _cc_parte p
     USING _cc_fato f, _cc_rateio rc
     WHERE p.id = f.id AND rc.categoria_id = f.categoria_id AND p.centro = 'csc';
  END IF;

  ANALYZE _cc_fato;    -- CTAS nasce sem estatística: margem para quando o fato crescer (B5)
  ANALYZE _cc_parte;

  -- ── Identificação dos recebíveis antecipados (§3.3) ─────────────────────────────────────
  CREATE TEMP TABLE _cc_usado      (fato_id bigint PRIMARY KEY) ON COMMIT DROP;
  CREATE TEMP TABLE _cc_taxa_usada (fato_id bigint PRIMARY KEY) ON COMMIT DROP;
  CREATE TEMP TABLE _cc_receb (
    evento_id bigint, numero text, mov date, venc date, valor numeric, fracao numeric, ids bigint[]
  ) ON COMMIT DROP;
  CREATE TEMP TABLE _cc_evento (
    id bigint, data date, conta text, valor numeric, taxa_registro numeric,
    identificado numeric, n_recebiveis int, taxa_monde numeric, motivo text
  ) ON COMMIT DROP;

  FOR e IN
    SELECT a.id, a.data, a.valor_antecipado, coalesce(a.desconto, 0) AS desconto, ac.nome AS conta,
           dp.conta_bancaria_id, dp.antecedencia_min_dias
      FROM financeiro.antecipacao a
      JOIN financeiro.antecipacao_conta ac ON ac.id = a.conta_id
      LEFT JOIN financeiro.antecipacao_conta_monde dp ON dp.antecipacao_conta_id = a.conta_id
     WHERE a.data >= make_date(p_ano, 1, 1) AND a.data < make_date(p_ano + 1, 1, 1)
     ORDER BY a.data, a.id
  LOOP
    v_falta := e.valor_antecipado;
    v_n := 0;
    v_taxa := 0;
    IF e.conta_bancaria_id IS NOT NULL THEN
      FOR c IN
        SELECT f.numero, f.mov, f.vencimento AS venc, sum(f.valor) AS valor, array_agg(f.id) AS ids
          FROM _cc_fato f
         WHERE f.grupo = c_grupo_receita
           AND f.valor > 0
           AND f.numero IS NOT NULL
           AND f.conta_bancaria_id = e.conta_bancaria_id
           -- Só categoria que está NA ÁRVORE: um recebível de categoria na bandeja/excluída seria
           -- deslocado fora da árvore e quebraria Σ Resultado de caixa ≡ REX (revisor-db M2).
           AND EXISTS (SELECT 1 FROM financeiro.dre_categoria_map mp
                        WHERE mp.categoria_id = f.categoria_id AND NOT mp.excluida)
           AND f.mov BETWEEN e.data - c_janela_antes AND e.data + c_janela_depois
           AND f.vencimento IS NOT NULL
           AND f.vencimento - f.mov > e.antecedencia_min_dias
           AND NOT EXISTS (SELECT 1 FROM _cc_usado u WHERE u.fato_id = f.id)
         GROUP BY f.numero, f.mov, f.vencimento
         -- Desempate TOTAL (revisor-db M3): o mesmo Número pode ter dois grupos com a mesma
         -- antecedência e a mesma soma em datas diferentes.
         ORDER BY (f.vencimento - f.mov) DESC, sum(f.valor) DESC, f.numero COLLATE "C", f.mov, f.vencimento
      LOOP
        EXIT WHEN v_falta <= 0;
        v_v := least(c.valor, v_falta);
        INSERT INTO _cc_receb VALUES (e.id, c.numero, c.mov, c.venc, c.valor, v_v / c.valor, c.ids);
        INSERT INTO _cc_usado SELECT unnest(c.ids);
        v_falta := v_falta - v_v;
        v_n := v_n + 1;
      END LOOP;

      -- Taxa do Monde desta antecipação: mesma conta e janela; a linha fica com a antecipação mais antiga.
      SELECT coalesce(sum(f.valor), 0), array_agg(f.id)
        INTO v_taxa, v_taxa_ids
        FROM _cc_fato f
       WHERE f.categoria_id = c_cat_taxa
         AND f.conta_bancaria_id = e.conta_bancaria_id
         AND f.mov BETWEEN e.data - c_janela_antes AND e.data + c_janela_depois
         AND NOT EXISTS (SELECT 1 FROM _cc_taxa_usada t WHERE t.fato_id = f.id);
      IF v_taxa_ids IS NOT NULL THEN
        INSERT INTO _cc_taxa_usada SELECT unnest(v_taxa_ids);
      END IF;
    END IF;

    INSERT INTO _cc_evento VALUES (
      e.id, e.data, e.conta, e.valor_antecipado, -e.desconto,
      e.valor_antecipado - greatest(v_falta, 0), v_n, v_taxa,
      CASE
        WHEN e.conta_bancaria_id IS NULL THEN 'conta sem de-para com o Monde'
        WHEN v_falta > 0.005 THEN 'recebíveis não encontrados nos recebimentos da conta'
      END
    );
  END LOOP;

  -- ── Valores por (centro, categoria, mês) ────────────────────────────────────────────────
  CREATE TEMP TABLE _cc_val (centro text, categoria_id int, m int, v numeric) ON COMMIT DROP;
  INSERT INTO _cc_val
  SELECT p.centro, f.categoria_id, f.m, f.valor * p.peso
    FROM _cc_fato f JOIN _cc_parte p ON p.id = f.id
   WHERE NOT p_ajuste OR f.categoria_id IS DISTINCT FROM c_cat_taxa;   -- sem NULL em comparação (B3)

  IF p_ajuste THEN
    -- O recebível antecipado sai do mês em que o dinheiro caiu…
    INSERT INTO _cc_val
    SELECT p.centro, f.categoria_id, f.m, -(f.valor * r.fracao * p.peso)
      FROM _cc_receb r
      CROSS JOIN LATERAL unnest(r.ids) AS u(id)
      JOIN _cc_fato f ON f.id = u.id
      JOIN _cc_parte p ON p.id = f.id;
    -- …e volta ao mês do vencimento original, no mesmo centro dono (se o vencimento cai no ano).
    INSERT INTO _cc_val
    SELECT p.centro, f.categoria_id, extract(month FROM r.venc)::int, f.valor * r.fracao * p.peso
      FROM _cc_receb r
      CROSS JOIN LATERAL unnest(r.ids) AS u(id)
      JOIN _cc_fato f ON f.id = u.id
      JOIN _cc_parte p ON p.id = f.id
     WHERE extract(year FROM r.venc)::int = p_ano;
  END IF;

  CREATE TEMP TABLE _cc_agg ON COMMIT DROP AS
  SELECT centro, categoria_id, m, sum(v) AS v FROM _cc_val GROUP BY 1, 2, 3;

  -- Categorias por centro: as MESMAS do mapa vivo (sem as excluídas), 12 meses.
  CREATE TEMP TABLE _cc_cat ON COMMIT DROP AS
  SELECT ce.id AS centro, mp.categoria_id,
         array_agg(coalesce(a.v, 0) ORDER BY i.i)::numeric[] AS r
    FROM financeiro.centro_custo ce
    CROSS JOIN financeiro.dre_categoria_map mp
    CROSS JOIN generate_series(1, 12) AS i(i)
    LEFT JOIN _cc_agg a ON a.centro = ce.id AND a.categoria_id = mp.categoria_id AND a.m = i.i
   WHERE NOT mp.excluida
   GROUP BY ce.id, mp.categoria_id;

  -- Blocos: folhas (Σ das categorias) e, na ordem, os de fórmula — a MESMA mecânica de get_dre_mensal.
  CREATE TEMP TABLE _cc_bloco (centro text, chave text, r numeric[], PRIMARY KEY (centro, chave)) ON COMMIT DROP;
  INSERT INTO _cc_bloco (centro, chave, r)
  SELECT ce.id, g.bloco_chave, array_agg(coalesce(s.v, 0) ORDER BY i.i)::numeric[]
    FROM financeiro.centro_custo ce
    CROSS JOIN (SELECT DISTINCT bloco_chave FROM financeiro.dre_categoria_map WHERE NOT excluida) g
    CROSS JOIN generate_series(1, 12) AS i(i)
    LEFT JOIN LATERAL (
      SELECT sum(cc.r[i.i]) AS v
        FROM _cc_cat cc
        JOIN financeiro.dre_categoria_map mp ON mp.categoria_id = cc.categoria_id
       WHERE cc.centro = ce.id AND mp.bloco_chave = g.bloco_chave AND NOT mp.excluida
    ) s ON true
   GROUP BY ce.id, g.bloco_chave;

  FOR b IN SELECT chave, formula FROM financeiro.dre_bloco WHERE formula IS NOT NULL ORDER BY ordem
  LOOP
    INSERT INTO _cc_bloco (centro, chave, r)
    SELECT ce.id, b.chave, array_agg(coalesce(s.v, 0) ORDER BY i.i)::numeric[]
      FROM financeiro.centro_custo ce
      CROSS JOIN generate_series(1, 12) AS i(i)
      LEFT JOIN LATERAL (
        SELECT sum(v.r[i.i]) AS v
          FROM _cc_bloco v
         WHERE v.centro = ce.id AND v.chave IN (SELECT jsonb_array_elements_text(b.formula))
      ) s ON true
     GROUP BY ce.id;
  END LOOP;

  SELECT json_build_object(
    'ano',          p_ano,
    'hoje',         v_hoje,
    'relacao',      v_rel,
    'mes_corrente', v_mes,
    'ajuste',       p_ajuste,
    'rateio',       p_rateio,
    'arvores', (
      SELECT json_object_agg(ce.id, (
        SELECT coalesce(json_agg(t.linha ORDER BY t.ord, t.sub_ord), '[]'::json)
          FROM (
            SELECT bl.ordem AS ord, 0 AS sub_ord,
                   json_build_object(
                     't', bl.tipo, 'chave', bl.chave, 'rotulo', bl.rotulo, 'estrela', bl.nota_estrela,
                     'meses', coalesce(vb.r, v_zeros), 'prev_corrente', NULL, 'venc', 0,
                     'total', (SELECT sum(x) FROM unnest(coalesce(vb.r, v_zeros)) x)
                   ) AS linha
              FROM financeiro.dre_bloco bl
              LEFT JOIN _cc_bloco vb ON vb.centro = ce.id AND vb.chave = bl.chave
            UNION ALL
            SELECT bl.ordem, mp.ordem,
                   json_build_object(
                     't', 'cat', 'g', mp.bloco_chave, 'categoria_id', mp.categoria_id,
                     'rotulo', coalesce(mp.rotulo, dc.categoria), 'estrela', mp.nota_estrela,
                     'meses', coalesce(cc.r, v_zeros), 'prev_corrente', NULL, 'venc', 0,
                     'total', (SELECT sum(x) FROM unnest(coalesce(cc.r, v_zeros)) x)
                   )
              FROM financeiro.dre_categoria_map mp
              JOIN financeiro.dre_bloco bl ON bl.chave = mp.bloco_chave
              JOIN financeiro.dim_categoria dc ON dc.id = mp.categoria_id
              LEFT JOIN _cc_cat cc ON cc.centro = ce.id AND cc.categoria_id = mp.categoria_id
             WHERE NOT mp.excluida
               AND NOT (p_ajuste AND mp.categoria_id = c_cat_taxa)
          ) t
      ) ORDER BY ce.ordem)
      FROM financeiro.centro_custo ce
    ),
    'recebiveis', (
      SELECT coalesce(json_agg(json_build_object(
               'dono', x.centro, 'mes_antecipacao', x.ma, 'mes_vencimento', x.mv, 'valor', x.v
             ) ORDER BY x.ma, x.mv, x.centro), '[]'::json)
        FROM (
          SELECT p.centro,
                 extract(month FROM r.mov)::int AS ma,
                 (extract(year FROM r.venc)::int - p_ano) * 12 + extract(month FROM r.venc)::int AS mv,
                 sum(f.valor * r.fracao * p.peso) AS v
            FROM _cc_receb r
            CROSS JOIN LATERAL unnest(r.ids) AS u(id)
            JOIN _cc_fato f ON f.id = u.id
            JOIN _cc_parte p ON p.id = f.id
           WHERE p_ajuste
           GROUP BY 1, 2, 3
        ) x
    ),
    'taxa_monde', (
      SELECT json_object_agg(ce.id, (
        SELECT array_agg(coalesce(t.v, 0) ORDER BY i.i)
          FROM generate_series(1, 12) AS i(i)
          LEFT JOIN (
            SELECT f.m, sum(f.valor * p.peso) AS v
              FROM _cc_fato f JOIN _cc_parte p ON p.id = f.id
             WHERE p_ajuste AND f.categoria_id = c_cat_taxa AND p.centro = ce.id
             GROUP BY f.m
          ) t ON t.m = i.i
      ) ORDER BY ce.ordem)
      FROM financeiro.centro_custo ce
    ),
    'eventos', (
      SELECT coalesce(json_agg(json_build_object(
               'data', ev.data, 'conta', ev.conta, 'valor', ev.valor, 'identificado', ev.identificado,
               'n_recebiveis', ev.n_recebiveis, 'taxa_registro', ev.taxa_registro,
               'taxa_monde', ev.taxa_monde, 'motivo', ev.motivo
             ) ORDER BY ev.data, ev.id), '[]'::json)
        FROM _cc_evento ev
    ),
    'cobertura', (
      SELECT json_build_object(
               'valor_movimentado', coalesce(sum(abs(f.valor * p.peso)), 0),
               'sem_centro',        coalesce(sum(abs(f.valor * p.peso)) FILTER (WHERE p.centro = 'sem_centro'), 0)
             )
        FROM _cc_fato f
        JOIN _cc_parte p ON p.id = f.id
       WHERE EXISTS (SELECT 1 FROM financeiro.dre_categoria_map mp
                      WHERE mp.categoria_id = f.categoria_id AND NOT mp.excluida)
    ),
    -- v6.6.3 (0325): pela chave. upload = os anos da crua do centro de custo (como sempre). api = os anos do fato realizado que
    -- têm rateio na cópia da sombra (a cópia não guarda a data do lançamento; o fato é derivado da Movimentação vigente).
    'anos_com_centro', (
      SELECT coalesce(json_agg(a ORDER BY a), '[]'::json)
        FROM (SELECT DISTINCT extract(year FROM movimentacao)::int AS a
                FROM raw.lancamentos_centro_custo
               WHERE movimentacao IS NOT NULL
                 AND monde.sb_fonte_de('lancamentos-centro-custo') = 'upload'
              UNION
              SELECT DISTINCT extract(year FROM fx.data_competencia)::int
                FROM financeiro.fato_fluxo fx
               WHERE fx.tipo = 'realizado'
                 AND monde.sb_fonte_de('lancamentos-centro-custo') = 'api'
                 AND EXISTS (SELECT 1 FROM financeiro.vw_centro_custo_rateio_vigente rv WHERE rv.numero = fx.numero)) y
    ),
    'centro_carregado_em', (
      SELECT max(concluido_em) FROM ingestao.carga
       WHERE base = 'lancamentos-centro-custo' AND status = 'aplicada'
    ),
    'antecipacoes_atualizado_em', (
      SELECT greatest(max(criado_em), max(atualizado_em)) FROM financeiro.antecipacao
    )
  ) INTO v_res;

  RETURN v_res;
END;
$function$;
REVOKE ALL ON FUNCTION financeiro.dre_caixa_centro_nucleo(integer, boolean, boolean) FROM PUBLIC, anon, authenticated;
COMMENT ON FUNCTION financeiro.dre_caixa_centro_nucleo(integer, boolean, boolean) IS
  'v6.5.1 (0308): núcleo INTERNO da DRE de caixa por centro (corpo da 0306) + rateio do CSC (p_rateio). Só os wrappers SECURITY DEFINER get_dre_caixa_centro / get_dre_caixa_centro_rateio o chamam. v6.6.3 (0325): rateio e anos_com_centro pela chave da base lancamentos-centro-custo (financeiro.vw_centro_custo_rateio_vigente); mesma saida com a chave em upload.';

CREATE OR REPLACE FUNCTION public.get_geral_recebiveis()
 RETURNS json
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_carga_id uuid;
  v_dp       date;
  v_gravado  timestamptz;
  v_semana   date;
  v_res      json;
BEGIN
  PERFORM app.exigir_acesso(ARRAY['financeiro/geral']);

  -- Carga vigente = a última foto de carga (gravada na MESMA transação do TRUNCATE+INSERT do raw).
  -- v6.6.3 (0325): posição e fotos pelas visões vigentes (a crua e as fotos do upload com a chave em upload; a cópia e as fotos
  -- diárias do espelho — D5 — com api).
  SELECT fc.carga_id, fc.data_posicao, fc.gravado_em
    INTO v_carga_id, v_dp, v_gravado
    FROM financeiro.vw_cr_foto_carga_vigente fc
   ORDER BY fc.gravado_em DESC, fc.carga_id DESC
   LIMIT 1;

  -- Sem base: zeros e listas vazias (nunca zero fabricado como se houvesse posição).
  IF v_carga_id IS NULL OR NOT EXISTS (SELECT 1 FROM financeiro.vw_contas_receber_vigente) THEN
    RETURN json_build_object(
      'carga',              NULL::json,
      'inadimplente',       json_build_object('n', 0, 'valor', 0, 'faixas', '[]'::json),
      'historico_desde',    (SELECT min(fc.data_posicao) FROM financeiro.vw_cr_foto_carga_vigente fc),
      -- A UI trata "sem base" pela chave `carga` nula.
      'em_aberto',          json_build_object('n', 0, 'valor', 0),
      'vencido',            json_build_object('n', 0, 'valor', 0),
      'devedores',          '[]'::json,
      'referencia_semana',  NULL::json,
      'evolucao_semanal',   '[]'::json
    );
  END IF;

  -- Segunda-feira da semana (seg–dom, ISO) da posição atual.
  v_semana  := date_trunc('week', v_dp::timestamp)::date;

  WITH ab AS (
    -- O mesmo conjunto que a foto grava: em aberto + marcados Inadimplente (inclusive liquidados).
    SELECT r.pessoa, r.vencimento, r.liquidacao, r.valor_final, r.conferido
      FROM financeiro.vw_contas_receber_vigente r
     WHERE r.liquidacao IS NULL OR r.conferido = 'Inadimplente'
  ),
  inad AS (
    -- Inadimplente = SÓ a marcação do Financeiro (decisão do GATE 1): em aberto E conferido='Inadimplente'.
    SELECT i.pessoa, i.vencimento, i.valor_final
      FROM ab i
     WHERE i.liquidacao IS NULL AND i.conferido = 'Inadimplente'
  ),
  tot AS (
    SELECT count(*) AS n, COALESCE(sum(i.valor_final), 0) AS valor FROM inad i
  ),
  fx AS (
    -- Faixas pelos dias de atraso (data_posicao − vencimento) dos MARCADOS; sem vencimento cai em
    -- 'nao_vencido' para a soma das faixas fechar com o total.
    SELECT CASE
             WHEN i.vencimento IS NULL OR v_dp - i.vencimento <= 0 THEN 'nao_vencido'
             WHEN v_dp - i.vencimento <= 30 THEN '1-30'
             WHEN v_dp - i.vencimento <= 60 THEN '31-60'
             WHEN v_dp - i.vencimento <= 90 THEN '61-90'
             ELSE '90+'
           END AS faixa,
           count(*) AS n,
           sum(i.valor_final) AS valor
      FROM inad i
     GROUP BY 1
  ),
  dev AS (
    -- Inadimplentes por DEVEDOR, com o aparo de Marketing (espaço/tab/CR/LF/NBSP).
    SELECT NULLIF(btrim(i.pessoa, E' \t\r\n' || chr(160)), '') AS pessoa,
           count(*)                                           AS n,
           sum(i.valor_final)                                 AS valor,
           max(v_dp - i.vencimento)                           AS maior_atraso
      FROM inad i
     GROUP BY 1
  ),
  semanas AS (
    -- A foto que REPRESENTA cada semana (seg–dom, pela data_posicao): a de maior (gravado_em, carga_id)
    -- da semana — a MESMA ordem da carga vigente — e só até a semana da vigente (ver a 0301).
    SELECT DISTINCT ON (date_trunc('week', fc.data_posicao::timestamp))
           date_trunc('week', fc.data_posicao::timestamp)::date AS semana,
           fc.carga_id,
           fc.data_posicao,
           fc.em_aberto          AS fc_ab_n,
           fc.inadimplente_n     AS fc_inad_n,
           fc.inadimplente_valor AS fc_inad_valor
      FROM financeiro.vw_cr_foto_carga_vigente fc
     WHERE date_trunc('week', fc.data_posicao::timestamp)::date <= v_semana
     ORDER BY date_trunc('week', fc.data_posicao::timestamp), fc.gravado_em DESC, fc.carga_id DESC
  ),
  sem_agg AS (
    -- Funil de CADA foto representante, com a data_posicao DAQUELA foto. O INADIMPLENTE sai da própria
    -- `contas_receber_foto_carga` (gravado na transação da carga, imune a uma futura poda do detalhe);
    -- em aberto e vencido só existem no DETALHE por título. `completo` = o detalhe ainda tem todos os
    -- títulos em aberto que a foto contou: se a retenção (decisão pendente, inv. 8) podar o detalhe de uma
    -- carga antiga, a semana sai da série (LACUNA na UI) em vez de virar um zero fabricado (inv. 4 —
    -- achado MÉDIO do revisor-db). count(f.numero) (NOT NULL na PK), nunca count(*): a linha nula do LEFT
    -- JOIN não pode contar como "em aberto"; uma posição realmente zerada (0 = 0) continua completa.
    SELECT s.semana,
           s.data_posicao,
           count(f.numero) FILTER (WHERE f.liquidacao IS NULL) = s.fc_ab_n                      AS completo,
           count(f.numero) FILTER (WHERE f.liquidacao IS NULL)                                  AS ab_n,
           COALESCE(sum(f.valor_final) FILTER (WHERE f.liquidacao IS NULL), 0)                  AS ab_valor,
           count(f.numero) FILTER (WHERE f.liquidacao IS NULL AND f.vencimento < s.data_posicao) AS venc_n,
           COALESCE(sum(f.valor_final) FILTER (WHERE f.liquidacao IS NULL
                                                 AND f.vencimento < s.data_posicao), 0)         AS venc_valor,
           s.fc_inad_n                                                                          AS inad_n,
           s.fc_inad_valor                                                                      AS inad_valor
      FROM semanas s
      LEFT JOIN financeiro.vw_cr_foto_vigente f ON f.carga_id = s.carga_id
     GROUP BY s.semana, s.data_posicao, s.fc_ab_n, s.fc_inad_n, s.fc_inad_valor
  )
  SELECT json_build_object(
    'carga', json_build_object('carga_id', v_carga_id, 'data_posicao', v_dp, 'gravado_em', v_gravado),
    'inadimplente', (
      SELECT json_build_object(
               'n',     t.n,
               'valor', t.valor,
               'faixas', (
                 SELECT json_agg(json_build_object(
                          'faixa', z.faixa,
                          'n',     COALESCE(f.n, 0),
                          'valor', COALESCE(f.valor, 0)
                        ) ORDER BY z.ord)
                   FROM (VALUES ('nao_vencido', 1), ('1-30', 2), ('31-60', 3), ('61-90', 4), ('90+', 5)) AS z(faixa, ord)
                   LEFT JOIN fx f ON f.faixa = z.faixa
               ))
        FROM tot t
    ),
    'historico_desde', (SELECT min(fc.data_posicao) FROM financeiro.vw_cr_foto_carga_vigente fc),
    -- Funil da posição atual (a posição vigente), em valor_final.
    'em_aberto', (
      SELECT json_build_object('n', count(*), 'valor', COALESCE(sum(x.valor_final), 0))
        FROM ab x
       WHERE x.liquidacao IS NULL
    ),
    'vencido', (
      SELECT json_build_object('n', count(*), 'valor', COALESCE(sum(x.valor_final), 0))
        FROM ab x
       WHERE x.liquidacao IS NULL AND x.vencimento < v_dp
    ),
    -- Lista COMPLETA dos devedores inadimplentes (sem corte; o top N é do front). Ordem total: valor DESC,
    -- pessoa ASC NULLS LAST (pessoa é única por grupo) ⇒ Σ n e Σ valor ≡ `inadimplente` por construção.
    'devedores', COALESCE((
      SELECT json_agg(json_build_object(
               'pessoa',       d.pessoa,
               'n',            d.n,
               'valor',        d.valor,
               'maior_atraso', d.maior_atraso
             ) ORDER BY d.valor DESC, d.pessoa ASC NULLS LAST)
        FROM dev d
    ), '[]'::json),
    -- Referência do Δ: o ponto da própria série imediatamente anterior à semana da posição atual.
    'referencia_semana', (
      SELECT json_build_object(
               'data_posicao', r.data_posicao,
               'em_aberto',    json_build_object('n', r.ab_n,   'valor', r.ab_valor),
               'vencido',      json_build_object('n', r.venc_n, 'valor', r.venc_valor),
               'inadimplente', json_build_object('n', r.inad_n, 'valor', r.inad_valor))
        FROM sem_agg r
       WHERE r.semana < v_semana AND r.completo
       ORDER BY r.semana DESC
       LIMIT 1
    ),
    'evolucao_semanal', COALESCE((
      SELECT json_agg(json_build_object(
               'semana',             e.semana,
               'data_posicao',       e.data_posicao,
               'inadimplente_n',     e.inad_n,
               'inadimplente_valor', e.inad_valor,
               'vencido_valor',      e.venc_valor
             ) ORDER BY e.semana)
        FROM sem_agg e
       WHERE e.completo
    ), '[]'::json)
  ) INTO v_res;

  RETURN v_res;
END $function$;
REVOKE EXECUTE ON FUNCTION public.get_geral_recebiveis() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.get_geral_recebiveis() TO authenticated, service_role;
GRANT  EXECUTE ON FUNCTION public.get_geral_recebiveis() TO verificador;
COMMENT ON FUNCTION public.get_geral_recebiveis() IS
  'Geral v6.5.0: posição de recebíveis na carga vigente de raw.contas_receber. em_aberto/vencido {n,valor}; inadimplente {n,valor,faixas} (marcação Conferido=Inadimplente); devedores [{pessoa,n,valor,maior_atraso}] (lista completa, do maior valor ao menor; aparo de pessoa de Marketing; Σ n e Σ valor ≡ inadimplente); referencia_semana (a última foto ANTES da semana da posição — pode ser de 2+ semanas atrás —, p/ o Δ; null sem foto anterior); evolucao_semanal [{semana,data_posicao,inadimplente_n,inadimplente_valor,vencido_valor}] (a última foto de cada semana seg–dom, do detalhe contas_receber_foto; semana sem carga não vem); historico_desde. Sem base: carga null, zeros e listas vazias. v6.6.3 (0325): posição e fotos pelas visões vigentes (financeiro.vw_contas_receber_vigente, vw_cr_foto_carga_vigente, vw_cr_foto_vigente): com a chave contas-receber em upload, a mesma saída; com api, a cópia da sombra e as fotos diárias do espelho (D5).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 5. Promoção: auxiliares internas (sem EXECUTE para ninguém) e a RPC do ciclo
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 5.1 Linhas do UPLOAD de cada base: a referência da guarda "encolheu" na 1ª promoção (ainda não há última promovida).
CREATE OR REPLACE FUNCTION monde.sb_upload_linhas(p_base text)
RETURNS integer
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_n integer;
BEGIN
  CASE p_base
    WHEN 'lancamentos-movimentacao' THEN SELECT count(*)::integer INTO v_n FROM raw.lancamentos_movimentacao;
    WHEN 'lancamentos-aberto'       THEN SELECT count(*)::integer INTO v_n FROM raw.titulos_em_aberto;
    WHEN 'contas-receber'           THEN SELECT count(*)::integer INTO v_n FROM raw.contas_receber;
    WHEN 'lancamentos-centro-custo' THEN SELECT count(*)::integer INTO v_n FROM financeiro.centro_custo_rateio;
    WHEN 'lancamentos-operacao'     THEN SELECT count(*)::integer INTO v_n FROM raw.lancamentos_operacao
                                          WHERE valor IS NOT NULL AND operacao IS NOT NULL AND tipo IN ('Entrada', 'Saída');
    ELSE RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base da chave de fonte', p_base USING ERRCODE = '22023';
  END CASE;
  RETURN v_n;
END;
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_upload_linhas(text) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_upload_linhas(text) IS
  'v6.6.3 (M6b): linhas do upload da base (Operacao: o filtro da derivacao). Referencia da guarda encolheu na 1a promocao. Interna.';

-- 5.2 Contagem e hash do CONTEÚDO da sombra (sem o id serial): md5 da lista ordenada dos md5 por linha — independe da ordem.
CREATE OR REPLACE FUNCTION monde.sb_sombra_resumo(p_base text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_r jsonb;
BEGIN
  CASE p_base
    WHEN 'lancamentos-movimentacao' THEN
      SELECT jsonb_build_object('linhas', count(*), 'hash', md5(COALESCE(string_agg(x.h, '' ORDER BY x.h), '')))
        INTO v_r FROM (SELECT md5((to_jsonb(s) - 'id')::text) AS h FROM monde.sb_movimentacao s) x;
    WHEN 'lancamentos-aberto' THEN
      SELECT jsonb_build_object('linhas', count(*), 'hash', md5(COALESCE(string_agg(x.h, '' ORDER BY x.h), '')))
        INTO v_r FROM (SELECT md5((to_jsonb(s) - 'id')::text) AS h FROM monde.sb_aberto s) x;
    WHEN 'contas-receber' THEN
      SELECT jsonb_build_object('linhas', count(*), 'hash', md5(COALESCE(string_agg(x.h, '' ORDER BY x.h), '')))
        INTO v_r FROM (SELECT md5((to_jsonb(s) - 'id')::text) AS h FROM monde.sb_contas_receber s) x;
    WHEN 'lancamentos-centro-custo' THEN
      SELECT jsonb_build_object('linhas', count(*), 'hash', md5(COALESCE(string_agg(x.h, '' ORDER BY x.h), '')))
        INTO v_r FROM (SELECT md5(to_jsonb(s)::text) AS h FROM monde.sb_centro_custo_rateio s) x;
    WHEN 'lancamentos-operacao' THEN
      SELECT jsonb_build_object('linhas', count(*), 'hash', md5(COALESCE(string_agg(x.h, '' ORDER BY x.h), '')))
        INTO v_r FROM (SELECT md5(to_jsonb(s)::text) AS h FROM monde.sb_operacao s) x;
    ELSE RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base da chave de fonte', p_base USING ERRCODE = '22023';
  END CASE;
  RETURN v_r;
END;
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_sombra_resumo(text) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_sombra_resumo(text) IS
  'v6.6.3 (M6b): {linhas, hash} da sombra da base; hash = md5 dos md5 por linha ordenados (sem id serial; independe da ordem). Quem a le toma o lock 4017090 (a sombra e UNLOGGED e refeita por TRUNCATE): monde.sb_promover_bases. Interna.';

-- 5.3 Cópia da sombra para a tabela api_* da base: DELETE + INSERT (item 5). Devolve as linhas copiadas.
CREATE OR REPLACE FUNCTION monde.sb_copiar_base(p_base text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_n integer;
BEGIN
  CASE p_base
    WHEN 'lancamentos-movimentacao' THEN
      DELETE FROM monde.api_movimentacao WHERE true;   -- pg_safeupdate
      INSERT INTO monde.api_movimentacao (
        id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao, pessoa, descricao, descricao_categoria,
        valor, categoria, grupo_categoria, conta, conta_id, movimento_id, ramo, conta_bancaria_fonte, provisoria,
        conta_bancaria_id, pessoa_id, categoria_id)
      SELECT s.id, s.numero, s.venda_no, s.emissao, s.vencimento, s.liquidacao, s.data_movimentacao, s.pessoa, s.descricao,
             s.descricao_categoria, s.valor, s.categoria, s.grupo_categoria, s.conta, s.conta_id, s.movimento_id, s.ramo,
             s.conta_bancaria_fonte, s.provisoria, s.conta_bancaria_id, s.pessoa_id, s.categoria_id
        FROM monde.sb_movimentacao s;
      GET DIAGNOSTICS v_n = ROW_COUNT;
      ANALYZE monde.api_movimentacao;   -- estatística da cópia já no commit (o leitor não planeja contra a tabela de antes)
    WHEN 'lancamentos-aberto' THEN
      DELETE FROM monde.api_aberto WHERE true;   -- pg_safeupdate
      INSERT INTO monde.api_aberto (
        id, numero, venda_no, emissao, vencimento, liquidacao, pessoa, descricao, descricao_categoria, valor, categoria,
        grupo_categoria, conta, conta_id, conta_bancaria_id, pessoa_id, categoria_id)
      SELECT s.id, s.numero, s.venda_no, s.emissao, s.vencimento, s.liquidacao, s.pessoa, s.descricao, s.descricao_categoria,
             s.valor, s.categoria, s.grupo_categoria, s.conta, s.conta_id, s.conta_bancaria_id, s.pessoa_id, s.categoria_id
        FROM monde.sb_aberto s;
      GET DIAGNOSTICS v_n = ROW_COUNT;
      ANALYZE monde.api_aberto;   -- estatística da cópia já no commit (o leitor não planeja contra a tabela de antes)
    WHEN 'contas-receber' THEN
      DELETE FROM monde.api_contas_receber WHERE true;   -- pg_safeupdate
      INSERT INTO monde.api_contas_receber (
        id, numero, emissao, pessoa, descricao, vencimento, liquidacao, valor_final, conferido, operacao_propria, conta_id, pessoa_id)
      SELECT s.id, s.numero, s.emissao, s.pessoa, s.descricao, s.vencimento, s.liquidacao, s.valor_final, s.conferido,
             s.operacao_propria, s.conta_id, s.pessoa_id
        FROM monde.sb_contas_receber s;
      GET DIAGNOSTICS v_n = ROW_COUNT;
      ANALYZE monde.api_contas_receber;   -- estatística da cópia já no commit (o leitor não planeja contra a tabela de antes)
    WHEN 'lancamentos-centro-custo' THEN
      DELETE FROM monde.api_centro_custo_rateio WHERE true;   -- pg_safeupdate
      INSERT INTO monde.api_centro_custo_rateio (numero, centro, peso)
      SELECT s.numero, s.centro, s.peso FROM monde.sb_centro_custo_rateio s;
      GET DIAGNOSTICS v_n = ROW_COUNT;
      ANALYZE monde.api_centro_custo_rateio;   -- estatística da cópia já no commit (o leitor não planeja contra a tabela de antes)
    WHEN 'lancamentos-operacao' THEN
      DELETE FROM monde.api_operacao WHERE true;   -- pg_safeupdate
      INSERT INTO monde.api_operacao (
        arquivo_origem, linha_origem, lancamento_numero, venda_numero, pessoa, descricao, liquidacao, vencimento, valor,
        operacao, tipo, operacao_id, conta_id, venda_id, regra)
      SELECT s.arquivo_origem, s.linha_origem, s.lancamento_numero, s.venda_numero, s.pessoa, s.descricao, s.liquidacao,
             s.vencimento, s.valor, s.operacao, s.tipo, s.operacao_id, s.conta_id, s.venda_id, s.regra
        FROM monde.sb_operacao s;
      GET DIAGNOSTICS v_n = ROW_COUNT;
      ANALYZE monde.api_operacao;   -- estatística da cópia já no commit (o leitor não planeja contra a tabela de antes)
    ELSE RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base da chave de fonte', p_base USING ERRCODE = '22023';
  END CASE;
  RETURN v_n;
END;
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_copiar_base(text) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_copiar_base(text) IS
  'v6.6.3 (M6b): copia a sombra da base para a api_* (DELETE + INSERT; nunca TRUNCATE: leitor nao bloqueado). Devolve as linhas copiadas. Quem a chama (monde.sb_promover_bases) ja decidiu e tomou os locks. Interna.';

-- 5.4 Núcleo da promoção: avalia (hash, guarda "encolheu"), toma os locks de derivação (try), copia, [liga a chave], deriva, registra.
--     p_forcar_copia: ignora o "sem_mudanca" (troca de chave: o fato vigente vem do upload e TEM de ser rederivado).
--     p_ligar: base cuja chave vira `api` DEPOIS da cópia e ANTES da derivação (a derivação lê a chave) — só se a cópia ocorreu.
CREATE OR REPLACE FUNCTION monde.sb_promover_bases(p_bases text[], p_forcar_copia boolean, p_ligar text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_t0       timestamptz := clock_timestamp();
  v_ord      constant text[] := ARRAY['lancamentos-movimentacao', 'lancamentos-aberto', 'contas-receber',
                                      'lancamentos-centro-custo', 'lancamentos-operacao'];
  v_i        integer;
  v_dec      text[]        := array_fill(NULL::text, ARRAY[5]);        -- copiar | sem_mudanca | encolheu | pulado
  v_mot      text[]        := array_fill(NULL::text, ARRAY[5]);
  v_hash     text[]        := array_fill(NULL::text, ARRAY[5]);
  v_lin      integer[]     := array_fill(NULL::integer, ARRAY[5]);
  v_ant      integer[]     := array_fill(NULL::integer, ARRAY[5]);
  v_rid      bigint[]      := array_fill(NULL::bigint, ARRAY[5]);
  v_ate      timestamptz[] := array_fill(NULL::timestamptz, ARRAY[5]);
  v_mscopia  integer[]     := array_fill(NULL::integer, ARRAY[5]);
  v_r        jsonb;
  v_ult_lin  integer;
  v_ult_hash text;
  v_achou    boolean;
  v_rid1     bigint;
  v_ate1     timestamptz;
  v_fluxo    boolean := false;
  v_oper     boolean := false;
  v_tp       timestamptz;
  v_ms_fluxo integer;
  v_ms_oper  integer;
  v_sit      text;
  v_res      jsonb := '[]'::jsonb;
  v_hoje     date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_desde    timestamptz;
  v_ok_hoje  boolean;
  v_r_fluxo  jsonb;
BEGIN
  -- Reentrante: o ciclo e a troca de chave já seguram o 4017090 (as sb_* são UNLOGGED/TRUNCATE: ninguém regenera enquanto lemos).
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado', 'bases', '[]'::jsonb);
  END IF;

  -- 1. Avalia cada base pedida (só leitura): hash do conteúdo e guarda "encolheu".
  FOR v_i IN 1..5 LOOP
    CONTINUE WHEN NOT (v_ord[v_i] = ANY (p_bases));
    v_r := monde.sb_sombra_resumo(v_ord[v_i]);
    v_lin[v_i]  := (v_r ->> 'linhas')::integer;
    v_hash[v_i] := v_r ->> 'hash';

    -- Referência: a última promoção ok/sem_mudanca DESDE A ÚLTIMA TROCA DE CHAVE desta base (revisor-db M4): voltar a upload e
    -- religar é a saída humana para um encolhimento LEGÍTIMO (> 10%), que de outro modo travaria a base em `encolheu` para sempre
    -- — na religação a referência volta a ser o upload (que reflete o mesmo Monde).
    SELECT f.alterada_em INTO v_desde FROM monde.sb_fonte f WHERE f.base = v_ord[v_i];
    SELECT p.linhas, p.hash INTO v_ult_lin, v_ult_hash
      FROM monde.sb_promocao p
     WHERE p.base = v_ord[v_i] AND p.situacao IN ('ok', 'sem_mudanca')
       AND p.promovida_em >= COALESCE(v_desde, '-infinity'::timestamptz)
     ORDER BY p.id DESC LIMIT 1;
    v_achou := FOUND;
    -- A derivação depende de "hoje" SP (previsto × realizado no fluxo; "A Receber/Pagar Futuro" na Operação): hash igual não
    -- basta para `sem_mudanca` se o fato ainda não foi derivado HOJE (revisor-db M1) — a 1ª promoção do dia copia e rederiva.
    SELECT EXISTS (SELECT 1 FROM monde.sb_promocao p
                    WHERE p.base = v_ord[v_i] AND p.situacao = 'ok'
                      AND (p.promovida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje) INTO v_ok_hoje;
    IF NOT v_achou THEN
      v_ult_lin := monde.sb_upload_linhas(v_ord[v_i]);   -- 1ª vez: a referência é o upload
      v_ult_hash := NULL;
    END IF;
    v_ant[v_i] := v_ult_lin;

    -- A regeneração que produziu a sombra: a última do log do tipo da base (as sb_* só mudam junto com o log, na mesma transação).
    IF v_ord[v_i] = 'lancamentos-operacao' THEN
      SELECT g.id, g.iniciada_em INTO v_rid1, v_ate1 FROM monde.sb_regeneracao_operacao g ORDER BY g.id DESC LIMIT 1;
    ELSE
      SELECT g.id, g.iniciada_em INTO v_rid1, v_ate1 FROM monde.sb_regeneracao g ORDER BY g.id DESC LIMIT 1;
    END IF;
    v_rid[v_i] := v_rid1;   -- INTO não aceita elemento de array como alvo
    v_ate[v_i] := v_ate1;

    IF v_lin[v_i] = 0 THEN
      v_dec[v_i] := 'encolheu'; v_mot[v_i] := 'sombra_vazia';
    ELSIF v_achou AND v_ok_hoje AND v_ult_hash IS NOT DISTINCT FROM v_hash[v_i] AND NOT COALESCE(p_forcar_copia, false) THEN
      v_dec[v_i] := 'sem_mudanca';
    ELSIF v_lin[v_i] < 0.9 * COALESCE(v_ult_lin, 0) THEN
      v_dec[v_i] := 'encolheu'; v_mot[v_i] := 'abaixo_de_90_por_cento_da_referencia';
    ELSE
      v_dec[v_i] := 'copiar';
    END IF;
  END LOOP;

  -- 2. Locks de derivação (try, nunca espera): ocupado => `pulado` SEM copiar; o próximo ciclo refaz.
  v_fluxo := COALESCE(v_dec[1] = 'copiar', false) OR COALESCE(v_dec[2] = 'copiar', false);
  -- revisor-db A2: as visões de fonte travam em ACCESS SHARE as DUAS cruas no planejamento (o ramo desligado não executa, mas
  -- é aberto). O upload de Movimentação/Em aberto faz TRUNCATE da crua ANTES de esperar o 4017050 — se aqui segurássemos o
  -- 4017050 e esperássemos a crua, seria deadlock. Por isso as cruas são travadas JÁ, sem esperar: ocupadas => `pulado`.
  -- E ANTES do 4017050 (re-revisão): o caso provável de falha é um upload em curso, e assim ele não deixa nenhum lock
  -- retido (advisory de transação não se solta) — o upload que chega ao 4017050 não esbarra nesta transação.
  IF v_fluxo THEN
    BEGIN
      LOCK TABLE raw.lancamentos_movimentacao, raw.titulos_em_aberto IN ACCESS SHARE MODE NOWAIT;
    EXCEPTION WHEN lock_not_available THEN
      FOR v_i IN 1..2 LOOP
        IF v_dec[v_i] = 'copiar' THEN v_dec[v_i] := 'pulado'; v_mot[v_i] := 'upload_em_curso'; END IF;
      END LOOP;
      v_fluxo := false;
    END;
  END IF;
  IF v_fluxo AND NOT pg_try_advisory_xact_lock(4017050) THEN
    FOR v_i IN 1..2 LOOP
      IF v_dec[v_i] = 'copiar' THEN v_dec[v_i] := 'pulado'; v_mot[v_i] := 'lock_derivacao_ocupado'; END IF;
    END LOOP;
    v_fluxo := false;
  END IF;
  -- Operação: 4017040 (a base) e 4017001 (a dimensão de Weddings, que a promoção de Vendas também reescreve — revisor-db A1).
  -- O upload de Operação toma o 4017040 ANTES do TRUNCATE da crua: com ele em mãos, a crua não está em TRUNCATE.
  v_oper := COALESCE(v_dec[5] = 'copiar', false);
  IF v_oper AND NOT (pg_try_advisory_xact_lock(4017040) AND pg_try_advisory_xact_lock(4017001)) THEN
    v_dec[5] := 'pulado'; v_mot[5] := 'lock_derivacao_ocupado';
    v_oper := false;
  END IF;

  -- 3. Cópia (DELETE + INSERT).
  FOR v_i IN 1..5 LOOP
    IF v_dec[v_i] = 'copiar' THEN
      v_tp := clock_timestamp();
      PERFORM monde.sb_copiar_base(v_ord[v_i]);
      v_mscopia[v_i] := (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer;
    END IF;
  END LOOP;

  -- 4. Troca de chave (só da base pedida e só se a cópia dela ocorreu): ANTES da derivação, que lê a chave.
  IF p_ligar IS NOT NULL THEN
    FOR v_i IN 1..5 LOOP
      IF v_ord[v_i] = p_ligar AND v_dec[v_i] = 'copiar' THEN
        INSERT INTO monde.sb_fonte (base, fonte, alterada_em, alterada_por)
        VALUES (p_ligar, 'api', now(), 'monde_sb_fonte_definir')
        ON CONFLICT (base) DO UPDATE SET fonte = 'api', alterada_em = now(), alterada_por = 'monde_sb_fonte_definir';
      END IF;
    END LOOP;
  END IF;

  -- 5. Derivação (uma vez por grupo): Movimentação/Em aberto => regenerar_fluxo_caixa; Operação => derivar_fato_lancamento_operacao.
  IF v_fluxo THEN
    v_tp := clock_timestamp();
    v_r_fluxo := public.regenerar_fluxo_caixa()::jsonb;   -- o retorno (contas novas não classificadas, avisos) vai ao log (revisor-db M3)
    v_ms_fluxo := (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer;
  END IF;
  IF v_oper THEN
    v_tp := clock_timestamp();
    PERFORM analytics.derivar_fato_lancamento_operacao();
    v_ms_oper := (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer;
  END IF;

  -- 6. Registro (uma linha por base avaliada).
  FOR v_i IN 1..5 LOOP
    CONTINUE WHEN v_dec[v_i] IS NULL;
    v_sit := CASE v_dec[v_i] WHEN 'copiar' THEN 'ok' ELSE v_dec[v_i] END;
    INSERT INTO monde.sb_promocao (base, situacao, linhas, linhas_antes, hash, espelho_ate, regeneracao_id, detalhe, promovida_em)
    VALUES (v_ord[v_i], v_sit, v_lin[v_i], v_ant[v_i], v_hash[v_i], v_ate[v_i], v_rid[v_i],
            jsonb_strip_nulls(jsonb_build_object(
              'motivo', v_mot[v_i],
              'regeneracao_tabela', CASE WHEN v_ord[v_i] = 'lancamentos-operacao' THEN 'sb_regeneracao_operacao' ELSE 'sb_regeneracao' END,
              'ms_copia', v_mscopia[v_i],
              'ms_derivacao', CASE WHEN v_sit = 'ok' AND v_i IN (1, 2) THEN v_ms_fluxo
                                   WHEN v_sit = 'ok' AND v_i = 5 THEN v_ms_oper END,
              'derivacao_fluxo', CASE WHEN v_sit = 'ok' AND v_i IN (1, 2) THEN v_r_fluxo END,
              'forcar_copia', COALESCE(p_forcar_copia, false))),
            clock_timestamp());
    v_res := v_res || jsonb_build_array(jsonb_strip_nulls(jsonb_build_object(
      'base', v_ord[v_i], 'situacao', v_sit, 'linhas', v_lin[v_i], 'linhas_antes', v_ant[v_i], 'motivo', v_mot[v_i])));
  END LOOP;

  RETURN jsonb_build_object('situacao', 'ok', 'bases', v_res,
                            'ms', (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_promover_bases(text[], boolean, text) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_promover_bases(text[], boolean, text) IS
  'v6.6.3 (M6b): nucleo da promocao para as bases pedidas. Avalia (hash do conteudo igual ao da ultima promovida => sem_mudanca; sombra zerada ou < 90% da ultima promovida (1a vez: do upload) => encolheu, nada copiado); toma por try-lock 4017050 (Movimentacao/Em aberto) e 4017040 (Operacao) — ocupado => pulado SEM copiar; copia (DELETE + INSERT); liga a chave (p_ligar) depois da copia e antes da derivacao; deriva uma vez por grupo (regenerar_fluxo_caixa; analytics.derivar_fato_lancamento_operacao); registra em sb_promocao. Centro e Contas a receber: so a copia. Lock 4017090 reentrante. Interna: chamada por monde_sb_promover e monde_sb_fonte_definir.';

-- 5.5 A RPC do ciclo: promove toda base com chave api. Sem nenhuma, sai cedo (custo ~zero).
CREATE OR REPLACE FUNCTION public.monde_sb_promover()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_bases text[];
BEGIN
  SELECT COALESCE(array_agg(f.base ORDER BY f.base), '{}'::text[]) INTO v_bases
    FROM monde.sb_fonte f
   WHERE f.fonte = 'api';
  IF cardinality(v_bases) = 0 THEN
    RETURN jsonb_build_object('situacao', 'sem_api', 'bases', '[]'::jsonb);
  END IF;
  RETURN monde.sb_promover_bases(v_bases, false, NULL);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_promover() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_promover() TO service_role;
COMMENT ON FUNCTION public.monde_sb_promover() IS
  'v6.6.3 (M6b): promove a sombra para as api_* de TODA base com chave api (chamada por monde_sb_ciclo depois de regeneracao ok). Sem chave api: {situacao: sem_api}. Por base: sem_mudanca (hash igual) | encolheu (sombra zerada ou < 90% da ultima promovida; nao promove) | pulado (lock de derivacao ocupado; nao copia) | ok (copiou e derivou). Devolve {situacao, bases:[{base, situacao, linhas, linhas_antes, motivo}], ms}. SEM exigir_acesso no corpo POR DESENHO: cron (service_role).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 6. Critério para ligar (D2) e a troca de chave
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 6.1 Quantos `real` de UMA execução da conferência do espelho (v6.6.2) não são explicados: os da amostra que não estão na lista
--     nominal da base + os que excedem a amostra (a amostra tem até 20 itens, reais primeiro).
CREATE OR REPLACE FUNCTION monde.sb_espelho_reais_fora(p_id bigint)
RETURNS integer
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT (
           (SELECT count(DISTINCT x.chave)
              FROM jsonb_to_recordset(k.amostra) AS x(chave text, numero text, classe text)
             WHERE x.classe = 'real'
               AND NOT EXISTS (SELECT 1 FROM monde.sb_lista_nominal l WHERE l.base = k.base AND l.numero = x.numero))
           + GREATEST(k.reais - (SELECT count(*) FROM jsonb_to_recordset(k.amostra) AS y(classe text) WHERE y.classe = 'real'), 0)
         )::integer
    FROM monde.contas_conferencia k
   WHERE k.id = p_id;
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_espelho_reais_fora(bigint) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_espelho_reais_fora(bigint) IS
  'v6.6.3 (M6b): reais de uma execucao de monde.contas_conferencia que nao estao na lista nominal (sb_lista_nominal) + os que excedem a amostra. Interna: monde_sb_pode_ligar.';

CREATE OR REPLACE FUNCTION public.monde_sb_pode_ligar(p_base text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  c_d12_aberta constant boolean := true;   -- D12 (escopo da Operação: todas as operações ou só as do robô) SEGUE ABERTA; muda por migration futura
  v_bases  constant text[] := ARRAY['lancamentos-movimentacao', 'lancamentos-aberto', 'contas-receber',
                                    'lancamentos-centro-custo', 'lancamentos-operacao'];
  v_hoje   date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_ini    date;
  v_fim    date;
  v_sb     text;     -- base da conferência da SOMBRA (sb_conferencia); NULL = não há
  v_esp    text;     -- base da conferência do ESPELHO (contas_conferencia); NULL = não há
  v_crit   jsonb := '[]'::jsonb;
  v_n      integer;
  v_m      integer;
  v_amostra jsonb;
  v_ult    record;
  v_pode   boolean;
BEGIN
  IF p_base IS NULL OR NOT (p_base = ANY (v_bases)) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base da chave de fonte', p_base USING ERRCODE = '22023';
  END IF;
  -- Janela: os 14 dias SP que terminam ONTEM (hoje pode ainda não ter conferência; a frescor da última é critério à parte).
  v_ini := v_hoje - 14;
  v_fim := v_hoje - 1;
  -- Em aberto também é conferido pela sombra `fluxo` (o fato de fluxo tem o previsto, que vem dele) — revisor-db M7.
  v_sb  := CASE p_base WHEN 'lancamentos-movimentacao' THEN 'fluxo'
                       WHEN 'lancamentos-aberto'       THEN 'fluxo'
                       WHEN 'lancamentos-centro-custo' THEN 'centro'
                       WHEN 'contas-receber'           THEN 'contas-receber'
                       WHEN 'lancamentos-operacao'     THEN 'operacao' END;
  v_esp := CASE WHEN p_base IN ('lancamentos-movimentacao', 'lancamentos-aberto', 'contas-receber') THEN p_base END;

  -- ── Sombra (sb_conferencia / sb_divergencia) ───────────────────────────────────────────────────
  IF v_sb IS NOT NULL THEN
    SELECT count(DISTINCT (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date) INTO v_n
      FROM monde.sb_conferencia k
     WHERE k.base = v_sb AND k.situacao = 'ok'
       AND (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN v_ini AND v_fim;
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'sombra_conferencias_diarias', 'ok', v_n = 14,
      'evidencia', jsonb_build_object('base_conferencia', v_sb, 'dias_com_conferencia_ok', v_n, 'dias_na_janela', 14)));

    SELECT count(*) INTO v_n
      FROM monde.sb_divergencia d
     WHERE d.base = v_sb AND d.classe = 'real' AND NOT d.lista_nominal
       AND (d.ultima_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_ini;
    SELECT COALESCE(jsonb_agg(z.chave), '[]'::jsonb) INTO v_amostra
      FROM (SELECT d.chave FROM monde.sb_divergencia d
             WHERE d.base = v_sb AND d.classe = 'real' AND NOT d.lista_nominal
               AND (d.ultima_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_ini
             ORDER BY d.ultima_em DESC, d.chave LIMIT 5) z;
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'sombra_sem_real_fora_da_lista_nominal', 'ok', v_n = 0,
      'evidencia', jsonb_build_object('reais_vistos_na_janela', v_n, 'chaves_amostra', v_amostra)));

    SELECT k.id, k.executada_em, k.divergentes_n, k.truncado INTO v_ult
      FROM monde.sb_conferencia k
     WHERE k.base = v_sb AND k.situacao = 'ok'
     ORDER BY k.executada_em DESC, k.id DESC LIMIT 1;
    IF v_ult.id IS NULL THEN
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'sombra_ultima_conferencia_limpa', 'ok', false, 'evidencia', jsonb_build_object('motivo', 'sem_conferencia_ok')));
    ELSE
      -- a divergência da última execução é a que tem ultima_em = executada_em (a gravação usa o mesmo instante nas duas)
      SELECT count(*) INTO v_n
        FROM monde.sb_divergencia d
       WHERE d.base = v_sb AND d.ultima_em = v_ult.executada_em AND d.classe NOT IN ('em_transito', 'lista_nominal');
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'sombra_ultima_conferencia_limpa',
        'ok', v_n = 0 AND NOT v_ult.truncado AND (v_ult.executada_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_hoje - 1,
        'evidencia', jsonb_build_object('executada_em', v_ult.executada_em, 'divergentes_na_execucao', v_ult.divergentes_n,
                                        'alem_de_em_transito_e_lista_nominal', v_n, 'truncado', v_ult.truncado)));
    END IF;
  END IF;

  -- ── Movimentação: nenhuma linha provisória na sombra (a sombra é UNLOGGED/TRUNCATE: lê sob o lock compartilhado) ──
  -- Sem esperar (revisor-db B2): o ciclo segura o 4017090 por 1–2 min e o `authenticator` tem lock_timeout de 8 s. Dentro de
  -- monde_sb_fonte_definir o lock é da própria sessão (reentrante). Ocupado => critério reprovado com o motivo, não erro.
  IF p_base = 'lancamentos-movimentacao' THEN
    IF pg_try_advisory_xact_lock_shared(4017090) THEN
      SELECT count(*) FILTER (WHERE s.provisoria)::integer, count(*)::integer INTO v_n, v_m FROM monde.sb_movimentacao s;
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'sombra_sem_linhas_provisorias', 'ok', v_n = 0 AND v_m > 0,
        'evidencia', jsonb_build_object('provisorias', v_n, 'linhas_da_sombra', v_m)));
    ELSE
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'sombra_sem_linhas_provisorias', 'ok', false,
        'evidencia', jsonb_build_object('motivo', 'ciclo_em_curso_tente_de_novo')));
    END IF;
  END IF;

  -- ── Espelho (monde.contas_conferencia, v6.6.2) ─────────────────────────────────────────────────
  IF v_esp IS NOT NULL THEN
    SELECT count(DISTINCT (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date) FILTER (WHERE k.situacao = 'completa')::integer,
           count(DISTINCT (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date)::integer
      INTO v_n, v_m
      FROM monde.contas_conferencia k
     WHERE k.base = v_esp
       AND (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN v_ini AND v_fim;
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'espelho_conferencias_diarias', 'ok', v_n = 14,
      'evidencia', jsonb_build_object('base_conferencia', v_esp, 'dias_com_execucao_completa', v_n,
                                      'dias_com_alguma_execucao', v_m, 'dias_na_janela', 14)));

    SELECT COALESCE(max(monde.sb_espelho_reais_fora(k.id)), 0) INTO v_n
      FROM monde.contas_conferencia k
     WHERE k.base = v_esp AND (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_ini;
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'espelho_sem_real_fora_da_lista_nominal', 'ok', v_n = 0,
      'evidencia', jsonb_build_object('maior_numero_de_reais_nao_explicados_numa_execucao_da_janela', v_n)));

    SELECT k.id, k.executada_em, k.situacao, k.nao_classificadas, k.atrasadas INTO v_ult
      FROM monde.contas_conferencia k
     WHERE k.base = v_esp
     ORDER BY k.executada_em DESC, k.id DESC LIMIT 1;
    IF v_ult.id IS NULL THEN
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'espelho_ultima_conferencia_limpa', 'ok', false, 'evidencia', jsonb_build_object('motivo', 'sem_conferencia')));
    ELSE
      v_n := monde.sb_espelho_reais_fora(v_ult.id);
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'espelho_ultima_conferencia_limpa',
        'ok', v_ult.situacao = 'completa' AND v_ult.nao_classificadas = 0 AND v_ult.atrasadas = 0 AND v_n = 0
              AND (v_ult.executada_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_hoje - 1,
        'evidencia', jsonb_build_object('executada_em', v_ult.executada_em, 'situacao', v_ult.situacao,
                                        'nao_classificadas', v_ult.nao_classificadas, 'atrasadas', v_ult.atrasadas,
                                        'reais_nao_explicados', v_n)));
    END IF;
  END IF;

  -- ── Operação: reprova enquanto a D12 estiver aberta (critério explícito, constante) ────────────
  IF p_base = 'lancamentos-operacao' THEN
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'd12_resolvida', 'ok', NOT c_d12_aberta,
      'evidencia', jsonb_build_object('d12_aberta', c_d12_aberta,
                                      'motivo', 'D12 aberta: escopo da Operacao (todas as operacoes ou so as do robo) ainda sem decisao')));
  END IF;

  SELECT NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_crit) c WHERE NOT (c ->> 'ok')::boolean) INTO v_pode;

  RETURN jsonb_build_object(
    'base', p_base, 'pode', v_pode,
    'janela', jsonb_build_object('inicio', v_ini, 'fim', v_fim, 'dias', 14),
    'criterios', v_crit);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_pode_ligar(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_pode_ligar(text) TO service_role;
COMMENT ON FUNCTION public.monde_sb_pode_ligar(text) IS
  'v6.6.3 (M6b): criterio D2 para ligar a base (chave api), com evidencias: {base, pode, janela:{inicio,fim,dias:14}, criterios:[{nome, ok, evidencia}]}. Janela = 14 dias SP encerrados ontem. Sombra (sb_conferencia/sb_divergencia): conferencia ok em cada dia; nenhum real fora da lista nominal visto na janela; ultima conferencia ok (hoje ou ontem, nao truncada) sem divergencia alem de em_transito/lista_nominal. Espelho (contas_conferencia): execucao completa em cada dia; nenhum real nao explicado (lista nominal) na janela; ultima completa sem nao_classificadas/atrasadas/real. Movimentacao: 0 linhas provisorias na sombra. Operacao: reprova com d12_resolvida (constante c_d12_aberta). Nao deriva: fato-sombra igual ao centavo SO nos meses fechados (a conferencia nao grava esse corte). Le a sombra sob o lock compartilhado 4017090 (reentrante dentro de monde_sb_fonte_definir). SEM exigir_acesso no corpo POR DESENHO: service_role.';

CREATE OR REPLACE FUNCTION public.monde_sb_fonte_definir(p_base text, p_fonte text, p_motivo text DEFAULT NULL, p_forcar boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_bases   constant text[] := ARRAY['lancamentos-movimentacao', 'lancamentos-aberto', 'contas-receber',
                                     'lancamentos-centro-custo', 'lancamentos-operacao'];
  v_hoje    date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_motivo  text := NULLIF(btrim(COALESCE(p_motivo, '')), '');
  v_atual   text;
  v_pode    jsonb;
  v_forcado boolean := false;
  v_reg     boolean;
  v_promo   jsonb;
  v_pb      jsonb;
  v_res     jsonb;
BEGIN
  IF p_base IS NULL OR NOT (p_base = ANY (v_bases)) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base da chave de fonte', p_base USING ERRCODE = '22023';
  END IF;
  IF p_fonte IS NULL OR NOT (p_fonte = ANY (ARRAY['upload', 'api']::text[])) THEN
    RAISE EXCEPTION 'FONTE_INVALIDA: % nao e uma fonte (upload, api)', p_fonte USING ERRCODE = '22023';
  END IF;

  -- Ordem única de locks (a do ciclo): 4017090 primeiro, depois 4017050/4017040 (dentro da promoção ou aqui). Nunca espera.
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'lock_ocupado');
  END IF;

  v_atual := monde.sb_fonte_de(p_base);
  IF v_atual = p_fonte THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'ja_em_' || p_fonte);
  END IF;

  IF p_fonte = 'api' THEN
    v_pode := public.monde_sb_pode_ligar(p_base);
    IF NOT (v_pode ->> 'pode')::boolean THEN
      IF NOT COALESCE(p_forcar, false) THEN
        RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'criterio_nao_atendido', 'criterio', v_pode);
      ELSIF v_motivo IS NULL THEN
        RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'forcar_exige_motivo', 'criterio', v_pode);
      END IF;
      v_forcado := true;
    END IF;

    -- A sombra tem de ser de HOJE (SP): regeneração ok do tipo da base.
    IF p_base = 'lancamentos-operacao' THEN
      SELECT EXISTS (SELECT 1 FROM monde.sb_regeneracao_operacao r
                      WHERE (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje) INTO v_reg;
    ELSE
      SELECT EXISTS (SELECT 1 FROM monde.sb_regeneracao r
                      WHERE (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje) INTO v_reg;
    END IF;
    IF NOT v_reg THEN
      RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'sem_regeneracao_ok_hoje', 'criterio', v_pode);
    END IF;

    -- Cópia + liga a chave + derivação, NA MESMA transação (a guarda "encolheu" vale mesmo com forçar; copia mesmo com hash igual).
    v_promo := monde.sb_promover_bases(ARRAY[p_base], true, p_base);
    v_pb := v_promo -> 'bases' -> 0;
    IF v_pb IS NULL OR v_pb ->> 'situacao' IS DISTINCT FROM 'ok' THEN
      RETURN jsonb_build_object('situacao', 'recusado',
                                'motivo', 'promocao_' || COALESCE(v_pb ->> 'situacao', v_promo ->> 'motivo', 'nao_executada'),
                                'promocao', v_promo, 'criterio', v_pode);
    END IF;

    INSERT INTO monde.sb_fonte_troca (base, de, para, motivo, forcado, criterio, resultado)
    VALUES (p_base, v_atual, 'api', v_motivo, v_forcado, v_pode, v_promo);
    RETURN jsonb_build_object('situacao', 'ok', 'base', p_base, 'de', v_atual, 'para', 'api',
                              'forcado', v_forcado, 'promocao', v_promo);
  END IF;

  -- Volta a upload: grava a chave e REDERIVA das cruas (Movimentação/Em aberto: o fato; Operação: o fato e a dimensão).
  -- Guarda (revisor-db M2): crua do upload VAZIA => recusado (rederivar dela apagaria o fato em silêncio).
  IF monde.sb_upload_linhas(p_base) = 0 THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'upload_vazio');
  END IF;
  -- Os locks de derivação são tomados ANTES de mudar qualquer coisa (ocupado => recusado, nada alterado). As cruas de
  -- Movimentação/Em aberto, sem esperar (revisor-db A2: o upload faz TRUNCATE da crua antes de esperar o 4017050).
  IF p_base IN ('lancamentos-movimentacao', 'lancamentos-aberto') THEN
    BEGIN   -- as cruas primeiro (o mesmo motivo de sb_promover_bases): falha provável = upload em curso, sem lock retido
      LOCK TABLE raw.lancamentos_movimentacao, raw.titulos_em_aberto IN ACCESS SHARE MODE NOWAIT;
    EXCEPTION WHEN lock_not_available THEN
      RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'upload_em_curso');
    END;
    IF NOT pg_try_advisory_xact_lock(4017050) THEN
      RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'lock_derivacao_ocupado');
    END IF;
  END IF;
  IF p_base = 'lancamentos-operacao' AND NOT (pg_try_advisory_xact_lock(4017040) AND pg_try_advisory_xact_lock(4017001)) THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'lock_derivacao_ocupado');
  END IF;

  INSERT INTO monde.sb_fonte (base, fonte, alterada_em, alterada_por)
  VALUES (p_base, 'upload', now(), 'monde_sb_fonte_definir')
  ON CONFLICT (base) DO UPDATE SET fonte = 'upload', alterada_em = now(), alterada_por = 'monde_sb_fonte_definir';

  IF p_base IN ('lancamentos-movimentacao', 'lancamentos-aberto') THEN
    v_res := jsonb_build_object('derivacao', 'regenerar_fluxo_caixa', 'resultado', public.regenerar_fluxo_caixa());
  ELSIF p_base = 'lancamentos-operacao' THEN
    v_res := jsonb_build_object('derivacao', 'derivar_fato_lancamento_operacao',
                                'linhas', analytics.derivar_fato_lancamento_operacao());
  ELSE
    v_res := jsonb_build_object('derivacao', 'nenhuma');
  END IF;

  INSERT INTO monde.sb_fonte_troca (base, de, para, motivo, forcado, criterio, resultado)
  VALUES (p_base, v_atual, 'upload', v_motivo, false, NULL, v_res);
  RETURN jsonb_build_object('situacao', 'ok', 'base', p_base, 'de', v_atual, 'para', 'upload', 'rederivacao', v_res);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_fonte_definir(text, text, text, boolean) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_fonte_definir(text, text, text, boolean) TO service_role;
COMMENT ON FUNCTION public.monde_sb_fonte_definir(text, text, text, boolean) IS
  'v6.6.3 (M6b): ato do Yan (script service_role). Para api: exige monde_sb_pode_ligar OU (p_forcar E motivo nao vazio, registrado), regeneracao ok hoje (SP) do tipo da base; copia a sombra, liga a chave e deriva na MESMA transacao (guarda encolheu vale mesmo com forcar; copia mesmo com hash igual); so entao grava sb_fonte_troca. Para upload: grava a chave e rederiva das cruas (fluxo/Operacao). Recusa devolve {situacao: recusado, motivo} sem mudar nada. Locks: 4017090 primeiro, depois 4017050/4017040 (sempre try). SEM exigir_acesso no corpo POR DESENHO: service_role.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 7. Carimbo (D3): quem lê é a tela. Chave `promocao` em monde_sb_saude (aditiva).
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.fonte_bases()
RETURNS json
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  PERFORM app.exigir_acesso(NULL::text[]);   -- qualquer usuário ativo (o carimbo aparece em toda tela)
  RETURN COALESCE((
    SELECT json_agg(json_build_object(
             'base', b.base,
             'fonte', COALESCE(f.fonte, 'upload'),
             'espelho_ate', CASE WHEN f.fonte = 'api' THEN p.espelho_ate END,
             'promovida_em', CASE WHEN f.fonte = 'api' THEN p.promovida_em END
           ) ORDER BY b.ord)
      FROM (VALUES ('lancamentos-movimentacao', 1), ('lancamentos-aberto', 2), ('contas-receber', 3),
                   ('lancamentos-centro-custo', 4), ('lancamentos-operacao', 5)) AS b(base, ord)
      LEFT JOIN monde.sb_fonte f ON f.base = b.base
      LEFT JOIN LATERAL (
        SELECT g.espelho_ate, g.promovida_em
          FROM monde.sb_promocao g
         WHERE g.base = b.base AND g.situacao IN ('ok', 'sem_mudanca')
         ORDER BY g.id DESC LIMIT 1
      ) p ON true
  ), '[]'::json);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.fonte_bases() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.fonte_bases() TO authenticated, service_role;
-- Credencial de máquina de VERIFICAÇÃO (somente leitura): o caso de contrato `fonte_bases` em rpc-contrato.test.ts (allowlist
-- derivada — scripts/credencial/derivar-allowlist.mjs; a função ainda não existia no catálogo para o derivador resolvê-la).
GRANT  EXECUTE ON FUNCTION public.fonte_bases() TO verificador;
COMMENT ON FUNCTION public.fonte_bases() IS
  'v6.6.3 (M6b): fonte vigente das 5 bases, em ordem fixa (lancamentos-movimentacao, lancamentos-aberto, contas-receber, lancamentos-centro-custo, lancamentos-operacao): [{base, fonte, espelho_ate, promovida_em}]. espelho_ate/promovida_em = os da ultima promocao ok/sem_mudanca quando a fonte e api; null quando upload (D3: carimbo Atualizado as HH:MM · API Monde). Qualquer usuario ativo (app.exigir_acesso(NULL) inline). Rapida: uma leitura indexada por base.';

-- monde_sb_saude — corpo VIVO (catálogo de 11/12; = 0323 §3); acrescenta SÓ a chave `promocao` (aditiva).
CREATE OR REPLACE FUNCTION public.monde_sb_saude()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'agora', now(),
    'regeneracao', jsonb_build_object('ultimas', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('concluida_em', r.concluida_em, 'ms', r.ms, 'contagens', r.contagens, 'avisos', r.avisos)
                       ORDER BY r.concluida_em DESC, r.id DESC)
        FROM (SELECT g.* FROM monde.sb_regeneracao g ORDER BY g.concluida_em DESC, g.id DESC LIMIT 2) r), '[]'::jsonb)),
    'operacao', jsonb_build_object('ultimas', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('concluida_em', r.concluida_em, 'ms', r.ms, 'contagens', r.contagens, 'avisos', r.avisos)
                       ORDER BY r.concluida_em DESC, r.id DESC)
        FROM (SELECT g.* FROM monde.sb_regeneracao_operacao g ORDER BY g.concluida_em DESC, g.id DESC LIMIT 2) r), '[]'::jsonb)),
    'conferencias', jsonb_build_object(
      'fluxo',          (SELECT max(k.executada_em) FROM monde.sb_conferencia k WHERE k.base = 'fluxo'),
      'centro',         (SELECT max(k.executada_em) FROM monde.sb_conferencia k WHERE k.base = 'centro'),
      'contas-receber', (SELECT max(k.executada_em) FROM monde.sb_conferencia k WHERE k.base = 'contas-receber'),
      'operacao',       (SELECT max(k.executada_em) FROM monde.sb_conferencia k WHERE k.base = 'operacao')),
    -- v6.6.3 (0325): a última promoção de cada base com chave api (array vazio com tudo em upload).
    'promocao', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('base', p.base, 'situacao', p.situacao, 'linhas', p.linhas,
                                          'linhas_antes', p.linhas_antes, 'promovida_em', p.promovida_em)
                       ORDER BY p.base)
        FROM (SELECT DISTINCT ON (g.base) g.*
                FROM monde.sb_promocao g
                JOIN monde.sb_fonte f ON f.base = g.base AND f.fonte = 'api'
               ORDER BY g.base, g.id DESC) p), '[]'::jsonb))
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_saude() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_saude() TO service_role;
COMMENT ON FUNCTION public.monde_sb_saude() IS
  'v6.6.3 (M5): saude da sombra, SO LEITURA: ultimas 2 regeneracoes (principal e Operacao: concluida_em, ms, contagens, avisos) e a data da ultima conferencia por base (fluxo, centro, contas-receber, operacao). v6.6.3 (M6b): chave promocao = ultima promocao de cada base com chave api [{base, situacao, linhas, linhas_antes, promovida_em}] (vazio com tudo em upload). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 8. monde_sb_ciclo — corpo da 0324 (§5) + a chamada da promoção no PONTO DE EXTENSÃO
--    Acrescenta SÓ: (a) a chamada de monde_sb_promover() quando as duas regenerações voltaram ok, com o resultado em `detalhe`;
--    (b) o reenvio de uma promoção que ficou `pulada` (lock de derivação ocupado) no ciclo `sem_mudanca`: sem isso, a cópia
--    parada esperaria a próxima regeneração (que, fora do expediente, pode demorar horas). Custo: uma consulta indexada.
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.monde_sb_ciclo()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_t0        timestamptz := clock_timestamp();
  v_hoje      date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_completa  boolean;
  v_sinc      jsonb;
  v_marca     jsonb;
  v_marca_ant jsonb;
  v_primeira  boolean;
  v_motivo    text;
  v_r1        jsonb;
  v_r2        jsonb;
  v_id1       bigint;
  v_id2       bigint;
  v_sit       text;
  v_regen     boolean := false;
  v_det       jsonb := '{}'::jsonb;
  v_ms        integer;
BEGIN
  -- Ocupado (regeneração/conferência em curso, ou ciclo anterior ainda rodando) ⇒ pulado: não espera, loga.
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    INSERT INTO monde.sb_ciclo (iniciado_em, concluido_em, ms, situacao, motivo)
    VALUES (v_t0, clock_timestamp(), (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer, 'pulado', 'lock_ocupado');
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado');
  END IF;

  -- Completa na 1ª execução do dia SP com sincronização completa (ou se a projeção estiver vazia: autocura a partir do espelho);
  -- senão incremental.
  v_completa := NOT EXISTS (SELECT 1 FROM monde.sb_ciclo c
                             WHERE c.completa AND (c.iniciado_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje)
                OR NOT EXISTS (SELECT 1 FROM monde.sb_conta);
  v_sinc := public.monde_sb_projecao_sincronizar(v_completa);
  v_det := v_det || jsonb_build_object('sincronizacao_ms', (v_sinc ->> 'ms')::integer);

  IF v_sinc ->> 'situacao' IS DISTINCT FROM 'ok' THEN
    INSERT INTO monde.sb_ciclo (iniciado_em, concluido_em, ms, situacao, motivo, sincronizacao, detalhe)
    VALUES (v_t0, clock_timestamp(), (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer, 'pulado',
            'sincronizacao_' || COALESCE(v_sinc ->> 'motivo', 'falhou'), v_sinc, v_det);
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'sincronizacao', 'sincronizacao', v_sinc);
  END IF;

  -- A marca é calculada DEPOIS da sincronização e ANTES de regenerar: mudança que chegue durante a regeneração faz o próximo
  -- ciclo regenerar de novo (conservador), nunca perde.
  v_marca := monde.sb_marca();
  SELECT c.marca INTO v_marca_ant FROM monde.sb_ciclo c WHERE c.regenerou ORDER BY c.id DESC LIMIT 1;

  -- 1ª regeneração do dia (SP): qualquer das duas sombras sem regeneração concluída hoje.
  v_primeira := NOT EXISTS (SELECT 1 FROM monde.sb_regeneracao r
                             WHERE (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje)
             OR NOT EXISTS (SELECT 1 FROM monde.sb_regeneracao_operacao r
                             WHERE (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje);

  IF v_primeira THEN
    v_motivo := 'primeira_do_dia';
  ELSIF v_marca IS DISTINCT FROM v_marca_ant THEN
    v_motivo := 'marca_mudou';
  ELSE
    v_motivo := 'sem_mudanca';
  END IF;

  IF v_motivo = 'sem_mudanca' THEN
    v_sit := 'sem_mudanca';
    -- 0325: promoção que ficou `pulada` (lock de derivação ocupado) é refeita já, sem esperar a próxima regeneração.
    IF EXISTS (SELECT 1 FROM monde.sb_fonte f
                WHERE f.fonte = 'api'
                  AND (SELECT p.situacao FROM monde.sb_promocao p WHERE p.base = f.base ORDER BY p.id DESC LIMIT 1) = 'pulado') THEN
      v_det := v_det || jsonb_build_object('promocao', public.monde_sb_promover());
    END IF;
  ELSE
    -- As duas regenerações (cada uma sincroniza o incremental de novo — barato — e recusa projeção vazia). A 2ª só roda se a
    -- 1ª foi ok; qualquer `pulado` torna o ciclo `pulado` e NÃO avança a marca de referência (o próximo tick refaz as duas).
    v_r1 := public.monde_sb_regenerar();
    v_det := v_det || jsonb_build_object('regenerar', jsonb_build_object('situacao', v_r1 ->> 'situacao', 'motivo', v_r1 ->> 'motivo', 'ms', (v_r1 ->> 'ms')::integer));
    IF v_r1 ->> 'situacao' = 'ok' THEN
      v_r2 := public.monde_sb_regenerar_operacao();
      v_det := v_det || jsonb_build_object('regenerar_operacao', jsonb_build_object('situacao', v_r2 ->> 'situacao', 'motivo', v_r2 ->> 'motivo', 'ms', (v_r2 ->> 'ms')::integer));
    END IF;

    SELECT r.id INTO v_id1 FROM monde.sb_regeneracao r WHERE r.iniciada_em >= v_t0 ORDER BY r.id DESC LIMIT 1;
    SELECT r.id INTO v_id2 FROM monde.sb_regeneracao_operacao r WHERE r.iniciada_em >= v_t0 ORDER BY r.id DESC LIMIT 1;

    v_regen := (v_r1 ->> 'situacao' = 'ok') AND COALESCE(v_r2 ->> 'situacao' = 'ok', false);
    v_sit := CASE WHEN v_regen THEN 'ok' ELSE 'pulado' END;
    IF NOT v_regen THEN
      v_motivo := COALESCE(v_r1 ->> 'motivo', v_r2 ->> 'motivo', v_motivo);
    END IF;

    -- PONTO DE EXTENSÃO (M6b, 0325): a promoção só roda quando as duas sombras foram regeneradas e commitam junto com este ciclo.
    -- Sem chave api, monde_sb_promover sai cedo (custo ~zero).
    IF v_regen THEN
      v_det := v_det || jsonb_build_object('promocao', public.monde_sb_promover());
    END IF;
  END IF;

  v_ms := (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer;
  INSERT INTO monde.sb_ciclo (
    iniciado_em, concluido_em, ms, situacao, motivo, completa, regenerou, marca, sincronizacao,
    regeneracao_id, regeneracao_operacao_id, detalhe
  )
  VALUES (v_t0, clock_timestamp(), v_ms, v_sit, v_motivo, v_completa, v_regen, v_marca, v_sinc, v_id1, v_id2, v_det);

  RETURN jsonb_build_object(
    'situacao', v_sit, 'motivo', v_motivo, 'regenerou', v_regen, 'completa', v_completa, 'ms', v_ms,
    'sincronizacao', v_sinc, 'detalhe', v_det
  );
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_ciclo() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_ciclo() TO service_role;
COMMENT ON FUNCTION public.monde_sb_ciclo() IS
  'v6.6.3 (M6a): ciclo da sombra de hora em hora (job monde-sb-ciclo, minuto 14; ensaio 11/12: tick quente 46 s > teto de 30 s da D4). Lock 4017090 (ocupado => pulado, loga) -> sincroniza a projecao (completa na 1a do dia SP ou projecao vazia; senao incremental) -> marca do espelho (monde.sb_marca) -> regenera as DUAS sombras se a 1a regeneracao do dia SP de alguma ainda nao saiu OU a marca difere da do ultimo ciclo que regenerou; senao sem_mudanca. So avanca a marca se as duas voltaram ok. Log em monde.sb_ciclo. Devolve {situacao, motivo, regenerou, completa, ms, sincronizacao, detalhe}. v6.6.3 (M6b): depois de regeneracao ok chama monde_sb_promover() (resultado em detalhe.promocao; sem chave api sai cedo) e, no ciclo sem_mudanca, refaz so a promocao que ficou pulada. Sem EXCEPTION WHEN OTHERS: erro reverte o ciclo inteiro. SEM exigir_acesso no corpo POR DESENHO: cron (service_role).';

NOTIFY pgrst, 'reload schema';
