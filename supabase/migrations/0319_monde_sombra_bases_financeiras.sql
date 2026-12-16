-- ---------------------------------------------------------------------------
-- 0319 — feat(v6.6.3/M3): Fonte API, etapa 3 — SOMBRA das bases financeiras de upload (Em aberto, Movimentação,
--        Contas a receber, Centro de custo) montada a partir do ESPELHO DE CONTAS do Monde (0313–0318), mais as tabelas
--        de nomes, a chave por base (desligada), a lista nominal, a foto diária de Contas a receber e a conferência
--        fato × sombra. Schema `monde`, prefixo `sb_`; RPCs `public.monde_sb_*`.
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ — só objetos NOVOS:
--       1. TREZE tabelas `monde.sb_*`: `sb_nome`, `sb_fonte`, `sb_lista_nominal`, `sb_movimentacao`, `sb_aberto`,
--          `sb_contas_receber`, `sb_centro_custo_rateio`, `sb_fato_fluxo`, `sb_cr_foto_dia`, `sb_cr_foto`,
--          `sb_regeneracao`, `sb_conferencia`, `sb_divergencia`. RLS ligada, sem policy, REVOKE ALL de
--          PUBLIC/anon/authenticated em todas.
--       2. QUATRO RPCs `SECURITY DEFINER` service_role-only: `monde_sb_nomes_upsert(text, jsonb)`,
--          `monde_sb_regenerar()`, `monde_sb_conferir(text)` e `monde_sb_conferencia_gravar(text, jsonb)`.
--       3. Seeds (INSERT top-level em tabela NOVA): `sb_fonte` (as 5 bases, todas em `upload`) e `sb_lista_nominal`
--          (as 12 ocorrências permanentes, em 8 números, da conferência da Movimentação — D2 da v6.6.2).
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: nenhuma tabela, coluna, view, função ou dado pré-existente é
--     alterado; nenhuma função viva é redefinida. NADA aqui escreve em `raw.*`, `financeiro.*`, `analytics.*` nem nas
--     dimensões (`dim_categoria`, `dim_conta_bancaria`, `centro_custo`): o contato com esses objetos é só de LEITURA
--     (as dimensões servem para casar o NOME; ausente ⇒ NULL + aviso, nunca INSERT — ao contrário de
--     `regenerar_fluxo_caixa()`, que as escreve). Nenhuma tela muda; nenhum leitor da chave `sb_fonte` existe nesta
--     migration (a leitura vem na M6, atrás da chave desligada). Nenhum DROP/TRUNCATE/UPDATE/DELETE no nível de topo:
--     o TRUNCATE/DELETE/UPDATE que existem são de CORPO de função, sobre tabelas NOVAS (reconstrução da sombra e
--     marca de resolução das divergências).
--   • BASE PARALELA, SEM FK: nenhuma tabela nova tem chave estrangeira (a promoção do upload faz `TRUNCATE … CASCADE` —
--     0278 — e uma FK seria varrida junto). `origem_id` do `sb_fato_fluxo` aponta por convenção para o id da linha da
--     `sb_movimentacao`/`sb_aberto`, sem constraint.
--   • RPCs DE MÁQUINA: nenhuma chama `app.exigir_acesso` (não há sessão de usuário; quem chama é a rota do cron, com
--     service_role) — a proteção é o GRANT (REVOKE de PUBLIC/anon/authenticated, EXECUTE só a service_role), a mesma
--     classe de `monde_ct_*` (0313). Todas `SET search_path = ''`, nomes sempre qualificados. Parâmetro jsonb é validado e
--     recusado com erro nomeado citando POSIÇÃO e CHAVE, nunca o conteúdo (D6: `pessoa` só `id` + `nome`, sem documento).
--   • TRAVA PRÓPRIA: `monde_sb_regenerar()` usa `pg_try_advisory_xact_lock(4017090)` (já em uso: 4017001–4017070); lock
--     ocupado ⇒ devolve `pulado`, não espera; o TRUNCATE espera no máximo 5 s (tabela em uso ⇒ `pulado`). A conferência espera o
--     lock COMPARTILHADO no máximo 30 s. `monde_sb_conferencia_gravar` serializa as gravações pelo lock 4017091.
--     Não toma o lock das promoções do upload (4017050): não escreve onde elas
--     escrevem. "Hoje" = `(now() AT TIME ZONE 'America/Sao_Paulo')::date` explícito (migration/função podem rodar em UTC).
--   • ENUMS: o `tipo` de `sb_nome`, a `base` das conferências e a `classe` das divergências são validados NO CORPO das
--     RPCs, não por CHECK (ampliar CHECK é destrutivo — skill banco-e-rpc §5; ampliar o array da função não).
--   • RECONSTRUÇÃO: `monde_sb_regenerar()` esvazia (TRUNCATE ... RESTART IDENTITY, dentro da função) e refaz as cinco
--     tabelas derivadas a cada chamada, na ordem cru → rateio → fato, numa única transação. O TRUNCATE pede ACCESS
--     EXCLUSIVE e NÃO é MVCC-safe (um leitor de snapshot anterior ao commit veria a tabela VAZIA). Por isso quem LÊ a
--     sombra toma o lock consultivo COMPARTILHADO do mesmo número (monde_sb_conferir é VOLATILE e o pega antes de ler):
--     com leitor em curso a regeneração sai 'pulado'; com regeneração em curso o leitor espera o commit. Leitor futuro
--     (M6) segue a mesma regra.
--   • DEPENDÊNCIAS: os NOMES (conta bancária, centro de custo, operação, pessoa, grupo da categoria) só chegam na M4
--     (carga pelo código). Até lá `conta`/`pessoa` saem nulas e são CONTADAS em `avisos`; as linhas de Movimentação
--     saem `provisoria` quando a conta bancária não veio do movimento. Não há patch destrutivo nesta versão (§8 do briefing).
--   • DOWN (manual, destrutivo — comentário `--`, só objetos NOVOS; sem FK, a ordem não importa):
--       DROP FUNCTION public.monde_sb_conferencia_gravar(text, jsonb);
--       DROP FUNCTION public.monde_sb_conferir(text);
--       DROP FUNCTION public.monde_sb_regenerar();
--       DROP FUNCTION public.monde_sb_nomes_upsert(text, jsonb);
--       DROP TABLE monde.sb_divergencia, monde.sb_conferencia, monde.sb_regeneracao, monde.sb_cr_foto,
--                  monde.sb_cr_foto_dia, monde.sb_fato_fluxo, monde.sb_centro_custo_rateio, monde.sb_contas_receber,
--                  monde.sb_aberto, monde.sb_movimentacao, monde.sb_lista_nominal, monde.sb_fonte, monde.sb_nome;
-- ---------------------------------------------------------------------------

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 1. Tabelas
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 1.1 Cache de nomes (D6). id = id do Monde (para `grupo_categoria`, o id da CATEGORIA). `pessoa`: só nome.
CREATE TABLE IF NOT EXISTS monde.sb_nome (
  tipo           text        NOT NULL,
  id             uuid        NOT NULL,
  nome           text        NOT NULL,
  extra          jsonb       NOT NULL DEFAULT '{}'::jsonb,
  atualizado_em  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (tipo, id)
);
ALTER TABLE monde.sb_nome ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_nome FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_nome IS
  'v6.6.3: cache de nomes por (tipo, id) — conta_bancaria (extra.tipo = tipo da conta na API, extra.ativa), centro_custo, operacao, pessoa (SO nome — D6, sem documento) e grupo_categoria (id = categoria). Tipo validado em monde_sb_nomes_upsert, nao por CHECK.';

-- 1.2 Chave por base (D1): quem manda no dado vivo. Nenhum leitor nesta migration (M6).
CREATE TABLE IF NOT EXISTS monde.sb_fonte (
  base         text        PRIMARY KEY,
  fonte        text        NOT NULL DEFAULT 'upload',
  alterada_em  timestamptz NOT NULL DEFAULT now(),
  alterada_por text,
  CONSTRAINT sb_fonte_fonte_check CHECK (fonte IN ('upload', 'api'))
);
ALTER TABLE monde.sb_fonte ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_fonte FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_fonte IS
  'v6.6.3: a chave por base (D1) — upload (default) ou api. Nasce com as 5 bases em upload; nenhum leitor na 0319 (a leitura pelas regeneracoes vivas e a M6).';

-- 1.3 Lista nominal: números que a conferência aceita como diferença conhecida (D2).
CREATE TABLE IF NOT EXISTS monde.sb_lista_nominal (
  base         text        NOT NULL,
  numero       text        NOT NULL,
  ocorrencias  integer     NOT NULL DEFAULT 1,
  motivo       text        NOT NULL,
  incluida_em  timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (base, numero)
);
ALTER TABLE monde.sb_lista_nominal ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_lista_nominal FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_lista_nominal IS
  'v6.6.3: numeros conhecidos por base cuja diferenca upload x API e aceita (D2). So numero e motivo: nunca nome, descricao ou documento.';

