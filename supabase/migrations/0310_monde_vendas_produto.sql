-- ---------------------------------------------------------------------------
-- 0310 — feat(v6.6.0/M2): Fonte API, etapa 1 — base de VENDAS lida do relatório sales_by_products
--        da API oficial do Monde, em PARALELO ao upload "Vendas por produto" (schema `monde`)
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ — só objetos NOVOS, todos no schema `monde` (criado na 0178) ou `public.monde_vp_*`:
--       1. CINCO tabelas: `monde.vendas_produto_linha` (uma linha por PRODUTO da venda, chave natural =
--          `data[].id` do relatório), `monde.vendas_produto_pendencia` (dias a reler), `monde.vendas_produto_leitura`
--          (log de cada substituição), `monde.vendas_produto_alteracao` (venda vista pelo `updated_since`) e
--          `monde.vendas_produto_conferencia` (uma linha por execução da conferência diária).
--       2. UMA view: `monde.vendas_produto_para_fato`, com o MESMO predicado de `analytics.vendas_excel_para_fato`
--          (0291): `setor_macro IS NOT NULL AND setor_macro IS DISTINCT FROM 'Welcome'`.
--       3. SETE RPCs `SECURITY DEFINER` service_role-only: `monde_vp_registrar_alteracoes`, `monde_vp_marcar_dias`,
--          `monde_vp_pendencias`, `monde_vp_substituir_intervalo`, `monde_vp_conferir`, `monde_vp_status`,
--          `monde_vp_cron_definir`.
--       4. DOIS crons criados INATIVOS: `monde-vendas-produto` (a cada 15 min, minutos 7/22/37/52, defasado do
--          incremental do espelho que roda em 0/15/30/45) e `monde-vendas-conferencia` (diário, 16:30 UTC =
--          13:30 de Brasília, depois da RPA das 11h).
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: nenhuma tabela, coluna, view, função ou dado
--     pré-existente é lido-e-alterado. Nada escreve em `raw.*`, `analytics.fato_venda*` ou `dim_*`. O único
--     contato com o upload é de LEITURA, pela VIEW `analytics.vendas_excel_para_fato` (em `monde_vp_conferir`) e por
--     `ingestao.carga` (para achar a hora da exportação).
--   • BASE PARALELA, SEM FK: nenhuma tabela nova tem chave estrangeira para tabela do upload. A promoção do upload
--     faz `TRUNCATE ... CASCADE` + `RESTART IDENTITY` (0278) — uma FK da base nova para o fato seria varrida
--     junto. O schema `monde` nunca é alcançado por aquele TRUNCATE (mesma garantia da 0178).
--   • NÃO LÊ O CRU DO UPLOAD: `monde_vp_conferir` lê a VIEW, nunca a tabela crua — há sonda
--     (`sonda-leitores-vendas-excel.test.ts`) que barra leitor novo do cru. Os corpos abaixo não citam o nome da
--     tabela crua nem em comentário (a sonda lê `pg_proc.prosrc` inteiro).
--   • UNIDADE DE RELEITURA = o DIA (não o mês). Medido em 03/12/2026: 166 vendas alteradas em 1 dia tocaram 19
--     meses e 79 dias distintos; reler por mês custaria ~475 exportações/dia (cada página do relatório é UMA
--     exportação no Histórico do Monde), por faixa de dias contíguos ~80–90. `monde.vendas_produto_pendencia` guarda
--     DIAS; `monde_vp_pendencias` devolve FAIXAS de dias contíguos, cada uma dentro de um único mês civil. A releitura
--     mensal completa (rede de segurança, briefing §1) continua: no 1º tick de cada mês o código marca TODOS os dias
--     da cobertura (desde 2023-01-01) com motivo `mensal` — ~900 páginas/exportações por mês (ciência do Yan, briefing §6).
--   • TRAVA PRÓPRIA: `monde_vp_substituir_intervalo` toma `pg_advisory_xact_lock(hashtextextended('monde.vendas_produto', 0))`
--     — não a 4017001 do pipeline de carga (outro domínio; compartilhar serializaria duas coisas que não se tocam).
--   • RPCs DE MÁQUINA: nenhuma chama `app.exigir_acesso` — não há sessão de usuário (quem chama é a rota
--     `/api/monde/ingest`, com service_role); a proteção é o GRANT (REVOKE de PUBLIC/anon/authenticated, EXECUTE só a
--     service_role), a mesma classe de `monde_ingest_*` (0178) e `monde_cabecalho_*` (0290). Todas com
--     `SET search_path = ''` e nomes qualificados.
--   • CRONS NASCEM INATIVOS (molde 0280): esta migration é aplicada ANTES do deploy da v6.6.0, e a rota
--     `/api/monde/ingest` da versão anterior trata modo desconhecido como `incremental` — um cron ativo agora faria
--     o incremental do espelho rodar a cada 15 min a mais, com o job VERDE em `cron.job_run_details` sem ter feito o
--     que devia. A ativação é um passo PÓS-DEPLOY, por RPC: `SELECT public.monde_vp_cron_definir(true)` (relê
--     `cron.job.active` e falha alto se o estado não bateu). Mudou `cron.job`: regenerar o baseline de schema
--     (`npm run db:baseline`) no mesmo commit.
--   • CONTROLE em `monde.ingest_control` (0178), via `monde_ingest_control_get/set` (sem tabela nova): `vp_cobertura_inicio`
--     (date `AAAA-MM-DD`: menor dia que a base cobre — nada antes dele é marcado nem conferido), `vp_updated_since`
--     (data-hora de Brasília `AAAA-MM-DDTHH:MM:SS`, checkpoint da descoberta), `vp_releitura_mensal` (`AAAA-MM`).
--     Sem `vp_cobertura_inicio`, `monde_vp_registrar_alteracoes` registra a alteração e NÃO marca dia algum, e
--     `monde_vp_conferir` devolve `{sem_cobertura: true}` — fail-closed: antes da carga inicial nada é marcado ao
--     acaso nem conferido contra uma base vazia.
--   • PRIVACIDADE: `raw` guarda o payload do relatório SEM os dados de contato do pagante (e-mail, telefone, CPF) —
--     quem monta o payload (TS) filtra por allowlist; o banco só valida que `raw` é um objeto. As mensagens de erro
--     das RPCs citam posição, nome de campo ou contagem, NUNCA o conteúdo da linha (um 23502/23514 cru vazaria a
--     linha inteira no DETAIL — skill banco-e-rpc).
--   • DEPENDÊNCIA DE UM PATCH DESTRUTIVO (aplicação HUMANA, TTY): `supabase/patches/0311_ingestao_processos_vendas_produto.sql`
--     alarga os dois CHECKs fechados do vigia (`ingestao_execucao_processo_valido`, `ingestao_expectativa_alvo_valido`)
--     e a RPC `ingestao_execucao_abrir` para aceitar os processos `monde-vendas-produto` e `monde-vendas-conferencia`.
--     Esta migration NÃO depende dele: sem o patch o código roda inteiro e só não registra execução no vigia
--     (`abrirExecucao` nunca lança).
--   • NÚMEROS DESTA SONDA (03/12/2026, 1 página lida de 01/10/2026): 40 linhas, 40 ids únicos, 29 vendas; 4 vendas
--     divergiram do upload (exportado em 01/12 09:41 BRT) e as 4 haviam sido alteradas no Monde DEPOIS da exportação —
--     é a regra "em trânsito" de `monde_vp_conferir`.
--   • DOWN (manual, destrutivo — comentário `--`, não bloco; só tabelas/RPCs NOVAS, sem dado a restaurar além do que a
--     API devolve de novo):
--       SELECT cron.unschedule('monde-vendas-produto');
--       SELECT cron.unschedule('monde-vendas-conferencia');
--       DROP FUNCTION public.monde_vp_cron_definir(boolean);
--       DROP FUNCTION public.monde_vp_status();
--       DROP FUNCTION public.monde_vp_conferir(integer, integer);
--       DROP FUNCTION public.monde_vp_substituir_intervalo(date, date, jsonb, timestamptz);
--       DROP FUNCTION public.monde_vp_pendencias(integer);
--       DROP FUNCTION public.monde_vp_marcar_dias(date, date, text);
--       DROP FUNCTION public.monde_vp_registrar_alteracoes(jsonb, timestamptz);
--       DROP VIEW monde.vendas_produto_para_fato;
--       DROP TABLE monde.vendas_produto_conferencia;
--       DROP TABLE monde.vendas_produto_alteracao;
--       DROP TABLE monde.vendas_produto_leitura;
--       DROP TABLE monde.vendas_produto_pendencia;
--       DROP TABLE monde.vendas_produto_linha;
-- ---------------------------------------------------------------------------

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 1. Tabelas
-- ═════════════════════════════════════════════════════════════════════════════════════

