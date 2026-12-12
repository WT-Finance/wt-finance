-- 0325 — FONTE DO ROLLBACK: corpos VIVOS (pg_get_functiondef) das 7 funções que a 0325 reescreve por CREATE OR REPLACE,
-- lidos do catálogo de PRODUÇÃO em 2026-12-11T19:34:50.827Z, ANTES da aplicação da 0325 (a 0324 já aplicada).
-- Não é migration e não é aplicado por ninguém: é o que se reaplica, à mão, se a 0325 precisar ser desfeita (ordem e DROPs no
-- header da 0325, bloco DOWN). A fonte certa é o catálogo vivo, não a migration de origem (skill banco-e-rpc §5).
-- A ACL de cada função está no comentário acima dela; reaplicar o corpo NÃO repõe grants — os REVOKE/GRANT e o COMMENT vão logo
-- abaixo de cada corpo. Reaplicar com as chaves de fonte TODAS em 'upload' (a 0325 nasce assim).

-- ═════ public.regenerar_fluxo_caixa()  dono=postgres  acl={postgres=X/postgres,service_role=X/postgres}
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
  WITH contas_todas AS (
    SELECT DISTINCT conta FROM raw.lancamentos_movimentacao WHERE conta IS NOT NULL
    UNION
    SELECT DISTINCT conta FROM raw.titulos_em_aberto        WHERE conta IS NOT NULL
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
    SELECT DISTINCT conta FROM raw.lancamentos_movimentacao WHERE conta IS NOT NULL
    UNION
    SELECT DISTINCT conta FROM raw.titulos_em_aberto        WHERE conta IS NOT NULL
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
      SELECT categoria, grupo_categoria FROM raw.lancamentos_movimentacao WHERE categoria IS NOT NULL
      UNION ALL
      SELECT categoria, grupo_categoria FROM raw.titulos_em_aberto        WHERE categoria IS NOT NULL
    ) src
    ORDER BY categoria, (grupo_categoria IS NULL), grupo_categoria DESC
  ) d
  ON CONFLICT (categoria) DO UPDATE SET grupo_categoria = EXCLUDED.grupo_categoria;

  -- 3. Rebuild fato_fluxo
  TRUNCATE financeiro.fato_fluxo RESTART IDENTITY;

  -- 3a. REALIZADO — movimentações com data_movimentacao <= data-base
  INSERT INTO financeiro.fato_fluxo (
    origem, origem_id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao,
    pessoa, descricao, valor, categoria_id, conta_bancaria_id, tipo, data_competencia, pos_corte
  )
  SELECT
    'movimentacao', r.id, r.numero, r.venda_no, r.emissao, r.vencimento, r.liquidacao, r.data_movimentacao,
    r.pessoa, r.descricao, r.valor, dc.id, dcb.id,
    'realizado', r.data_movimentacao, (r.data_movimentacao > v_corte)
  FROM raw.lancamentos_movimentacao r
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
  FROM raw.lancamentos_movimentacao r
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
  FROM raw.titulos_em_aberto r
  LEFT JOIN financeiro.dim_categoria      dc  ON dc.categoria = r.categoria
  LEFT JOIN financeiro.dim_conta_bancaria dcb ON dcb.conta    = r.conta
  WHERE r.vencimento IS NOT NULL;

  SELECT count(*) INTO v_previsto_n FROM financeiro.fato_fluxo WHERE tipo = 'previsto';

  -- Linhas descartadas por data-eixo nula (aviso, nunca silêncio — invariante 3).
  SELECT (SELECT count(*) FROM raw.lancamentos_movimentacao WHERE data_movimentacao IS NULL)
       + (SELECT count(*) FROM raw.titulos_em_aberto        WHERE vencimento        IS NULL)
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
REVOKE EXECUTE ON FUNCTION public.regenerar_fluxo_caixa() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.regenerar_fluxo_caixa() FROM anon;
REVOKE EXECUTE ON FUNCTION public.regenerar_fluxo_caixa() FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.regenerar_fluxo_caixa() FROM ingestor;
GRANT  EXECUTE ON FUNCTION public.regenerar_fluxo_caixa() TO service_role;
REVOKE EXECUTE ON FUNCTION public.regenerar_fluxo_caixa() FROM verificador;