-- 1.4 Cruas-sombra: o formato da crua do upload + rastreio. Reconstruídas a cada regeneração.
--     UNLOGGED (as cinco derivadas: cruas-sombra, rateio e fato): são refeitas INTEIRAS a cada regeneração a partir do
--     espelho, então não pagam WAL (medido no ensaio: o passo do fato caiu de ~21 s para ~6 s). Num crash o Postgres as
--     devolve VAZIAS — quem lê confere que não estão vazias (monde_sb_conferir devolve 'sem_sombra') e a próxima
--     regeneração as refaz. Fotos diárias, nomes, chave, lista nominal, log e conferências são LOGGED (histórico).
CREATE UNLOGGED TABLE IF NOT EXISTS monde.sb_movimentacao (
  id                   bigserial     PRIMARY KEY,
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
  -- rastreio
  conta_id             uuid,
  movimento_id         uuid,
  ramo                 text          NOT NULL,
  conta_bancaria_fonte text          NOT NULL,
  provisoria           boolean       NOT NULL,
  conta_bancaria_id    uuid,
  pessoa_id            uuid,
  categoria_id         uuid
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_movimentacao_numero ON monde.sb_movimentacao (numero);
CREATE INDEX IF NOT EXISTS idx_monde_sb_movimentacao_data   ON monde.sb_movimentacao (data_movimentacao);
CREATE INDEX IF NOT EXISTS idx_monde_sb_movimentacao_conta  ON monde.sb_movimentacao (conta_id);
ALTER TABLE monde.sb_movimentacao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_movimentacao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_movimentacao IS
  'v6.6.3: sombra de raw.lancamentos_movimentacao — uma linha por (linha da regra da 0318 x categoria da conta da linha). ramo: normal | fatura_multi_liquidada | fatura_multi_aberta | fatura_1. provisoria = a conta bancaria nao veio do movimento (detalhe ainda nao lido). Reconstruida por monde_sb_regenerar.';

CREATE UNLOGGED TABLE IF NOT EXISTS monde.sb_aberto (
  id                   bigserial     PRIMARY KEY,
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
  -- rastreio
  conta_id             uuid,
  conta_bancaria_id    uuid,
  pessoa_id            uuid,
  categoria_id         uuid
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_aberto_numero ON monde.sb_aberto (numero);
ALTER TABLE monde.sb_aberto ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_aberto FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_aberto IS
  'v6.6.3: sombra de raw.titulos_em_aberto — conta aberta (nao excluida, nao cancelada, sem liquidacao, fora fatura de cartao) x categoria com sinal pela natureza da categoria; sem categoria e valor_final <> 0 = uma linha pelo valor_final com sinal da natureza da conta. Reconstruida por monde_sb_regenerar.';

CREATE UNLOGGED TABLE IF NOT EXISTS monde.sb_contas_receber (
  id                bigserial     PRIMARY KEY,
  numero            text          NOT NULL,
  emissao           date,
  pessoa            text,
  descricao         text,
  vencimento        date,
  liquidacao        date,
  valor_final       numeric,
  conferido         text,
  operacao_propria  text,
  -- rastreio
  conta_id          uuid,
  pessoa_id         uuid
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_contas_receber_numero ON monde.sb_contas_receber (numero);
ALTER TABLE monde.sb_contas_receber ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_contas_receber FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_contas_receber IS
  'v6.6.3: sombra de raw.contas_receber — contas de natureza credit, nao canceladas/excluidas, com numero e vencimento entre 2024-01-01 e 31/12 do ano corrente (SP). Reconstruida por monde_sb_regenerar.';

-- 1.5 Rateio por centro de custo (formato de financeiro.centro_custo_rateio) e fato (formato de financeiro.fato_fluxo).
CREATE UNLOGGED TABLE IF NOT EXISTS monde.sb_centro_custo_rateio (
  numero  text    NOT NULL,
  centro  text    NOT NULL,
  peso    numeric NOT NULL,
  PRIMARY KEY (numero, centro)
);
ALTER TABLE monde.sb_centro_custo_rateio ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_centro_custo_rateio FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_centro_custo_rateio IS
  'v6.6.3: sombra de financeiro.centro_custo_rateio — por numero da sb_movimentacao, a conta_rateio (centro_custo) da conta com as regras de promover_carga_centro_custo. Soma dos pesos = 1 exato por numero.';

CREATE UNLOGGED TABLE IF NOT EXISTS monde.sb_fato_fluxo (
  id                 bigserial     PRIMARY KEY,
  origem             text          NOT NULL,
  origem_id          bigint,
  numero             text,
  venda_no           bigint,
  emissao            date,
  vencimento         date,
  liquidacao         date,
  data_movimentacao  date,
  pessoa             text,
  descricao          text,
  valor              numeric       NOT NULL,
  categoria_id       integer,
  conta_bancaria_id  integer,
  tipo               text          NOT NULL,
  data_competencia   date          NOT NULL,
  pos_corte          boolean       NOT NULL,
  gerado_em          timestamptz   NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_fato_fluxo_tipo_data ON monde.sb_fato_fluxo (tipo, data_competencia);
CREATE INDEX IF NOT EXISTS idx_monde_sb_fato_fluxo_numero    ON monde.sb_fato_fluxo (numero);
ALTER TABLE monde.sb_fato_fluxo ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_fato_fluxo FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_fato_fluxo IS
  'v6.6.3: sombra de financeiro.fato_fluxo — as regras de regenerar_fluxo_caixa() (realizado <= hoje SP; movimentacao futura e Em aberto = previsto; pos_corte > 2028-12-31) sobre sb_movimentacao/sb_aberto. categoria_id/conta_bancaria_id so LIDOS das dimensoes por nome (nunca INSERT em dim_*).';

-- 1.6 Foto diária de Contas a receber (D5): independe da carga do upload. O `conferido` vem do DETALHE da conta: a foto
--     guarda quantos títulos ainda estavam sem detalhe (`sem_detalhe`) e, enquanto > 0, é refeita na regeneração seguinte do dia.
CREATE TABLE IF NOT EXISTS monde.sb_cr_foto_dia (
  data_posicao        date          PRIMARY KEY,
  gravado_em          timestamptz   NOT NULL DEFAULT now(),
  titulos             integer       NOT NULL,
  em_aberto           integer       NOT NULL,
  a_vencer_n          integer       NOT NULL,
  a_vencer_valor      numeric       NOT NULL,
  inadimplente_n      integer       NOT NULL,
  inadimplente_valor  numeric       NOT NULL,
  vencido_n           integer       NOT NULL,
  vencido_valor       numeric       NOT NULL,
  sem_detalhe         integer       NOT NULL DEFAULT 0   -- títulos cuja conta ainda não teve o detalhe lido (conferido vem do detalhe)
);
ALTER TABLE monde.sb_cr_foto_dia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_cr_foto_dia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_cr_foto_dia IS
  'v6.6.3 (D5): foto diaria da posicao de Contas a receber (formato de contas_receber_foto_carga, chave data_posicao) + vencido (em aberto com vencimento < data_posicao), para a serie semanal nao depender do detalhe por titulo. Uma por dia SP; refeita no mesmo dia enquanto sem_detalhe > 0 (conferido vem do detalhe da conta).';

CREATE TABLE IF NOT EXISTS monde.sb_cr_foto (
  id            bigserial   PRIMARY KEY,
  data_posicao  date        NOT NULL,
  numero        text        NOT NULL,
  vencimento    date,
  liquidacao    date,
  valor_final   numeric,
  conferido     text
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_cr_foto_data ON monde.sb_cr_foto (data_posicao);
ALTER TABLE monde.sb_cr_foto ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_cr_foto FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_cr_foto IS
  'v6.6.3 (D5): detalhe por titulo da foto diaria — em aberto U conferido = Inadimplente (formato de contas_receber_foto).';

-- 1.7 Log de cada regeneração (custo por tick — D4; hora do carimbo "Atualizado às HH:MM · API Monde" — D3).
CREATE TABLE IF NOT EXISTS monde.sb_regeneracao (
  id            bigserial    PRIMARY KEY,
  iniciada_em   timestamptz  NOT NULL,
  concluida_em  timestamptz  NOT NULL,
  ms            integer      NOT NULL,
  contagens     jsonb        NOT NULL DEFAULT '{}'::jsonb,
  avisos        jsonb        NOT NULL DEFAULT '{}'::jsonb,
  passos        jsonb        NOT NULL DEFAULT '{}'::jsonb   -- ms por passo (A..G): base da otimização da M6 (D4)
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_regeneracao_fim ON monde.sb_regeneracao (concluida_em DESC);
ALTER TABLE monde.sb_regeneracao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_regeneracao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_regeneracao IS
  'v6.6.3: uma linha por regeneracao que RODOU (nao por tick pulado): inicio, fim, ms, contagens por tabela e avisos. Retencao a decidir na M4 (poda).';

-- 1.8 Conferência fato × sombra: execução e divergências que atravessam execuções.
CREATE TABLE IF NOT EXISTS monde.sb_conferencia (
  id             bigserial    PRIMARY KEY,
  executada_em   timestamptz  NOT NULL DEFAULT now(),
  base           text         NOT NULL,
  janela_inicio  date,
  janela_fim     date,
  situacao       text         NOT NULL,
  contagens      jsonb        NOT NULL DEFAULT '{}'::jsonb,
  divergentes_n  integer      NOT NULL DEFAULT 0,
  truncado       boolean      NOT NULL DEFAULT false,
  amostra        jsonb        NOT NULL DEFAULT '[]'::jsonb
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_conferencia_base_exec ON monde.sb_conferencia (base, executada_em DESC);
ALTER TABLE monde.sb_conferencia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_conferencia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_conferencia IS
  'v6.6.3: uma linha por execucao da conferencia fato x sombra (fluxo | centro | contas-receber). amostra = ate 50 divergentes so com chave/numero/valores/classe: NUNCA nome, descricao ou documento.';

CREATE TABLE IF NOT EXISTS monde.sb_divergencia (
  base           text         NOT NULL,
  chave          text         NOT NULL,
  grao           text,
  numero         text,
  mes            text,
  classe         text         NOT NULL,
  lista_nominal  boolean      NOT NULL DEFAULT false,
  provisoria     boolean      NOT NULL DEFAULT false,
  valor_upload   numeric,
  valor_sombra   numeric,
  diferenca      numeric,
  primeira_em    timestamptz  NOT NULL DEFAULT now(),
  ultima_em      timestamptz  NOT NULL DEFAULT now(),
  execucoes      integer      NOT NULL DEFAULT 1,
  resolvida_em   timestamptz,
  PRIMARY KEY (base, chave)
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_divergencia_abertas ON monde.sb_divergencia (base) WHERE resolvida_em IS NULL;
ALTER TABLE monde.sb_divergencia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_divergencia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_divergencia IS
  'v6.6.3: divergencias por (base, chave) entre execucoes: primeira_em preservada, ultima_em, execucoes + 1 a cada execucao em que a chave volta, resolvida_em quando some. classe (em_transito | real | provisoria | lista_nominal | nao_classificada) validada em monde_sb_conferencia_gravar. So numero/mes/chave/valores: nunca nome, descricao ou documento.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 2. Seeds (INSERT top-level em tabela NOVA é aditivo)
-- ═════════════════════════════════════════════════════════════════════════════════════

INSERT INTO monde.sb_fonte (base, fonte) VALUES
  ('lancamentos-aberto',        'upload'),
  ('contas-receber',            'upload'),
  ('lancamentos-movimentacao',  'upload'),
  ('lancamentos-centro-custo',  'upload'),
  ('lancamentos-operacao',      'upload')
ON CONFLICT (base) DO NOTHING;

INSERT INTO monde.sb_lista_nominal (base, numero, ocorrencias, motivo) VALUES
  ('lancamentos-movimentacao', '135813',   3, 'permanente da conferência v6.6.2 (D2)'),
  ('lancamentos-movimentacao', '149597',   1, 'permanente da conferência v6.6.2 (D2)'),
  ('lancamentos-movimentacao', '149716',   1, 'permanente da conferência v6.6.2 (D2)'),
  ('lancamentos-movimentacao', '160096',   1, 'permanente da conferência v6.6.2 (D2)'),
  ('lancamentos-movimentacao', '162313',   1, 'permanente da conferência v6.6.2 (D2)'),
  ('lancamentos-movimentacao', '176530-2', 2, 'permanente da conferência v6.6.2 (D2)'),
  ('lancamentos-movimentacao', '230034',   2, 'permanente da conferência v6.6.2 (D2)'),
  ('lancamentos-movimentacao', '158111',   1, 'permanente da conferência v6.6.2 (D2)')
ON CONFLICT (base, numero) DO NOTHING;

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 3. RPCs
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 3.1 Upsert de nomes por (tipo, id). Itens: [{id, nome, extra?}]. Em `pessoa`, SÓ id e nome (D6).
CREATE OR REPLACE FUNCTION public.monde_sb_nomes_upsert(p_tipo text, p_itens jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_re   constant text := '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';
  v_perm text[];
  v_pos  bigint;
  v_k    text;
  v_ins  integer;
  v_upd  integer;
  v_tot  integer;
BEGIN
  IF p_tipo IS NULL OR NOT (p_tipo = ANY (ARRAY['conta_bancaria', 'centro_custo', 'operacao', 'pessoa', 'grupo_categoria']::text[])) THEN
    RAISE EXCEPTION 'TIPO_INVALIDO: % nao e um tipo de nome (conta_bancaria, centro_custo, operacao, pessoa, grupo_categoria)', p_tipo
      USING ERRCODE = '22023';
  END IF;
  IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: p_itens deve ser um array json' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_itens) > 20000 THEN
    RAISE EXCEPTION 'ITENS_DEMAIS: no maximo 20000 itens por chamada (recebidos %)', jsonb_array_length(p_itens)
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x) <> 'object'
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'ITEM_INVALIDO: o item na posicao % nao e um objeto', v_pos USING ERRCODE = '22023';
  END IF;

  -- D6: pessoa = só id + nome (sem documento, e-mail, telefone). Demais tipos: id, nome e extra.
  v_perm := CASE WHEN p_tipo = 'pessoa' THEN ARRAY['id', 'nome'] ELSE ARRAY['id', 'nome', 'extra'] END;
  SELECT t.pos, k.key INTO v_pos, v_k
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_object_keys(t.x) AS k(key)
   WHERE k.key <> ALL (v_perm)
   ORDER BY t.pos, k.key LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'CHAVE_NAO_PERMITIDA: item na posicao %, chave "%" (tipo %: so %)', v_pos, v_k, p_tipo, array_to_string(v_perm, '/')
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x -> 'id') IS DISTINCT FROM 'string' OR (t.x ->> 'id') !~ v_re
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'ID_INVALIDO: item na posicao %, chave "id" deve ser um uuid', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x -> 'nome') IS DISTINCT FROM 'string' OR btrim(t.x ->> 'nome') = ''
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'NOME_INVALIDO: item na posicao %, chave "nome" deve ser um texto nao vazio', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE t.x ? 'extra' AND jsonb_typeof(t.x -> 'extra') NOT IN ('object', 'null')
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'EXTRA_INVALIDO: item na posicao %, chave "extra" deve ser um objeto', v_pos USING ERRCODE = '22023';
  END IF;

  -- Mesmo id repetido no lote: vale o ÚLTIMO (senão o ON CONFLICT atingiria a mesma linha 2x).
  WITH itens AS (
    SELECT DISTINCT ON ((t.x ->> 'id')::uuid)
           (t.x ->> 'id')::uuid AS id,
           btrim(t.x ->> 'nome') AS nome,
           CASE WHEN jsonb_typeof(t.x -> 'extra') = 'object' THEN t.x -> 'extra' ELSE '{}'::jsonb END AS extra
      FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
     ORDER BY (t.x ->> 'id')::uuid, t.pos DESC
  ), up AS (
    INSERT INTO monde.sb_nome AS s (tipo, id, nome, extra, atualizado_em)
    SELECT p_tipo, i.id, i.nome, i.extra, now() FROM itens i
    ON CONFLICT (tipo, id) DO UPDATE
      SET nome = EXCLUDED.nome, extra = EXCLUDED.extra, atualizado_em = EXCLUDED.atualizado_em
      WHERE (s.nome, s.extra) IS DISTINCT FROM (EXCLUDED.nome, EXCLUDED.extra)
    RETURNING (xmax = 0) AS inserido
  )
  SELECT count(*) FILTER (WHERE up.inserido), count(*) FILTER (WHERE NOT up.inserido), (SELECT count(*) FROM itens)
    INTO v_ins, v_upd, v_tot
    FROM up;

  RETURN jsonb_build_object('tipo', p_tipo, 'recebidos', v_tot, 'inseridos', v_ins, 'atualizados', v_upd,
                            'inalterados', v_tot - v_ins - v_upd);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_nomes_upsert(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_nomes_upsert(text, jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_sb_nomes_upsert(text, jsonb) IS
  'v6.6.3: upsert do cache de nomes por (tipo, id). Itens [{id, nome, extra?}]. Tipo fora da lista = 22023; em pessoa so id e nome (D6). Devolve inseridos/atualizados/inalterados. service_role-only.';

-- 3.2 Regeneração da sombra (cru → rateio → fato) + foto diária de CR + log. Lock próprio; ocupado ⇒ pulado.
CREATE OR REPLACE FUNCTION public.monde_sb_regenerar()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_t0       timestamptz := clock_timestamp();
  v_inicio   constant date := DATE '2024-01-01';   -- início do histórico
  v_corte    constant date := DATE '2028-12-31';   -- pos_corte (regenerar_fluxo_caixa §3.4)
  v_hoje     date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_fim_ano  date;
  v_n        integer;
  v_foto     boolean := false;
  v_cont     jsonb;
  v_av       jsonb;
  v_ms       integer;
  v_prov     integer;
  v_sem_cat  jsonb;
  v_sem_cb   jsonb;
  v_cb_s_nome integer;
  v_s_conta  integer;
  v_pes_sem  integer;
  v_cen_sem  integer;
  v_cen_des  integer;
  v_cr_sem   integer;
  v_tp       timestamptz;                -- início do passo corrente
  v_passos   jsonb := '{}'::jsonb;       -- ms por passo (sb_regeneracao.passos)
  v_lt       text;                        -- lock_timeout do chamador (restaurado depois do TRUNCATE)
  v_cat_fora integer;
  v_ab_sem_valor integer;
  v_ab_sem_det integer;
  v_cr_sem_det integer;
BEGIN
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado');
  END IF;
  v_fim_ano := make_date(EXTRACT(year FROM v_hoje)::integer, 12, 31);
  v_tp := clock_timestamp();

  -- TRUNCATE pede ACCESS EXCLUSIVE: com teto de espera (5 s), para não enfileirar atrás de um leitor longo (ex.: o dump do
  -- backup-gate) nem bloquear quem chegar depois. Tabela em uso ⇒ 'pulado' (é o 1º comando: nada a desfazer).
  v_lt := current_setting('lock_timeout');
  PERFORM set_config('lock_timeout', '5s', true);
  BEGIN
    TRUNCATE monde.sb_movimentacao, monde.sb_aberto, monde.sb_contas_receber,
             monde.sb_centro_custo_rateio, monde.sb_fato_fluxo RESTART IDENTITY;
  EXCEPTION WHEN lock_not_available THEN
    PERFORM set_config('lock_timeout', v_lt, true);
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'tabela_em_uso');
  END;
  PERFORM set_config('lock_timeout', v_lt, true);

  v_passos := v_passos || jsonb_build_object('truncate', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── A. Movimentação: a regra da 0318 × categorias da conta da linha ──────────────────────────────
  INSERT INTO monde.sb_movimentacao (
    numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao, pessoa, descricao, descricao_categoria,
    valor, categoria, grupo_categoria, conta,
    conta_id, movimento_id, ramo, conta_bancaria_fonte, provisoria, conta_bancaria_id, pessoa_id, categoria_id
  )
  WITH mv AS MATERIALIZED (
    -- Fora: contrapartida (transferência) e movimento de conta de cartão (é movement.id de algum item de fatura).
    SELECT m.id, m.data, m.valor, m.conta_bancaria_id
      FROM monde.movimentacao m
     WHERE m.excluida_em IS NULL AND m.data >= v_inicio AND m.contrapartida_id IS NULL
       AND NOT EXISTS (SELECT 1 FROM monde.conta_cartao_item ci WHERE ci.movimento_id = m.id)
  ), lig AS MATERIALIZED (
    SELECT mv.id AS movimento_id, mv.data, mv.valor, mv.conta_bancaria_id AS cb_mov,
           c.id AS conta_id, c.numero, c.tipo, c.conta_bancaria_id AS cb_conta
      FROM mv
      JOIN monde.conta_movimento cm ON cm.movimento_id = mv.id
      JOIN monde.conta c ON c.id = cm.conta_id
  ), nmov AS MATERIALIZED (
    SELECT cm.conta_id, count(*) AS n
      FROM monde.conta_movimento cm
     WHERE cm.conta_id IN (SELECT l.conta_id FROM lig l WHERE l.tipo = 'credit_card_invoice')
     GROUP BY cm.conta_id
  ), f_multi AS MATERIALIZED (
    SELECT DISTINCT l.conta_id
      FROM lig l JOIN nmov n ON n.conta_id = l.conta_id
     WHERE l.tipo = 'credit_card_invoice' AND n.n > 1
  ), bruto AS (
    -- conta normal: (numero da conta, data do movimento, valor do movimento); banco = o do MOVIMENTO, senão o da conta (provisória)
    SELECT 'normal'::text AS ramo, l.numero, l.data, l.valor, l.conta_id, l.movimento_id,
           COALESCE(l.cb_mov, l.cb_conta) AS cb_id,
           CASE WHEN l.cb_mov IS NOT NULL THEN 'movimento'
                WHEN l.cb_conta IS NOT NULL THEN 'conta' ELSE 'nenhuma' END AS cb_fonte
      FROM lig l
     WHERE l.tipo <> 'credit_card_invoice'
    UNION ALL
    -- 0318: fatura de >1 movimento LIQUIDADA: compras na data de LIQUIDAÇÃO da fatura (uma vez por fatura, valor do item).
    -- Banco = o do movimento do ITEM de cartão; senão o da compra se for conta de cartão (provisória); senão nenhum (provisória).
    SELECT 'fatura_multi_liquidada', COALESCE(cp.numero, f.numero), f.liquidacao, ci.valor, COALESCE(cp.id, f.id), ci.movimento_id,
           COALESCE(im.conta_bancaria_id, CASE WHEN ncp.id IS NOT NULL THEN cp.conta_bancaria_id END),
           CASE WHEN im.conta_bancaria_id IS NOT NULL THEN 'item_cartao'
                WHEN ncp.id IS NOT NULL THEN 'compra' ELSE 'nenhuma' END
      FROM f_multi x
      JOIN monde.conta f ON f.id = x.conta_id
      JOIN monde.conta_cartao_item ci ON ci.fatura_id = f.id
      LEFT JOIN monde.conta cp ON cp.id = ci.conta_id
      LEFT JOIN monde.movimentacao im ON im.id = ci.movimento_id
      LEFT JOIN monde.sb_nome ncp ON ncp.tipo = 'conta_bancaria' AND ncp.id = cp.conta_bancaria_id
                                 AND ncp.extra ->> 'tipo' = 'card_account'
     WHERE f.liquidacao >= v_inicio
       AND cp.tipo IS DISTINCT FROM 'credit_card_invoice'   -- saldo transportado de outra fatura não é linha do arquivo
    UNION ALL
    -- 0318: fatura de >1 movimento SEM liquidação (aberta): (numero da fatura, data, valor do movimento). Banco = o do
    -- movimento, senão o da fatura (provisória).
    SELECT 'fatura_multi_aberta', l.numero, l.data, l.valor, l.conta_id, l.movimento_id,
           COALESCE(l.cb_mov, l.cb_conta),
           CASE WHEN l.cb_mov IS NOT NULL THEN 'movimento'
                WHEN l.cb_conta IS NOT NULL THEN 'conta' ELSE 'nenhuma' END
      FROM lig l
      JOIN nmov n ON n.conta_id = l.conta_id
      JOIN monde.conta f ON f.id = l.conta_id
     WHERE l.tipo = 'credit_card_invoice' AND n.n > 1 AND f.liquidacao IS NULL
    UNION ALL
    -- fatura de UM movimento: compras na data do movimento (valor do item); banco como na fatura multi liquidada.
    SELECT 'fatura_1', COALESCE(cp.numero, l.numero), l.data, ci.valor, COALESCE(cp.id, l.conta_id), ci.movimento_id,
           COALESCE(im.conta_bancaria_id, CASE WHEN ncp.id IS NOT NULL THEN cp.conta_bancaria_id END),
           CASE WHEN im.conta_bancaria_id IS NOT NULL THEN 'item_cartao'
                WHEN ncp.id IS NOT NULL THEN 'compra' ELSE 'nenhuma' END
      FROM lig l
      JOIN nmov n ON n.conta_id = l.conta_id AND n.n = 1
      JOIN monde.conta_cartao_item ci ON ci.fatura_id = l.conta_id
      LEFT JOIN monde.conta cp ON cp.id = ci.conta_id
      LEFT JOIN monde.movimentacao im ON im.id = ci.movimento_id
      LEFT JOIN monde.sb_nome ncp ON ncp.tipo = 'conta_bancaria' AND ncp.id = cp.conta_bancaria_id
                                 AND ncp.extra ->> 'tipo' = 'card_account'
     WHERE l.tipo = 'credit_card_invoice'
       AND cp.tipo IS DISTINCT FROM 'credit_card_invoice'
  ), linhas AS MATERIALIZED (
    SELECT row_number() OVER () AS lid, b.*
      FROM bruto b
     WHERE b.numero IS NOT NULL AND btrim(b.numero) <> ''
  ), cat AS MATERIALIZED (
    -- categoria da conta, com sinal: receita +, demais −
    SELECT cc.conta_id, cc.posicao, cc.categoria_id, k.descricao AS nome,
           cc.valor * CASE k.natureza WHEN 'revenue' THEN 1 ELSE -1 END AS v
      FROM monde.conta_categoria cc
      LEFT JOIN monde.categoria k ON k.id = cc.categoria_id   -- categoria fora do espelho: fica (nome NULL, sinal −) e é contada
     WHERE cc.conta_id IN (SELECT conta_id FROM linhas)
  ), tot AS MATERIALIZED (
    SELECT conta_id, sum(v) AS t FROM cat GROUP BY conta_id
  ), rep AS (
    -- Repartição: proporcional ao valor da categoria com sinal sobre o total da conta; soma zero ⇒ cada categoria inteira;
    -- sem categoria ⇒ uma linha com categoria NULL e o valor inteiro. rn_desc = 1 é a ÚLTIMA categoria por posicao.
    SELECT x.lid, x.ramo, x.numero, x.data, x.valor AS valor_linha, x.conta_id, x.movimento_id, x.cb_id, x.cb_fonte,
           k.categoria_id, k.nome AS categoria, t.t,
           CASE WHEN k.conta_id IS NULL THEN x.valor
                WHEN t.t = 0 THEN k.v
                ELSE round(k.v * x.valor / t.t, 2) END AS v1,
           row_number() OVER (PARTITION BY x.lid ORDER BY k.posicao DESC NULLS LAST) AS rn_desc
      FROM linhas x
      LEFT JOIN cat k ON k.conta_id = x.conta_id
      LEFT JOIN tot t ON t.conta_id = x.conta_id
  ), fin AS (
    -- Resto de centavos na última categoria: Σ das linhas repartidas = valor da linha (só no ramo proporcional).
    SELECT r.*,
           CASE WHEN r.t IS NOT NULL AND r.t <> 0 AND r.rn_desc = 1
                THEN r.valor_linha - (sum(r.v1) OVER (PARTITION BY r.lid) - r.v1)
                ELSE r.v1 END AS valor
      FROM rep r
  ), vend AS MATERIALIZED (
    SELECT DISTINCT ON (v.sale_id) v.sale_id, v.venda_numero
      FROM monde.venda v
     WHERE v.sale_id IS NOT NULL
     ORDER BY v.sale_id, v.id
  )
  SELECT btrim(f.numero),
         CASE WHEN vd.venda_numero ~ '^[0-9]{1,18}$' THEN vd.venda_numero::bigint END,
         k.emissao, k.vencimento, k.liquidacao, f.data,
         COALESCE(pn.nome, mp.nome), k.descricao, NULL::text,
         f.valor, f.categoria, COALESCE(dc.grupo_categoria, gn.nome), cbn.nome,
         f.conta_id, f.movimento_id, f.ramo, f.cb_fonte,
         (f.cb_fonte NOT IN ('movimento', 'item_cartao')),
         f.cb_id, k.pessoa_id, f.categoria_id
    FROM fin f
    JOIN monde.conta k ON k.id = f.conta_id
    LEFT JOIN vend vd ON vd.sale_id = k.venda_id
    LEFT JOIN monde.sb_nome pn ON pn.tipo = 'pessoa' AND pn.id = k.pessoa_id
    LEFT JOIN monde.pessoa mp ON mp.id = k.pessoa_id
    LEFT JOIN financeiro.dim_categoria dc ON dc.categoria = f.categoria
    LEFT JOIN monde.sb_nome gn ON gn.tipo = 'grupo_categoria' AND gn.id = f.categoria_id
    LEFT JOIN monde.sb_nome cbn ON cbn.tipo = 'conta_bancaria' AND cbn.id = f.cb_id;

  v_passos := v_passos || jsonb_build_object('A_movimentacao', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── B. Em aberto ─────────────────────────────────────────────────────────────────────────────────
  INSERT INTO monde.sb_aberto (
    numero, venda_no, emissao, vencimento, liquidacao, pessoa, descricao, descricao_categoria,
    valor, categoria, grupo_categoria, conta, conta_id, conta_bancaria_id, pessoa_id, categoria_id
  )
  WITH ab AS MATERIALIZED (
    SELECT c.id, btrim(c.numero) AS numero, c.natureza, c.valor_final, c.emissao, c.vencimento, c.descricao,
           c.venda_id, c.pessoa_id, c.conta_bancaria_id
      FROM monde.conta c
     WHERE c.excluida_em IS NULL AND NOT c.cancelada AND c.liquidacao IS NULL
       AND c.tipo <> 'credit_card_invoice' AND c.numero IS NOT NULL AND btrim(c.numero) <> ''
  ), ln AS (
    SELECT ab.id AS conta_id, cc.categoria_id, k.descricao AS categoria,
           CASE k.natureza WHEN 'revenue' THEN cc.valor ELSE -cc.valor END AS valor
      FROM ab
      JOIN monde.conta_categoria cc ON cc.conta_id = ab.id
      LEFT JOIN monde.categoria k ON k.id = cc.categoria_id   -- categoria fora do espelho: fica (nome NULL, sinal −) e é contada
    UNION ALL
    SELECT ab.id, NULL::uuid, NULL::text,
           CASE ab.natureza WHEN 'credit' THEN ab.valor_final ELSE -ab.valor_final END
      FROM ab
     WHERE NOT EXISTS (SELECT 1 FROM monde.conta_categoria k WHERE k.conta_id = ab.id)
       AND (ab.valor_final IS NULL OR ab.valor_final <> 0)   -- NULL fica visível (valor NULL) e é contado; o fato o ignora
  ), vend AS MATERIALIZED (
    SELECT DISTINCT ON (v.sale_id) v.sale_id, v.venda_numero
      FROM monde.venda v
     WHERE v.sale_id IS NOT NULL
     ORDER BY v.sale_id, v.id
  )
  SELECT ab.numero,
         CASE WHEN vd.venda_numero ~ '^[0-9]{1,18}$' THEN vd.venda_numero::bigint END,
         ab.emissao, ab.vencimento, NULL::date,
         COALESCE(pn.nome, mp.nome), ab.descricao, NULL::text,
         ln.valor, ln.categoria, COALESCE(dc.grupo_categoria, gn.nome), cbn.nome,
         ab.id, ab.conta_bancaria_id, ab.pessoa_id, ln.categoria_id
    FROM ln
    JOIN ab ON ab.id = ln.conta_id
    LEFT JOIN vend vd ON vd.sale_id = ab.venda_id
    LEFT JOIN monde.sb_nome pn ON pn.tipo = 'pessoa' AND pn.id = ab.pessoa_id
    LEFT JOIN monde.pessoa mp ON mp.id = ab.pessoa_id
    LEFT JOIN financeiro.dim_categoria dc ON dc.categoria = ln.categoria
    LEFT JOIN monde.sb_nome gn ON gn.tipo = 'grupo_categoria' AND gn.id = ln.categoria_id
    LEFT JOIN monde.sb_nome cbn ON cbn.tipo = 'conta_bancaria' AND cbn.id = ab.conta_bancaria_id;

  v_passos := v_passos || jsonb_build_object('B_aberto', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── C. Contas a receber ──────────────────────────────────────────────────────────────────────────
  INSERT INTO monde.sb_contas_receber (
    numero, emissao, pessoa, descricao, vencimento, liquidacao, valor_final, conferido, operacao_propria, conta_id, pessoa_id
  )
  SELECT btrim(c.numero), c.emissao, COALESCE(pn.nome, mp.nome), c.descricao, c.vencimento, c.liquidacao,
         c.valor_final, c.conferido, onm.nome, c.id, c.pessoa_id
    FROM monde.conta c
    LEFT JOIN monde.sb_nome pn  ON pn.tipo = 'pessoa' AND pn.id = c.pessoa_id
    LEFT JOIN monde.pessoa mp   ON mp.id = c.pessoa_id
    LEFT JOIN monde.sb_nome onm ON onm.tipo = 'operacao' AND onm.id = c.operacao_id
   WHERE c.natureza = 'credit' AND NOT c.cancelada AND c.excluida_em IS NULL
     AND c.numero IS NOT NULL AND btrim(c.numero) <> ''
     AND c.vencimento BETWEEN v_inicio AND v_fim_ano;

  v_passos := v_passos || jsonb_build_object('C_contas_receber', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── D. Rateio por centro de custo (regras do bloco Rateio de promover_carga_centro_custo) ─────────
  INSERT INTO monde.sb_centro_custo_rateio (numero, centro, peso)
  WITH pesos_conta AS MATERIALIZED (
    -- as contas por trás de cada número da sombra e o |valor| das linhas de cada uma
    SELECT m.numero, m.conta_id, sum(abs(m.valor)) AS w
      FROM monde.sb_movimentacao m
     WHERE m.numero IS NOT NULL AND m.conta_id IS NOT NULL
     GROUP BY m.numero, m.conta_id
  ), pw AS MATERIALIZED (
    -- número com |valor| total zero: contas com peso igual
    SELECT p.numero, p.conta_id,
           CASE WHEN sum(p.w) OVER (PARTITION BY p.numero) = 0 THEN 1::numeric ELSE p.w END AS w
      FROM pesos_conta p
  ), rt AS MATERIALIZED (
    -- por conta e centro (nome do centro por btrim contra centro_custo.nome_monde; ausente/desconhecido ⇒ sem_centro)
    -- Cada linha de conta_rateio é uma alocação DISTINTA (na promoção do upload o max() só deduplicava o mesmo % repetido
    -- por movimentação): alvos que caem no mesmo centro (mesmo nome_monde, ou nomes desconhecidos ⇒ sem_centro) SOMAM.
    SELECT cr.conta_id, COALESCE(cc.id, 'sem_centro') AS centro,
           sum(cr.percentual) AS pct, bool_or(COALESCE(cr.valor, 0) <> 0) AS tem_valor
      FROM monde.conta_rateio cr
      LEFT JOIN monde.sb_nome n ON n.tipo = 'centro_custo' AND n.id = cr.alvo_id
      LEFT JOIN financeiro.centro_custo cc ON cc.nome_monde = btrim(n.nome)
     WHERE cr.tipo = 'centro_custo'
       AND cr.conta_id IN (SELECT conta_id FROM pesos_conta)
     GROUP BY cr.conta_id, COALESCE(cc.id, 'sem_centro')
  ), rt2 AS (
    -- tem_outro = a conta tem algum centro diferente de sem_centro (janela, sem subconsulta por linha)
    SELECT r.*, bool_or(r.centro <> 'sem_centro') OVER (PARTITION BY r.conta_id) AS tem_outro
      FROM rt r
  ), part AS (
    -- Sem centro sem valor numa conta que tem outro centro = sobra de arredondamento: sai.
    SELECT r.conta_id, r.centro, r.pct, r.tem_valor
      FROM rt2 r
     WHERE NOT (r.centro = 'sem_centro' AND NOT r.tem_valor AND r.tem_outro)
  ), norm AS (
    -- Σ % = 0 ⇒ partes iguais. O peso é do %, nunca do valor do centro.
    SELECT conta_id, centro,
           CASE WHEN sum(COALESCE(pct, 0)) OVER w > 0
                THEN COALESCE(pct, 0) / sum(COALESCE(pct, 0)) OVER w
                ELSE 1::numeric / count(*) OVER w
           END AS peso
      FROM part
    WINDOW w AS (PARTITION BY conta_id)
  ), todos AS (
    SELECT conta_id, centro, peso FROM norm
    UNION ALL
    -- conta SEM rateio ⇒ sem_centro com peso 1
    SELECT DISTINCT p.conta_id, 'sem_centro'::text, 1::numeric
      FROM pesos_conta p
     WHERE NOT EXISTS (SELECT 1 FROM norm n WHERE n.conta_id = p.conta_id)
  ), tw AS (
    SELECT numero, sum(w) AS s FROM pw GROUP BY numero
  ), bruto AS (
    -- combinação entre contas do mesmo número: média dos pesos ponderada pelo |valor| das linhas
    SELECT p.numero, t.centro, sum(p.w * t.peso) / w.s AS peso
      FROM pw p
      JOIN todos t ON t.conta_id = p.conta_id
      JOIN tw w ON w.numero = p.numero
     GROUP BY p.numero, t.centro, w.s
  ), ordenados AS (
    SELECT b.numero, b.centro, b.peso,
           row_number() OVER (PARTITION BY b.numero ORDER BY d.ordem DESC, b.centro DESC) AS rn_desc,
           sum(b.peso) OVER (PARTITION BY b.numero) AS soma
      FROM bruto b
      JOIN financeiro.centro_custo d ON d.id = b.centro
     WHERE b.peso > 0
  )
  -- O último centro (pela ordem) fica com o resto: Σ pesos = 1 EXATO por número.
  SELECT numero, centro, CASE WHEN rn_desc = 1 THEN 1 - (soma - peso) ELSE peso END
    FROM ordenados;

  v_passos := v_passos || jsonb_build_object('D_rateio', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── E. Fato-sombra (as regras de regenerar_fluxo_caixa; dimensões só LIDAS) ───────────────────────
  -- E1. Realizado: movimentação com data_movimentacao <= hoje.
  INSERT INTO monde.sb_fato_fluxo (
    origem, origem_id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao,
    pessoa, descricao, valor, categoria_id, conta_bancaria_id, tipo, data_competencia, pos_corte
  )
  SELECT 'movimentacao', r.id, r.numero, r.venda_no, r.emissao, r.vencimento, r.liquidacao, r.data_movimentacao,
         r.pessoa, r.descricao, r.valor, dc.id, dcb.id,
         'realizado', r.data_movimentacao, (r.data_movimentacao > v_corte)
    FROM monde.sb_movimentacao r
    LEFT JOIN financeiro.dim_categoria      dc  ON dc.categoria = r.categoria
    LEFT JOIN financeiro.dim_conta_bancaria dcb ON dcb.conta    = r.conta
   WHERE r.data_movimentacao IS NOT NULL AND r.data_movimentacao <= v_hoje AND r.valor IS NOT NULL;

  -- E2. Previsto (a): movimentação futura — vencimento = data da movimentação.
  INSERT INTO monde.sb_fato_fluxo (
    origem, origem_id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao,
    pessoa, descricao, valor, categoria_id, conta_bancaria_id, tipo, data_competencia, pos_corte
  )
  SELECT 'movimentacao', r.id, r.numero, r.venda_no, r.emissao, r.data_movimentacao, r.liquidacao, r.data_movimentacao,
         r.pessoa, r.descricao, r.valor, dc.id, dcb.id,
         'previsto', r.data_movimentacao, (r.data_movimentacao > v_corte)
    FROM monde.sb_movimentacao r
    LEFT JOIN financeiro.dim_categoria      dc  ON dc.categoria = r.categoria
    LEFT JOIN financeiro.dim_conta_bancaria dcb ON dcb.conta    = r.conta
   WHERE r.data_movimentacao IS NOT NULL AND r.data_movimentacao > v_hoje AND r.valor IS NOT NULL;

  -- E3. Previsto (b): títulos em aberto, por vencimento.
  INSERT INTO monde.sb_fato_fluxo (
    origem, origem_id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao,
    pessoa, descricao, valor, categoria_id, conta_bancaria_id, tipo, data_competencia, pos_corte
  )
  SELECT 'em_aberto', r.id, r.numero, r.venda_no, r.emissao, r.vencimento, r.liquidacao, NULL,
         r.pessoa, r.descricao, r.valor, dc.id, dcb.id,
         'previsto', r.vencimento, (r.vencimento > v_corte)
    FROM monde.sb_aberto r
    LEFT JOIN financeiro.dim_categoria      dc  ON dc.categoria = r.categoria
    LEFT JOIN financeiro.dim_conta_bancaria dcb ON dcb.conta    = r.conta
   WHERE r.vencimento IS NOT NULL AND r.valor IS NOT NULL;

  v_passos := v_passos || jsonb_build_object('E_fato', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── F. Foto diária de Contas a receber (D5): no máximo uma por dia SP; só com a sombra povoada ─────
  -- títulos cuja conta ainda não teve o detalhe lido (índice parcial idx_monde_conta_sem_detalhe: conjunto pequeno)
  SELECT count(*) INTO v_cr_sem_det
    FROM monde.sb_contas_receber r
   WHERE r.conta_id IN (SELECT c.id FROM monde.conta c WHERE c.detalhe_lido_em IS NULL AND c.excluida_em IS NULL);

  INSERT INTO monde.sb_cr_foto_dia (
    data_posicao, titulos, em_aberto, a_vencer_n, a_vencer_valor, inadimplente_n, inadimplente_valor, vencido_n, vencido_valor,
    sem_detalhe
  )
  SELECT v_hoje,
         count(*),
         count(*) FILTER (WHERE r.liquidacao IS NULL),
         count(*) FILTER (WHERE r.liquidacao IS NULL AND r.vencimento > v_hoje),
         COALESCE(sum(r.valor_final) FILTER (WHERE r.liquidacao IS NULL AND r.vencimento > v_hoje), 0),
         count(*) FILTER (WHERE r.liquidacao IS NULL AND r.conferido = 'Inadimplente'),
         COALESCE(sum(r.valor_final) FILTER (WHERE r.liquidacao IS NULL AND r.conferido = 'Inadimplente'), 0),
         count(*) FILTER (WHERE r.liquidacao IS NULL AND r.vencimento < v_hoje),
         COALESCE(sum(r.valor_final) FILTER (WHERE r.liquidacao IS NULL AND r.vencimento < v_hoje), 0),
         v_cr_sem_det
    FROM monde.sb_contas_receber r
  HAVING count(*) > 0
  ON CONFLICT (data_posicao) DO UPDATE
     SET gravado_em = now(), titulos = EXCLUDED.titulos, em_aberto = EXCLUDED.em_aberto,
         a_vencer_n = EXCLUDED.a_vencer_n, a_vencer_valor = EXCLUDED.a_vencer_valor,
         inadimplente_n = EXCLUDED.inadimplente_n, inadimplente_valor = EXCLUDED.inadimplente_valor,
         vencido_n = EXCLUDED.vencido_n, vencido_valor = EXCLUDED.vencido_valor, sem_detalhe = EXCLUDED.sem_detalhe
   WHERE monde.sb_cr_foto_dia.sem_detalhe > 0;   -- só refaz a foto do dia que nasceu provisória
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 1 THEN
    -- Linhas: em aberto ∪ marcados Inadimplente (inclusive liquidados), como na foto da promoção. Refeita ⇒ troca o detalhe do dia.
    DELETE FROM monde.sb_cr_foto WHERE data_posicao = v_hoje;
    INSERT INTO monde.sb_cr_foto (data_posicao, numero, vencimento, liquidacao, valor_final, conferido)
    SELECT v_hoje, r.numero, r.vencimento, r.liquidacao, r.valor_final, r.conferido
      FROM monde.sb_contas_receber r
     WHERE r.liquidacao IS NULL OR r.conferido = 'Inadimplente';
    v_foto := true;
  END IF;

  v_passos := v_passos || jsonb_build_object('F_foto_cr', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── G. Avisos (nunca silêncio) ───────────────────────────────────────────────────────────────────
  SELECT count(*) FILTER (WHERE provisoria) INTO v_prov FROM monde.sb_movimentacao;

  -- categorias sem dim_categoria (amostra de até 20 nomes)
  WITH cats AS (
    SELECT DISTINCT x.categoria
      FROM (SELECT categoria FROM monde.sb_movimentacao UNION SELECT categoria FROM monde.sb_aberto) x
     WHERE x.categoria IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM financeiro.dim_categoria d WHERE d.categoria = x.categoria)
  )
  SELECT jsonb_build_object('n', (SELECT count(*) FROM cats),
                            'amostra', COALESCE((SELECT jsonb_agg(c.categoria ORDER BY c.categoria)
                                                   FROM (SELECT categoria FROM cats ORDER BY categoria LIMIT 20) c), '[]'::jsonb))
    INTO v_sem_cat;

  -- contas bancárias com nome mas sem dim_conta_bancaria (amostra de até 20)
  WITH cbs AS (
    SELECT DISTINCT x.conta
      FROM (SELECT conta FROM monde.sb_movimentacao UNION SELECT conta FROM monde.sb_aberto) x
     WHERE x.conta IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM financeiro.dim_conta_bancaria d WHERE d.conta = x.conta)
  )
  SELECT jsonb_build_object('n', (SELECT count(*) FROM cbs),
                            'amostra', COALESCE((SELECT jsonb_agg(c.conta ORDER BY c.conta)
                                                   FROM (SELECT conta FROM cbs ORDER BY conta LIMIT 20) c), '[]'::jsonb))
    INTO v_sem_cb;

  -- contas bancárias que existem por id mas ainda sem nome no cache (a carga de nomes é da M4)
  SELECT count(DISTINCT x.conta_bancaria_id) INTO v_cb_s_nome
    FROM (SELECT conta_bancaria_id FROM monde.sb_movimentacao WHERE conta IS NULL
          UNION ALL
          SELECT conta_bancaria_id FROM monde.sb_aberto WHERE conta IS NULL) x
   WHERE x.conta_bancaria_id IS NOT NULL;

  -- linhas sem conta bancária alguma
  SELECT (SELECT count(*) FROM monde.sb_movimentacao WHERE conta_bancaria_id IS NULL)
       + (SELECT count(*) FROM monde.sb_aberto WHERE conta_bancaria_id IS NULL)
    INTO v_s_conta;

  -- pessoas sem nome (nem no cache nem em monde.pessoa)
  SELECT count(DISTINCT x.pessoa_id) INTO v_pes_sem
    FROM (SELECT pessoa_id FROM monde.sb_movimentacao WHERE pessoa IS NULL
          UNION ALL SELECT pessoa_id FROM monde.sb_aberto WHERE pessoa IS NULL
          UNION ALL SELECT pessoa_id FROM monde.sb_contas_receber WHERE pessoa IS NULL) x
   WHERE x.pessoa_id IS NOT NULL;

  -- centros: alvo sem nome no cache; nome sem correspondente em centro_custo.nome_monde
  SELECT count(DISTINCT cr.alvo_id) FILTER (WHERE n.id IS NULL),
         count(DISTINCT cr.alvo_id) FILTER (WHERE n.id IS NOT NULL AND cc.id IS NULL)
    INTO v_cen_sem, v_cen_des
    FROM (SELECT DISTINCT conta_id FROM monde.sb_movimentacao WHERE conta_id IS NOT NULL) x
    JOIN monde.conta_rateio cr ON cr.conta_id = x.conta_id AND cr.tipo = 'centro_custo'
    LEFT JOIN monde.sb_nome n ON n.tipo = 'centro_custo' AND n.id = cr.alvo_id
    LEFT JOIN financeiro.centro_custo cc ON cc.nome_monde = btrim(n.nome);

  SELECT count(*) INTO v_cr_sem FROM monde.sb_contas_receber WHERE valor_final IS NULL;

  -- categoria citada pela conta e ausente de monde.categoria (a linha fica, com nome NULL e sinal −)
  SELECT count(DISTINCT cc.categoria_id) INTO v_cat_fora
    FROM monde.conta_categoria cc
   WHERE NOT EXISTS (SELECT 1 FROM monde.categoria k WHERE k.id = cc.categoria_id);
  -- Em aberto sem valor_final (linha visível na sombra com valor NULL, fora do fato)
  SELECT count(*) INTO v_ab_sem_valor FROM monde.sb_aberto WHERE valor IS NULL;
  -- contas abertas ainda sem detalhe lido (sem categorias: caem na linha única sem categoria) — índice parcial
  SELECT count(*) INTO v_ab_sem_det
    FROM monde.conta c
   WHERE c.detalhe_lido_em IS NULL AND c.excluida_em IS NULL AND c.liquidacao IS NULL AND NOT c.cancelada;

  v_av := jsonb_build_object(
    'linhas_provisorias',             v_prov,
    'categorias_sem_dim',             v_sem_cat,
    'contas_bancarias_sem_dim',       v_sem_cb,
    'contas_bancarias_sem_nome',      v_cb_s_nome,
    'linhas_sem_conta_bancaria',      v_s_conta,
    'pessoas_sem_nome',               v_pes_sem,
    'centros_sem_nome',               v_cen_sem,
    'centros_desconhecidos',          v_cen_des,
    'contas_receber_sem_valor_final', v_cr_sem,
    'categorias_fora_do_espelho',     v_cat_fora,
    'aberto_sem_valor_final',         v_ab_sem_valor,
    'abertas_sem_detalhe',            v_ab_sem_det,
    'cr_foto_sem_detalhe',            v_cr_sem_det,
    'foto_cr_gravada',                v_foto
  );

  v_cont := jsonb_build_object(
    'data_base',              to_char(v_hoje, 'YYYY-MM-DD'),
    'movimentacao',           (SELECT count(*) FROM monde.sb_movimentacao),
    'movimentacao_numeros',   (SELECT count(DISTINCT numero) FROM monde.sb_movimentacao),
    'aberto',                 (SELECT count(*) FROM monde.sb_aberto),
    'contas_receber',         (SELECT count(*) FROM monde.sb_contas_receber),
    'rateio',                 (SELECT count(*) FROM monde.sb_centro_custo_rateio),
    'rateio_numeros',         (SELECT count(DISTINCT numero) FROM monde.sb_centro_custo_rateio),
    'fato_realizado',         (SELECT count(*) FROM monde.sb_fato_fluxo WHERE tipo = 'realizado'),
    'fato_previsto',          (SELECT count(*) FROM monde.sb_fato_fluxo WHERE tipo = 'previsto'),
    'fato_pos_corte',         (SELECT count(*) FROM monde.sb_fato_fluxo WHERE pos_corte),
    'fato_sem_categoria_id',  (SELECT count(*) FROM monde.sb_fato_fluxo WHERE categoria_id IS NULL),
    'fato_sem_conta_bancaria_id', (SELECT count(*) FROM monde.sb_fato_fluxo WHERE conta_bancaria_id IS NULL),
    'fotos_cr_dias',          (SELECT count(*) FROM monde.sb_cr_foto_dia),
    'nomes',                  COALESCE((SELECT jsonb_object_agg(tipo, n) FROM (SELECT tipo, count(*) AS n FROM monde.sb_nome GROUP BY tipo) z), '{}'::jsonb)
  );

  v_passos := v_passos || jsonb_build_object('G_avisos', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();
  v_ms := (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer;

  INSERT INTO monde.sb_regeneracao (iniciada_em, concluida_em, ms, contagens, avisos, passos)
  VALUES (v_t0, clock_timestamp(), v_ms, v_cont, v_av, v_passos);

  RETURN jsonb_build_object('situacao', 'ok', 'ms', v_ms, 'passos', v_passos, 'contagens', v_cont, 'avisos', v_av);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_regenerar() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_regenerar() TO service_role;
COMMENT ON FUNCTION public.monde_sb_regenerar() IS
  'v6.6.3: reconstroi a sombra (sb_movimentacao, sb_aberto, sb_contas_receber, sb_centro_custo_rateio, sb_fato_fluxo) a partir do espelho de contas, grava a foto diaria de CR (1x/dia SP) e o log. Lock 4017090 proprio (ocupado = pulado). NAO escreve em raw/financeiro/analytics nem nas dimensoes. service_role-only.';

-- 3.3 Conferência fato × sombra (SÓ LEITURA). p_base: fluxo | centro | contas-receber.
CREATE OR REPLACE FUNCTION public.monde_sb_conferir(p_base text)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE   -- NÃO é STABLE: toma lock consultivo (abaixo) e cada comando precisa de snapshot tirado DEPOIS dele
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_hoje     date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_mes_atual date;
  v_ini      date;
  v_fim      date;     -- exclusivo (fluxo/centro); inclusivo em contas-receber
  v_cap      constant integer := 2000;
  v_sombra_em timestamptz;
  v_g1       jsonb;
  v_g2       jsonb;
  v_prev     jsonb;
  v_n        integer;
  v_div      integer;
  v_lista    jsonb;
  v_agr      jsonb;
  v_cont     jsonb;
  v_lt       text;
BEGIN
  IF p_base IS NULL OR NOT (p_base = ANY (ARRAY['fluxo', 'centro', 'contas-receber']::text[])) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base conferivel (fluxo, centro, contas-receber)', p_base
      USING ERRCODE = '22023';
  END IF;
  -- Lock consultivo COMPARTILHADO do mesmo número da regeneração (4017090): enquanto a conferência lê, nenhuma
  -- regeneração começa (a dela usa pg_try_… exclusivo ⇒ sai 'pulado'); se uma estiver em curso, esperamos o commit.
  -- Sem isso, o TRUNCATE (não MVCC-safe) deixaria um leitor de snapshot anterior ver a sombra VAZIA no meio da leitura.
  -- Teto de 30 s na espera (regeneração dura ~1–2 min): estourou ⇒ 55P03 (lock_not_available) e o chamador tenta de novo.
  v_lt := current_setting('lock_timeout');
  PERFORM set_config('lock_timeout', '30s', true);
  PERFORM pg_advisory_xact_lock_shared(4017090);
  PERFORM set_config('lock_timeout', v_lt, true);
  v_mes_atual := date_trunc('month', v_hoje)::date;
  SELECT max(r.concluida_em) INTO v_sombra_em FROM monde.sb_regeneracao r;
  -- As derivadas são UNLOGGED: depois de um crash voltam vazias com o log ainda cheio ⇒ sem sombra, não "tudo só upload".
  IF v_sombra_em IS NULL OR NOT EXISTS (SELECT 1 FROM monde.sb_fato_fluxo) THEN
    RETURN jsonb_build_object('situacao', 'sem_sombra');
  END IF;

  -- ── fluxo: realizado dos meses FECHADOS, upload × sombra ────────────────────────────────────────
  IF p_base = 'fluxo' THEN
    -- Início = a DATA exata do 1º movimento do upload (não o 1º dia do mês dele): um upload que comece no meio de um mês
    -- não acusa falsa divergência pelos dias que ele não cobre; os dois lados são cortados na mesma data.
    SELECT min(u.data_movimentacao) INTO v_ini FROM raw.lancamentos_movimentacao u;
    v_fim := v_mes_atual;   -- exclusivo: o mês corrente não é fechado
    IF v_ini IS NULL THEN
      RETURN jsonb_build_object('situacao', 'sem_upload');
    END IF;
    IF v_ini >= v_fim THEN
      RETURN jsonb_build_object('situacao', 'sem_janela', 'janela', jsonb_build_object('inicio', v_ini, 'fim', NULL));
    END IF;

    WITH up AS MATERIALIZED (
      SELECT COALESCE(btrim(f.numero), '') AS numero, to_char(f.data_competencia, 'YYYY-MM') AS mes,
             COALESCE(f.categoria_id, -1) AS cat, COALESCE(f.conta_bancaria_id, -1) AS cb, f.valor
        FROM financeiro.fato_fluxo f
       WHERE f.tipo = 'realizado' AND f.data_competencia >= v_ini AND f.data_competencia < v_fim
    ), sb AS MATERIALIZED (
      SELECT COALESCE(btrim(f.numero), '') AS numero, to_char(f.data_competencia, 'YYYY-MM') AS mes,
             COALESCE(f.categoria_id, -1) AS cat, COALESCE(f.conta_bancaria_id, -1) AS cb, f.valor,
             COALESCE(m.provisoria, false) AS prov
        FROM monde.sb_fato_fluxo f
        LEFT JOIN monde.sb_movimentacao m ON f.origem = 'movimentacao' AND m.id = f.origem_id
       WHERE f.tipo = 'realizado' AND f.data_competencia >= v_ini AND f.data_competencia < v_fim
    ), g1 AS (
      SELECT a.v AS vu, b.v AS vs
        FROM (SELECT mes, cat, sum(valor) AS v FROM up GROUP BY mes, cat) a
        FULL JOIN (SELECT mes, cat, sum(valor) AS v FROM sb GROUP BY mes, cat) b ON a.mes = b.mes AND a.cat = b.cat
    ), g2 AS (
      SELECT a.v AS vu, b.v AS vs
        FROM (SELECT mes, cat, cb, sum(valor) AS v FROM up GROUP BY mes, cat, cb) a
        FULL JOIN (SELECT mes, cat, cb, sum(valor) AS v FROM sb GROUP BY mes, cat, cb) b
          ON a.mes = b.mes AND a.cat = b.cat AND a.cb = b.cb
    ), nu AS (
      SELECT numero, mes, sum(valor) AS v FROM up GROUP BY numero, mes
    ), ns AS (
      SELECT numero, mes, sum(valor) AS v, bool_or(prov) AS prov FROM sb GROUP BY numero, mes
    ), c AS (
      SELECT COALESCE(a.numero, b.numero) AS numero, COALESCE(a.mes, b.mes) AS mes, a.v AS vu, b.v AS vs,
             COALESCE(b.prov, false) AS prov
        FROM nu a FULL JOIN ns b ON a.numero = b.numero AND a.mes = b.mes
    ), dv AS (
      SELECT c.*, row_number() OVER (ORDER BY abs(COALESCE(c.vs, 0) - COALESCE(c.vu, 0)) DESC, c.numero, c.mes) AS rn
        FROM c
       WHERE abs(COALESCE(c.vs, 0) - COALESCE(c.vu, 0)) > 0.005
    )
    SELECT
      (SELECT jsonb_build_object(
                'celulas', count(*),
                'iguais', count(*) FILTER (WHERE abs(COALESCE(vs, 0) - COALESCE(vu, 0)) <= 0.005),
                'divergentes', count(*) FILTER (WHERE abs(COALESCE(vs, 0) - COALESCE(vu, 0)) > 0.005),
                'so_upload', count(*) FILTER (WHERE vs IS NULL AND abs(COALESCE(vu, 0)) > 0.005),
                'so_sombra', count(*) FILTER (WHERE vu IS NULL AND abs(COALESCE(vs, 0)) > 0.005),
                'soma_abs_dif', round(COALESCE(sum(abs(COALESCE(vs, 0) - COALESCE(vu, 0))), 0), 2),
                'total_upload', round(COALESCE(sum(vu), 0), 2), 'total_sombra', round(COALESCE(sum(vs), 0), 2))
         FROM g1),
      (SELECT jsonb_build_object(
                'celulas', count(*),
                'iguais', count(*) FILTER (WHERE abs(COALESCE(vs, 0) - COALESCE(vu, 0)) <= 0.005),
                'divergentes', count(*) FILTER (WHERE abs(COALESCE(vs, 0) - COALESCE(vu, 0)) > 0.005),
                'so_upload', count(*) FILTER (WHERE vs IS NULL AND abs(COALESCE(vu, 0)) > 0.005),
                'so_sombra', count(*) FILTER (WHERE vu IS NULL AND abs(COALESCE(vs, 0)) > 0.005),
                'soma_abs_dif', round(COALESCE(sum(abs(COALESCE(vs, 0) - COALESCE(vu, 0))), 0), 2),
                'total_upload', round(COALESCE(sum(vu), 0), 2), 'total_sombra', round(COALESCE(sum(vs), 0), 2))
         FROM g2),
      (SELECT count(*) FROM c),
      (SELECT count(*) FROM dv),
      (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'chave', d.numero || '|' || d.mes, 'grao', 'numero_mes', 'numero', NULLIF(d.numero, ''), 'mes', d.mes,
                'valor_upload', round(COALESCE(d.vu, 0), 2), 'valor_sombra', round(COALESCE(d.vs, 0), 2),
                'diferenca', round(COALESCE(d.vs, 0) - COALESCE(d.vu, 0), 2),
                'lista_nominal', (ln.numero IS NOT NULL), 'provisoria', d.prov) ORDER BY d.rn), '[]'::jsonb)
         FROM dv d
         LEFT JOIN monde.sb_lista_nominal ln ON ln.base = 'lancamentos-movimentacao' AND ln.numero = d.numero
        WHERE d.rn <= v_cap)
      INTO v_g1, v_g2, v_n, v_div, v_lista;
    -- (v_n = números × mês comparados; v_div = divergentes do grão número × mês; v_lista = a lista, até v_cap)
    -- Diagnóstico: o previsto dos dois lados, sem critério (o upload congela na hora da carga).
    SELECT jsonb_build_object(
             'upload_n', (SELECT count(*) FROM financeiro.fato_fluxo WHERE tipo = 'previsto'),
             'upload_total', round((SELECT COALESCE(sum(valor), 0) FROM financeiro.fato_fluxo WHERE tipo = 'previsto'), 2),
             'sombra_n', (SELECT count(*) FROM monde.sb_fato_fluxo WHERE tipo = 'previsto'),
             'sombra_total', round((SELECT COALESCE(sum(valor), 0) FROM monde.sb_fato_fluxo WHERE tipo = 'previsto'), 2))
      INTO v_prev;

    RETURN jsonb_build_object(
      'situacao', 'ok', 'base', p_base, 'sombra_em', v_sombra_em,
      'janela', jsonb_build_object('inicio', v_ini, 'fim', (v_fim - 1)),
      'contagens', jsonb_build_object('mes_categoria', v_g1, 'mes_categoria_conta', v_g2,
                                      'numeros_mes_comparados', v_n, 'divergentes', v_div,
                                      'previsto_diagnostico', v_prev),
      'divergentes', v_lista,
      'truncado', v_div > v_cap);

  -- ── centro: rateio (numero × centro) e DRE por centro (centro × categoria × mês, realizado) ──────
  ELSIF p_base = 'centro' THEN
    SELECT date_trunc('month', min(u.movimentacao))::date, date_trunc('month', max(u.movimentacao))::date
      INTO v_ini, v_fim
      FROM raw.lancamentos_centro_custo u;
    IF v_ini IS NULL THEN
      RETURN jsonb_build_object('situacao', 'sem_upload');
    END IF;
    -- meses fechados dentro de [min, max] do arquivo de centro: fim EXCLUSIVO = o menor entre (mês do max + 1) e o mês corrente
    v_fim := LEAST((v_fim + interval '1 month')::date, v_mes_atual);
    IF v_ini >= v_fim THEN
      RETURN jsonb_build_object('situacao', 'sem_janela', 'janela', jsonb_build_object('inicio', v_ini, 'fim', NULL));
    END IF;

    WITH ru AS MATERIALIZED (
      SELECT btrim(r.numero) AS numero, r.centro, sum(r.peso) AS peso
        FROM financeiro.centro_custo_rateio r GROUP BY btrim(r.numero), r.centro
    ), rs AS MATERIALIZED (
      SELECT s.numero, s.centro, s.peso
        FROM monde.sb_centro_custo_rateio s
       WHERE s.numero IN (SELECT numero FROM ru)
    ), rc AS (
      SELECT COALESCE(a.numero, b.numero) AS numero, COALESCE(a.centro, b.centro) AS centro, a.peso AS pu, b.peso AS ps
        FROM ru a FULL JOIN rs b ON a.numero = b.numero AND a.centro = b.centro
    ), rdv AS (
      SELECT rc.*, abs(COALESCE(rc.ps, 0) - COALESCE(rc.pu, 0)) AS d
        FROM rc WHERE abs(COALESCE(rc.ps, 0) - COALESCE(rc.pu, 0)) > 0.000000001
    ), du AS MATERIALIZED (
      SELECT r.centro, COALESCE(f.categoria_id, -1) AS cat, to_char(f.data_competencia, 'YYYY-MM') AS mes,
             sum(f.valor * r.peso) AS v
        FROM financeiro.fato_fluxo f
        JOIN ru r ON r.numero = btrim(f.numero)
       WHERE f.tipo = 'realizado' AND f.data_competencia >= v_ini AND f.data_competencia < v_fim
       GROUP BY r.centro, COALESCE(f.categoria_id, -1), to_char(f.data_competencia, 'YYYY-MM')
    ), ds AS MATERIALIZED (
      SELECT r.centro, COALESCE(f.categoria_id, -1) AS cat, to_char(f.data_competencia, 'YYYY-MM') AS mes,
             sum(f.valor * r.peso) AS v
        FROM monde.sb_fato_fluxo f
        JOIN monde.sb_centro_custo_rateio r ON r.numero = btrim(f.numero)
       WHERE f.tipo = 'realizado' AND f.data_competencia >= v_ini AND f.data_competencia < v_fim
         AND r.numero IN (SELECT numero FROM ru)   -- só números que o arquivo de centro conhece (senão seria falsa divergência)
       GROUP BY r.centro, COALESCE(f.categoria_id, -1), to_char(f.data_competencia, 'YYYY-MM')
    ), dc AS (
      SELECT COALESCE(a.centro, b.centro) AS centro, COALESCE(a.cat, b.cat) AS cat, COALESCE(a.mes, b.mes) AS mes,
             a.v AS vu, b.v AS vs
        FROM du a FULL JOIN ds b ON a.centro = b.centro AND a.cat = b.cat AND a.mes = b.mes
    ), ddv AS (
      SELECT dc.*, abs(COALESCE(dc.vs, 0) - COALESCE(dc.vu, 0)) AS d
        FROM dc WHERE abs(COALESCE(dc.vs, 0) - COALESCE(dc.vu, 0)) > 0.005
    ), todos AS (
      -- DRE primeiro (R$), depois rateio (pesos): ordenação fechada por |diferença| desc e chave.
      SELECT 1 AS ord, 'dre'::text AS grao, 'dre|' || d.centro || '|' || d.cat || '|' || d.mes AS chave,
             NULL::text AS numero, d.mes AS mes, d.vu, d.vs, d.d
        FROM ddv d
      UNION ALL
      SELECT 2, 'rateio', 'rateio|' || r.numero || '|' || r.centro, r.numero, NULL::text, r.pu, r.ps, r.d
        FROM rdv r
    ), rk AS (
      SELECT t.*, row_number() OVER (ORDER BY t.ord, t.d DESC, t.chave) AS rn FROM todos t
    )
    SELECT
      (SELECT jsonb_build_object(
                'numeros_upload', (SELECT count(DISTINCT numero) FROM ru),
                'pares_upload', (SELECT count(*) FROM ru), 'pares_sombra', (SELECT count(*) FROM rs),
                'iguais', count(*) FILTER (WHERE abs(COALESCE(ps, 0) - COALESCE(pu, 0)) <= 0.000000001),
                'divergentes', count(*) FILTER (WHERE abs(COALESCE(ps, 0) - COALESCE(pu, 0)) > 0.000000001),
                'so_upload', count(*) FILTER (WHERE ps IS NULL AND abs(COALESCE(pu, 0)) > 0.000000001),
                'so_sombra', count(*) FILTER (WHERE pu IS NULL AND abs(COALESCE(ps, 0)) > 0.000000001))
         FROM rc),
      (SELECT jsonb_build_object(
                'celulas', count(*),
                'iguais', count(*) FILTER (WHERE abs(COALESCE(vs, 0) - COALESCE(vu, 0)) <= 0.005),
                'divergentes', count(*) FILTER (WHERE abs(COALESCE(vs, 0) - COALESCE(vu, 0)) > 0.005),
                'so_upload', count(*) FILTER (WHERE vs IS NULL AND abs(COALESCE(vu, 0)) > 0.005),
                'so_sombra', count(*) FILTER (WHERE vu IS NULL AND abs(COALESCE(vs, 0)) > 0.005),
                'soma_abs_dif', round(COALESCE(sum(abs(COALESCE(vs, 0) - COALESCE(vu, 0))), 0), 2),
                'total_upload', round(COALESCE(sum(vu), 0), 2), 'total_sombra', round(COALESCE(sum(vs), 0), 2))
         FROM dc),
      (SELECT count(*) FROM rk),
      (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'chave', k.chave, 'grao', k.grao, 'numero', k.numero, 'mes', k.mes,
                'valor_upload', round(COALESCE(k.vu, 0), CASE k.grao WHEN 'dre' THEN 2 ELSE 9 END),
                'valor_sombra', round(COALESCE(k.vs, 0), CASE k.grao WHEN 'dre' THEN 2 ELSE 9 END),
                'diferenca', round(COALESCE(k.vs, 0) - COALESCE(k.vu, 0), CASE k.grao WHEN 'dre' THEN 2 ELSE 9 END),
                'lista_nominal', (ln.numero IS NOT NULL),
                'provisoria', COALESCE(pv.prov, false)) ORDER BY k.rn), '[]'::jsonb)
         FROM rk k
         LEFT JOIN monde.sb_lista_nominal ln ON ln.base = 'lancamentos-movimentacao' AND ln.numero = k.numero
         LEFT JOIN (SELECT m.numero, bool_or(m.provisoria) AS prov FROM monde.sb_movimentacao m GROUP BY m.numero) pv
                ON pv.numero = k.numero
        WHERE k.rn <= v_cap)
      INTO v_g1, v_g2, v_n, v_lista;

    RETURN jsonb_build_object(
      'situacao', 'ok', 'base', p_base, 'sombra_em', v_sombra_em,
      'janela', jsonb_build_object('inicio', v_ini, 'fim', (v_fim - 1)),
      'contagens', jsonb_build_object('rateio', v_g1, 'dre_centro_categoria_mes', v_g2, 'divergentes', v_n),
      'divergentes', v_lista,
      'truncado', v_n > v_cap);

  -- ── contas-receber: título a título (por número) + agregados da posição ──────────────────────────
  ELSE
    SELECT min(u.vencimento), max(u.vencimento) INTO v_ini, v_fim FROM raw.contas_receber u;   -- fim INCLUSIVO
    IF v_ini IS NULL THEN
      RETURN jsonb_build_object('situacao', 'sem_upload');
    END IF;

    WITH up AS MATERIALIZED (
      SELECT btrim(u.numero) AS k, sum(u.valor_final) AS valor, min(u.vencimento) AS venc,
             CASE WHEN bool_or(u.liquidacao IS NULL) THEN NULL ELSE max(u.liquidacao) END AS liq,
             min(u.conferido) AS conf
        FROM raw.contas_receber u
       WHERE u.numero IS NOT NULL AND btrim(u.numero) <> ''
       GROUP BY btrim(u.numero)
    ), sb AS MATERIALIZED (
      SELECT s.numero AS k, sum(s.valor_final) AS valor, min(s.vencimento) AS venc,
             CASE WHEN bool_or(s.liquidacao IS NULL) THEN NULL ELSE max(s.liquidacao) END AS liq,
             min(s.conferido) AS conf
        FROM monde.sb_contas_receber s
       WHERE s.vencimento BETWEEN v_ini AND v_fim
       GROUP BY s.numero
    ), cmp AS (
      SELECT COALESCE(a.k, b.k) AS k, a.k IS NOT NULL AS no_up, b.k IS NOT NULL AS no_sb,
             a.valor AS vu, b.valor AS vs, a.venc AS venc_u, b.venc AS venc_s, a.liq AS liq_u, b.liq AS liq_s,
             a.conf AS conf_u, b.conf AS conf_s
        FROM up a FULL JOIN sb b ON a.k = b.k
    ), c2 AS (
      SELECT cmp.*,
             (cmp.no_up AND cmp.no_sb
              AND cmp.vu IS NOT DISTINCT FROM cmp.vs AND cmp.venc_u IS NOT DISTINCT FROM cmp.venc_s
              AND cmp.liq_u IS NOT DISTINCT FROM cmp.liq_s AND cmp.conf_u IS NOT DISTINCT FROM cmp.conf_s) AS igual
        FROM cmp
    ), dv AS (
      SELECT c2.*, row_number() OVER (ORDER BY abs(COALESCE(c2.vs, 0) - COALESCE(c2.vu, 0)) DESC, c2.k) AS rn
        FROM c2 WHERE NOT c2.igual
    )
    SELECT
      (SELECT jsonb_build_object(
                'titulos_upload', count(*) FILTER (WHERE no_up), 'titulos_sombra', count(*) FILTER (WHERE no_sb),
                'iguais', count(*) FILTER (WHERE igual), 'divergentes', count(*) FILTER (WHERE NOT igual),
                'so_upload', count(*) FILTER (WHERE no_up AND NOT no_sb), 'so_sombra', count(*) FILTER (WHERE no_sb AND NOT no_up))
         FROM c2),
      (SELECT count(*) FROM dv),
      (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                'chave', d.k, 'grao', 'titulo', 'numero', d.k,
                'valor_upload', d.vu, 'valor_sombra', d.vs,
                'diferenca', round(COALESCE(d.vs, 0) - COALESCE(d.vu, 0), 2),
                'campos', array_remove(ARRAY[
                    CASE WHEN NOT (d.no_up AND d.no_sb) THEN 'presenca' END,
                    CASE WHEN d.no_up AND d.no_sb AND d.vu IS DISTINCT FROM d.vs THEN 'valor_final' END,
                    CASE WHEN d.no_up AND d.no_sb AND d.venc_u IS DISTINCT FROM d.venc_s THEN 'vencimento' END,
                    CASE WHEN d.no_up AND d.no_sb AND d.liq_u IS DISTINCT FROM d.liq_s THEN 'liquidacao' END,
                    CASE WHEN d.no_up AND d.no_sb AND d.conf_u IS DISTINCT FROM d.conf_s THEN 'conferido' END
                  ]::text[], NULL),
                'vencimento_upload', d.venc_u, 'vencimento_sombra', d.venc_s,
                'liquidacao_upload', d.liq_u, 'liquidacao_sombra', d.liq_s,
                'conferido_upload', d.conf_u, 'conferido_sombra', d.conf_s,
                'lista_nominal', false, 'provisoria', false) ORDER BY d.rn), '[]'::jsonb)
         FROM dv d WHERE d.rn <= v_cap)
      INTO v_g1, v_n, v_lista;

    -- Agregados atuais (posição inteira dos dois lados, sem janela): em aberto, a vencer, inadimplente, vencido.
    SELECT jsonb_build_object(
             'upload', (SELECT jsonb_build_object(
                          'titulos', count(*),
                          'em_aberto_n', count(*) FILTER (WHERE liquidacao IS NULL),
                          'em_aberto_valor', COALESCE(sum(valor_final) FILTER (WHERE liquidacao IS NULL), 0),
                          'a_vencer_n', count(*) FILTER (WHERE liquidacao IS NULL AND vencimento > v_hoje),
                          'a_vencer_valor', COALESCE(sum(valor_final) FILTER (WHERE liquidacao IS NULL AND vencimento > v_hoje), 0),
                          'inadimplente_n', count(*) FILTER (WHERE liquidacao IS NULL AND conferido = 'Inadimplente'),
                          'inadimplente_valor', COALESCE(sum(valor_final) FILTER (WHERE liquidacao IS NULL AND conferido = 'Inadimplente'), 0),
                          'vencido_n', count(*) FILTER (WHERE liquidacao IS NULL AND vencimento < v_hoje),
                          'vencido_valor', COALESCE(sum(valor_final) FILTER (WHERE liquidacao IS NULL AND vencimento < v_hoje), 0))
                        FROM raw.contas_receber),
             'sombra', (SELECT jsonb_build_object(
                          'titulos', count(*),
                          'em_aberto_n', count(*) FILTER (WHERE liquidacao IS NULL),
                          'em_aberto_valor', COALESCE(sum(valor_final) FILTER (WHERE liquidacao IS NULL), 0),
                          'a_vencer_n', count(*) FILTER (WHERE liquidacao IS NULL AND vencimento > v_hoje),
                          'a_vencer_valor', COALESCE(sum(valor_final) FILTER (WHERE liquidacao IS NULL AND vencimento > v_hoje), 0),
                          'inadimplente_n', count(*) FILTER (WHERE liquidacao IS NULL AND conferido = 'Inadimplente'),
                          'inadimplente_valor', COALESCE(sum(valor_final) FILTER (WHERE liquidacao IS NULL AND conferido = 'Inadimplente'), 0),
                          'vencido_n', count(*) FILTER (WHERE liquidacao IS NULL AND vencimento < v_hoje),
                          'vencido_valor', COALESCE(sum(valor_final) FILTER (WHERE liquidacao IS NULL AND vencimento < v_hoje), 0))
                        FROM monde.sb_contas_receber))
      INTO v_agr;

    RETURN jsonb_build_object(
      'situacao', 'ok', 'base', p_base, 'sombra_em', v_sombra_em,
      'janela', jsonb_build_object('inicio', v_ini, 'fim', v_fim),
      'contagens', v_g1 || jsonb_build_object('agregados', v_agr),
      'divergentes', v_lista,
      'truncado', v_n > v_cap);
  END IF;
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_conferir(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_conferir(text) TO service_role;
COMMENT ON FUNCTION public.monde_sb_conferir(text) IS
  'v6.6.3: SO LEITURA. Compara o upload com a sombra: fluxo (realizado dos meses fechados, graos mes x categoria e mes x categoria x conta + divergentes por numero x mes), centro (rateio numero x centro e DRE centro x categoria x mes) e contas-receber (titulo a titulo + agregados). Ate 2000 divergentes por |diferenca| desc. Nunca devolve nome, descricao ou documento. service_role-only.';

-- 3.4 Grava a execução e as divergências (upsert por (base, chave); resolve as que não voltaram).
CREATE OR REPLACE FUNCTION public.monde_sb_conferencia_gravar(p_base text, p_resultado jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_agora  timestamptz := clock_timestamp();
  v_pos    bigint;
  v_divs   jsonb;
  v_id     bigint;
  v_ok     boolean;
  v_trunc  boolean;
  v_novas  integer := 0;
  v_vistas integer := 0;
  v_resol  integer := 0;
  v_n      integer;
BEGIN
  IF p_base IS NULL OR NOT (p_base = ANY (ARRAY['fluxo', 'centro', 'contas-receber']::text[])) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base conferivel (fluxo, centro, contas-receber)', p_base
      USING ERRCODE = '22023';
  END IF;
  IF p_resultado IS NULL OR jsonb_typeof(p_resultado) <> 'object' THEN
    RAISE EXCEPTION 'RESULTADO_INVALIDO: p_resultado deve ser um objeto json' USING ERRCODE = '22023';
  END IF;
  v_divs := COALESCE(p_resultado -> 'divergentes', '[]'::jsonb);
  IF jsonb_typeof(v_divs) <> 'array' THEN
    RAISE EXCEPTION 'RESULTADO_INVALIDO: "divergentes" deve ser um array json' USING ERRCODE = '22023';
  END IF;
  -- Gravações serializadas (lock próprio 4017091): a resolução "não veio nesta execução" só vale entre execuções em ordem.
  PERFORM pg_advisory_xact_lock(4017091);
  v_agora := clock_timestamp();

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x) <> 'object'
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'DIVERGENTE_INVALIDO: o item na posicao % nao e um objeto', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x -> 'chave') IS DISTINCT FROM 'string' OR btrim(t.x ->> 'chave') = ''
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'CHAVE_INVALIDA: item na posicao %, chave "chave" deve ser um texto nao vazio', v_pos USING ERRCODE = '22023';
  END IF;

  -- classe validada no CORPO (não por CHECK): valor novo é aditivo.
  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
   WHERE (t.x ->> 'classe') IS NULL
      OR NOT ((t.x ->> 'classe') = ANY (ARRAY['em_transito', 'real', 'provisoria', 'lista_nominal', 'nao_classificada']::text[]))
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'CLASSE_INVALIDA: item na posicao %, "classe" deve ser em_transito, real, provisoria, lista_nominal ou nao_classificada', v_pos
      USING ERRCODE = '22023';
  END IF;

  v_ok := COALESCE(p_resultado ->> 'situacao', 'ok') = 'ok';
  v_trunc := COALESCE((p_resultado ->> 'truncado')::boolean, false);

  INSERT INTO monde.sb_conferencia (executada_em, base, janela_inicio, janela_fim, situacao, contagens, divergentes_n, truncado, amostra)
  VALUES (
    v_agora, p_base,
    NULLIF(p_resultado -> 'janela' ->> 'inicio', '')::date,
    NULLIF(p_resultado -> 'janela' ->> 'fim', '')::date,
    COALESCE(p_resultado ->> 'situacao', 'ok'),
    COALESCE(p_resultado -> 'contagens', '{}'::jsonb),
    jsonb_array_length(v_divs),
    v_trunc,
    -- só campos sem texto livre: nunca nome/descrição/documento
    (SELECT COALESCE(jsonb_agg(jsonb_build_object(
              'chave', t.x ->> 'chave', 'numero', t.x ->> 'numero', 'mes', t.x ->> 'mes', 'grao', t.x ->> 'grao',
              'valor_upload', t.x -> 'valor_upload', 'valor_sombra', t.x -> 'valor_sombra', 'classe', t.x ->> 'classe')
            ORDER BY t.pos), '[]'::jsonb)
       FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
      WHERE t.pos <= 50)
  )
  RETURNING id INTO v_id;

  -- Execução parcial (sem_sombra/sem_upload/sem_janela) não mexe nas divergências.
  IF v_ok THEN
    -- Mesma chave repetida no lote: vale a ÚLTIMA (senão o ON CONFLICT atingiria a mesma linha 2x).
    WITH itens AS (
      SELECT DISTINCT ON (t.x ->> 'chave')
             t.x ->> 'chave' AS chave, t.x ->> 'grao' AS grao, t.x ->> 'numero' AS numero, t.x ->> 'mes' AS mes,
             t.x ->> 'classe' AS classe,
             COALESCE((t.x ->> 'lista_nominal')::boolean, false) AS lista_nominal,
             COALESCE((t.x ->> 'provisoria')::boolean, false) AS provisoria,
             (t.x ->> 'valor_upload')::numeric AS valor_upload,
             (t.x ->> 'valor_sombra')::numeric AS valor_sombra,
             (t.x ->> 'diferenca')::numeric AS diferenca
        FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
       ORDER BY t.x ->> 'chave', t.pos DESC
    ), up AS (
      INSERT INTO monde.sb_divergencia AS d (
        base, chave, grao, numero, mes, classe, lista_nominal, provisoria, valor_upload, valor_sombra, diferenca,
        primeira_em, ultima_em, execucoes, resolvida_em
      )
      SELECT p_base, i.chave, i.grao, i.numero, i.mes, i.classe, i.lista_nominal, i.provisoria,
             i.valor_upload, i.valor_sombra, i.diferenca, v_agora, v_agora, 1, NULL
        FROM itens i
      ON CONFLICT (base, chave) DO UPDATE
        SET grao = EXCLUDED.grao, numero = EXCLUDED.numero, mes = EXCLUDED.mes, classe = EXCLUDED.classe,
            lista_nominal = EXCLUDED.lista_nominal, provisoria = EXCLUDED.provisoria,
            valor_upload = EXCLUDED.valor_upload, valor_sombra = EXCLUDED.valor_sombra, diferenca = EXCLUDED.diferenca,
            ultima_em = EXCLUDED.ultima_em, execucoes = d.execucoes + 1, resolvida_em = NULL
            -- primeira_em fica como estava
      RETURNING (xmax = 0) AS nova
    )
    SELECT count(*) FILTER (WHERE up.nova), count(*) INTO v_novas, v_vistas FROM up;

    -- Resolve as chaves da base que NÃO vieram nesta execução — só se a lista veio completa (sem truncar).
    IF NOT v_trunc THEN
      UPDATE monde.sb_divergencia d
         SET resolvida_em = v_agora
       WHERE d.base = p_base AND d.resolvida_em IS NULL AND d.ultima_em < v_agora;
      GET DIAGNOSTICS v_resol = ROW_COUNT;
    END IF;
  END IF;

  SELECT count(*) INTO v_n FROM monde.sb_divergencia WHERE base = p_base AND resolvida_em IS NULL;

  RETURN jsonb_build_object('conferencia_id', v_id, 'base', p_base, 'divergentes_na_execucao', v_vistas,
                            'novas', v_novas, 'resolvidas', v_resol, 'abertas', v_n,
                            'resolucao_aplicada', (v_ok AND NOT v_trunc));
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_conferencia_gravar(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_conferencia_gravar(text, jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_sb_conferencia_gravar(text, jsonb) IS
  'v6.6.3: grava a execucao em sb_conferencia e faz upsert de cada divergente em sb_divergencia (primeira_em preservada, execucoes + 1; classe validada no corpo). Marca resolvida_em nas chaves da base que nao vieram — exceto se a execucao veio truncada ou nao-ok. Idempotente por INSERT ... ON CONFLICT. service_role-only.';
