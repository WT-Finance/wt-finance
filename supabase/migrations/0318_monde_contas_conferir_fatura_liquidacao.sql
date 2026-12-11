-- ---------------------------------------------------------------------------
-- 0318 — fix(v6.6.2): Fonte API, etapa 2 — na conferência da Movimentação, a fatura de cartão paga com MAIS de um
--        movimento passa a ser expandida nas compras NA DATA DE LIQUIDAÇÃO da fatura (como o arquivo faz), e linha de
--        soma 0,00 de um lado contra ausência do outro deixa de ser divergência
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ — `CREATE OR REPLACE` de UMA RPC existente, `public.monde_ct_conferir(text, integer)`, com o corpo
--     COPIADO LITERALMENTE da 0316 (conferido IDÊNTICO ao corpo vivo em 11/12 antes de escrever) e duas mudanças, ambas
--     só no ramo da Movimentação, marcadas `-- 0318`:
--       1. CTE `linhas`, ramo "fatura com mais de um movimento": deixa de ser (número da fatura, data de cada movimento,
--          valor do movimento) e passa a ser (número da compra, LIQUIDAÇÃO da fatura, valor do item), uma vez por fatura,
--          quando a liquidação cai na janela do arquivo. Fatura com mais de um movimento e SEM liquidação (aberta, paga em
--          parte) segue como antes — não há prova de como o arquivo a mostra.
--       2. CTE `c2`: `igual` também quando um lado está ausente e o outro soma 0,00 (sem efeito financeiro); soma NULL do
--          lado presente não conta como zero. Limite declarado: compara a soma LÍQUIDA por (número, dia), como os dois
--          lados presentes já comparavam — um lançamento e o estorno dele no mesmo dia, ambos faltando de um lado, não
--          aparecem (o mesmo vale hoje quando os dois lados estão presentes).
--       3. Nos DOIS ramos que expandem fatura nas compras: sai o item cuja "compra" é OUTRA fatura (saldo transportado de
--          uma fatura para a seguinte). Prova: o arquivo NUNCA traz número de fatura — 0 das 895 faturas liquidadas na
--          janela têm o número no arquivo; os 4 itens desse tipo na janela viravam "só API" sem par.
--     REVOKE/GRANT/COMMENT reemitidos (COMMENT atualizado). Nenhuma tabela, coluna, dado ou outra função é tocada.
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL: assinatura e formato do retorno iguais; a única consumidora é o código da
--     própria v6.6.2 (`src/lib/monde/contas/conferencia.ts`), ainda não implantado; os crons de contas seguem INATIVOS.
--   • POR QUE EXISTE (medido na conferência real de 11/12, depois da 0315/0317): o "resíduo declarado" do ADR-0187 (regra 5)
--     eram 407 das 523 divergências da Movimentação, e a conferência de produção as classificaria como REAIS (a conta
--     existe e não há alteração depois do corte) — o alarme da Movimentação abriria no 1º dia e nunca resolveria.
--     Medição só leitura (`m7-fatura-multi.mjs`): expandindo as 22 faturas multi-movimento da janela nas compras na data de
--     liquidação, 379 de 380 linhas casam ao centavo com o upload (a que sobra é um estorno que o arquivo põe na data do
--     próprio estorno). Para a fatura de UM movimento a regra atual já equivale: nas 873 da janela, a data do movimento é
--     sempre a da liquidação. Conta que não é fatura segue na data do movimento (o arquivo usa a data do movimento em
--     130 de 141 contas de um movimento com data ≠ liquidação). Linhas de 0,00: o arquivo às vezes traz (22 grupos número ×
--     dia só de zeros) e às vezes não (9 contas de valor 0,00 com movimento 0,00 só na API) — sem dinheiro em jogo, a
--     ausência de um lado não é divergência.
--   • RPC DE MÁQUINA: sem `app.exigir_acesso` (quem chama é `/api/monde/ingest`, service_role); `SET search_path = ''`.
--   • DOWN (manual — comentário `--`): reaplicar o bloco `monde_ct_conferir` da 0316 (CREATE OR REPLACE + REVOKE/GRANT/COMMENT).
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.monde_ct_conferir(p_base text, p_folga_min integer DEFAULT 5)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_folga   integer := COALESCE(p_folga_min, 5);
  v_carga   uuid;
  v_t       timestamptz;
  v_inicio  date;
  v_fim     date;
  v_tit_up  integer;
  v_tit_api integer;
  v_ig      integer;
  v_div     integer;
  v_lista   jsonb;
  v_varr    jsonb;
  v_fila0   integer;
  v_fila1   integer;
  v_falha   integer;
  v_portao  jsonb;
  v_sem_leit integer;
  v_antes    integer;
  v_dias_sem jsonb;
  v_sem_det  integer;
  v_sem_cta  integer;
  v_fila_jan integer;
  v_fila_jan_falha integer;
  v_multi    integer;