-- Uma linha por PRODUTO vendido (grão do relatório sales_by_products). PK = `data[].id` do relatório (id do
-- produto NA venda; igual ao id do produto em /sales/{id}, provado na sonda de 03/12/2026).
CREATE TABLE IF NOT EXISTS monde.vendas_produto_linha (
  produto_venda_id             uuid          PRIMARY KEY,
  venda_id                     uuid          NOT NULL,
  venda_numero                 integer       NOT NULL,
  data_venda                   date          NOT NULL,
  data_inicio                  date,
  -- Mesma semântica do upload: situação da VENDA (sale.status opened -> Aberta, closed -> Fechada).
  situacao                     text,
  pagante                      text,
  vendedor                     text,
  intermediario                text,
  setor                        text,
  setor_macro                  text,
  setor_micro                  text,
  passageiros                  text,
  produto                      text,
  fornecedor                   text,
  documento                    text,
  operacao_propria             text,
  moeda                        text,
  empresa                      text,
  valor_total                  numeric(14,2) NOT NULL,
  receitas                     numeric(14,2) NOT NULL,
  total_produtos_moeda_origem  numeric(14,2),
  reembolso_cliente            numeric(14,2),
  raw                          jsonb         NOT NULL,
  lido_em                      timestamptz   NOT NULL DEFAULT now(),

  CONSTRAINT vendas_produto_linha_situacao_check CHECK (situacao IS NULL OR situacao IN ('Aberta', 'Fechada'))
);
CREATE INDEX IF NOT EXISTS idx_vendas_produto_linha_data_venda   ON monde.vendas_produto_linha (data_venda);
CREATE INDEX IF NOT EXISTS idx_vendas_produto_linha_venda_id     ON monde.vendas_produto_linha (venda_id);
CREATE INDEX IF NOT EXISTS idx_vendas_produto_linha_venda_numero ON monde.vendas_produto_linha (venda_numero);
ALTER TABLE monde.vendas_produto_linha ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.vendas_produto_linha FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.vendas_produto_linha IS
  'v6.6.0: base de Vendas lida do relatorio sales_by_products da API Monde, PARALELA ao upload (nada aqui referencia ou escreve no fato do upload; sem FK). Uma linha por produto da venda; PK = data[].id do relatorio. raw SEM e-mail/telefone/CPF do pagante. Escrita so por monde_vp_substituir_intervalo (service_role).';

-- Dias a reler. Remarcar um dia já pendente atualiza marcado_em e motivo (ver monde_vp_marcar_dias).
CREATE TABLE IF NOT EXISTS monde.vendas_produto_pendencia (
  data        date        PRIMARY KEY,
  motivo      text        NOT NULL,
  marcado_em  timestamptz NOT NULL DEFAULT now(),

  CONSTRAINT vendas_produto_pendencia_motivo_check CHECK (motivo IN ('inicial', 'incremental', 'mensal', 'manual'))
);
ALTER TABLE monde.vendas_produto_pendencia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.vendas_produto_pendencia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.vendas_produto_pendencia IS
  'v6.6.0: dias (data da venda) a reler do relatorio. motivo: inicial | incremental (venda alterada, via updated_since) | mensal (releitura de rede de seguranca) | manual. A leitura so limpa a pendencia com marcado_em <= inicio da leitura (marca feita durante a leitura sobrevive).';

