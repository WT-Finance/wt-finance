-- ---------------------------------------------------------------------------
-- 0326 — fix(v6.6.4): Fonte API — corrige a regra `itens` da sombra da base Operação (`public.monde_sb_regenerar_operacao()`).
--        Achado da 1ª conferência da v6.6.3 (conta 144291). Schema `monde` / RPC `public.monde_sb_*`.
--
-- DEFEITO: na CTE `par`, ramo `regra = 'itens'`, quando a conta tem UMA venda nos itens (`iv.nv = 1`) a sombra gravava o valor da
--   CONTA inteira (`abs(ct.valor_robo)`), mesmo quando a conta tem itens SEM venda (`monde.conta_item.venda_id IS NULL`); o robô
--   (upload) grava só os itens daquela venda. Ex.: conta 144291 — sombra 66.275,22; robô 10.268,10.
--
-- CORREÇÃO: só o VALOR do ramo `itens` muda. Quando `iv.nv = 1` E a conta tem pelo menos um item sem venda com valor
--   (`venda_id IS NULL AND COALESCE(valor, 0) <> 0`) E `iv.soma IS NOT NULL`, o valor passa a ser `abs(iv.soma)`. Em qualquer outro
--   caso fica exatamente como antes (nv = 1 sem item sem venda → `abs(ct.valor_robo)`; `iv.soma IS NULL` → como antes; nv > 1
--   inalterado). `tipo`, `item_sem_valor` e os demais ramos de `par` não mudam; o item sem venda NÃO vira linha. A CTE auxiliar
--   `isv` (contas com item sem venda) é lida sobre o MESMO universo `ct`, como a `iv` (não varre `monde.conta_item` inteira).
--
-- PROVA (só leitura, contra produção, 17/12/2026): com a regra nova mudam exatamente 14 pares (14 contas: 10 `vendor_invoice` e
--   4 `vendor_standalone`); a regra velha reproduz a sombra de hoje em 38.242/38.242 pares; dos 14, os 5 que o robô tem batem
--   5/5 com a regra nova (ex.: 144291: 66.275,22 → 10.268,10).
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ: um único `CREATE OR REPLACE FUNCTION public.monde_sb_regenerar_operacao()` — corpo = o catálogo VIVO de produção
--     de 17/12 (`pg_get_functiondef`; idêntico ao da 0324) + a CTE `isv` e o CASE do valor do ramo `itens`. Assinatura, atributos
--     (SECURITY DEFINER, `SET search_path TO ''`), demais CTEs, INSERT e log inalterados. REVOKE/GRANT de EXECUTE redeclarados
--     exatamente como na 0324 (revoga PUBLIC/anon/authenticated; EXECUTE só a service_role). COMMENT ON FUNCTION não é tocado
--     (CREATE OR REPLACE o preserva).
--   • POR QUE É ADITIVA: só `CREATE OR REPLACE FUNCTION`; nenhum DDL que remova ou reescreva objeto; nenhuma escrita em dado existente na migration. A sombra
--     (`monde.sb_operacao`) é regerada pelo ciclo horário `monde-sb-ciclo` — nenhuma tela lê a sombra com a chave de fonte em
--     `upload`, então a correção não tem efeito visível até a promoção.
--   • SEM exigir_acesso no corpo POR DESENHO (rota de ingestão, service_role; proteção = GRANT), como na 0322–0324.
--   • DOWN (manual): reaplicar `supabase/patches/0326-rollback-corpo-vivo.sql` (corpo vivo anterior + REVOKE/GRANT; fica FORA de
--     `supabase/migrations/` de propósito). Reverte só a regra do ramo `itens`; a sombra volta no próximo ciclo.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.monde_sb_regenerar_operacao()
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_t0      timestamptz := clock_timestamp();
  v_tp      timestamptz;
  v_inicio  constant date := DATE '2022-10-01';   -- D9: início do histórico da Operação
  v_re      constant text := '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';
  v_hoje    date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;   -- explícito: pode rodar sob pg_cron como postgres (UTC)
  v_lt      text;
  v_cont    jsonb;
  v_av      jsonb;
  v_passos  jsonb := '{}'::jsonb;
  v_ms      integer;
