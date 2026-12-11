-- ---------------------------------------------------------------------------
-- 0317 — fix(v6.6.2): o passo 'referências' só segue referência citada por registro DENTRO da janela do histórico
--        (desde 2024-01-01) — sem isso ele descia, de fatura em compra em movimento em fatura, por todo o cartão antigo
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ: `CREATE OR REPLACE` de UMA função existente da 0315, mesma assinatura, mesmo retorno, mesmos
--     REVOKE/GRANT: `public.monde_ct_referencias_pendentes(integer)`. O corpo é o da 0315 copiado LITERALMENTE, com
--     a data da janela declarada e três predicados a mais (marcados `-- 0317`), e o COMMENT atualizado. Nenhuma tabela,
--     coluna, índice ou dado é tocado no nível de topo. `monde_ct_referencias_tentadas` e a tabela
--     `monde.conta_referencia_ausente` ficam como estão.
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: a função só existe no banco desde a 0315 (11/12) e só é chamada
--     pela rota da v6.6.2, ainda NÃO mergeada; a `main` não a conhece. A mudança só ENCOLHE o conjunto que ela devolve.
--   • POR QUE EXISTE (medido em produção em 11/12, na drenagem local logo depois da 0315): a memória de ausentes CRESCEU em
--     vez de cair (101 contas / 749 movimentos → ~950 / ~740 em 12 ticks). Fecho transitivo: movimento de 12/2023 (citado
--     por conta liquidada em 2024) → fatura de 2023 → seus itens → compras de 2022–2023 → movimentos delas → outras
--     faturas antigas... O histórico do espelho foi DECIDIDO "desde 01/2024" (Yan, briefing); seguir referência citada por
--     registro anterior à janela é trabalho sem fim previsível e fora do escopo. Regra: só se segue uma referência quando o
--     registro QUE CITA está na janela — fatura com `liquidacao` nula ou >= 2024-01-01 (item de fatura); movimento com
--     `data` >= 2024-01-01 (movimentacao.conta_id / fatura_id); conta com `liquidacao` nula ou >= 2024-01-01
--     (conta_movimento). As três lacunas medidas (A: faturas de 2024 citando compras antigas; B: movimento de 2026
--     citando conta ausente; C: contas liquidadas em 2024–2026 citando movimento ausente) continuam cobertas. O que já foi
--     trazido de antes da janela fica no espelho (dado real; nenhuma tela lê o espelho) e deixa de puxar mais nada.
--   • EFEITO NA MEMÓRIA: o `DELETE` de sincronização (corpo de RPC — runtime, sobre a tabela NOVA da 0315) tira na 1ª
--     chamada as linhas cuja referência saiu do conjunto (as citadas só por registro anterior à janela).
--   • JANELA = `HISTORICO_INICIO_MES` de `src/lib/monde/contas/carga.ts` ('2024-01'), repetida aqui como `DATE '2024-01-01'`
--     (mesma data; mudar uma exige mudar a outra).
--   • RPC DE MÁQUINA: sem `app.exigir_acesso` (quem chama é `/api/monde/ingest`, service_role); proteção pelo GRANT.
--     `SET search_path = ''`. Sem advisory lock próprio (serialização pelo `monde_ingest_claim` da rota).
--   • DOWN (manual — comentário `--`): reaplicar o corpo da função como está na 0315.
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.monde_ct_referencias_pendentes(p_limite integer)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_ac     uuid[];
  v_am     uuid[];
  v_contas uuid[];
  v_movs   uuid[];
  v_desde  CONSTANT date := DATE '2024-01-01';  -- 0317: = HISTORICO_INICIO_MES (carga.ts)