CREATE TABLE IF NOT EXISTS monde.vendas_produto_leitura (
  id                bigserial     PRIMARY KEY,
  de                date          NOT NULL,
  ate               date          NOT NULL,
  inicio_leitura    timestamptz   NOT NULL,
  concluido_em      timestamptz   NOT NULL DEFAULT now(),
  removidas         integer       NOT NULL,
  inseridas         integer       NOT NULL,
  soma_valor_total  numeric(16,2) NOT NULL,
  soma_receitas     numeric(16,2) NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_vendas_produto_leitura_concluido ON monde.vendas_produto_leitura (concluido_em DESC);
ALTER TABLE monde.vendas_produto_leitura ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.vendas_produto_leitura FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.vendas_produto_leitura IS
  'v6.6.0: log de cada substituicao de intervalo (uma linha por monde_vp_substituir_intervalo bem-sucedida). Sem retencao ainda: ~100 linhas/dia no maximo.';

-- Venda vista pelo filtro updated_since de /sales. A listagem da API NAO traz updated_at: `alterada_ate` e o
-- instante em que COMECOU a listagem que a trouxe — LIMITE SUPERIOR do instante da alteracao (a venda veio porque
-- mudou em [checkpoint, inicio da listagem]) —, mantido pelo maior valor visto. A conferencia usa o limite
-- SUPERIOR de proposito: "pode ter sido alterada depois da exportacao" vira teste exato, independente da largura
-- da janela (a carga inicial olha 7 dias para tras numa janela so). Erra so para o lado de desculpar uma
-- divergencia por um dia — nunca para o lado de alarme falso.
CREATE TABLE IF NOT EXISTS monde.vendas_produto_alteracao (
  venda_id        uuid        PRIMARY KEY,
  venda_numero    integer,
  data_venda      date,
  alterada_ate    timestamptz NOT NULL,
  visto_em        timestamptz NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_vendas_produto_alteracao_venda_numero ON monde.vendas_produto_alteracao (venda_numero);
ALTER TABLE monde.vendas_produto_alteracao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.vendas_produto_alteracao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.vendas_produto_alteracao IS
  'v6.6.0: vendas vistas pelo updated_since de /sales (inclui nova, retrodatada, cancelada, edicao de produto/pagamento). alterada_ate = inicio da listagem que a trouxe, limite SUPERIOR do instante da alteracao (maior visto); venda_numero indexado porque a conferencia casa por numero (venda so do upload nao tem venda_id). Sem retencao ainda.';

CREATE TABLE IF NOT EXISTS monde.vendas_produto_conferencia (
  id               bigserial   PRIMARY KEY,
  executada_em     timestamptz NOT NULL DEFAULT now(),
  t_upload         timestamptz NOT NULL,
  janela_de        date        NOT NULL,
  janela_ate       date        NOT NULL,
  vendas_upload    integer     NOT NULL,
  vendas_api       integer     NOT NULL,
  iguais           integer     NOT NULL,
  reais            integer     NOT NULL,
  em_transito      integer     NOT NULL,
  dias_pendentes   integer     NOT NULL,
  amostra          jsonb       NOT NULL DEFAULT '[]'::jsonb
);
CREATE INDEX IF NOT EXISTS idx_vendas_produto_conferencia_executada ON monde.vendas_produto_conferencia (executada_em DESC);
ALTER TABLE monde.vendas_produto_conferencia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.vendas_produto_conferencia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.vendas_produto_conferencia IS
  'v6.6.0: uma linha por execucao de monde_vp_conferir (base da API x upload, venda a venda, mesma janela de tempo). amostra = divergencias (reais primeiro) sem nome de pessoa.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 2. View — o MESMO predicado da view do upload (0291)
-- ═════════════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE VIEW monde.vendas_produto_para_fato AS
SELECT *
FROM monde.vendas_produto_linha
WHERE setor_macro IS NOT NULL
  AND setor_macro IS DISTINCT FROM 'Welcome';
REVOKE ALL ON monde.vendas_produto_para_fato FROM PUBLIC, anon, authenticated;
COMMENT ON VIEW monde.vendas_produto_para_fato IS
  'v6.6.0: monde.vendas_produto_linha sem Welcome e sem linha sem setor — MESMO predicado de analytics.vendas_excel_para_fato (0291), para a base da API e a do upload serem comparaveis. Se a view do upload mudar, esta muda junto.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 3. RPCs (service_role-only; sem exigir_acesso — job de servidor, como monde_ingest_*)
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 3.1 Registra as vendas vistas pelo updated_since e marca os DIAS a reler.
--     Dias marcados = sale_date novo da venda + todo data_venda em que a venda JA tem linha (cobre venda que mudou
--     de data: o dia antigo tambem muda). So dias dentro de [cobertura, hoje de Sao Paulo]. Venda cancelada entra
--     igual (o relatorio nao a traz mais; a releitura do dia a remove).
--     p_vendas: [{sale_id, venda_numero, sale_date, status}] — `status` e aceito e ignorado (nao e guardado).
--     p_listagem_inicio: instante em que a listagem comecou, ANTES da 1a pagina (limite SUPERIOR do instante da alteracao).
--     Retorna {vendas, dias_marcados}.
CREATE OR REPLACE FUNCTION public.monde_vp_registrar_alteracoes(p_vendas jsonb, p_listagem_inicio timestamptz)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_hoje   date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_cob    date;
  v_vendas integer;
  v_dias   integer;
BEGIN
  IF p_vendas IS NULL OR jsonb_typeof(p_vendas) <> 'array' THEN
    RAISE EXCEPTION 'VENDAS_INVALIDAS: p_vendas deve ser um array json' USING ERRCODE = '22023';
  END IF;
  IF p_listagem_inicio IS NULL THEN
    RAISE EXCEPTION 'LISTAGEM_OBRIGATORIA: monde_vp_registrar_alteracoes exige p_listagem_inicio' USING ERRCODE = '22023';
  END IF;

  SELECT NULLIF(btrim(c.valor), '')::date INTO v_cob
    FROM monde.ingest_control c WHERE c.chave = 'vp_cobertura_inicio';

  WITH e AS (
    SELECT DISTINCT ON ((x ->> 'sale_id')::uuid)
           (x ->> 'sale_id')::uuid                  AS sale_id,
           NULLIF(x ->> 'venda_numero', '')::integer AS venda_numero,
           NULLIF(x ->> 'sale_date', '')::date       AS sale_date
      FROM jsonb_array_elements(p_vendas) AS x
     WHERE NULLIF(x ->> 'sale_id', '') IS NOT NULL
     ORDER BY (x ->> 'sale_id')::uuid, NULLIF(x ->> 'sale_date', '')::date DESC NULLS LAST, x ->> 'venda_numero'
  ), up AS (
    INSERT INTO monde.vendas_produto_alteracao AS a (venda_id, venda_numero, data_venda, alterada_ate, visto_em)
    SELECT e.sale_id, e.venda_numero, e.sale_date, p_listagem_inicio, now() FROM e
    ON CONFLICT (venda_id) DO UPDATE SET
      venda_numero   = COALESCE(EXCLUDED.venda_numero, a.venda_numero),
      data_venda     = COALESCE(EXCLUDED.data_venda, a.data_venda),
      alterada_ate = GREATEST(a.alterada_ate, EXCLUDED.alterada_ate),
      visto_em       = now()
    RETURNING a.venda_id
  ), dias AS (
    SELECT e.sale_date AS d FROM e WHERE e.sale_date IS NOT NULL
    UNION
    SELECT l.data_venda FROM monde.vendas_produto_linha l WHERE l.venda_id IN (SELECT e.sale_id FROM e)
  ), marca AS (
    INSERT INTO monde.vendas_produto_pendencia (data, motivo, marcado_em)
    SELECT dias.d, 'incremental', now()
      FROM dias
     WHERE v_cob IS NOT NULL AND dias.d >= v_cob AND dias.d <= v_hoje
    ON CONFLICT (data) DO UPDATE SET marcado_em = now(), motivo = 'incremental'
    RETURNING data
  )
  SELECT (SELECT count(*) FROM up), (SELECT count(*) FROM marca) INTO v_vendas, v_dias;

  RETURN jsonb_build_object('vendas', v_vendas, 'dias_marcados', v_dias);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_vp_registrar_alteracoes(jsonb, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_vp_registrar_alteracoes(jsonb, timestamptz) TO service_role;
COMMENT ON FUNCTION public.monde_vp_registrar_alteracoes(jsonb, timestamptz) IS
  'v6.6.0: registra vendas vistas pelo updated_since (alterada_ate = maior inicio de listagem visto, limite superior da alteracao) e marca como pendentes (motivo incremental) o sale_date novo e todo dia em que a venda ja tem linha, dentro de [vp_cobertura_inicio, hoje em Sao Paulo]. Sem cobertura gravada marca nada (so registra). Retorna {vendas, dias_marcados}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.2 Marca todos os dias de [p_de, p_ate] como pendentes (remarcar atualiza marcado_em e motivo). Retorna nº de dias.
CREATE OR REPLACE FUNCTION public.monde_vp_marcar_dias(p_de date, p_ate date, p_motivo text)
RETURNS integer
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_n integer;
BEGIN
  IF p_de IS NULL OR p_ate IS NULL THEN
    RAISE EXCEPTION 'INTERVALO_OBRIGATORIO: monde_vp_marcar_dias exige p_de e p_ate' USING ERRCODE = '22023';
  END IF;
  IF p_ate < p_de THEN
    RAISE EXCEPTION 'INTERVALO_INVALIDO: p_ate (%) anterior a p_de (%)', p_ate, p_de USING ERRCODE = '22023';
  END IF;
  -- Rede contra erro de digitacao (anos de dias de uma vez): a carga inicial cobre ~1.500 dias.
  IF p_ate - p_de > 3660 THEN
    RAISE EXCEPTION 'INTERVALO_GRANDE_DEMAIS: % dias (maximo 3660)', p_ate - p_de + 1 USING ERRCODE = '22023';
  END IF;
  IF p_motivo IS NULL OR NOT (p_motivo = ANY (ARRAY['inicial', 'incremental', 'mensal', 'manual']::text[])) THEN
    RAISE EXCEPTION 'MOTIVO_INVALIDO: % nao e um motivo conhecido (inicial, incremental, mensal, manual)', p_motivo
      USING ERRCODE = '22023';
  END IF;

  INSERT INTO monde.vendas_produto_pendencia (data, motivo, marcado_em)
  SELECT d::date, p_motivo, now()
    FROM generate_series(p_de::timestamp, p_ate::timestamp, interval '1 day') AS d
  ON CONFLICT (data) DO UPDATE SET marcado_em = now(), motivo = EXCLUDED.motivo;
  GET DIAGNOSTICS v_n = ROW_COUNT;

  RETURN v_n;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_vp_marcar_dias(date, date, text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_vp_marcar_dias(date, date, text) TO service_role;
COMMENT ON FUNCTION public.monde_vp_marcar_dias(date, date, text) IS
  'v6.6.0: marca todos os dias de [p_de, p_ate] como pendentes (motivo inicial|incremental|mensal|manual; remarcar atualiza marcado_em e motivo) e devolve quantos dias. Maximo 3660 dias por chamada. Nao limita a [cobertura, hoje] (quem chama decide o intervalo). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.3 Faixas de dias pendentes CONTIGUOS, cada uma dentro de UM mes civil, mais recente primeiro.
CREATE OR REPLACE FUNCTION public.monde_vp_pendencias(p_limite integer DEFAULT 50)
RETURNS TABLE (de date, ate date, dias integer)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT min(t.data) AS de, max(t.data) AS ate, count(*)::integer AS dias
    FROM (
      SELECT p.data,
             date_trunc('month', p.data::timestamp) AS mes,
             p.data - (row_number() OVER (PARTITION BY date_trunc('month', p.data::timestamp) ORDER BY p.data))::integer AS grupo
        FROM monde.vendas_produto_pendencia p
    ) t
   GROUP BY t.mes, t.grupo
   ORDER BY min(t.data) DESC
   LIMIT LEAST(GREATEST(COALESCE(p_limite, 50), 1), 1000)
$$;
REVOKE EXECUTE ON FUNCTION public.monde_vp_pendencias(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_vp_pendencias(integer) TO service_role;
COMMENT ON FUNCTION public.monde_vp_pendencias(integer) IS
  'v6.6.0: faixas {de, ate, dias} de dias pendentes CONTIGUOS (cada faixa dentro de um unico mes civil), mais recente primeiro, ate p_limite (1..1000, padrao 50). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.4 Substitui, numa transacao, as linhas de [p_de, p_ate] pelas do payload.
--     p_linhas: array de objetos com as MESMAS chaves das colunas de monde.vendas_produto_linha (menos lido_em, que
--     sai de now() — instante do banco, nunca do cliente). [] e legitimo (dia sem venda); NULL / nao-array nao e.
--     Apaga o intervalo E os produto_venda_id do payload (venda que mudou de dia colidiria na PK). Limpa so as
--     pendencias do intervalo com marcado_em <= p_inicio_leitura. Retorna {removidas, inseridas, soma_valor_total,
--     soma_receitas}. Falha em qualquer ponto = nada muda (a funcao e a transacao).
CREATE OR REPLACE FUNCTION public.monde_vp_substituir_intervalo(
  p_de             date,
  p_ate            date,
  p_linhas         jsonb,
  p_inicio_leitura timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_pos       bigint;
  v_campo     text;
  v_dup_n     integer;
  v_dup_id    uuid;
  v_removidas integer;
  v_inseridas integer;
  v_sv        numeric;
  v_sr        numeric;
BEGIN
  IF p_de IS NULL OR p_ate IS NULL THEN
    RAISE EXCEPTION 'INTERVALO_OBRIGATORIO: monde_vp_substituir_intervalo exige p_de e p_ate' USING ERRCODE = '22023';
  END IF;
  IF p_ate < p_de THEN
    RAISE EXCEPTION 'INTERVALO_INVALIDO: p_ate (%) anterior a p_de (%)', p_ate, p_de USING ERRCODE = '22023';
  END IF;
  -- Freio proporcional: a faixa da carga cabe num mes civil. Intervalo largo por bug de chamada, somado a um
  -- payload [] (legitimo para dia sem venda), apagaria a base inteira "com sucesso".
  IF p_ate - p_de > 31 THEN
    RAISE EXCEPTION 'INTERVALO_GRANDE_DEMAIS: % dias (maximo 32 por substituicao)', p_ate - p_de + 1 USING ERRCODE = '22023';
  END IF;
  IF p_inicio_leitura IS NULL THEN
    RAISE EXCEPTION 'INICIO_LEITURA_OBRIGATORIO: monde_vp_substituir_intervalo exige p_inicio_leitura' USING ERRCODE = '22023';
  END IF;
  -- Futuro limpa pendencia marcada DEPOIS do inicio real da leitura (fail-open): tolera so um pouco de
  -- diferenca de relogio entre a rota e o banco.
  IF p_inicio_leitura > now() + interval '2 minutes' THEN
    RAISE EXCEPTION 'INICIO_LEITURA_NO_FUTURO: p_inicio_leitura (%) esta adiante do relogio do banco', p_inicio_leitura
      USING ERRCODE = '22023';
  END IF;
  -- NULL nunca vira [] (apagaria o intervalo inteiro sem leitura nenhuma).
  IF p_linhas IS NULL OR jsonb_typeof(p_linhas) <> 'array' THEN
    RAISE EXCEPTION 'LINHAS_INVALIDAS: p_linhas deve ser um array json ([] quando o intervalo nao tem venda)' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_linhas) AS x WHERE jsonb_typeof(x) <> 'object') THEN
    RAISE EXCEPTION 'LINHAS_INVALIDAS: todo elemento de p_linhas deve ser um objeto json' USING ERRCODE = '22023';
  END IF;

  -- Trava PROPRIA desta base (nao a 4017001 do pipeline de carga do upload).
  PERFORM pg_advisory_xact_lock(hashtextextended('monde.vendas_produto', 0));

  -- Chave que nao e coluna seria ignorada em silencio por jsonb_populate_record: uma coluna renomeada no TS viraria
  -- NULL sem alarme (com setor_macro, a linha sumiria da view da conferencia). Recusa citando posicao e chave.
  SELECT t.pos, k
    INTO v_pos, v_campo
    FROM jsonb_array_elements(p_linhas) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_object_keys(t.x) AS k
   WHERE k NOT IN (SELECT a.attname::text
                     FROM pg_catalog.pg_attribute a
                    WHERE a.attrelid = 'monde.vendas_produto_linha'::regclass
                      AND a.attnum > 0 AND NOT a.attisdropped AND a.attname <> 'lido_em')
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'CHAVE_DESCONHECIDA: linha % traz a chave "%", que nao e coluna gravavel de monde.vendas_produto_linha', v_pos, v_campo
      USING ERRCODE = '22023';
  END IF;

  -- Validacao ANTES de gravar, citando so posicao (1-based) e nome de campo — nunca o conteudo da linha.
  SELECT t.pos,
         CASE
           WHEN r.produto_venda_id IS NULL THEN 'produto_venda_id'
           WHEN r.venda_id         IS NULL THEN 'venda_id'
           WHEN r.venda_numero     IS NULL THEN 'venda_numero'
           WHEN r.data_venda       IS NULL THEN 'data_venda'
           WHEN r.valor_total      IS NULL THEN 'valor_total'
           WHEN r.receitas         IS NULL THEN 'receitas'
           ELSE 'raw'
         END
    INTO v_pos, v_campo
    FROM jsonb_array_elements(p_linhas) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_populate_record(NULL::monde.vendas_produto_linha, t.x) AS r
   WHERE r.produto_venda_id IS NULL OR r.venda_id IS NULL OR r.venda_numero IS NULL OR r.data_venda IS NULL
      OR r.valor_total IS NULL OR r.receitas IS NULL OR r.raw IS NULL OR jsonb_typeof(r.raw) <> 'object'
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'LINHA_INVALIDA: linha % sem o campo obrigatorio (ou com tipo errado) %', v_pos, v_campo USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_linhas) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_populate_record(NULL::monde.vendas_produto_linha, t.x) AS r
   WHERE r.data_venda < p_de OR r.data_venda > p_ate
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'LINHA_FORA_DO_INTERVALO: linha % tem data_venda fora de [%, %]', v_pos, p_de, p_ate USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_linhas) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_populate_record(NULL::monde.vendas_produto_linha, t.x) AS r
   WHERE r.situacao IS NOT NULL AND r.situacao NOT IN ('Aberta', 'Fechada')
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'SITUACAO_INVALIDA: linha % com situacao diferente de Aberta/Fechada', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT count(*), min(d.produto_venda_id::text)::uuid
    INTO v_dup_n, v_dup_id
    FROM (
      SELECT r.produto_venda_id
        FROM jsonb_populate_recordset(NULL::monde.vendas_produto_linha, p_linhas) AS r
       GROUP BY r.produto_venda_id
      HAVING count(*) > 1
    ) d;
  IF v_dup_n > 0 THEN
    RAISE EXCEPTION 'ID_REPETIDO: % produto_venda_id repetido(s) no payload (ex.: %)', v_dup_n, v_dup_id USING ERRCODE = '22023';
  END IF;

  DELETE FROM monde.vendas_produto_linha l
   WHERE l.data_venda BETWEEN p_de AND p_ate
      OR l.produto_venda_id IN (
           SELECT r.produto_venda_id FROM jsonb_populate_recordset(NULL::monde.vendas_produto_linha, p_linhas) AS r
         );
  GET DIAGNOSTICS v_removidas = ROW_COUNT;

  WITH ins AS (
    INSERT INTO monde.vendas_produto_linha (
      produto_venda_id, venda_id, venda_numero, data_venda, data_inicio, situacao, pagante, vendedor,
      intermediario, setor, setor_macro, setor_micro, passageiros, produto, fornecedor, documento,
      operacao_propria, moeda, empresa, valor_total, receitas, total_produtos_moeda_origem,
      reembolso_cliente, raw
    )
    SELECT r.produto_venda_id, r.venda_id, r.venda_numero, r.data_venda, r.data_inicio, r.situacao, r.pagante, r.vendedor,
           r.intermediario, r.setor, r.setor_macro, r.setor_micro, r.passageiros, r.produto, r.fornecedor, r.documento,
           r.operacao_propria, r.moeda, r.empresa, r.valor_total, r.receitas, r.total_produtos_moeda_origem,
           r.reembolso_cliente, r.raw
      FROM jsonb_populate_recordset(NULL::monde.vendas_produto_linha, p_linhas) AS r
    RETURNING valor_total, receitas
  )
  SELECT count(*), COALESCE(sum(valor_total), 0), COALESCE(sum(receitas), 0)
    INTO v_inseridas, v_sv, v_sr
    FROM ins;

  -- So limpa o que foi marcado ATE o inicio da leitura: marca feita durante a leitura sobrevive e vira releitura.
  DELETE FROM monde.vendas_produto_pendencia pd
   WHERE pd.data BETWEEN p_de AND p_ate AND pd.marcado_em <= p_inicio_leitura;

  INSERT INTO monde.vendas_produto_leitura (de, ate, inicio_leitura, removidas, inseridas, soma_valor_total, soma_receitas)
  VALUES (p_de, p_ate, p_inicio_leitura, v_removidas, v_inseridas, v_sv, v_sr);

  RETURN jsonb_build_object(
    'removidas', v_removidas, 'inseridas', v_inseridas,
    'soma_valor_total', v_sv, 'soma_receitas', v_sr
  );
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_vp_substituir_intervalo(date, date, jsonb, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_vp_substituir_intervalo(date, date, jsonb, timestamptz) TO service_role;
COMMENT ON FUNCTION public.monde_vp_substituir_intervalo(date, date, jsonb, timestamptz) IS
  'v6.6.0: substitui atomicamente as linhas de [p_de, p_ate] pelas do payload (array de objetos com as chaves das colunas de monde.vendas_produto_linha, menos lido_em = now()). [] e legitimo; NULL/nao-array e erro. Valida antes de gravar (campos obrigatorios, data dentro do intervalo, situacao, id repetido) citando so posicao/campo, nunca o conteudo. Apaga o intervalo e os ids do payload, limpa pendencias com marcado_em <= p_inicio_leitura, grava o log. Trava advisory propria. Retorna {removidas, inseridas, soma_valor_total, soma_receitas}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.5 Conferencia: base da API x upload, venda a venda, MESMA janela de tempo.
--     Le o upload SO pela VIEW analytics.vendas_excel_para_fato. Compara por numero da venda, como TEXTO nos dois
--     lados (o numero do upload e texto e pode nao ser numerico; normaliza espacos/NBSP e zeros a esquerda).
--     Janela = [max(cobertura, menor data do upload), min(maior data do upload, dia — em Sao Paulo — da exportacao)],
--     sem os dias pendentes. Divergencia = soma de Valor Total ou de Receitas diferente, ou venda so de um lado.
--     "Em transito" = divergente E alterada no Monde a partir de (t_upload - folga) (vendas_produto_alteracao);
--     o resto e "real". `alterada_ate` e LIMITE SUPERIOR do instante da alteracao (inicio da listagem que a trouxe),
--     entao p_folga_min so cobre a diferenca de relogio entre a rota e o banco: padrao 5.
--     Retorna {id, executada_em, t_upload, janela:{de,ate}, vendas_upload, vendas_api, iguais, reais, em_transito,
--     dias_pendentes, amostra:[...]} e grava a linha em vendas_produto_conferencia. Casos sem conferencia possivel
--     devolvem uma flag explicita (sem_upload | sem_cobertura | janela_vazia) e NAO gravam linha.
CREATE OR REPLACE FUNCTION public.monde_vp_conferir(p_folga_min integer DEFAULT 5, p_amostra integer DEFAULT 20)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_folga     integer := COALESCE(p_folga_min, 5);
  v_amostra_n integer := LEAST(GREATEST(COALESCE(p_amostra, 20), 0), 200);
  v_t_upload  timestamptz;
  v_cob       date;
  v_min_up    date;
  v_max_up    date;
  v_dia_t     date;
  v_de        date;
  v_ate       date;
  v_up        integer;
  v_api       integer;
  v_ig        integer;
  v_re        integer;
  v_tr        integer;
  v_pend      integer;
  v_amostra   jsonb;
  v_id        bigint;
  v_em        timestamptz;
BEGIN
  IF v_folga < 0 OR v_folga > 10080 THEN
    RAISE EXCEPTION 'FOLGA_INVALIDA: p_folga_min deve estar entre 0 e 10080 (recebido %)', v_folga USING ERRCODE = '22023';
  END IF;

  -- Hora da exportacao do upload: a da ultima carga APLICADA da base (extraido_em quando a RPA informa; senao a
  -- conclusao da carga). Desempate fechado: nunca deixar a escolha ao plano.
  SELECT COALESCE(c.extraido_em, c.concluido_em) INTO v_t_upload
    FROM ingestao.carga c
   WHERE c.base = 'vendas-produto' AND c.status = 'aplicada'
   ORDER BY c.concluido_em DESC NULLS LAST, c.recebido_em DESC, c.carga_id DESC
   LIMIT 1;
  IF v_t_upload IS NULL THEN
    RETURN jsonb_build_object('sem_upload', true);
  END IF;

  SELECT NULLIF(btrim(k.valor), '')::date INTO v_cob
    FROM monde.ingest_control k WHERE k.chave = 'vp_cobertura_inicio';
  IF v_cob IS NULL THEN
    RETURN jsonb_build_object('sem_cobertura', true, 't_upload', v_t_upload);
  END IF;

  SELECT min(u.data_venda), max(u.data_venda) INTO v_min_up, v_max_up
    FROM analytics.vendas_excel_para_fato u WHERE u.data_venda IS NOT NULL;
  IF v_min_up IS NULL THEN
    RETURN jsonb_build_object('sem_upload', true, 't_upload', v_t_upload);
  END IF;

  v_dia_t := (v_t_upload AT TIME ZONE 'America/Sao_Paulo')::date;
  v_de    := GREATEST(v_cob, v_min_up);
  v_ate   := LEAST(v_max_up, v_dia_t);
  IF v_de > v_ate THEN
    RETURN jsonb_build_object('janela_vazia', true, 't_upload', v_t_upload,
                              'janela', jsonb_build_object('de', v_de, 'ate', v_ate));
  END IF;

  -- UM statement: as duas bases e as pendencias saem do mesmo snapshot.
  WITH pend AS (
    SELECT p.data FROM monde.vendas_produto_pendencia p WHERE p.data BETWEEN v_de AND v_ate
  ), up AS (
    SELECT regexp_replace(btrim(u.venda_numero, E' \t\r\n '), '^0+([0-9])', '\1') AS k,
           min(u.data_venda)                  AS data_venda,
           sum(COALESCE(u.valor_total, 0))    AS valor,
           sum(COALESCE(u.receitas, 0))       AS rec
      FROM analytics.vendas_excel_para_fato u
     WHERE u.data_venda BETWEEN v_de AND v_ate
       AND NOT EXISTS (SELECT 1 FROM pend WHERE pend.data = u.data_venda)
       AND btrim(u.venda_numero, E' \t\r\n ') <> ''
     GROUP BY 1
  ), ap AS (
    SELECT a.venda_numero::text               AS k,
           min(a.data_venda)                  AS data_venda,
           sum(a.valor_total)                 AS valor,
           sum(a.receitas)                    AS rec
      FROM monde.vendas_produto_para_fato a
     WHERE a.data_venda BETWEEN v_de AND v_ate
       AND NOT EXISTS (SELECT 1 FROM pend WHERE pend.data = a.data_venda)
     GROUP BY 1
  ), j AS (
    SELECT COALESCE(u.k, a.k)                           AS k,
           COALESCE(u.data_venda, a.data_venda)         AS data_venda,
           u.k IS NOT NULL                              AS no_up,
           a.k IS NOT NULL                              AS no_api,
           u.valor AS val_up, a.valor AS val_api, u.rec AS rec_up, a.rec AS rec_api
      FROM up u FULL JOIN ap a ON a.k = u.k
  ), c AS (
    SELECT j.*,
           (j.no_up AND j.no_api AND j.val_up = j.val_api AND j.rec_up = j.rec_api) AS igual
      FROM j
  ), c2 AS (
    SELECT c.*,
           (NOT c.igual AND EXISTS (
              SELECT 1 FROM monde.vendas_produto_alteracao al
               WHERE al.venda_numero = CASE WHEN c.k ~ '^[0-9]{1,9}$' THEN c.k::integer END
                 AND al.alterada_ate >= v_t_upload - make_interval(mins => v_folga)
           )) AS em_transito
      FROM c
  )
  SELECT count(*) FILTER (WHERE c2.no_up),
         count(*) FILTER (WHERE c2.no_api),
         count(*) FILTER (WHERE c2.igual),
         count(*) FILTER (WHERE NOT c2.igual AND NOT c2.em_transito),
         count(*) FILTER (WHERE c2.em_transito),
         (SELECT count(*) FROM pend),
         (SELECT COALESCE(jsonb_agg(s.o ORDER BY s.rn), '[]'::jsonb)
            FROM (
              SELECT row_number() OVER (
                       ORDER BY c2b.em_transito, -- reais (false) primeiro
                                abs(COALESCE(c2b.val_up, 0) - COALESCE(c2b.val_api, 0))
                                  + abs(COALESCE(c2b.rec_up, 0) - COALESCE(c2b.rec_api, 0)) DESC,
                                c2b.k
                     ) AS rn,
                     jsonb_build_object(
                       'venda_numero',    c2b.k,
                       'data_venda',      c2b.data_venda,
                       'classe',          CASE WHEN c2b.em_transito THEN 'em_transito' ELSE 'real' END,
                       'tipo',            CASE
                                            WHEN NOT c2b.no_api THEN 'so_upload'
                                            WHEN NOT c2b.no_up  THEN 'so_api'
                                            WHEN c2b.val_up IS DISTINCT FROM c2b.val_api AND c2b.rec_up IS DISTINCT FROM c2b.rec_api THEN 'valor_e_receitas'
                                            WHEN c2b.val_up IS DISTINCT FROM c2b.val_api THEN 'valor'
                                            ELSE 'receitas'
                                          END,
                       'valor_upload',    c2b.val_up,  'valor_api',    c2b.val_api,
                       'receitas_upload', c2b.rec_up,  'receitas_api', c2b.rec_api
                     ) AS o
                FROM c2 AS c2b
               WHERE NOT c2b.igual
            ) s
           WHERE s.rn <= v_amostra_n)
    INTO v_up, v_api, v_ig, v_re, v_tr, v_pend, v_amostra
    FROM c2;

  INSERT INTO monde.vendas_produto_conferencia (
    t_upload, janela_de, janela_ate, vendas_upload, vendas_api, iguais, reais, em_transito, dias_pendentes, amostra
  ) VALUES (
    v_t_upload, v_de, v_ate, v_up, v_api, v_ig, v_re, v_tr, v_pend, v_amostra
  )
  RETURNING id, executada_em INTO v_id, v_em;

  RETURN jsonb_build_object(
    'id', v_id, 'executada_em', v_em, 't_upload', v_t_upload, 'folga_min', v_folga,
    'janela', jsonb_build_object('de', v_de, 'ate', v_ate),
    'vendas_upload', v_up, 'vendas_api', v_api, 'iguais', v_ig,
    'reais', v_re, 'em_transito', v_tr, 'dias_pendentes', v_pend,
    'amostra', v_amostra
  );
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_vp_conferir(integer, integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_vp_conferir(integer, integer) TO service_role;
COMMENT ON FUNCTION public.monde_vp_conferir(integer, integer) IS
  'v6.6.0: confere a base da API contra o upload venda a venda (soma de Valor Total e de Receitas por numero da venda, ao centavo; venda so de um lado e divergencia) na MESMA janela de tempo: ate o dia da exportacao do upload, sem dias pendentes. Le o upload so pela view analytics.vendas_excel_para_fato. Divergencia de venda alterada no Monde a partir de (hora da exportacao - p_folga_min) e em_transito; o resto e real. Grava a linha em vendas_produto_conferencia e devolve {janela, vendas_upload, vendas_api, iguais, reais, em_transito, dias_pendentes, amostra}; sem_upload / sem_cobertura / janela_vazia quando nao ha o que conferir. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.6 Status (leitura) — cobertura, pendencias, ultimas leituras/conferencias, soma por ano, estado dos crons.
CREATE OR REPLACE FUNCTION public.monde_vp_status()
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'agora', now(),
    'cobertura_inicio',  (SELECT k.valor FROM monde.ingest_control k WHERE k.chave = 'vp_cobertura_inicio'),
    'updated_since',     (SELECT k.valor FROM monde.ingest_control k WHERE k.chave = 'vp_updated_since'),
    'releitura_mensal',  (SELECT k.valor FROM monde.ingest_control k WHERE k.chave = 'vp_releitura_mensal'),
    'linhas',            (SELECT count(*) FROM monde.vendas_produto_linha),
    'dias_pendentes',    (SELECT count(*) FROM monde.vendas_produto_pendencia),
    'pendencias_por_motivo', COALESCE((
      SELECT jsonb_object_agg(m.motivo, m.n)
        FROM (SELECT p.motivo, count(*) AS n FROM monde.vendas_produto_pendencia p GROUP BY p.motivo) m
    ), '{}'::jsonb),
    'pendencia_mais_antiga', (SELECT min(p.marcado_em) FROM monde.vendas_produto_pendencia p),
    'ultima_leitura', (
      SELECT to_jsonb(l) FROM (SELECT * FROM monde.vendas_produto_leitura ORDER BY id DESC LIMIT 1) l
    ),
    'ultima_conferencia', (
      SELECT to_jsonb(c) FROM (SELECT * FROM monde.vendas_produto_conferencia ORDER BY id DESC LIMIT 1) c
    ),
    -- Pela VIEW (sem Welcome / sem setor): comparavel com a base do upload (ingestao_soma_por_ano).
    'por_ano', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'ano', y.ano, 'linhas', y.linhas, 'vendas', y.vendas,
               'valor_total', y.valor_total, 'receitas', y.receitas
             ) ORDER BY y.ano)
        FROM (
          SELECT date_part('year', f.data_venda)::integer AS ano,
                 count(*) AS linhas, count(DISTINCT f.venda_id) AS vendas,
                 sum(f.valor_total) AS valor_total, sum(f.receitas) AS receitas
            FROM monde.vendas_produto_para_fato f
           GROUP BY 1
        ) y
    ), '[]'::jsonb),
    'crons', COALESCE((
      SELECT jsonb_object_agg(j.jobname, j.active)
        FROM cron.job j WHERE j.jobname IN ('monde-vendas-produto', 'monde-vendas-conferencia')
    ), '{}'::jsonb)
  )
