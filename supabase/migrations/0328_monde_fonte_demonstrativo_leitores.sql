-- ---------------------------------------------------------------------------
-- 0328 — feat(v6.6.4): Fonte API — visão de fonte do Demonstrativo por competência e leitores repontados (M6).
--        Schemas `monde` (visão nova) e `financeiro`/`public` (visão e 4 funções redefinidas).
--
-- ADITIVA (declaração prévia, CLAUDE.md "Banco de dados — essência"):
--   • CREATE VIEW monde.vw_fonte_demonstrativo — molde monde.vw_fonte_movimentacao (0325:309): o raw do upload quando a chave
--     de `demonstrativo-competencia` está em `upload`, a cópia monde.api_demonstrativo (0327) quando está em `api`. O filtro
--     não referencia coluna ⇒ one-time filter: só um ramo executa. As 11 colunas do raw, mesmos tipos.
--   • CREATE OR REPLACE VIEW financeiro.vw_dre_competencia — corpo vivo (0260:467) com SÓ o FROM trocado para a visão de
--     fonte; mesmas colunas, nomes, ordem e tipos (`valor` com cast explícito para numeric(18,2): UNION ALL não pode mudar o
--     tipo da coluna da visão).
--   • CREATE OR REPLACE FUNCTION, a partir do CORPO VIVO (pg_get_functiondef de 17/12), trocando SÓ a referência
--     raw.demonstrativo_competencia → monde.vw_fonte_demonstrativo:
--       - public.get_dre_competencia_mensal(integer)      — anos, cobertura_de, cobertura_ate, carregado_em (4 trechos)
--       - public.get_marketing_proporcao_receita(integer) — mês máximo da cobertura (1 trecho)
--       - public.dre_comp_estrutura(integer)               — ano máximo e totais do editor (2 trechos)
--       - public.provisionar_dre_comp_par__nucleo()        — pares da bandeja (1 trecho; COMMENT reafirmado)
--     GRANTs redeclarados idênticos aos vivos.
--   • Ficam NO RAW de propósito (medem o ARQUIVO, não a fonte vigente): status_demonstrativo_competencia,
--     ingestao_soma_por_ano, promover_carga_demonstrativo (TRUNCATE + checksums do upload).
--
-- Efeito com a chave em `upload` (todas as bases nascem e ficam em upload nesta versão): NENHUM — a visão de fonte devolve o
-- raw inteiro e os leitores dão o mesmo resultado (prova: rpc-contrato + comparação antes × depois). Com a chave em `api`
-- (ato do Yan, fora da versão) a DRE por competência, o Marketing (proporção), o editor de estrutura e a bandeja passam a ler a
-- cópia da API; o carimbo (`carregado_em`) vira o início da regeneração promovida (D4), com o texto de hoje.
-- Bloqueio: a promoção da API usa DELETE … WHERE (0327), nunca TRUNCATE — a visão UNION ALL trava os dois ramos no planejamento.
--
-- DOWN: supabase/patches/0328-down-visao-fonte-demonstrativo.sql (corpos vivos de 17/12 + visão original; DROP da visão de fonte).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE VIEW monde.vw_fonte_demonstrativo AS
SELECT r.id, r.arquivo_origem, r.carregado_em, r.tipo, r.grupo, r.descricao, r.ano, r.mes, r.mes_num, r.competencia, r.valor
  FROM raw.demonstrativo_competencia r
 WHERE monde.sb_fonte_de('demonstrativo-competencia') = 'upload'
UNION ALL
SELECT a.id, a.arquivo_origem, a.carregado_em, a.tipo, a.grupo, a.descricao, a.ano, a.mes, a.mes_num, a.competencia, a.valor
  FROM monde.api_demonstrativo a
 WHERE monde.sb_fonte_de('demonstrativo-competencia') = 'api';
REVOKE ALL ON monde.vw_fonte_demonstrativo FROM PUBLIC, anon, authenticated;
COMMENT ON VIEW monde.vw_fonte_demonstrativo IS
  'v6.6.4: fonte vigente do Demonstrativo por competencia: raw.demonstrativo_competencia (upload) quando monde.sb_fonte_de(''demonstrativo-competencia'') = upload; monde.api_demonstrativo (copia promovida da sombra da API, 0327) quando = api. One-time filter: so um ramo executa. Lida por financeiro.vw_dre_competencia, get_dre_competencia_mensal, get_marketing_proporcao_receita, dre_comp_estrutura e provisionar_dre_comp_par__nucleo. Sem acesso direto de anon/authenticated (leitores SECURITY DEFINER / visao do dono).';