BEGIN
  IF p_limite IS NULL OR p_limite < 1 OR p_limite > 500 THEN
    RAISE EXCEPTION 'LIMITE_INVALIDO: p_limite deve estar entre 1 e 500 (recebido %)', p_limite USING ERRCODE = '22023';
  END IF;

  -- Contas citadas (item de fatura não excluída; movimento não excluído pela conta ou pela fatura) e ausentes.
  -- 0317: só quando quem cita está na janela (fatura aberta ou liquidada desde v_desde; movimento desde v_desde).
  v_ac := ARRAY(
    SELECT r.id
      FROM (
        SELECT ci.conta_id AS id
          FROM monde.conta_cartao_item ci
          JOIN monde.conta f ON f.id = ci.fatura_id AND f.excluida_em IS NULL
         WHERE ci.conta_id IS NOT NULL
           AND (f.liquidacao IS NULL OR f.liquidacao >= v_desde)  -- 0317
        UNION
        SELECT m.conta_id FROM monde.movimentacao m WHERE m.excluida_em IS NULL AND m.conta_id IS NOT NULL
           AND m.data >= v_desde  -- 0317
        UNION
        SELECT m.fatura_id FROM monde.movimentacao m WHERE m.excluida_em IS NULL AND m.fatura_id IS NOT NULL
           AND m.data >= v_desde  -- 0317
      ) r
     WHERE NOT EXISTS (SELECT 1 FROM monde.conta c WHERE c.id = r.id)
  );
  -- Movimentos citados por conta não excluída e ausentes de monde.movimentacao.
  -- 0317: só quando a conta que cita está na janela (aberta ou liquidada desde v_desde).
  v_am := ARRAY(
    SELECT DISTINCT cm.movimento_id
      FROM monde.conta_movimento cm
      JOIN monde.conta c ON c.id = cm.conta_id AND c.excluida_em IS NULL
     WHERE NOT EXISTS (SELECT 1 FROM monde.movimentacao m WHERE m.id = cm.movimento_id)
       AND (c.liquidacao IS NULL OR c.liquidacao >= v_desde)  -- 0317
  );

  -- Memória: sai o que deixou de estar ausente (anti-join por tipo); entra o novo (nunca tentado).
  DELETE FROM monde.conta_referencia_ausente r
   WHERE (r.tipo = 'conta'     AND NOT EXISTS (SELECT 1 FROM unnest(v_ac) AS a(id) WHERE a.id = r.id))
      OR (r.tipo = 'movimento' AND NOT EXISTS (SELECT 1 FROM unnest(v_am) AS a(id) WHERE a.id = r.id));
  INSERT INTO monde.conta_referencia_ausente (id, tipo)
  SELECT i, 'conta' FROM unnest(v_ac) AS i
  ON CONFLICT (id) DO NOTHING;
  INSERT INTO monde.conta_referencia_ausente (id, tipo)
  SELECT i, 'movimento' FROM unnest(v_am) AS i
  ON CONFLICT (id) DO NOTHING;

  -- Escolha (nunca tentadas primeiro, mais novas na memória primeiro). NÃO marca: quem marca é monde_ct_referencias_tentadas.
  WITH cand AS (
    SELECT r.id, r.tipo
      FROM monde.conta_referencia_ausente r
     WHERE (
             r.ultima_em IS NULL
          OR (r.tentativas < 3  AND r.ultima_em < now() - interval '1 hour')
          OR (r.tentativas >= 3 AND r.ultima_em < now() - interval '7 days')
           )
       AND NOT (r.tipo = 'conta' AND EXISTS (SELECT 1 FROM monde.conta_fila f WHERE f.conta_id = r.id))
     ORDER BY (r.ultima_em IS NULL) DESC, r.primeira_em DESC, r.id
     LIMIT p_limite
  )
  SELECT COALESCE(array_agg(c.id) FILTER (WHERE c.tipo = 'conta'), '{}'::uuid[]),
         COALESCE(array_agg(c.id) FILTER (WHERE c.tipo = 'movimento'), '{}'::uuid[])
    INTO v_contas, v_movs
    FROM cand c;

  RETURN jsonb_build_object(
    'contas', to_jsonb(v_contas),
    'movimentos', to_jsonb(v_movs),
    'ausentes', jsonb_build_object('contas', cardinality(v_ac), 'movimentos', cardinality(v_am))
  );
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_referencias_pendentes(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_referencias_pendentes(integer) TO service_role;
COMMENT ON FUNCTION public.monde_ct_referencias_pendentes(integer) IS
  'v6.6.2 (0315; janela na 0317): referencias VIVAS ausentes do espelho, citadas por registro DENTRO da janela do historico (desde 2024-01-01) — contas citadas por conta_cartao_item de fatura nao excluida aberta ou liquidada na janela, e por movimentacao.conta_id/fatura_id de movimento nao excluido datado na janela, ausentes de monde.conta; movimentos citados por conta_movimento de conta nao excluida aberta ou liquidada na janela, ausentes de monde.movimentacao (o que vem de antes da janela nao puxa mais nada: sem fecho transitivo pelo cartao antigo). Sincroniza a memoria monde.conta_referencia_ausente e ESCOLHE ate p_limite (1..500) ids no total, nunca conta ja em conta_fila: nunca tentadas primeiro (mais novas antes); tentada so volta com tentativas < 3 e > 1 h, ou tentativas >= 3 e > 7 dias. NAO marca tentativa (ver monde_ct_referencias_tentadas). Retorna {contas: [uuid], movimentos: [uuid], ausentes: {contas, movimentos}} (ausentes = total vivo). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';
