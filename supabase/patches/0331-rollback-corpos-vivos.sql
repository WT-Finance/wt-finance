-- 0331 — ROLLBACK MANUAL (NÃO é migration; fica FORA de supabase/migrations/ de propósito).
-- Corpos VIVOS de produção de 21/12/2026 (pg_get_functiondef) das 6 funções que a 0331 reescreve, + REVOKE/GRANT.
-- As funções e tabelas NOVAS da 0331 ficam inertes sem quem as chame (o TS anterior não as chama). A regra 2 sai por
-- DELETE pontual em monde.dem_regra_exclusao (destrutivo: humano em TTY). Depois: regenerar a sombra.
-- Efeito colateral: com o corpo antigo, a coluna passada das linhas NÃO regravadas pela 0331 está defasada; a passada
-- em curso fecha como 'encolheu' (seguro: nada é apagado) e a seguinte volta ao normal.

CREATE OR REPLACE FUNCTION public.monde_dem_reembolso_gravar(p_itens jsonb, p_passada bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_pos     bigint;
  v_campo   text;
  v_grav    integer;
  v_novos   integer;
  v_mudados integer;
BEGIN
  IF p_passada IS NULL THEN
    RAISE EXCEPTION 'PASSADA_OBRIGATORIA: monde_dem_reembolso_gravar exige p_passada' USING ERRCODE = '22023';
  END IF;
  IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: p_itens deve ser um array json' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_itens) AS x WHERE jsonb_typeof(x) <> 'object') THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: todo elemento de p_itens deve ser um objeto json' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('monde.dem_reembolso', 0));

  -- Lista fechada de chaves (sem `description`, de propósito).
  SELECT t.pos, k
    INTO v_pos, v_campo
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_object_keys(t.x) AS k
   WHERE k <> ALL (ARRAY['id', 'tipo', 'valor', 'emissao', 'vencimento']::text[])
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'CHAVE_DESCONHECIDA: item % traz a chave "%", que nao e gravavel em monde.dem_reembolso', v_pos, v_campo
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos,
         CASE
           WHEN NULLIF(btrim(r.id), '')   IS NULL THEN 'id'
           WHEN NULLIF(btrim(r.tipo), '') IS NULL THEN 'tipo'
           WHEN r.valor                   IS NULL THEN 'valor'
           ELSE 'emissao'
         END
    INTO v_pos, v_campo
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_to_record(t.x) AS r(id text, tipo text, valor numeric, emissao date, vencimento date)
   WHERE NULLIF(btrim(r.id), '') IS NULL OR NULLIF(btrim(r.tipo), '') IS NULL OR r.valor IS NULL OR r.emissao IS NULL
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'ITEM_INVALIDO: item % sem o campo obrigatorio (ou com tipo errado) %', v_pos, v_campo USING ERRCODE = '22023';
  END IF;

  -- Mesmo id repetido no payload (a lista pagina por cursor e pode repetir um item entre páginas): vale o ÚLTIMO.
  WITH e AS (
    SELECT DISTINCT ON (r.id) r.id, r.tipo, r.valor, r.emissao, r.vencimento
      FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
           LATERAL jsonb_to_record(t.x) AS r(id text, tipo text, valor numeric, emissao date, vencimento date)
     ORDER BY r.id, t.pos DESC
  ), up AS (
    INSERT INTO monde.dem_reembolso AS d (id, tipo, valor, emissao, vencimento, passada, lido_em, mudou_em)
    SELECT e.id, e.tipo, e.valor, e.emissao, e.vencimento, p_passada, now(), now() FROM e
    ON CONFLICT (id) DO UPDATE SET
      mudou_em   = CASE WHEN (d.tipo, d.valor, d.emissao, d.vencimento)
                              IS DISTINCT FROM (EXCLUDED.tipo, EXCLUDED.valor, EXCLUDED.emissao, EXCLUDED.vencimento)
                        THEN now() ELSE d.mudou_em END,
      tipo       = EXCLUDED.tipo,
      valor      = EXCLUDED.valor,
      emissao    = EXCLUDED.emissao,
      vencimento = EXCLUDED.vencimento,
      passada    = GREATEST(d.passada, EXCLUDED.passada),
      lido_em    = now()
    RETURNING (xmax = 0) AS novo, (mudou_em = now()) AS tocou
  )
  SELECT count(*)::integer, (count(*) FILTER (WHERE novo))::integer, (count(*) FILTER (WHERE NOT novo AND tocou))::integer
    INTO v_grav, v_novos, v_mudados
    FROM up;

  RETURN jsonb_build_object('gravados', v_grav, 'novos', v_novos, 'mudados', v_mudados);
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_dem_reembolso_gravar(jsonb, bigint) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_reembolso_gravar(jsonb, bigint) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_dem_reembolso_fechar_passada(p_passada bigint, p_paginas integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_vistos integer;
  v_total  integer;
  v_rem    integer;
BEGIN
  IF p_passada IS NULL OR p_paginas IS NULL THEN
    RAISE EXCEPTION 'PASSADA_OBRIGATORIA: monde_dem_reembolso_fechar_passada exige p_passada e p_paginas' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('monde.dem_reembolso', 0));

  SELECT (count(*) FILTER (WHERE r.passada = p_passada))::integer, count(*)::integer
    INTO v_vistos, v_total
    FROM monde.dem_reembolso r;

  -- Guarda "encolheu": passada que viu < 90% do que a tabela tem (ou nada) NÃO apaga e NÃO conta como completa.
  IF v_vistos = 0 OR v_vistos < 0.9 * v_total THEN
    RETURN jsonb_build_object('situacao', 'encolheu', 'vistos', v_vistos, 'total', v_total);
  END IF;

  -- O que faltou em DUAS passadas seguidas saiu da lista.
  DELETE FROM monde.dem_reembolso r WHERE r.passada < p_passada - 1;
  GET DIAGNOSTICS v_rem = ROW_COUNT;

  INSERT INTO monde.ingest_control (chave, valor, atualizado_em) VALUES
    ('dem_reemb_passada_completa_em', now()::text,        now()),
    ('dem_reemb_passada_completa',    p_passada::text,    now()),
    ('dem_reemb_paginas_ultima',      p_paginas::text,    now())
  ON CONFLICT (chave) DO UPDATE SET valor = EXCLUDED.valor, atualizado_em = EXCLUDED.atualizado_em;

  RETURN jsonb_build_object('situacao', 'ok', 'removidos', v_rem, 'vistos', v_vistos, 'total', v_total);
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_dem_reembolso_fechar_passada(bigint, integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_reembolso_fechar_passada(bigint, integer) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_dem_venda_substituir(p_de date, p_ate date, p_linhas jsonb, p_inicio_leitura timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_pos       bigint;
  v_campo     text;
  v_dup_n     integer;
  v_dup_id    uuid;
  v_removidas integer;
  v_inseridas integer;
  v_cc        bigint;
  v_cv        bigint;
BEGIN
  IF p_de IS NULL OR p_ate IS NULL THEN
    RAISE EXCEPTION 'INTERVALO_OBRIGATORIO: monde_dem_venda_substituir exige p_de e p_ate' USING ERRCODE = '22023';
  END IF;
  IF p_ate < p_de THEN
    RAISE EXCEPTION 'INTERVALO_INVALIDO: p_ate (%) anterior a p_de (%)', p_ate, p_de USING ERRCODE = '22023';
  END IF;
  IF p_ate - p_de > 31 THEN
    RAISE EXCEPTION 'INTERVALO_GRANDE_DEMAIS: % dias (maximo 32 por substituicao)', p_ate - p_de + 1 USING ERRCODE = '22023';
  END IF;
  IF p_inicio_leitura IS NULL THEN
    RAISE EXCEPTION 'INICIO_LEITURA_OBRIGATORIO: monde_dem_venda_substituir exige p_inicio_leitura' USING ERRCODE = '22023';
  END IF;
  IF p_inicio_leitura > now() + interval '2 minutes' THEN
    RAISE EXCEPTION 'INICIO_LEITURA_NO_FUTURO: p_inicio_leitura (%) esta adiante do relogio do banco', p_inicio_leitura
      USING ERRCODE = '22023';
  END IF;
  IF p_linhas IS NULL OR jsonb_typeof(p_linhas) <> 'array' THEN
    RAISE EXCEPTION 'LINHAS_INVALIDAS: p_linhas deve ser um array json ([] quando o intervalo nao tem venda)' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_linhas) AS x WHERE jsonb_typeof(x) <> 'object') THEN
    RAISE EXCEPTION 'LINHAS_INVALIDAS: todo elemento de p_linhas deve ser um objeto json' USING ERRCODE = '22023';
  END IF;

  -- Trava PRÓPRIA desta base.
  PERFORM pg_advisory_xact_lock(hashtextextended('monde.dem_venda_produto', 0));

  -- Lista FECHADA de chaves: chave que não é coluna seria ignorada em silêncio por jsonb_populate_record.
  SELECT t.pos, k
    INTO v_pos, v_campo
    FROM jsonb_array_elements(p_linhas) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_object_keys(t.x) AS k
   WHERE k NOT IN (SELECT a.attname::text
                     FROM pg_catalog.pg_attribute a
                    WHERE a.attrelid = 'monde.dem_venda_produto'::regclass
                      AND a.attnum > 0 AND NOT a.attisdropped AND a.attname <> 'lido_em')
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'CHAVE_DESCONHECIDA: linha % traz a chave "%", que nao e coluna gravavel de monde.dem_venda_produto', v_pos, v_campo
      USING ERRCODE = '22023';
  END IF;

  -- Obrigatórios, ANTES de gravar, citando só posição e nome do campo (nunca o conteúdo — um NOT NULL vazaria a linha inteira).
  SELECT t.pos,
         CASE
           WHEN r.produto_venda_id IS NULL THEN 'produto_venda_id'
           WHEN r.venda_id         IS NULL THEN 'venda_id'
           WHEN r.data_venda       IS NULL THEN 'data_venda'
           ELSE 'produto_situacao'
         END
    INTO v_pos, v_campo
    FROM jsonb_array_elements(p_linhas) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_populate_record(NULL::monde.dem_venda_produto, t.x) AS r
   WHERE r.produto_venda_id IS NULL OR r.venda_id IS NULL OR r.data_venda IS NULL OR r.produto_situacao IS NULL
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'LINHA_INVALIDA: linha % sem o campo obrigatorio (ou com tipo errado) %', v_pos, v_campo USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_linhas) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_populate_record(NULL::monde.dem_venda_produto, t.x) AS r
   WHERE r.data_venda < p_de OR r.data_venda > p_ate
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'LINHA_FORA_DO_INTERVALO: linha % tem data_venda fora de [%, %]', v_pos, p_de, p_ate USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_linhas) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_populate_record(NULL::monde.dem_venda_produto, t.x) AS r
   WHERE r.produto_situacao NOT IN ('active', 'canceled')
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'SITUACAO_INVALIDA: linha % com produto_situacao diferente de active/canceled', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT count(*), min(d.produto_venda_id::text)::uuid
    INTO v_dup_n, v_dup_id
    FROM (
      SELECT r.produto_venda_id
        FROM jsonb_populate_recordset(NULL::monde.dem_venda_produto, p_linhas) AS r
       GROUP BY r.produto_venda_id
      HAVING count(*) > 1
    ) d;
  IF v_dup_n > 0 THEN
    RAISE EXCEPTION 'ID_REPETIDO: % produto_venda_id repetido(s) no payload (ex.: %)', v_dup_n, v_dup_id USING ERRCODE = '22023';
  END IF;

  -- Apaga o intervalo E os ids do payload (item que mudou de dia colidiria na PK).
  DELETE FROM monde.dem_venda_produto l
   WHERE l.data_venda BETWEEN p_de AND p_ate
      OR l.produto_venda_id IN (
           SELECT r.produto_venda_id FROM jsonb_populate_recordset(NULL::monde.dem_venda_produto, p_linhas) AS r
         );
  GET DIAGNOSTICS v_removidas = ROW_COUNT;

  WITH ins AS (
    INSERT INTO monde.dem_venda_produto (
      produto_venda_id, venda_id, venda_numero, data_venda, produto_id, produto_situacao, comissao, over_valor,
      taxa_du, taxa_rav, taxa_cc_du, taxa_cc_rav, desconto, valor_total, taxa_servico
    )
    SELECT r.produto_venda_id, r.venda_id, r.venda_numero, r.data_venda, r.produto_id, r.produto_situacao,
           COALESCE(r.comissao, 0), COALESCE(r.over_valor, 0), COALESCE(r.taxa_du, 0), COALESCE(r.taxa_rav, 0),
           COALESCE(r.taxa_cc_du, 0), COALESCE(r.taxa_cc_rav, 0), COALESCE(r.desconto, 0), COALESCE(r.valor_total, 0),
           COALESCE(r.taxa_servico, 0)
      FROM jsonb_populate_recordset(NULL::monde.dem_venda_produto, p_linhas) AS r
    RETURNING comissao, valor_total
  )
  SELECT count(*), round(COALESCE(sum(comissao), 0) * 100)::bigint, round(COALESCE(sum(valor_total), 0) * 100)::bigint
    INTO v_inseridas, v_cc, v_cv
    FROM ins;

  -- Só limpa o que foi marcado ATÉ o início da leitura: marca feita durante a leitura sobrevive e vira releitura.
  DELETE FROM monde.dem_venda_pendencia pd
   WHERE pd.data BETWEEN p_de AND p_ate AND pd.marcado_em <= p_inicio_leitura;

  RETURN jsonb_build_object('removidas', v_removidas, 'inseridas', v_inseridas,
                            'centavos_comissao', v_cc, 'centavos_valor_total', v_cv);
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_dem_venda_substituir(date, date, jsonb, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_venda_substituir(date, date, jsonb, timestamptz) TO service_role;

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

CREATE OR REPLACE FUNCTION public.monde_ct_podar()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_ent integer;
  v_cnf integer;
  v_div integer;
BEGIN
  DELETE FROM monde.conta_webhook_entrega w WHERE w.recebida_em < now() - interval '30 days';
  GET DIAGNOSTICS v_ent = ROW_COUNT;

  -- + parada há 90 dias (revisor-db B1): carga que nunca teve conferência completa (substituída por outra) não fica
  -- para sempre.
  DELETE FROM monde.contas_divergencia d
   WHERE EXISTS (SELECT 1 FROM monde.contas_conferencia k
                  WHERE k.base = d.base AND k.carga_id = d.carga_id AND k.situacao = 'completa'
                    AND k.executada_em < now() - interval '30 days')
      OR d.atualizado_em < now() - interval '90 days';
  GET DIAGNOSTICS v_div = ROW_COUNT;

  DELETE FROM monde.contas_conferencia k WHERE k.executada_em < now() - interval '180 days';
  GET DIAGNOSTICS v_cnf = ROW_COUNT;

  RETURN jsonb_build_object('webhook_entregas', v_ent, 'conferencias', v_cnf, 'divergencias', v_div);
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_podar() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_podar() TO service_role;