BEGIN
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado');
  END IF;
  v_tp := clock_timestamp();

  -- 0324: sincroniza a projeção (incremental) e recusa se ela estiver vazia — ANTES do TRUNCATE (nada a desfazer).
  PERFORM public.monde_sb_projecao_sincronizar(false);
  v_passos := v_passos || jsonb_build_object('sincronizacao', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  IF NOT EXISTS (SELECT 1 FROM monde.sb_conta) OR NOT EXISTS (SELECT 1 FROM monde.sb_venda) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'projecao_vazia');
  END IF;
  v_tp := clock_timestamp();

  -- TRUNCATE pede ACCESS EXCLUSIVE: teto de espera de 5 s (leitor longo ⇒ 'pulado'; é o 1º comando: nada a desfazer).
  v_lt := current_setting('lock_timeout');
  PERFORM set_config('lock_timeout', '5s', true);
  BEGIN
    TRUNCATE monde.sb_operacao, monde.sb_venda_ausente;
  EXCEPTION WHEN lock_not_available THEN
    PERFORM set_config('lock_timeout', v_lt, true);
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'tabela_em_uso');
  END;
  PERFORM set_config('lock_timeout', v_lt, true);

  v_passos := v_passos || jsonb_build_object('truncate', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── Montagem: candidatos (conta × venda) → filtro → INSERT + estatísticas, numa só instrução ───────
  WITH RECURSIVE ct AS MATERIALIZED (
    SELECT c.id, btrim(c.numero) AS numero, c.natureza, c.tipo, c.valor_final,
           -- 0323: a Análise de Operações mostra conta avulsa/fatura pelo valor ORIGINAL e conta de venda pelo valor final
           -- (medido: onde os dois diferem, vendor_standalone 150/0, vendor_invoice 104/1, customer_invoice 36/0 usam `valor`;
           -- sale_payment 2/21.994 usa `valor_final`). Tipo fora da lista segue em `valor_final` (comportamento da 0322).
           CASE WHEN c.tipo IN ('vendor_standalone', 'vendor_invoice', 'customer_invoice') THEN COALESCE(c.valor, c.valor_final) ELSE c.valor_final END AS valor_robo, c.venda_id, c.operacao_id,
           c.pessoa_id, c.descricao, c.liquidacao, c.vencimento
      FROM monde.sb_conta c
     WHERE c.excluida_em IS NULL AND NOT c.cancelada AND c.tipo <> 'credit_card_invoice'
       AND (c.liquidacao >= v_inicio OR c.liquidacao IS NULL)
  ), iv AS MATERIALIZED (
    -- uma linha por (conta, venda) dos itens que trazem venda; nv = quantas vendas distintas a conta tem nos itens
    SELECT g.conta_id, g.venda_id, g.soma, count(*) OVER (PARTITION BY g.conta_id) AS nv
      FROM (SELECT ci.conta_id, ci.venda_id, sum(ci.valor) AS soma
              FROM monde.conta_item ci
              JOIN ct ON ct.id = ci.conta_id
             WHERE ci.venda_id IS NOT NULL
             GROUP BY ci.conta_id, ci.venda_id) g
  ), isv AS MATERIALIZED (
    -- 0326: contas do universo com ao menos um item SEM venda e com valor. Conta de uma venda só nos itens, mas com item sem
    -- venda, vale pela soma dos itens daquela venda (como o robô), não pelo valor da conta inteira.
    SELECT DISTINCT ci.conta_id
      FROM monde.conta_item ci
      JOIN ct ON ct.id = ci.conta_id
     WHERE ci.venda_id IS NULL AND COALESCE(ci.valor, 0) <> 0
  ), par AS MATERIALIZED (
    SELECT ct.id AS conta_id, iv.venda_id, 'itens'::text AS regra,
           CASE WHEN iv.nv = 1 THEN (CASE WHEN iv.soma IS NOT NULL AND isv.conta_id IS NOT NULL
                                          THEN abs(iv.soma) ELSE abs(ct.valor_robo) END)
                ELSE COALESCE(abs(iv.soma), abs(ct.valor_robo)) END AS valor,
           CASE WHEN iv.soma IS NULL THEN CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END
                WHEN iv.soma >= 0 THEN 'Entrada' ELSE 'Saída' END AS tipo,
           (iv.soma IS NULL) AS item_sem_valor
      FROM ct JOIN iv ON iv.conta_id = ct.id
      LEFT JOIN isv ON isv.conta_id = ct.id   -- 0326: junção, não EXISTS no CASE (evita subplano por linha; isv é DISTINCT)
     WHERE ct.tipo <> 'commission'
    UNION ALL
    SELECT ct.id, ct.venda_id, 'venda_da_conta', abs(ct.valor_robo),
           CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END, false
      FROM ct
     WHERE ct.venda_id IS NOT NULL AND ct.tipo <> 'commission' AND NOT EXISTS (SELECT 1 FROM iv WHERE iv.conta_id = ct.id)
    UNION ALL
    -- D11: toda comissão é UMA linha "Sem operação" (a API não expõe a ligação comissão → venda), sem condição de item/venda.
    SELECT ct.id, NULL::uuid, 'sem_operacao_comissao', abs(ct.valor_robo),
           CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END, false
      FROM ct
     WHERE ct.tipo = 'commission'
    UNION ALL
    SELECT ct.id, NULL::uuid, 'operacao_da_conta', abs(ct.valor_robo),
           CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END, false
      FROM ct
     WHERE ct.venda_id IS NULL AND ct.operacao_id IS NOT NULL AND ct.tipo <> 'commission'
       AND NOT EXISTS (SELECT 1 FROM iv WHERE iv.conta_id = ct.id)
    UNION ALL
    SELECT ct.id, NULL::uuid, 'sem_operacao_itens', abs(ct.valor_robo),
           CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END, false
      FROM ct
     WHERE ct.venda_id IS NULL AND ct.operacao_id IS NULL AND ct.tipo <> 'commission'
       AND NOT EXISTS (SELECT 1 FROM iv WHERE iv.conta_id = ct.id)
       AND EXISTS (SELECT 1 FROM monde.conta_item ci WHERE ci.conta_id = ct.id)
  ), vend AS MATERIALIZED (
    -- a venda do espelho: número e operação (a expressão `operacao_raw` — chave `operation` objeto/texto; senão a antiga
    -- `operation_id` — já vem extraída em monde.sb_venda). O cast para uuid só acontece depois do teste de forma.
    -- `pay` = payments da venda só se NÃO cancelada (regra aqui, sobre status/status_raw); a projeção já guarda `pagamentos`
    -- só quando cita `vendor` (pré-filtro barato para a regra direto_fornecedor).
    SELECT x.sale_id, x.venda_numero,
           CASE WHEN x.op ~ v_re THEN x.op::uuid END AS op_id,
           x.pay
      FROM (SELECT DISTINCT ON (v.sale_id) v.sale_id, v.venda_numero,
                   v.operacao_raw AS op,
                   CASE WHEN v.status IS DISTINCT FROM 'canceled'
                         AND COALESCE(v.status_raw, '') <> 'canceled'
                        THEN v.pagamentos END AS pay
              FROM monde.sb_venda v
             WHERE v.sale_id IS NOT NULL
             ORDER BY v.sale_id, v.id) x
  ), cand AS MATERIALIZED (
    SELECT p.conta_id, p.venda_id, p.regra, p.valor, p.tipo, p.item_sem_valor,
           ct.numero, ct.liquidacao, ct.vencimento, ct.descricao,
           COALESCE(pn.nome, mp.nome) AS pessoa,
           COALESCE(vd.venda_numero, svo.venda_numero) AS venda_numero,
           (p.venda_id IS NOT NULL AND vd.sale_id IS NULL AND svo.sale_id IS NULL) AS venda_ausente,
           CASE WHEN p.regra = 'sem_operacao_comissao' THEN NULL::uuid
                ELSE COALESCE(vd.op_id, svo.operacao_id, ct.operacao_id) END AS op_id,
           onm.nome AS operacao
      FROM par p
      JOIN ct ON ct.id = p.conta_id
      LEFT JOIN vend vd                    ON vd.sale_id = p.venda_id
      LEFT JOIN monde.sb_venda_operacao svo ON svo.sale_id = p.venda_id
      LEFT JOIN monde.sb_nome pn  ON pn.tipo = 'pessoa' AND pn.id = ct.pessoa_id
      LEFT JOIN monde.pessoa mp   ON mp.id = ct.pessoa_id
      LEFT JOIN monde.sb_nome onm ON onm.tipo = 'operacao'
                                 AND onm.id = CASE WHEN p.regra = 'sem_operacao_comissao' THEN NULL::uuid
                                                   ELSE COALESCE(vd.op_id, svo.operacao_id, ct.operacao_id) END
  ), nos(v, sale_id, sob) AS (
    -- regra direto_fornecedor: percorre `payments` de cada venda UMA vez por nó; `sob` = há uma chave `vendor` no caminho.
    SELECT vd.pay, vd.sale_id, false FROM vend vd WHERE vd.pay IS NOT NULL
    UNION ALL
    SELECT c.val, n.sale_id, n.sob OR COALESCE(c.chave = 'vendor', false)   -- elemento de array: chave NULL ⇒ herda `sob`
      FROM nos n
      CROSS JOIN LATERAL (
        SELECT e.key AS chave, e.value AS val
          FROM jsonb_each(CASE WHEN jsonb_typeof(n.v) = 'object' THEN n.v ELSE '{}'::jsonb END) e
        UNION ALL
        SELECT NULL::text, a.value
          FROM jsonb_array_elements(CASE WHEN jsonb_typeof(n.v) = 'array' THEN n.v ELSE '[]'::jsonb END) a
      ) c
     WHERE jsonb_typeof(c.val) IN ('object', 'array')
  ), dd AS MATERIALIZED (
    -- por venda × dia: Σ products[].(payment_amount, senão amount, senão 0) dos objetos sob `vendor` com due_date e products[].
    -- Os casts só acontecem dentro de CASE que já testou a forma (a ordem dos predicados do WHERE não é garantida).
    SELECT z.sale_id, z.dia, sum(z.val) AS valor
      FROM (SELECT n.sale_id,
                   -- pg_input_is_valid (PG 16+): data impossível (2026-02-30) vira NULL em vez de derrubar a regeneração
                   CASE WHEN (n.v ->> 'due_date') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}'
                         AND pg_input_is_valid(left(n.v ->> 'due_date', 10), 'date')
                        THEN left(n.v ->> 'due_date', 10)::date END AS dia,
                   CASE WHEN (p ->> 'payment_amount') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN (p ->> 'payment_amount')::numeric
                        WHEN (p ->> 'amount') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN (p ->> 'amount')::numeric
                        ELSE 0 END AS val
              FROM nos n
              CROSS JOIN LATERAL jsonb_array_elements(
                     CASE WHEN jsonb_typeof(n.v) = 'object' AND jsonb_typeof(n.v -> 'products') = 'array'
                          THEN n.v -> 'products' ELSE '[]'::jsonb END) p
             WHERE n.sob) z
     WHERE z.dia IS NOT NULL
     GROUP BY z.sale_id, z.dia
    HAVING sum(z.val) <> 0
  ), dcand AS MATERIALIZED (
    -- abs(): o robô nunca tem valor negativo (0 em 43.867 linhas) — a direção é o tipo, e aqui as duas linhas são iguais
    SELECT NULL::uuid AS conta_id, dd.sale_id AS venda_id, 'direto_fornecedor'::text AS regra, abs(dd.valor) AS valor, t.tipo,
           false AS item_sem_valor, NULL::text AS numero, dd.dia AS liquidacao, NULL::date AS vencimento,
           'Direto no Fornecedor'::text AS descricao, NULL::text AS pessoa, vd.venda_numero,
           false AS venda_ausente, vd.op_id, onm.nome AS operacao
      FROM dd
      JOIN vend vd ON vd.sale_id = dd.sale_id
      CROSS JOIN (VALUES ('Entrada'::text), ('Saída'::text)) t(tipo)
      LEFT JOIN monde.sb_nome onm ON onm.tipo = 'operacao' AND onm.id = vd.op_id
     WHERE dd.dia BETWEEN v_inicio AND v_hoje
  ), manter AS MATERIALIZED (
    -- Entra: as linhas "Sem operação" (D7/D11) e toda linha cuja operação se resolveu. Linha de venda sem operação em
    -- lugar nenhum não entra (venda comum, fora da base de operações; ou venda ausente ainda não lida) — só é contada.
    SELECT c.conta_id, c.venda_id, c.regra, c.valor, c.tipo, c.item_sem_valor, c.numero, c.liquidacao, c.vencimento,
           c.descricao, c.pessoa, c.venda_numero, c.venda_ausente, c.op_id, c.operacao
      FROM cand c WHERE c.regra LIKE 'sem\_operacao%' OR c.op_id IS NOT NULL
    UNION ALL
    SELECT d.conta_id, d.venda_id, d.regra, d.valor, d.tipo, d.item_sem_valor, d.numero, d.liquidacao, d.vencimento,
           d.descricao, d.pessoa, d.venda_numero, d.venda_ausente, d.op_id, d.operacao
      FROM dcand d WHERE d.op_id IS NOT NULL
  ), ins AS (
    INSERT INTO monde.sb_operacao (
      arquivo_origem, linha_origem, lancamento_numero, venda_numero, pessoa, descricao, liquidacao, vencimento,
      valor, operacao, tipo, operacao_id, conta_id, venda_id, regra
    )
    SELECT 'api',
           (row_number() OVER (ORDER BY m.numero NULLS FIRST, m.conta_id NULLS FIRST, m.venda_id NULLS FIRST,
                                        m.regra, m.liquidacao, m.tipo))::integer,
           m.numero, m.venda_numero, m.pessoa, m.descricao, m.liquidacao, m.vencimento,
           m.valor, m.operacao, m.tipo, m.op_id::text, m.conta_id, m.venda_id, m.regra
      FROM manter m
    RETURNING 1
  ), aus AS (
    -- a fila de vendas ausentes: a MESMA definição do universo (cand); ref = a data mais recente das contas que a citam
    INSERT INTO monde.sb_venda_ausente (sale_id, ref)
    SELECT c.venda_id, max(COALESCE(c.liquidacao, c.vencimento))
      FROM cand c
     WHERE c.venda_ausente
     GROUP BY c.venda_id
    RETURNING 1
  )
  SELECT
    jsonb_build_object(
      'linhas', (SELECT count(*) FROM ins),
      'por_regra', COALESCE((SELECT jsonb_object_agg(r.regra, r.n)
                               FROM (SELECT m.regra, count(*) AS n FROM manter m GROUP BY m.regra) r), '{}'::jsonb),
      'sem_operacao_linhas', (SELECT count(*) FROM manter m WHERE m.op_id IS NULL),
      'sem_operacao_valor',  (SELECT COALESCE(sum(m.valor), 0) FROM manter m WHERE m.op_id IS NULL)
    ),
    jsonb_build_object(
      'operacoes_sem_nome',          (SELECT count(DISTINCT m.op_id) FROM manter m WHERE m.operacao IS NULL AND m.op_id IS NOT NULL),
      'linhas_operacao_sem_nome',    (SELECT count(*) FROM manter m WHERE m.operacao IS NULL AND m.op_id IS NOT NULL),
      'vendas_ausentes',             (SELECT count(DISTINCT c.venda_id) FROM cand c WHERE c.venda_ausente),
      'linhas_venda_ausente',        (SELECT count(*) FROM cand c WHERE c.venda_ausente),
      'linhas_venda_sem_operacao',   (SELECT count(*) FROM cand c WHERE c.regra IN ('itens', 'venda_da_conta') AND c.op_id IS NULL),
      'valor_venda_sem_operacao',    (SELECT COALESCE(sum(c.valor), 0) FROM cand c WHERE c.regra IN ('itens', 'venda_da_conta') AND c.op_id IS NULL),
      'itens_sem_valor',             (SELECT count(*) FROM cand c WHERE c.item_sem_valor),
      'direto_fornecedor_sem_operacao_linhas', (SELECT count(*) FROM dcand d WHERE d.op_id IS NULL),
      'fila_vendas_ausentes',        (SELECT count(*) FROM aus),
      -- conta do universo sem detalhe lido (sem itens/venda conhecidos): "ainda não lido" ≠ "não pertence à base"
      'contas_sem_detalhe',          (SELECT count(*) FROM monde.sb_conta c0
                                       WHERE c0.detalhe_lido_em IS NULL AND c0.excluida_em IS NULL AND NOT c0.cancelada
                                         AND c0.tipo <> 'credit_card_invoice'
                                         AND (c0.liquidacao >= v_inicio OR c0.liquidacao IS NULL))
    )
    INTO v_cont, v_av;

  v_passos := v_passos || jsonb_build_object('operacao', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_ms := (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer;

  INSERT INTO monde.sb_regeneracao_operacao (iniciada_em, concluida_em, ms, contagens, avisos, passos)
  VALUES (v_t0, clock_timestamp(), v_ms, v_cont, v_av, v_passos);

  RETURN jsonb_build_object('situacao', 'ok', 'ms', v_ms, 'contagens', v_cont, 'avisos', v_av, 'passos', v_passos);
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_regenerar_operacao() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_regenerar_operacao() TO service_role;

COMMENT ON FUNCTION public.monde_sb_regenerar_operacao() IS
  'v6.6.3: refaz monde.sb_operacao (sombra de raw.lancamentos_operacao) do espelho de contas e de vendas: uma linha por conta x venda; valor = |valor| em conta avulsa/fatura (vendor_standalone, vendor_invoice, customer_invoice) e |valor_final| nas demais (0323) (regras itens | venda_da_conta | operacao_da_conta | direto_fornecedor | sem_operacao_comissao | sem_operacao_itens) + refaz sb_venda_ausente (fila). 0326: na regra itens, conta com UMA venda nos itens mas com item SEM venda (valor <> 0) vale pela soma dos itens daquela venda, como o robo; sem item sem venda segue o valor da conta. Universo: nao excluida/cancelada, tipo <> credit_card_invoice, liquidacao >= 2022-10-01 ou em aberto; todas as operacoes (D12). Desde a 0324 le a PROJECAO estreita (monde.sb_conta, monde.sb_venda), sincronizada (incremental) no inicio; projecao vazia => {situacao: pulado, motivo: projecao_vazia} antes do TRUNCATE. Lock 4017090 (o mesmo de monde_sb_regenerar): ocupado ou tabela em uso => {situacao: pulado}. Log em sb_regeneracao_operacao (NAO em sb_regeneracao). Devolve {situacao, ms, contagens, avisos, passos}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';