BEGIN
  IF p_base IS NULL OR NOT (p_base = ANY (ARRAY['lancamentos-aberto', 'lancamentos-movimentacao', 'contas-receber']::text[])) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base conferivel (lancamentos-aberto, lancamentos-movimentacao, contas-receber)', p_base
      USING ERRCODE = '22023';
  END IF;
  IF v_folga < 0 OR v_folga > 10080 THEN
    RAISE EXCEPTION 'FOLGA_INVALIDA: p_folga_min deve estar entre 0 e 10080 (recebido %)', v_folga USING ERRCODE = '22023';
  END IF;

  -- Última carga APLICADA da base. Desempate fechado: nunca deixar a escolha ao plano.
  SELECT c.carga_id, COALESCE(c.extraido_em, c.concluido_em) INTO v_carga, v_t
    FROM ingestao.carga c
   WHERE c.base = p_base AND c.status = 'aplicada'
   ORDER BY c.concluido_em DESC NULLS LAST, c.recebido_em DESC, c.carga_id DESC
   LIMIT 1;
  IF v_carga IS NULL THEN
    RETURN jsonb_build_object('situacao', 'sem_carga');
  END IF;

  IF EXISTS (SELECT 1 FROM monde.contas_conferencia k
              WHERE k.base = p_base AND k.carga_id = v_carga AND k.situacao = 'completa') THEN
    RETURN jsonb_build_object('situacao', 'ja_conferida',
                              'carga', jsonb_build_object('carga_id', v_carga, 't_upload', v_t));
  END IF;

  -- Portão (dados para o TS): última varredura `abertas` COMPLETA e tamanho da fila de prioridade 0.
  SELECT jsonb_build_object('id', v.id, 'iniciada_em', v.iniciada_em, 'concluida_em', v.concluida_em) INTO v_varr
    FROM monde.conta_varredura v
   WHERE v.tipo = 'abertas' AND v.concluida_em IS NOT NULL
   ORDER BY v.iniciada_em DESC, v.id DESC LIMIT 1;
  -- fila_prioridade_1 = histórico ainda pendente (M6: o TS não declara portão verde com o histórico incompleto);
  -- fila_com_falha = itens com 5+ falhas (M5: o TS decide se seguram o portão).
  SELECT count(*) FILTER (WHERE f.prioridade = 0), count(*) FILTER (WHERE f.prioridade = 1),
         count(*) FILTER (WHERE f.tentativas >= 5)
    INTO v_fila0, v_fila1, v_falha
    FROM monde.conta_fila f;
  v_portao := jsonb_build_object('varredura_abertas', v_varr, 'fila_prioridade_0', v_fila0,
                                 'fila_prioridade_1', v_fila1, 'fila_com_falha', v_falha);

  -- ── Em aberto: universo inteiro (sem janela), arquivo Σ valor por numero × espelho de contas abertas ──
  IF p_base = 'lancamentos-aberto' THEN
    WITH arq AS (
      SELECT btrim(u.numero) AS k, min(u.vencimento) AS data, sum(u.valor) AS valor
        FROM raw.titulos_em_aberto u
       WHERE u.numero IS NOT NULL AND btrim(u.numero) <> ''
       GROUP BY 1
    ), cv AS (
      SELECT c.id, c.numero, c.vencimento,
             CASE
               WHEN count(cc.conta_id) = 0
                 THEN CASE c.natureza WHEN 'credit' THEN c.valor_final ELSE -c.valor_final END
               WHEN count(cc.conta_id) FILTER (WHERE cat.id IS NULL) > 0 THEN NULL
               ELSE sum(CASE cat.natureza WHEN 'revenue' THEN cc.valor ELSE -cc.valor END)
             END AS v
        FROM monde.conta c
        LEFT JOIN monde.conta_categoria cc ON cc.conta_id = c.id
        LEFT JOIN monde.categoria cat ON cat.id = cc.categoria_id
       WHERE c.excluida_em IS NULL AND NOT c.cancelada AND c.liquidacao IS NULL
         AND c.tipo <> 'credit_card_invoice' AND c.numero IS NOT NULL
         AND (c.valor_final IS DISTINCT FROM 0 OR EXISTS (SELECT 1 FROM monde.conta_categoria k WHERE k.conta_id = c.id))
       GROUP BY c.id
    ), esp AS (
      SELECT cv.numero AS k, min(cv.vencimento) AS data,
             CASE WHEN bool_or(cv.v IS NULL) THEN NULL ELSE sum(cv.v) END AS valor
        FROM cv GROUP BY 1
    ), cmp AS (
      SELECT COALESCE(a.k, e.k) AS k, COALESCE(a.data, e.data) AS data,
             a.valor AS val_up, e.valor AS val_api, a.k IS NOT NULL AS no_up, e.k IS NOT NULL AS no_api
        FROM arq a FULL JOIN esp e ON e.k = a.k
    ), c2 AS (
      SELECT cmp.*, (cmp.no_up AND cmp.no_api AND COALESCE(cmp.val_up = cmp.val_api, false)) AS igual FROM cmp
    ), dv AS (
      SELECT c2.*, row_number() OVER (ORDER BY abs(COALESCE(c2.val_up, 0) - COALESCE(c2.val_api, 0)) DESC, c2.k) AS rn
        FROM c2 WHERE NOT c2.igual
    )
    SELECT (SELECT count(*) FROM arq), (SELECT count(*) FROM esp),
           (SELECT count(*) FROM c2 WHERE c2.igual), (SELECT count(*) FROM dv),
           (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                     'chave', d.k, 'numero', d.k, 'data', d.data,
                     'valor_upload', d.val_up, 'valor_api', d.val_api,
                     'contas', COALESCE(p.contas_ids, '{}'::uuid[]),
                     'alteracao', CASE WHEN p.alt_fim IS NULL THEN NULL
                                       ELSE jsonb_build_object('inicio', p.alt_inicio, 'fim', p.alt_fim, 'fonte', p.alt_fonte) END,
                     'detalhe_lido_em', p.det_lido_em) ORDER BY d.rn), '[]'::jsonb)
              FROM dv d LEFT JOIN LATERAL monde.ct_prova(d.k) p ON true
             WHERE d.rn <= 2000)
      INTO v_tit_up, v_tit_api, v_ig, v_div, v_lista;

  -- ── Contas a receber: título a título, janela = [min, max] de vencimento do arquivo ──
  ELSIF p_base = 'contas-receber' THEN
    SELECT min(u.vencimento), max(u.vencimento) INTO v_inicio, v_fim FROM raw.contas_receber u;

    WITH arq AS (
      SELECT btrim(u.numero) AS k, min(u.vencimento) AS data, sum(u.valor_final) AS valor
        FROM raw.contas_receber u
       WHERE u.numero IS NOT NULL AND btrim(u.numero) <> ''
       GROUP BY 1
    ), esp AS (
      SELECT c.numero AS k, min(c.vencimento) AS data,
             CASE WHEN bool_or(c.valor_final IS NULL) THEN NULL ELSE sum(c.valor_final) END AS valor
        FROM monde.conta c
       WHERE c.natureza = 'credit' AND NOT c.cancelada AND c.excluida_em IS NULL
         AND c.vencimento BETWEEN v_inicio AND v_fim AND c.numero IS NOT NULL
       GROUP BY 1
    ), cmp AS (
      SELECT COALESCE(a.k, e.k) AS k, COALESCE(a.data, e.data) AS data,
             a.valor AS val_up, e.valor AS val_api, a.k IS NOT NULL AS no_up, e.k IS NOT NULL AS no_api
        FROM arq a FULL JOIN esp e ON e.k = a.k
    ), c2 AS (
      SELECT cmp.*, (cmp.no_up AND cmp.no_api AND COALESCE(cmp.val_up = cmp.val_api, false)) AS igual FROM cmp
    ), dv AS (
      SELECT c2.*, row_number() OVER (ORDER BY abs(COALESCE(c2.val_up, 0) - COALESCE(c2.val_api, 0)) DESC, c2.k) AS rn
        FROM c2 WHERE NOT c2.igual
    )
    SELECT (SELECT count(*) FROM arq), (SELECT count(*) FROM esp),
           (SELECT count(*) FROM c2 WHERE c2.igual), (SELECT count(*) FROM dv),
           (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                     'chave', d.k, 'numero', d.k, 'data', d.data,
                     'valor_upload', d.val_up, 'valor_api', d.val_api,
                     'contas', COALESCE(p.contas_ids, '{}'::uuid[]),
                     'alteracao', CASE WHEN p.alt_fim IS NULL THEN NULL
                                       ELSE jsonb_build_object('inicio', p.alt_inicio, 'fim', p.alt_fim, 'fonte', p.alt_fonte) END,
                     'detalhe_lido_em', p.det_lido_em) ORDER BY d.rn), '[]'::jsonb)
              FROM dv d LEFT JOIN LATERAL monde.ct_prova(d.k) p ON true
             WHERE d.rn <= 2000)
      INTO v_tit_up, v_tit_api, v_ig, v_div, v_lista;

  -- ── Movimentação: janela = [min, max] de data_movimentacao do arquivo; Σ valor por (numero, data) ──
  ELSE
    SELECT min(u.data_movimentacao), max(u.data_movimentacao) INTO v_inicio, v_fim FROM raw.lancamentos_movimentacao u;

    WITH arq AS (
      SELECT btrim(u.numero) AS numero, u.data_movimentacao AS data, sum(u.valor) AS valor
        FROM raw.lancamentos_movimentacao u
       WHERE u.numero IS NOT NULL AND btrim(u.numero) <> '' AND u.data_movimentacao IS NOT NULL
       GROUP BY 1, 2
    ), mv AS (
      -- Fora: contrapartida (transferência) e movimento de conta de cartão (é movement.id de alguma fatura).
      SELECT m.id, m.data, m.valor
        FROM monde.movimentacao m
       WHERE m.excluida_em IS NULL AND m.data BETWEEN v_inicio AND v_fim AND m.contrapartida_id IS NULL
         AND NOT EXISTS (SELECT 1 FROM monde.conta_cartao_item ci WHERE ci.movimento_id = m.id)
    ), lig AS (
      SELECT mv.data, mv.valor, c.id AS conta_id, c.numero, c.tipo
        FROM mv
        JOIN monde.conta_movimento cm ON cm.movimento_id = mv.id
        JOIN monde.conta c ON c.id = cm.conta_id
    ), nmov AS (
      SELECT cm.conta_id, count(*) AS n
        FROM monde.conta_movimento cm
       WHERE cm.conta_id IN (SELECT l.conta_id FROM lig l WHERE l.tipo = 'credit_card_invoice')
       GROUP BY 1
    ), linhas AS (
      -- conta normal: (numero da conta, data, valor do movimento)
      SELECT l.numero, l.data, l.valor FROM lig l WHERE l.tipo <> 'credit_card_invoice'
      UNION ALL
      -- 0318: fatura com mais de um movimento e LIQUIDADA na janela: expande nas compras (numero da compra, data de
      -- LIQUIDAÇÃO da fatura, valor do item), uma vez por fatura — é como o arquivo a mostra (379/380 linhas, 11/12).
      -- (A fatura de UM movimento, abaixo, usa a data do MOVIMENTO: nas 873 da janela ela é sempre a da liquidação — se um
      -- dia divergirem, unificar os dois ramos em COALESCE(f.liquidacao, l.data); revisor-db 0318 B3.)
      SELECT COALESCE(cp.numero, f.numero), f.liquidacao, ci.valor
        FROM (SELECT DISTINCT l.conta_id FROM lig l JOIN nmov n ON n.conta_id = l.conta_id
               WHERE l.tipo = 'credit_card_invoice' AND n.n > 1) x
        JOIN monde.conta f ON f.id = x.conta_id
        JOIN monde.conta_cartao_item ci ON ci.fatura_id = f.id
        LEFT JOIN monde.conta cp ON cp.id = ci.conta_id
       WHERE f.liquidacao BETWEEN v_inicio AND v_fim  -- 0318
         AND cp.tipo IS DISTINCT FROM 'credit_card_invoice'  -- 0318: saldo transportado de outra fatura não é linha do arquivo
      UNION ALL
      -- 0318: fatura com mais de um movimento SEM liquidação (aberta, paga em parte): (numero da fatura, data, valor) como
      -- antes — sem prova de como o arquivo a mostra. Liquidada FORA da janela não entra (o arquivo a põe na liquidação).
      SELECT l.numero, l.data, l.valor FROM lig l JOIN nmov n ON n.conta_id = l.conta_id
        JOIN monde.conta f ON f.id = l.conta_id
       WHERE l.tipo = 'credit_card_invoice' AND n.n > 1
         AND f.liquidacao IS NULL  -- 0318
      UNION ALL
      -- fatura com UM movimento: expande nas compras (numero da compra, data do movimento, valor do item)
      SELECT COALESCE(cp.numero, l.numero), l.data, ci.valor
        FROM lig l
        JOIN nmov n ON n.conta_id = l.conta_id AND n.n = 1
        JOIN monde.conta_cartao_item ci ON ci.fatura_id = l.conta_id
        LEFT JOIN monde.conta cp ON cp.id = ci.conta_id
       WHERE l.tipo = 'credit_card_invoice'
         AND cp.tipo IS DISTINCT FROM 'credit_card_invoice'  -- 0318: saldo transportado de outra fatura não é linha do arquivo
    ), esp AS (
      SELECT x.numero, x.data, sum(x.valor) AS valor
        FROM linhas x WHERE x.numero IS NOT NULL GROUP BY 1, 2
    ), cmp AS (
      SELECT COALESCE(a.numero, e.numero) AS numero, COALESCE(a.data, e.data) AS data,
             a.valor AS val_up, e.valor AS val_api, a.numero IS NOT NULL AS no_up, e.numero IS NOT NULL AS no_api
        FROM arq a FULL JOIN esp e ON e.numero = a.numero AND e.data = a.data
    ), c2 AS (
      SELECT cmp.*, (cmp.no_up AND cmp.no_api AND COALESCE(cmp.val_up = cmp.val_api, false))
                 -- 0318: um lado ausente e o outro somando 0,00 — sem efeito financeiro, não é divergência. Soma NULL do
                 -- lado presente NÃO conta como zero (revisor-db 0318 B1); o resultado nunca é NULL (COALESCE).
                 OR COALESCE(NOT (cmp.no_up AND cmp.no_api)
                             AND (NOT cmp.no_up OR cmp.val_up = 0) AND (NOT cmp.no_api OR cmp.val_api = 0), false) AS igual
        FROM cmp
    ), dv AS (
      SELECT c2.*, row_number() OVER (ORDER BY abs(COALESCE(c2.val_up, 0) - COALESCE(c2.val_api, 0)) DESC, c2.numero, c2.data) AS rn
        FROM c2 WHERE NOT c2.igual
    )
    SELECT (SELECT count(*) FROM arq), (SELECT count(*) FROM esp),
           (SELECT count(*) FROM c2 WHERE c2.igual), (SELECT count(*) FROM dv),
           (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                     'chave', d.numero || '|' || to_char(d.data, 'YYYY-MM-DD'), 'numero', d.numero, 'data', d.data,
                     'valor_upload', d.val_up, 'valor_api', d.val_api,
                     'contas', COALESCE(p.contas_ids, '{}'::uuid[]),
                     'alteracao', CASE WHEN p.alt_fim IS NULL THEN NULL
                                       ELSE jsonb_build_object('inicio', p.alt_inicio, 'fim', p.alt_fim, 'fonte', p.alt_fonte) END,
                     'detalhe_lido_em', p.det_lido_em) ORDER BY d.rn), '[]'::jsonb)
              FROM dv d LEFT JOIN LATERAL monde.ct_prova(d.numero, true) p ON true
             WHERE d.rn <= 2000)
      INTO v_tit_up, v_tit_api, v_ig, v_div, v_lista;

    -- Portão da Movimentação: dias da janela sem leitura completa (ou lidos ANTES de T_upload), movimentos sem detalhe
    -- e movimentos sem conta ligada (nem contrapartida nem cartão), e a fila de contas liquidadas na janela.
    IF v_inicio IS NOT NULL THEN
      SELECT count(*) FILTER (WHERE d.data IS NULL), count(*) FILTER (WHERE d.lida_em < v_t)
        INTO v_sem_leit, v_antes
        FROM generate_series(v_inicio::timestamp, v_fim::timestamp, interval '1 day') AS g
        LEFT JOIN monde.movimentacao_dia d ON d.data = g::date;
      SELECT COALESCE(jsonb_agg(z.dia ORDER BY z.dia), '[]'::jsonb) INTO v_dias_sem
        FROM (
          SELECT g::date AS dia
            FROM generate_series(v_inicio::timestamp, v_fim::timestamp, interval '1 day') AS g
            LEFT JOIN monde.movimentacao_dia d ON d.data = g::date
           WHERE d.data IS NULL
           ORDER BY 1 LIMIT 40
        ) z;
      -- Sem detalhe E sem ligação: o movimento que o detalhe de uma conta (movements[]) ou de uma fatura
      -- (credit_card_items[].movement) já liga não precisa do próprio detalhe — só o solto precisa (transferência?).
      SELECT count(*) INTO v_sem_det
        FROM monde.movimentacao m
       WHERE m.excluida_em IS NULL AND m.data BETWEEN v_inicio AND v_fim AND m.detalhe_lido_em IS NULL
         AND NOT EXISTS (SELECT 1 FROM monde.conta_movimento cm WHERE cm.movimento_id = m.id)
         AND NOT EXISTS (SELECT 1 FROM monde.conta_cartao_item ci WHERE ci.movimento_id = m.id);
      SELECT count(*) INTO v_sem_cta
        FROM monde.movimentacao m
       WHERE m.excluida_em IS NULL AND m.data BETWEEN v_inicio AND v_fim AND m.detalhe_lido_em IS NOT NULL
         AND m.contrapartida_id IS NULL
         AND NOT EXISTS (SELECT 1 FROM monde.conta_cartao_item ci WHERE ci.movimento_id = m.id)
         AND NOT EXISTS (SELECT 1 FROM monde.conta_movimento cm WHERE cm.movimento_id = m.id);
      SELECT count(*), count(*) FILTER (WHERE f.tentativas >= 5) INTO v_fila_jan, v_fila_jan_falha
        FROM monde.conta_fila f JOIN monde.conta c ON c.id = f.conta_id
       WHERE c.liquidacao BETWEEN v_inicio AND v_fim;
      -- Movimento ligado a MAIS de uma conta (pagamento em lote): o valor se repete em cada conta na soma — diagnóstico
      -- (revisor-db M7), a regra não muda aqui.
      SELECT count(*) INTO v_multi
        FROM (SELECT cm.movimento_id
                FROM monde.conta_movimento cm JOIN monde.movimentacao m ON m.id = cm.movimento_id
               WHERE m.excluida_em IS NULL AND m.data BETWEEN v_inicio AND v_fim
               GROUP BY cm.movimento_id HAVING count(*) > 1) z;
    END IF;
    v_portao := v_portao || jsonb_build_object(
      'dias_sem_leitura', COALESCE(v_sem_leit, 0), 'dias_sem_leitura_amostra', COALESCE(v_dias_sem, '[]'::jsonb),
      'dias_lidos_antes_de_t_upload', COALESCE(v_antes, 0),
      'movimentos_sem_detalhe', COALESCE(v_sem_det, 0), 'movimentos_sem_conta', COALESCE(v_sem_cta, 0),
      'fila_contas_liquidadas_na_janela', COALESCE(v_fila_jan, 0),
      'fila_contas_liquidadas_na_janela_com_falha', COALESCE(v_fila_jan_falha, 0),
      'movimentos_multi_conta', COALESCE(v_multi, 0));
  END IF;

  RETURN jsonb_build_object(
    'situacao', 'pronta',
    'carga', jsonb_build_object('carga_id', v_carga, 't_upload', v_t),
    'folga_min', v_folga,
    'corte', v_t - make_interval(mins => v_folga),
    'janela', jsonb_build_object('inicio', v_inicio, 'fim', v_fim),
    'portao', v_portao,
    'contagens', jsonb_build_object('titulos_upload', v_tit_up, 'titulos_api', v_tit_api, 'iguais', v_ig, 'divergentes', v_div),
    'divergentes', v_lista,
    'truncado', v_div > 2000
  );
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_conferir(text, integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_conferir(text, integer) TO service_role;
COMMENT ON FUNCTION public.monde_ct_conferir(text, integer) IS
  'v6.6.2: conferencia FASE 1, SO LEITURA (STABLE). Base = lancamentos-aberto | lancamentos-movimentacao | contas-receber. Compara o arquivo da ultima carga aplicada com o espelho na MESMA janela e devolve {situacao sem_carga|ja_conferida|pronta, carga, corte (T_upload - folga), janela, portao, contagens, divergentes (teto 2000, truncado), ...} para o TS decidir portao e classificacao. Divergente = {chave, numero, data, valor_upload, valor_api, contas (ids de todas as contas com o numero), alteracao {inicio, fim, fonte} | null, detalhe_lido_em}. Regras de valor/cartao/janela no header da 0313 e no ADR-0187; 0316: Em aberto ignora titulo 0,00 sem categoria; 0318: na Movimentacao, fatura de cartao com mais de um movimento e liquidada na janela expande nas compras na data de LIQUIDACAO (aberta segue como numero da fatura), item de fatura que aponta para outra fatura (saldo transportado) nao entra, e lado ausente contra soma 0,00 nao e divergencia. NADA de nome/descricao/documento no retorno. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';
