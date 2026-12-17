-- ---------------------------------------------------------------------------
-- 0329 — fix(v6.6.4): Demonstrativo pela API — o mês corrente corta no DIA, como o upload; a conferência trata o intervalo
--        entre o dia da exportação e o dia da regeneração como trânsito. Schema `monde` / RPC `public.monde_sb_*`.
--
-- ACHADO (M7, medição real de 17/12/2026, leituras completas): a conferência deu 38 divergências `real` em dez/2026 (mês em
--   curso). O upload do Demonstrativo é exportado com emissão ATÉ O DIA da exportação; a sombra ia até o fim do mês e levava as
--   contas já lançadas com emissão futura (folha, pró-labore, DAS, VR…). Nas 8 maiores linhas, a diferença é exatamente o valor
--   dessas contas (ex.: Salário 68.894,35; Prestadores PJ 71.166,66). Cortando a sombra em emissão <= 17/12, dez/2026 fica em
--   56/58 linhas iguais (sobram Prejuízos e Taxa do Cartão, que nascem na liquidação do dia); cortando em 16/12, 50/58 — o upload
--   inclui o próprio dia. Sem a correção, o alarme `divergencia:demonstrativo` abriria todo dia e o critério D2 nunca fecharia.
--   ENSAIO REVERTIDO (0329 + 0330, produção, 17/12 19:15 UTC, regeneração + conferência NOVAS): dez/2026 0 `real` e 2 `em_transito`
--   (as duas linhas que sobravam no corte simples caem no intervalo/corte); 2024–2025 34 `lista_nominal` e 0 `real`; 2026 fechado
--   6 `real` sem causa (Σ|dif| ≈ R$ 2 mil) e 2 `em_transito`.
--
-- CORREÇÃO:
--   1. `monde_sb_regenerar_demonstrativo()`: os três blocos (categorias pela emissão, venda pela data da venda, reembolsos pela
--      emissão) e o aviso de itens sem catálogo ganham `<= v_hoje` (dia SP da regeneração). Meses fechados não mudam. Com a chave
--      em `api`, o mês corrente fica como o do upload de hoje (a "regra de hoje" da D4), sem lançamento de data futura.
--   2. `monde_sb_conferir_demonstrativo()`: `v_dia_up` (dia SP da exportação = carga − 30 min) e `v_dia_reg` (dia SP da
--      regeneração); conta, venda ou reembolso com data em (LEAST, GREATEST] desses dois dias marca a chave do mês como
--      `em_transito` (está num lado e não no outro). Quando os dois dias coincidem, o intervalo é vazio e nada muda.
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ: dois `CREATE OR REPLACE FUNCTION` — corpos = o catálogo VIVO de produção de 17/12 (`pg_get_functiondef`,
--     iguais aos da 0327) + só as linhas marcadas `0329`. Assinaturas, atributos (SECURITY DEFINER, `SET search_path TO ''`),
--     demais CTEs e envelopes inalterados. REVOKE/GRANT redeclarados como na 0327 (EXECUTE só service_role). COMMENT ON
--     FUNCTION não é tocado (CREATE OR REPLACE o preserva).
--   • POR QUE É ADITIVA: só `CREATE OR REPLACE FUNCTION`; nenhum DDL que remova ou reescreva objeto; nenhuma escrita em dado
--     existente. A sombra é UNLOGGED e refeita pelo cron `monde-sb-demonstrativo` (minuto 44); nenhuma tela a lê com a chave
--     em `upload`.
--   • SEM exigir_acesso no corpo POR DESENHO (service_role; proteção = GRANT), como na 0327.
--   • COMMENT ON FUNCTION das duas funções reescrito (texto da 0327 + o corte/intervalo da 0329) — aditivo.
--   • APLICAÇÃO (revisor-db M-1): logo depois do push, chamar `monde_sb_regenerar_demonstrativo()` via REST (service_role) antes de
--     qualquer conferência — até o cron do minuto 44, a sombra guardada ainda é a de antes (com emissão futura).
--   • DOWN (manual): `supabase/patches/0329-rollback-corpos-vivos.sql` (corpos vivos anteriores + REVOKE/GRANT; FORA de
--     `supabase/migrations/` de propósito). A sombra volta no próximo ciclo.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.monde_sb_regenerar_demonstrativo()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_t0       timestamptz := clock_timestamp();
  v_tp       timestamptz;
  c_ini      constant date := DATE '2024-01-01';
  c_meses    constant text[] := ARRAY['janeiro', 'fevereiro', 'março', 'abril', 'maio', 'junho', 'julho', 'agosto',
                                      'setembro', 'outubro', 'novembro', 'dezembro'];
  c_tipos_reemb constant text[] := ARRAY['customer', 'vendor'];   -- os dois valores reais de refund_type (sondagem M2)
  v_hoje     date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_fim      date;     -- exclusivo: 1º de janeiro do ano seguinte (a janela vai até 1º de dezembro do ano corrente, SP)
  v_lt       text;
  v_passos   jsonb := '{}'::jsonb;
  v_cont     jsonb;
  v_av       jsonb;
  v_ms       integer;
  v_id       bigint;
  v_n        integer;
  v_nomes    jsonb;
  v_sem_cat  integer;
  v_pend_n   integer;
  v_pend_ant date;
  v_pend_ini integer;
  v_venda_n  integer;
  v_pend_vel integer;      -- pendências de venda marcadas há mais de 12 h (leitura parada)
  v_proj_em  timestamptz;  -- fim da última regeneração da projeção sb_conta (ciclo :14 da v6.6.3)
  v_misto    integer;
  v_desc     jsonb;
  v_passada  timestamptz;
  v_completa boolean;