-- ═════ public.promover_carga_operacao(p_checksums jsonb, p_carga_id uuid)  dono=postgres  acl={postgres=X/postgres,service_role=X/postgres,ingestor=X/postgres}
CREATE OR REPLACE FUNCTION public.promover_carga_operacao(p_checksums jsonb, p_carga_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_existente   jsonb;
  v_total_stg   int;
  v_hoje        date := (now() AT TIME ZONE 'America/Sao_Paulo')::date; -- "hoje" SP (skill banco-e-rpc §3)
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

  -- Deriva o FATO a partir do raw — mesmo filtro de lancamentoOperacaoAplicavel (M4): valor,
  -- operação e tipo IN ('Entrada','Saída') são NOT NULL/CHECK em analytics.fato_lancamento_operacao.
  -- status/mes_ano/data_final são DERIVADOS aqui (anexo §6), nunca gravados no raw.
  TRUNCATE analytics.fato_lancamento_operacao;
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
  FROM raw.lancamentos_operacao
  WHERE valor IS NOT NULL AND operacao IS NOT NULL AND tipo IN ('Entrada', 'Saída');

  GET DIAGNOSTICS v_gravadas = ROW_COUNT;
  v_descartadas := v_total_stg - v_gravadas;
  IF v_descartadas > 0 THEN
    v_avisos := v_avisos || format(
      '%s linha(s) do arquivo sem operação, valor ou tipo utilizável (placeholder do scrape ou célula '
      'vazia) não foram gravadas — mesmo critério do parser de cliente anterior.', v_descartadas);
  END IF;

  PERFORM public.regenerar_dim_operacao_weddings();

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
REVOKE EXECUTE ON FUNCTION public.promover_carga_operacao(p_checksums jsonb, p_carga_id uuid) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.promover_carga_operacao(p_checksums jsonb, p_carga_id uuid) FROM anon;
REVOKE EXECUTE ON FUNCTION public.promover_carga_operacao(p_checksums jsonb, p_carga_id uuid) FROM authenticated;
GRANT  EXECUTE ON FUNCTION public.promover_carga_operacao(p_checksums jsonb, p_carga_id uuid) TO ingestor;
GRANT  EXECUTE ON FUNCTION public.promover_carga_operacao(p_checksums jsonb, p_carga_id uuid) TO service_role;
REVOKE EXECUTE ON FUNCTION public.promover_carga_operacao(p_checksums jsonb, p_carga_id uuid) FROM verificador;
COMMENT ON FUNCTION public.promover_carga_operacao(p_checksums jsonb, p_carga_id uuid) IS 'v6.0.0/M5: promove a staging de Lançamentos por Operação para raw.lancamentos_operacao numa transação única e deriva analytics.fato_lancamento_operacao (status/data_final/mes_ano calculados com "hoje" de São Paulo, anexo §6). Esta base não tem checksum monetário no arquivo (contrato §4) — o cruzamento de Vencimento vira ALARME em avisos, nunca RAISE. Idempotente por (base, carga_id) via ingestao.promocao. v6.1.0: propaga operacao_id (0287) e devolve em "operacoes_antes" o conjunto de operações da base ANTES da troca, capturado sob o lock (0288) — o replay devolve o original. SEM exigir_acesso no corpo POR DESENHO: RPC de carga, protegida por GRANT — só service_role executa.';

-- ═════ analytics.regenerar_dim_operacao_weddings()  dono=postgres  acl={postgres=X/postgres}
CREATE OR REPLACE FUNCTION analytics.regenerar_dim_operacao_weddings()
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_count int;
BEGIN
  TRUNCATE analytics.dim_operacao_weddings;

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
REVOKE EXECUTE ON FUNCTION analytics.regenerar_dim_operacao_weddings() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION analytics.regenerar_dim_operacao_weddings() FROM anon;
REVOKE EXECUTE ON FUNCTION analytics.regenerar_dim_operacao_weddings() FROM authenticated;
REVOKE EXECUTE ON FUNCTION analytics.regenerar_dim_operacao_weddings() FROM ingestor;
REVOKE EXECUTE ON FUNCTION analytics.regenerar_dim_operacao_weddings() FROM service_role;
REVOKE EXECUTE ON FUNCTION analytics.regenerar_dim_operacao_weddings() FROM verificador;
COMMENT ON FUNCTION analytics.regenerar_dim_operacao_weddings() IS 'Regenera analytics.dim_operacao_weddings a partir dos lançamentos. NÃO é o ponto de entrada do app: o app chama o wrapper public.regenerar_dim_operacao_weddings() (SECURITY DEFINER, GRANT a service_role), que delega para cá. EXECUTE revogado de PUBLIC na 0269 (v5.10.0/D2-010).';

-- ═════ financeiro.dre_caixa_centro_nucleo(p_ano integer, p_ajuste boolean, p_rateio boolean)  dono=postgres  acl={postgres=X/postgres}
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
  CREATE TEMP TABLE _cc_parte ON COMMIT DROP AS
  SELECT f.id, coalesce(r.centro, 'sem_centro') AS centro, coalesce(r.peso, 1::numeric) AS peso
    FROM _cc_fato f
    LEFT JOIN financeiro.centro_custo_rateio r ON r.numero = f.numero;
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
    'anos_com_centro', (
      SELECT coalesce(json_agg(a ORDER BY a), '[]'::json)
        FROM (SELECT DISTINCT extract(year FROM movimentacao)::int AS a
                FROM raw.lancamentos_centro_custo WHERE movimentacao IS NOT NULL) y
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
REVOKE EXECUTE ON FUNCTION financeiro.dre_caixa_centro_nucleo(p_ano integer, p_ajuste boolean, p_rateio boolean) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION financeiro.dre_caixa_centro_nucleo(p_ano integer, p_ajuste boolean, p_rateio boolean) FROM anon;
REVOKE EXECUTE ON FUNCTION financeiro.dre_caixa_centro_nucleo(p_ano integer, p_ajuste boolean, p_rateio boolean) FROM authenticated;
REVOKE EXECUTE ON FUNCTION financeiro.dre_caixa_centro_nucleo(p_ano integer, p_ajuste boolean, p_rateio boolean) FROM ingestor;
REVOKE EXECUTE ON FUNCTION financeiro.dre_caixa_centro_nucleo(p_ano integer, p_ajuste boolean, p_rateio boolean) FROM service_role;
REVOKE EXECUTE ON FUNCTION financeiro.dre_caixa_centro_nucleo(p_ano integer, p_ajuste boolean, p_rateio boolean) FROM verificador;
COMMENT ON FUNCTION financeiro.dre_caixa_centro_nucleo(p_ano integer, p_ajuste boolean, p_rateio boolean) IS 'v6.5.1 (0308): núcleo INTERNO da DRE de caixa por centro (corpo da 0306) + rateio do CSC (p_rateio). Só os wrappers SECURITY DEFINER get_dre_caixa_centro / get_dre_caixa_centro_rateio o chamam.';

-- ═════ public.get_geral_recebiveis()  dono=postgres  acl={postgres=X/postgres,service_role=X/postgres,authenticated=X/postgres,verificador=X/postgres}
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
  SELECT fc.carga_id, fc.data_posicao, fc.gravado_em
    INTO v_carga_id, v_dp, v_gravado
    FROM financeiro.contas_receber_foto_carga fc
   ORDER BY fc.gravado_em DESC, fc.carga_id DESC
   LIMIT 1;

  -- Sem base: zeros e listas vazias (nunca zero fabricado como se houvesse posição).
  IF v_carga_id IS NULL OR NOT EXISTS (SELECT 1 FROM raw.contas_receber) THEN
    RETURN json_build_object(
      'carga',              NULL::json,
      'inadimplente',       json_build_object('n', 0, 'valor', 0, 'faixas', '[]'::json),
      'historico_desde',    (SELECT min(fc.data_posicao) FROM financeiro.contas_receber_foto_carga fc),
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
      FROM raw.contas_receber r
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
      FROM financeiro.contas_receber_foto_carga fc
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
      LEFT JOIN financeiro.contas_receber_foto f ON f.carga_id = s.carga_id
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
    'historico_desde', (SELECT min(fc.data_posicao) FROM financeiro.contas_receber_foto_carga fc),
    -- Funil da posição atual (raw.contas_receber, a mesma `ab`), em valor_final.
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
REVOKE EXECUTE ON FUNCTION public.get_geral_recebiveis() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.get_geral_recebiveis() FROM anon;
GRANT  EXECUTE ON FUNCTION public.get_geral_recebiveis() TO authenticated;
REVOKE EXECUTE ON FUNCTION public.get_geral_recebiveis() FROM ingestor;
GRANT  EXECUTE ON FUNCTION public.get_geral_recebiveis() TO service_role;
GRANT  EXECUTE ON FUNCTION public.get_geral_recebiveis() TO verificador;
COMMENT ON FUNCTION public.get_geral_recebiveis() IS 'Geral v6.5.0: posição de recebíveis na carga vigente de raw.contas_receber. em_aberto/vencido {n,valor}; inadimplente {n,valor,faixas} (marcação Conferido=Inadimplente); devedores [{pessoa,n,valor,maior_atraso}] (lista completa, do maior valor ao menor; aparo de pessoa de Marketing; Σ n e Σ valor ≡ inadimplente); referencia_semana (a última foto ANTES da semana da posição — pode ser de 2+ semanas atrás —, p/ o Δ; null sem foto anterior); evolucao_semanal [{semana,data_posicao,inadimplente_n,inadimplente_valor,vencido_valor}] (a última foto de cada semana seg–dom, do detalhe contas_receber_foto; semana sem carga não vem); historico_desde. Sem base: carga null, zeros e listas vazias.';

-- ═════ public.monde_sb_saude()  dono=postgres  acl={postgres=X/postgres,service_role=X/postgres}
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
      'operacao',       (SELECT max(k.executada_em) FROM monde.sb_conferencia k WHERE k.base = 'operacao')))
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_saude() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.monde_sb_saude() FROM anon;
REVOKE EXECUTE ON FUNCTION public.monde_sb_saude() FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.monde_sb_saude() FROM ingestor;
GRANT  EXECUTE ON FUNCTION public.monde_sb_saude() TO service_role;
REVOKE EXECUTE ON FUNCTION public.monde_sb_saude() FROM verificador;
COMMENT ON FUNCTION public.monde_sb_saude() IS 'v6.6.3 (M5): SO LEITURA. {agora, regeneracao:{ultimas}, operacao:{ultimas}, conferencias:{fluxo, centro, contas-receber, operacao}}: as 2 regeneracoes mais recentes de cada log (monde.sb_regeneracao e sb_regeneracao_operacao so ganham linha quando RODAM) com {concluida_em, ms, contagens, avisos}, e max(executada_em) de monde.sb_conferencia por base (null se nunca). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role), protegida so por GRANT, service_role-only.';

-- ═════ public.monde_sb_ciclo()  dono=postgres  acl={postgres=X/postgres,service_role=X/postgres}
CREATE OR REPLACE FUNCTION public.monde_sb_ciclo()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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

    -- ┌────────────────────────────────────────────────────────────────────────────────────────────────┐
    -- │ PONTO DE EXTENSÃO (M6b, migration 0325): a promoção `monde_sb_promover()` entra AQUI, só quando  │
    -- │ v_regen é verdadeiro (as duas sombras regeneradas e commitadas junto com este ciclo).            │
    -- └────────────────────────────────────────────────────────────────────────────────────────────────┘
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
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_ciclo() FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.monde_sb_ciclo() FROM anon;
REVOKE EXECUTE ON FUNCTION public.monde_sb_ciclo() FROM authenticated;
REVOKE EXECUTE ON FUNCTION public.monde_sb_ciclo() FROM ingestor;
GRANT  EXECUTE ON FUNCTION public.monde_sb_ciclo() TO service_role;
REVOKE EXECUTE ON FUNCTION public.monde_sb_ciclo() FROM verificador;
COMMENT ON FUNCTION public.monde_sb_ciclo() IS 'v6.6.3 (M6a): ciclo da sombra de hora em hora (job monde-sb-ciclo, minuto 14; ensaio 11/12: tick quente 46 s > teto de 30 s da D4). Lock 4017090 (ocupado => pulado, loga) -> sincroniza a projecao (completa na 1a do dia SP ou projecao vazia; senao incremental) -> marca do espelho (monde.sb_marca) -> regenera as DUAS sombras se a 1a regeneracao do dia SP de alguma ainda nao saiu OU a marca difere da do ultimo ciclo que regenerou; senao sem_mudanca. So avanca a marca se as duas voltaram ok. Log em monde.sb_ciclo. Devolve {situacao, motivo, regenerou, completa, ms, sincronizacao, detalhe}. Sem EXCEPTION WHEN OTHERS: erro reverte o ciclo inteiro. SEM exigir_acesso no corpo POR DESENHO: cron (service_role).';