CREATE OR REPLACE VIEW financeiro.vw_dre_competencia AS
 SELECT r.id,
    r.tipo,
    r.grupo,
    r.descricao,
    r.ano,
    r.mes_num,
    r.competencia,
    r.valor::numeric(18,2) AS valor,
    p.sub_chave,
    p.rotulo_linha,
    COALESCE(p.excluida, false) AS excluida
   FROM monde.vw_fonte_demonstrativo r
     LEFT JOIN financeiro.dre_comp_par p ON p.grupo_arquivo = r.grupo AND p.descricao_arquivo = r.descricao;
REVOKE ALL ON financeiro.vw_dre_competencia FROM PUBLIC, anon, authenticated;
GRANT SELECT ON financeiro.vw_dre_competencia TO service_role;

CREATE OR REPLACE FUNCTION public.get_dre_competencia_mensal(p_ano integer)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_ult_mes  int;
  v_relacao  text;
  v_mes_corr int;
  v_out      json;
BEGIN
  PERFORM app.exigir_acesso(ARRAY['financeiro/dre']);

  SELECT max(v.mes_num) INTO v_ult_mes
  FROM financeiro.vw_dre_competencia v
  WHERE v.ano = p_ano;

  IF v_ult_mes IS NULL THEN
    v_relacao := 'futuro';   v_mes_corr := NULL;
  ELSIF v_ult_mes >= 12 THEN
    v_relacao := 'fechado';  v_mes_corr := NULL;
  ELSE
    v_relacao := 'corrente'; v_mes_corr := v_ult_mes;
  END IF;

  WITH dado AS (
    SELECT v.grupo, v.descricao, v.mes_num, v.valor, v.sub_chave, v.rotulo_linha, v.excluida
    FROM financeiro.vw_dre_competencia v
    WHERE v.ano = p_ano
  ),
  classificado AS (
    SELECT d.sub_chave, d.rotulo_linha, d.mes_num, d.valor
    FROM dado d
    WHERE d.sub_chave IS NOT NULL AND NOT d.excluida
  ),
  folha_mes AS (
    SELECT c.sub_chave AS folha, c.mes_num, sum(c.valor) AS valor
    FROM classificado c
    GROUP BY 1, 2
  ),
  bloco_mes AS (
    SELECT e.raiz AS chave, f.mes_num, sum(e.coeficiente * f.valor) AS valor
    FROM financeiro.vw_dre_comp_expansao e
    JOIN folha_mes f ON f.folha = e.folha
    GROUP BY 1, 2
  ),
  linha_mes AS (
    SELECT c.sub_chave, c.rotulo_linha, c.mes_num, sum(c.valor) AS valor
    FROM classificado c
    GROUP BY 1, 2, 3
  ),
  destino AS (
    SELECT p.sub_chave, p.rotulo_linha, min(p.ordem) AS ordem
    FROM financeiro.dre_comp_par p
    WHERE p.sub_chave IS NOT NULL AND NOT p.excluida
    GROUP BY 1, 2
  ),
  bandeja_mes AS (
    SELECT d.grupo, d.descricao, d.mes_num, sum(d.valor) AS valor
    FROM dado d
    WHERE d.sub_chave IS NULL AND NOT d.excluida
    GROUP BY 1, 2, 3
  ),
  linhas AS (
    SELECT b.ordem AS o1, 0 AS o2, 0 AS o3,
           json_build_object(
             't',             b.tipo,
             'chave',         b.chave,
             'rotulo',        b.rotulo,
             'estrela',       false,
             'meses',         (SELECT COALESCE(json_agg(COALESCE(bm.valor, 0) ORDER BY g.m), '[]'::json)
                                 FROM generate_series(1, 12) g(m)
                                 LEFT JOIN bloco_mes bm ON bm.chave = b.chave AND bm.mes_num = g.m),
             'prev_corrente', NULL,
             'venc',          0,
             'total',         COALESCE((SELECT sum(bm.valor) FROM bloco_mes bm WHERE bm.chave = b.chave), 0)
           ) AS linha
    FROM financeiro.dre_comp_bloco b
    UNION ALL
    SELECT b.ordem, 1, dt.ordem,
           json_build_object(
             't',             'cat',
             'g',             dt.sub_chave,
             'chave',         dt.sub_chave || ' · ' || dt.rotulo_linha,
             'rotulo',        dt.rotulo_linha,
             'estrela',       false,
             'meses',         (SELECT COALESCE(json_agg(COALESCE(lm.valor, 0) ORDER BY g.m), '[]'::json)
                                 FROM generate_series(1, 12) g(m)
                                 LEFT JOIN linha_mes lm
                                        ON lm.sub_chave = dt.sub_chave
                                       AND lm.rotulo_linha = dt.rotulo_linha
                                       AND lm.mes_num = g.m),
             'prev_corrente', NULL,
             'venc',          0,
             'total',         COALESCE((SELECT sum(lm.valor) FROM linha_mes lm
                                         WHERE lm.sub_chave = dt.sub_chave
                                           AND lm.rotulo_linha = dt.rotulo_linha), 0)
           )
    FROM destino dt
    JOIN financeiro.dre_comp_bloco b ON b.chave = dt.sub_chave
  ),
  bandeja AS (
    SELECT bm.grupo, bm.descricao,
           json_build_object(
             'chave',         bm.grupo || ' · ' || bm.descricao,
             'rotulo',        bm.descricao,
             'grupo_monde',   bm.grupo,
             'meses',         (SELECT COALESCE(json_agg(COALESCE(b2.valor, 0) ORDER BY g.m), '[]'::json)
                                 FROM generate_series(1, 12) g(m)
                                 LEFT JOIN bandeja_mes b2
                                        ON b2.grupo = bm.grupo AND b2.descricao = bm.descricao
                                       AND b2.mes_num = g.m),
             'prev_corrente', NULL,
             'venc',          0,
             'total',         (SELECT sum(b3.valor) FROM bandeja_mes b3
                                WHERE b3.grupo = bm.grupo AND b3.descricao = bm.descricao)
           ) AS item
    FROM (SELECT DISTINCT grupo, descricao FROM bandeja_mes) bm
  ),
  recon AS (
    SELECT
      COALESCE((SELECT round(sum(d.valor) * 100) FROM dado d), 0)::bigint AS base,
      COALESCE((SELECT round(sum(c.valor) * 100) FROM classificado c), 0)::bigint AS linhas,
      COALESCE((SELECT round(sum(d.valor) * 100) FROM dado d
                 WHERE d.sub_chave IS NULL AND NOT d.excluida), 0)::bigint AS bandeja,
      COALESCE((SELECT round(sum(d.valor) * 100) FROM dado d WHERE d.excluida), 0)::bigint AS excluidas
  )
  SELECT json_build_object(
    'ano',             p_ano,
    'hoje',            (now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'relacao',         v_relacao,
    'mes_corrente',    v_mes_corr,
    'token_estrutura', (SELECT max(x) FROM (
                          SELECT max(atualizado_em) AS x FROM financeiro.dre_comp_bloco
                          UNION ALL
                          SELECT max(atualizado_em)      FROM financeiro.dre_comp_par
                        ) t),
    'linhas',          (SELECT COALESCE(json_agg(l.linha ORDER BY l.o1, l.o2, l.o3), '[]'::json) FROM linhas l),
    'bandeja',         (SELECT COALESCE(json_agg(b.item ORDER BY b.grupo, b.descricao), '[]'::json) FROM bandeja b),
    'anos',            (SELECT COALESCE(json_agg(DISTINCT r.ano ORDER BY r.ano), '[]'::json)
                          FROM monde.vw_fonte_demonstrativo r),
    'cobertura_de',    (SELECT min(r.competencia) FROM monde.vw_fonte_demonstrativo r),
    'cobertura_ate',   (SELECT max(r.competencia) FROM monde.vw_fonte_demonstrativo r),
    'carregado_em',    (SELECT max(r.carregado_em) FROM monde.vw_fonte_demonstrativo r),
    'reconciliacao',   (SELECT json_build_object(
                                 'base_centavos',      rc.base,
                                 'linhas_centavos',    rc.linhas,
                                 'bandeja_centavos',   rc.bandeja,
                                 'excluidas_centavos', rc.excluidas,
                                 'fecha',              rc.base = rc.linhas + rc.bandeja + rc.excluidas)
                          FROM recon rc)
  ) INTO v_out;

  RETURN v_out;
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.get_dre_competencia_mensal(integer) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.get_dre_competencia_mensal(integer) TO authenticated, service_role, verificador;

CREATE OR REPLACE FUNCTION public.get_marketing_proporcao_receita(p_ano integer)
 RETURNS json
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_hoje_ano int;
  v_cob      date;
  v_meses    int;
  v_mkt      bigint;
  v_rb       bigint;
  v_pct      numeric;
BEGIN
  PERFORM app.exigir_acesso(ARRAY['marketing/gastos']);

  IF p_ano IS NULL OR p_ano < 2000 OR p_ano > 2100 THEN
    RAISE EXCEPTION 'Ano inválido.';
  END IF;

  v_hoje_ano := extract(year FROM (now() AT TIME ZONE 'America/Sao_Paulo')::date)::int;

  -- Cobertura GLOBAL da base de competência (a mesma de `cobertura_ate` da RPC da DRE).
  SELECT max(r.competencia) INTO v_cob FROM monde.vw_fonte_demonstrativo r;

  -- Janela da grade: ano passado = 12; ano de hoje (ou posterior) = mesFinalCoberto; base vazia = 0.
  IF p_ano < v_hoje_ano THEN
    v_meses := 12;
  ELSIF v_cob IS NULL THEN
    v_meses := 0;
  ELSIF extract(year FROM v_cob)::int > p_ano THEN
    v_meses := 12;
  ELSIF extract(year FROM v_cob)::int < p_ano THEN
    v_meses := 0;
  ELSE
    v_meses := least(greatest(extract(month FROM v_cob)::int, 0), 12);
  END IF;

  IF v_meses > 0 THEN
    -- Marketing: linhas classificadas, não excluídas, do grupo MKT, nos meses da janela.
    SELECT COALESCE(round(sum(v.valor) * 100), 0)::bigint INTO v_mkt
    FROM financeiro.vw_dre_competencia v
    WHERE v.ano = p_ano
      AND v.mes_num BETWEEN 1 AND v_meses
      AND v.sub_chave = 'MKT'
      AND NOT v.excluida;

    -- Receita Bruta (bloco RB_H): combinação linear das folhas da raiz RB_H, nos meses da janela.
    SELECT COALESCE(round(sum(e.coeficiente * v.valor) * 100), 0)::bigint INTO v_rb
    FROM financeiro.vw_dre_comp_expansao e
    JOIN financeiro.vw_dre_competencia v ON v.sub_chave = e.folha
    WHERE e.raiz = 'RB_H'
      AND v.ano = p_ano
      AND v.mes_num BETWEEN 1 AND v_meses
      AND v.sub_chave IS NOT NULL
      AND NOT v.excluida;

    -- Mesma conta de avPercentual(mkt/100, baseAv(rb/100)): base < meio centavo (rb ≤ 0 em
    -- centavos inteiros) → sem ponto.
    IF v_rb > 0 THEN
      v_pct := v_mkt::numeric / v_rb::numeric * 100;
    END IF;
  END IF;

  RETURN json_build_object(
    'ano',          p_ano,
    'mesesCobertos', v_meses,
    'parcial',      (p_ano = v_hoje_ano AND v_meses < 12),
    'coberturaAte', v_cob,
    'pct',          v_pct
  );
END $function$;
REVOKE EXECUTE ON FUNCTION public.get_marketing_proporcao_receita(integer) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.get_marketing_proporcao_receita(integer) TO authenticated, service_role, verificador;

CREATE OR REPLACE FUNCTION public.dre_comp_estrutura(p_ano integer DEFAULT NULL::integer)
 RETURNS json
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_ano int;
BEGIN
  PERFORM app.exigir_acesso(ARRAY['financeiro/dre']);

  v_ano := COALESCE(p_ano, (SELECT max(r.ano) FROM monde.vw_fonte_demonstrativo r));

  RETURN json_build_object(
    'ano_totais', v_ano,
    'totais', (
      SELECT COALESCE(json_object_agg(t.id::text, t.total), '{}'::json)
      FROM (
        SELECT p.id, sum(r.valor) AS total
        FROM financeiro.dre_comp_par p
        JOIN monde.vw_fonte_demonstrativo r
          ON r.grupo = p.grupo_arquivo AND r.descricao = p.descricao_arquivo
        WHERE r.ano = v_ano
        GROUP BY p.id
      ) t
    ),
    'token', (
      SELECT greatest(
        (SELECT max(atualizado_em) FROM financeiro.dre_comp_bloco),
        (SELECT max(atualizado_em) FROM financeiro.dre_comp_par)
      )
    ),
    'blocos', (
      SELECT COALESCE(json_agg(json_build_object(
        'chave', b.chave, 'rotulo', b.rotulo, 'tipo', b.tipo,
        'ordem', b.ordem, 'formula', b.formula, 'nota_estrela', false
      ) ORDER BY b.ordem), '[]'::json)
      FROM financeiro.dre_comp_bloco b
    ),
    -- maps = linhas COM destino (ou excluídas). A bandeja sai separada, abaixo.
    'maps', (
      SELECT COALESCE(json_agg(json_build_object(
        'categoria_id', p.id,
        'nome',         p.grupo_arquivo || ' · ' || p.descricao_arquivo,
        'rotulo',       p.rotulo_linha,
        'bloco_chave',  p.sub_chave,
        'ordem',        p.ordem,
        'nota_estrela', p.nota_estrela,
        'excluida',     p.excluida
      ) ORDER BY p.sub_chave NULLS LAST, p.ordem), '[]'::json)
      FROM financeiro.dre_comp_par p
      WHERE p.sub_chave IS NOT NULL OR p.excluida
    ),
    'bandeja', (
      SELECT COALESCE(json_agg(json_build_object(
        'categoria_id', p.id,
        'nome',         p.grupo_arquivo || ' · ' || p.descricao_arquivo,
        'grupo_monde',  p.grupo_arquivo
      ) ORDER BY p.grupo_arquivo, p.descricao_arquivo), '[]'::json)
      FROM financeiro.dre_comp_par p
      WHERE p.sub_chave IS NULL AND NOT p.excluida
    )
  );
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.dre_comp_estrutura(integer) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.dre_comp_estrutura(integer) TO authenticated, service_role, verificador;

CREATE OR REPLACE FUNCTION public.provisionar_dre_comp_par__nucleo()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_novos int;
BEGIN
  INSERT INTO financeiro.dre_comp_par (grupo_arquivo, descricao_arquivo, sub_chave, rotulo_linha)
  SELECT DISTINCT r.grupo, r.descricao, NULL, r.descricao
  FROM monde.vw_fonte_demonstrativo r
  WHERE NOT EXISTS (
    SELECT 1 FROM financeiro.dre_comp_par p
    WHERE p.grupo_arquivo = r.grupo AND p.descricao_arquivo = r.descricao
  );
  GET DIAGNOSTICS v_novos = ROW_COUNT;

  RETURN jsonb_build_object(
    'novos', v_novos,
    'total', (SELECT count(*) FROM financeiro.dre_comp_par),
    'bandeja', (SELECT count(*) FROM financeiro.dre_comp_par
                 WHERE sub_chave IS NULL AND NOT excluida)
  );
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.provisionar_dre_comp_par__nucleo() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.provisionar_dre_comp_par__nucleo() TO service_role;
COMMENT ON FUNCTION public.provisionar_dre_comp_par__nucleo() IS
  'v6.0.0/M5: NÚCLEO de provisionar_dre_comp_par (0257/0260) — insere, com sub_chave NULL, todo par (grupo, descrição) presente na fonte vigente do Demonstrativo (monde.vw_fonte_demonstrativo, 0328: o upload ou a copia da API, conforme a chave de fonte) e ausente de financeiro.dre_comp_par. Idempotente por construção (NOT EXISTS). SEM exigir_acesso no corpo POR DESENHO (molde <fn>__nucleo, 0121): quem checa financeiro/dre é o WRAPPER público (provisionar_dre_comp_par, mesmo nome/assinatura de sempre) — este núcleo é chamado por ELE e por promover_carga_demonstrativo (RPC de carga, protegida só por GRANT). Protegido só por GRANT: service_role executa (o wrapper, SECURITY DEFINER, e a RPC de carga, também SECURITY DEFINER, alcançam-no como o owner da função, independente de quem fez a requisição original).';