BEGIN
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado');
  END IF;
  v_fim := make_date(EXTRACT(year FROM v_hoje)::integer + 1, 1, 1);

  -- A projeção estreita de contas é mantida pelo ciclo da v6.6.3; sem ela não há o que montar (e nada foi tocado ainda).
  IF NOT EXISTS (SELECT 1 FROM monde.sb_conta) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'projecao_vazia');
  END IF;

  v_tp := clock_timestamp();
  -- TRUNCATE pede ACCESS EXCLUSIVE: teto de espera de 5 s (leitor longo ⇒ 'pulado'; é o 1º comando de escrita: nada a desfazer).
  v_lt := current_setting('lock_timeout');
  PERFORM set_config('lock_timeout', '5s', true);
  BEGIN
    TRUNCATE monde.sb_demonstrativo;
  EXCEPTION WHEN lock_not_available THEN
    PERFORM set_config('lock_timeout', v_lt, true);
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'tabela_em_uso');
  END;
  PERFORM set_config('lock_timeout', v_lt, true);
  v_passos := v_passos || jsonb_build_object('truncate', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── Montagem: categorias + venda + reembolsos → agrega por chave → INSERT, numa só instrução ──────────────────────
  WITH cat AS (
    -- (1) categorias das contas: valor = +cc.valor se a categoria é receita, senão -cc.valor (cc.valor NULL conta como 0)
    SELECT date_trunc('month', s.emissao::timestamp)::date AS competencia,
           COALESCE(NULLIF(btrim(ct.descricao), ''), 'Sem descrição') AS descricao,
           ct.natureza,
           sum(CASE WHEN ct.natureza = 'revenue' THEN COALESCE(cc.valor, 0) ELSE -COALESCE(cc.valor, 0) END) AS valor
      FROM monde.sb_conta s
      JOIN monde.conta_categoria cc ON cc.conta_id = s.id
      JOIN monde.categoria ct       ON ct.id = cc.categoria_id
     WHERE NOT COALESCE(s.cancelada, false) AND s.excluida_em IS NULL AND NOT COALESCE(ct.repasse, false)
       AND s.emissao >= c_ini AND s.emissao < v_fim
       AND s.emissao <= v_hoje   -- 0329: como o upload (exportado com emissão até o dia), nada com emissão futura
       AND NOT EXISTS (SELECT 1 FROM monde.dem_regra_exclusao e
                        WHERE e.categoria = btrim(ct.descricao) AND e.tipo_conta = s.tipo)
     GROUP BY 1, 2, 3
  ), dc AS (
    SELECT DISTINCT ON (btrim(d.categoria)) btrim(d.categoria) AS categoria, d.grupo_categoria AS grupo
      FROM financeiro.dim_categoria d
     ORDER BY btrim(d.categoria), d.id
  ), cat2 AS (
    SELECT x.competencia,
           COALESCE(g.grupo, dc.grupo, 'Sem grupo') AS grupo,
           x.descricao,
           CASE x.natureza WHEN 'revenue' THEN 'Receitas' ELSE 'Despesas' END AS tipo_nat,
           x.valor,
           'categoria'::text AS bloco
      FROM cat x
      LEFT JOIN monde.dem_categoria_grupo g ON g.categoria = x.descricao AND g.natureza = x.natureza
      LEFT JOIN dc                          ON dc.categoria = x.descricao
  ), ven AS (
    -- (2) bloco da venda: uma linha só entra no mês se algum item contribuiu valor <> 0; operação = produto de catálogo kind 'operation'
    --     (produto sem catálogo é não-operação e é contado no aviso)
    SELECT date_trunc('month', v.data_venda::timestamp)::date AS competencia,
           l.grupo, l.descricao,
           CASE l.grupo WHEN 'Receitas da venda' THEN 'Receitas' ELSE 'Despesas' END AS tipo_nat,
           sum(l.valor) AS valor,
           'venda'::text AS bloco
      FROM monde.dem_venda_produto v
      LEFT JOIN monde.produto_catalogo pc ON pc.id = v.produto_id
      CROSS JOIN LATERAL (VALUES
        ('Receitas da venda'::text,  'Comissão'::text,         v.comissao),
        ('Receitas da venda',        'Over',                   v.over_valor),
        ('Receitas da venda',        'Taxa DU',                v.taxa_du),
        ('Receitas da venda',        'Taxa RAV',               v.taxa_rav),
        ('Receitas da venda',        'Taxa de Serviço',        CASE WHEN COALESCE(pc.kind = 'operation', false) THEN 0::numeric ELSE v.taxa_servico END),
        ('Receitas da venda',        'Operação própria',       CASE WHEN COALESCE(pc.kind = 'operation', false) THEN v.valor_total ELSE 0::numeric END),
        ('Descontos da venda',       'Desconto',               -v.desconto),
        ('Descontos da venda',       'Taxa CC DU',             -v.taxa_cc_du),
        ('Descontos da venda',       'Taxa CC RAV',            -v.taxa_cc_rav)
      ) AS l(grupo, descricao, valor)
     WHERE v.data_venda >= c_ini AND v.data_venda < v_fim AND v.data_venda <= v_hoje AND l.valor <> 0   -- 0329: corte no dia
     GROUP BY 1, 2, 3
  ), reemb AS (
    -- (3) reembolsos, por item: valor >= 0 vai a Receitas da venda; < 0 a Descontos da venda; mês pela emissão
    SELECT date_trunc('month', r.emissao::timestamp)::date AS competencia,
           CASE WHEN r.valor >= 0 THEN 'Receitas da venda' ELSE 'Descontos da venda' END AS grupo,
           CASE WHEN r.tipo = 'customer' THEN 'Reembolso Cliente' ELSE 'Reembolso Fornecedor' END AS descricao,
           CASE WHEN r.valor >= 0 THEN 'Receitas' ELSE 'Despesas' END AS tipo_nat,
           sum(r.valor) AS valor,
           'reembolso'::text AS bloco
      FROM monde.dem_reembolso r
     WHERE r.emissao >= c_ini AND r.emissao < v_fim AND r.emissao <= v_hoje   -- 0329: corte no dia
     GROUP BY 1, 2, 3, 4
  ), uni AS (
    SELECT competencia, grupo, descricao, tipo_nat, valor, bloco FROM cat2
    UNION ALL
    SELECT competencia, grupo, descricao, tipo_nat, valor, bloco FROM ven
    UNION ALL
    SELECT competencia, grupo, descricao, tipo_nat, valor, bloco FROM reemb
  ), ins AS (
    INSERT INTO monde.sb_demonstrativo (tipo, grupo, descricao, ano, mes, mes_num, competencia, valor, bloco)
    SELECT COALESCE(gt.tipo, min(u.tipo_nat)),
           u.grupo, u.descricao,
           EXTRACT(year FROM u.competencia)::integer,
           c_meses[EXTRACT(month FROM u.competencia)::integer],
           EXTRACT(month FROM u.competencia)::integer,
           u.competencia,
           round(sum(u.valor), 2),
           CASE WHEN count(DISTINCT u.bloco) > 1 THEN 'misto' ELSE min(u.bloco) END
      FROM uni u
      LEFT JOIN monde.dem_grupo_tipo gt ON gt.grupo = u.grupo
     GROUP BY u.competencia, u.grupo, u.descricao, gt.tipo
    RETURNING bloco
  )
  SELECT jsonb_build_object(
           'linhas', (SELECT count(*) FROM ins),
           'por_bloco', COALESCE((SELECT jsonb_object_agg(r.bloco, r.n)
                                    FROM (SELECT i.bloco, count(*) AS n FROM ins i GROUP BY i.bloco) r), '{}'::jsonb),
           'linhas_categoria', (SELECT count(*) FROM cat2),
           'linhas_venda', (SELECT count(*) FROM ven),
           'linhas_reembolso', (SELECT count(*) FROM reemb))
    INTO v_cont;

  v_passos := v_passos || jsonb_build_object('montagem', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── Avisos e `completa` (leituras: só contagens e nomes de categoria; nunca nome de pessoa) ─────────────────────────
  SELECT count(*)::integer, COALESCE(jsonb_agg(z.descricao ORDER BY z.descricao) FILTER (WHERE z.rn <= 10), '[]'::jsonb)
    INTO v_sem_cat, v_nomes
    FROM (SELECT d.descricao, row_number() OVER (ORDER BY d.descricao) AS rn
            FROM (SELECT DISTINCT s.descricao FROM monde.sb_demonstrativo s WHERE s.grupo = 'Sem grupo') d) z;

  SELECT count(*)::integer INTO v_n
    FROM monde.dem_venda_produto v
    LEFT JOIN monde.produto_catalogo pc ON pc.id = v.produto_id
   WHERE v.data_venda >= c_ini AND v.data_venda < v_fim AND v.data_venda <= v_hoje AND pc.id IS NULL;

  SELECT count(*)::integer, min(p.data), (count(*) FILTER (WHERE p.motivo = 'inicial'))::integer
    INTO v_pend_n, v_pend_ant, v_pend_ini
    FROM monde.dem_venda_pendencia p;

  SELECT count(*)::integer INTO v_venda_n FROM monde.dem_venda_produto;

  -- revisor-db M-2/B-1: leitura de vendas parada (pendência velha) ou projeção sb_conta parada também não é `completa`.
  SELECT count(*)::integer INTO v_pend_vel
    FROM monde.dem_venda_pendencia p WHERE p.marcado_em < now() - interval '12 hours';
  SELECT max(g.concluida_em) INTO v_proj_em FROM monde.sb_regeneracao g;

  SELECT COALESCE(jsonb_agg(z.tipo ORDER BY z.tipo), '[]'::jsonb) INTO v_desc
    FROM (SELECT DISTINCT r.tipo FROM monde.dem_reembolso r WHERE NOT (r.tipo = ANY (c_tipos_reemb)) LIMIT 10) z;

  SELECT NULLIF(btrim(c.valor), '')::timestamptz INTO v_passada
    FROM monde.ingest_control c WHERE c.chave = 'dem_reemb_passada_completa_em';

  SELECT count(*)::integer INTO v_misto FROM monde.sb_demonstrativo s WHERE s.bloco = 'misto';

  v_completa := v_pend_ini = 0 AND v_pend_vel = 0 AND v_venda_n > 0
                AND COALESCE(v_passada >= now() - interval '6 hours', false)
                AND COALESCE(v_proj_em >= now() - interval '3 hours', false);

  v_av := jsonb_build_object(
    'categorias_sem_grupo', jsonb_build_object('n', v_sem_cat, 'nomes', v_nomes),
    'itens_sem_catalogo', v_n,
    'pendencias_venda', jsonb_build_object('n', v_pend_n, 'mais_antiga', v_pend_ant, 'inicial', v_pend_ini,
                                           'marcadas_ha_mais_de_12h', v_pend_vel),
    'projecao_sb_conta_em', v_proj_em,
    'tipos_reembolso_desconhecidos', v_desc,
    'ultima_passada_reembolso', v_passada,
    'chaves_mistas', v_misto);

  v_passos := v_passos || jsonb_build_object('avisos', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_ms := (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer;

  INSERT INTO monde.sb_regeneracao_demonstrativo (iniciada_em, concluida_em, ms, situacao, completa, contagens, avisos, passos)
  VALUES (v_t0, clock_timestamp(), v_ms, 'ok', v_completa, v_cont, v_av, v_passos)
  RETURNING id INTO v_id;

  RETURN jsonb_build_object('situacao', 'ok', 'regeneracao_id', v_id, 'ms', v_ms, 'completa', v_completa,
                            'contagens', v_cont, 'avisos', v_av, 'passos', v_passos);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.monde_sb_regenerar_demonstrativo() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_regenerar_demonstrativo() TO service_role;

CREATE OR REPLACE FUNCTION public.monde_sb_conferir_demonstrativo()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  c_limite    constant integer := 500;
  v_hoje      date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_mes1      date;
  v_fim       date;
  v_regen     jsonb;
  v_reg       record;
  v_up_n      integer;
  v_up_em     timestamptz;
  v_corte     timestamptz;
  v_itens     jsonb;
  v_tot       integer;
  v_real      integer;
  v_trans     integer;
  v_lista     integer;
  v_fechado   integer;
  v_n_sb      integer;
  v_n_up      integer;
  v_dia_up    date;   -- 0329: dia (SP) da exportação do upload
  v_dia_reg   date;   -- 0329: dia (SP) da regeneração da sombra
BEGIN
  v_mes1 := v_hoje - (EXTRACT(day FROM v_hoje)::integer - 1);
  v_fim := make_date(EXTRACT(year FROM v_hoje)::integer, 12, 1);

  -- Carimbo de frescor das leituras (devolvido em toda situação): agora e a conclusão da última regeneração ok E completa.
  v_regen := jsonb_build_object(
    'agora', clock_timestamp(),
    'ultima_completa_em', (SELECT r.concluida_em FROM monde.sb_regeneracao_demonstrativo r
                            WHERE r.situacao = 'ok' AND r.completa ORDER BY r.id DESC LIMIT 1));

  -- A sombra é UNLOGGED/TRUNCATE: lê sob o lock COMPARTILHADO (o ciclo toma o exclusivo; ocupado => não espera).
  IF NOT pg_try_advisory_xact_lock_shared(4017090) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado', 'regeneracao', v_regen);
  END IF;
  -- Upload em curso (a promoção do Demonstrativo faz TRUNCATE da crua depois de tomar o 4017010): não espera.
  IF NOT pg_try_advisory_xact_lock_shared(4017010) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'upload_em_curso', 'regeneracao', v_regen);
  END IF;

  SELECT r.id, r.iniciada_em INTO v_reg
    FROM monde.sb_regeneracao_demonstrativo r
   WHERE r.situacao = 'ok'
   ORDER BY r.id DESC LIMIT 1;
  IF v_reg.id IS NULL OR NOT EXISTS (SELECT 1 FROM monde.sb_demonstrativo) THEN
    RETURN jsonb_build_object('situacao', 'sem_sombra', 'regeneracao', v_regen);
  END IF;

  SELECT count(*)::integer, max(u.carregado_em) INTO v_up_n, v_up_em FROM raw.demonstrativo_competencia u;
  IF v_up_n = 0 THEN
    RETURN jsonb_build_object('situacao', 'sem_upload', 'regeneracao', v_regen);
  END IF;

  v_corte := LEAST(v_reg.iniciada_em, v_up_em) - interval '30 minutes';
  -- 0329: o upload traz emissão até o DIA da exportação e a sombra corta no dia da regeneração. Conta, venda ou reembolso
  -- com data depois do menor desses dias e até o maior está num lado e não no outro: é trânsito, não divergência real.
  v_dia_up  := ((v_up_em - interval '30 minutes') AT TIME ZONE 'America/Sao_Paulo')::date;
  v_dia_reg := (v_reg.iniciada_em AT TIME ZONE 'America/Sao_Paulo')::date;

  WITH sb AS (
    SELECT s.competencia, s.grupo, s.descricao, sum(s.valor) AS valor
      FROM monde.sb_demonstrativo s GROUP BY 1, 2, 3
  ), up AS (
    -- revisor-db M-3: só a janela da sombra (2024-01 → dez do ano corrente); linha do arquivo fora dela não é divergência
    SELECT u.competencia, u.grupo, u.descricao, sum(u.valor) AS valor
      FROM raw.demonstrativo_competencia u
     WHERE u.competencia >= DATE '2024-01-01' AND u.competencia <= v_fim
     GROUP BY 1, 2, 3
  ), j AS (
    SELECT COALESCE(sb.competencia, up.competencia) AS competencia,
           COALESCE(sb.grupo, up.grupo)             AS grupo,
           COALESCE(sb.descricao, up.descricao)     AS descricao,
           COALESCE(up.valor, 0)                    AS valor_upload,
           COALESCE(sb.valor, 0)                    AS valor_sombra,
           COALESCE(sb.valor, 0) - COALESCE(up.valor, 0) AS dif
      FROM sb
      FULL JOIN up ON up.competencia = sb.competencia AND up.grupo = sb.grupo AND up.descricao = sb.descricao
  ), d AS (
    SELECT * FROM j WHERE abs(j.dif) >= 0.005
  ), tc AS MATERIALIZED (
    -- categoria em trânsito: conta × categoria cuja conta mudou (ou foi excluída) depois do corte, ou cuja emissão cai entre
    -- o dia da exportação do upload e o dia da regeneração (0329)
    SELECT DISTINCT date_trunc('month', s.emissao::timestamp)::date AS competencia, btrim(ct.descricao) AS descricao
      FROM monde.sb_conta s
      JOIN monde.conta_categoria cc ON cc.conta_id = s.id
      JOIN monde.categoria ct       ON ct.id = cc.categoria_id
     WHERE s.emissao IS NOT NULL
       AND (s.atualizado_em > v_corte OR s.excluida_em > v_corte
            OR (s.emissao > LEAST(v_dia_up, v_dia_reg) AND s.emissao <= GREATEST(v_dia_up, v_dia_reg)))
  ), tv AS MATERIALIZED (
    -- venda em trânsito: dia pendente no mês, item do mês lido depois do corte, ou venda com data entre os dois dias (0329)
    SELECT date_trunc('month', p.data::timestamp)::date AS competencia FROM monde.dem_venda_pendencia p
    UNION
    SELECT date_trunc('month', v.data_venda::timestamp)::date FROM monde.dem_venda_produto v
     WHERE v.lido_em > v_corte
        OR (v.data_venda > LEAST(v_dia_up, v_dia_reg) AND v.data_venda <= GREATEST(v_dia_up, v_dia_reg))
  ), tr AS MATERIALIZED (
    -- reembolso em trânsito: item do mês que mudou depois do corte, ou com emissão entre os dois dias (0329)
    SELECT DISTINCT date_trunc('month', r.emissao::timestamp)::date AS competencia
      FROM monde.dem_reembolso r
     WHERE r.mudou_em > v_corte
        OR (r.emissao > LEAST(v_dia_up, v_dia_reg) AND r.emissao <= GREATEST(v_dia_up, v_dia_reg))
  ), cls AS (
    SELECT d.*,
           CASE
             WHEN EXISTS (SELECT 1 FROM monde.sb_lista_nominal_dem l
                           WHERE l.competencia = d.competencia AND l.grupo = d.grupo AND l.descricao = d.descricao
                             AND l.diferenca = round(d.dif, 2))
               THEN 'lista_nominal'
             WHEN EXISTS (SELECT 1 FROM tc WHERE tc.competencia = d.competencia AND tc.descricao = d.descricao)
               OR (d.grupo IN ('Receitas da venda', 'Descontos da venda')
                   AND d.descricao IN ('Comissão', 'Over', 'Taxa DU', 'Taxa RAV', 'Taxa de Serviço', 'Operação própria',
                                       'Desconto', 'Taxa CC DU', 'Taxa CC RAV')
                   AND EXISTS (SELECT 1 FROM tv WHERE tv.competencia = d.competencia))
               OR (d.grupo IN ('Receitas da venda', 'Descontos da venda')
                   AND d.descricao IN ('Reembolso Cliente', 'Reembolso Fornecedor')
                   AND EXISTS (SELECT 1 FROM tr WHERE tr.competencia = d.competencia))
               THEN 'em_transito'
             ELSE 'real'
           END AS classe
      FROM d
  ), o AS (
    -- reais primeiro (o corte do truncamento nunca esconde um real), depois por |diferença| decrescente
    SELECT c.*, row_number() OVER (ORDER BY CASE c.classe WHEN 'real' THEN 0 WHEN 'em_transito' THEN 1 ELSE 2 END,
                                            abs(c.dif) DESC, c.competencia, c.grupo, c.descricao) AS rn
      FROM cls c
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
                    'chave', to_char(o.competencia, 'YYYY-MM') || '|' || o.grupo || '|' || o.descricao,
                    'grao', 'dem_linha_mes',
                    'mes', to_char(o.competencia, 'YYYY-MM'),
                    'classe', o.classe,
                    'lista_nominal', (o.classe = 'lista_nominal'),
                    'valor_upload', o.valor_upload,
                    'valor_sombra', o.valor_sombra,
                    'diferenca', o.dif) ORDER BY o.rn) FILTER (WHERE o.rn <= c_limite), '[]'::jsonb),
         count(*)::integer,
         (count(*) FILTER (WHERE o.classe = 'real'))::integer,
         (count(*) FILTER (WHERE o.classe = 'em_transito'))::integer,
         (count(*) FILTER (WHERE o.classe = 'lista_nominal'))::integer,
         (count(*) FILTER (WHERE o.classe <> 'lista_nominal' AND o.competencia < v_mes1))::integer,
         (SELECT count(*) FROM sb)::integer,
         (SELECT count(*) FROM up)::integer
    INTO v_itens, v_tot, v_real, v_trans, v_lista, v_fechado, v_n_sb, v_n_up
    FROM o;

  RETURN jsonb_build_object(
    'situacao', 'ok',
    'janela', jsonb_build_object('inicio', DATE '2024-01-01', 'fim', v_fim),
    'contagens', jsonb_build_object(
      'linhas_sombra', v_n_sb, 'linhas_upload', v_n_up,
      'por_classe', jsonb_build_object('real', v_real, 'em_transito', v_trans, 'lista_nominal', v_lista),
      'divergencias_mes_fechado', v_fechado,
      'regeneracao_id', v_reg.id, 'upload_carregado_em', v_up_em, 'corte', v_corte),
    'divergentes', v_itens,
    'truncado', v_tot > c_limite,
    'regeneracao', v_regen);
END;
$function$;

REVOKE EXECUTE ON FUNCTION public.monde_sb_conferir_demonstrativo() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_conferir_demonstrativo() TO service_role;

COMMENT ON FUNCTION public.monde_sb_regenerar_demonstrativo() IS
  'v6.6.4: refaz monde.sb_demonstrativo (sombra do Demonstrativo competencia) so da API, janela 2024-01-01 ate dezembro do ano corrente (SP), cortada no DIA da regeneracao (0329: emissao/data da venda <= hoje SP, como o upload, exportado com emissao ate o dia). (1) categorias: sb_conta x conta_categoria x categoria, nao cancelada/excluida, categoria nao repasse, sem par em dem_regra_exclusao (categoria, tipo da conta), mes = emissao, valor +cc.valor (receita) ou -cc.valor (despesa), grupo = dem_categoria_grupo (descricao, natureza) > financeiro.dim_categoria > Sem grupo, tipo = dem_grupo_tipo > natureza; (2) venda: dem_venda_produto x produto_catalogo (operacao = kind operation): Receitas da venda (Comissao, Over, Taxa DU, Taxa RAV, Taxa de Servico so de nao-operacao, Operacao propria so de operacao) e Descontos da venda (Desconto, Taxa CC DU, Taxa CC RAV), mes = data da venda, linha so se algum item contribuiu <> 0; (3) reembolsos por item (Reembolso Cliente se tipo customer, senao Fornecedor; >= 0 Receitas da venda, < 0 Descontos da venda; mes = emissao); agrega por (competencia, grupo, descricao) com bloco misto. TRUNCATE com lock_timeout 5 s (pulado/tabela_em_uso); projecao vazia => pulado antes de tocar a sombra. Log em sb_regeneracao_demonstrativo com avisos e completa (0 pendencias inicial, nenhuma pendencia de venda marcada ha mais de 12 h, dem_venda_produto nao vazia, passada completa de reembolso nas ultimas 6 h, projecao sb_conta regenerada nas ultimas 3 h). Lock 4017090 (try). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao/cron (service_role).';

COMMENT ON FUNCTION public.monde_sb_conferir_demonstrativo() IS
  'v6.6.4: SO LEITURA. Sombra (monde.sb_demonstrativo, da ultima regeneracao ok) x upload (raw.demonstrativo_competencia), FULL JOIN em (competencia, grupo, descricao), ausente = 0, diferenca = sombra - upload, |dif| >= 0,005. Corte = LEAST(iniciada_em da regeneracao, max(carregado_em) do upload) - 30 min. Classe, nesta ordem: lista_nominal (chave em sb_lista_nominal_dem com a MESMA diferenca ao centavo); em_transito (insumo da linha mudou depois do corte: conta x categoria com atualizado_em/excluida_em > corte; venda: dia pendente no mes ou item do mes lido depois do corte; reembolso: item do mes com mudou_em > corte; 0329: conta, venda ou reembolso com data em (LEAST, GREATEST] do dia SP da exportacao do upload (max(carregado_em) - 30 min) e do dia SP da regeneracao); real (o resto; sem tolerancia em R$). Devolve {situacao, janela, contagens, divergentes: [{chave AAAA-MM|grupo|descricao, grao dem_linha_mes, mes, classe, lista_nominal, valor_upload, valor_sombra, diferenca}], truncado, regeneracao: {agora, ultima_completa_em}}: ate 500, reais primeiro e depois por |dif| decrescente. A chave regeneracao vem em TODA situacao (o chamador a retira antes de monde_sb_conferencia_gravar). Sem sombra/upload: situacao sem_sombra | sem_upload; lock da sombra ou do upload ocupado: pulado (motivo lock_ocupado | upload_em_curso). Le sob os locks compartilhados 4017090 e 4017010. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';