$$;
REVOKE EXECUTE ON FUNCTION public.monde_vp_status() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_vp_status() TO service_role;
COMMENT ON FUNCTION public.monde_vp_status() IS
  'v6.6.0: estado da base de Vendas da API — chaves de controle (cobertura, updated_since, releitura mensal), linhas, dias pendentes (total, por motivo, mais antiga), ultima leitura, ultima conferencia, soma por ano (pela view, comparavel ao upload) e o estado dos dois crons. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.7 Liga/desliga os DOIS crons (molde ingestao_vigia_definir, 0280). Relê cron.job.active — nunca confia no
--     retorno void de cron.alter_job. O dono do job (postgres) e o dono desta funcao SECURITY DEFINER: mesma
--     analise de posse do pg_cron registrada na 0280 (nao e preciso ser superusuario quando se E o dono).
CREATE OR REPLACE FUNCTION public.monde_vp_cron_definir(p_ativo boolean)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_nomes  text[] := ARRAY['monde-vendas-produto', 'monde-vendas-conferencia'];
  v_nome   text;
  v_jobid  bigint;
  v_ativo  boolean;
  v_result jsonb := '{}'::jsonb;
BEGIN
  IF p_ativo IS NULL THEN
    RAISE EXCEPTION 'ATIVO_OBRIGATORIO: monde_vp_cron_definir exige ativo (true|false)' USING ERRCODE = '22023';
  END IF;

  -- Antes de mexer em qualquer um: os dois precisam existir (ou nenhum e alterado).
  FOREACH v_nome IN ARRAY v_nomes LOOP
    IF NOT EXISTS (SELECT 1 FROM cron.job j WHERE j.jobname = v_nome) THEN
      RAISE EXCEPTION 'CRON_NAO_ENCONTRADO: o job % nao existe em cron.job (esperado desde a migration 0310)', v_nome
        USING ERRCODE = '22023';
    END IF;
  END LOOP;

  FOREACH v_nome IN ARRAY v_nomes LOOP
    SELECT j.jobid INTO v_jobid FROM cron.job j WHERE j.jobname = v_nome;
    PERFORM cron.alter_job(v_jobid, active := p_ativo);

    SELECT j.active INTO v_ativo FROM cron.job j WHERE j.jobid = v_jobid;
    IF v_ativo IS DISTINCT FROM p_ativo THEN
      RAISE EXCEPTION 'CRON_ALTERACAO_NAO_APLICADA: cron.alter_job nao gravou o estado pedido em % (pedido=%, lido=%)',
        v_nome, p_ativo, v_ativo USING ERRCODE = '55000';
    END IF;
    v_result := v_result || jsonb_build_object(v_nome, v_ativo);
  END LOOP;

  RETURN jsonb_build_object('ativo', p_ativo, 'crons', v_result);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_vp_cron_definir(boolean) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_vp_cron_definir(boolean) TO service_role;
COMMENT ON FUNCTION public.monde_vp_cron_definir(boolean) IS
  'v6.6.0: liga/desliga os dois crons da base de Vendas da API (monde-vendas-produto e monde-vendas-conferencia) via cron.alter_job, relendo cron.job.active (CRON_ALTERACAO_NAO_APLICADA se nao bateu; CRON_NAO_ENCONTRADO se faltar um). Nascem inativos (0310): ligar so DEPOIS do deploy da v6.6.0. Mudou cron.job: regenerar o baseline de schema. SEM exigir_acesso no corpo POR DESENHO: chamada de operador via service_role; protegida so por GRANT, service_role-only.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 4. Crons — molde 0182/0280 (Vault: monde_app_url / monde_cron_secret, REUSADOS). NASCEM INATIVOS.
--    Idempotente ao reaplicar (unschedule antes). Ativacao: SELECT public.monde_vp_cron_definir(true); pos-deploy.
-- ═════════════════════════════════════════════════════════════════════════════════════

SELECT cron.unschedule('monde-vendas-produto')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'monde-vendas-produto');

SELECT cron.alter_job(
  cron.schedule(
    'monde-vendas-produto',
    '7,22,37,52 * * * *',
    $cron$
      SELECT net.http_post(
        url := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'monde_app_url')
               || '/api/monde/ingest?mode=vendas-produto',
        headers := jsonb_build_object(
          'Authorization', 'Bearer ' || (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'monde_cron_secret'),
          'Content-Type', 'application/json'
        ),
        body := '{}'::jsonb,
        timeout_milliseconds := 120000
      );
    $cron$
  ),
  active := false
);

SELECT cron.unschedule('monde-vendas-conferencia')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'monde-vendas-conferencia');

SELECT cron.alter_job(
  cron.schedule(
    'monde-vendas-conferencia',
    '30 16 * * *',
    $cron$
      SELECT net.http_post(
        url := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'monde_app_url')
               || '/api/monde/ingest?mode=vendas-conferencia',
        headers := jsonb_build_object(
          'Authorization', 'Bearer ' || (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'monde_cron_secret'),
          'Content-Type', 'application/json'
        ),
        body := '{}'::jsonb,
        timeout_milliseconds := 120000
      );
    $cron$
  ),
  active := false
);

-- DOWN dos crons (comentario de LINHA, nao de bloco — precedente 0236):
--   SELECT cron.unschedule('monde-vendas-produto');
--   SELECT cron.unschedule('monde-vendas-conferencia');
-- ATIVACAO DE EMERGENCIA, se a RPC nao estiver disponivel:
--   SELECT cron.alter_job((SELECT jobid FROM cron.job WHERE jobname = 'monde-vendas-produto'), active := true);

NOTIFY pgrst, 'reload schema';
