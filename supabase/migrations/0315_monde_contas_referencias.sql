-- ---------------------------------------------------------------------------
-- 0315 — feat(v6.6.2): Fonte API, etapa 2 — o espelho de contas passa a BUSCAR o que ele mesmo REFERENCIA e não tem
--        (contas e movimentos "só referenciados"), com memória de tentativa para referência que dá 404
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ — só objetos NOVOS:
--       1. UMA tabela `monde.conta_referencia_ausente` (memória de tentativa; RLS ligada e REVOKE ALL de PUBLIC, anon,
--          authenticated).
--       2. DUAS RPCs `SECURITY DEFINER` service_role-only, com COMMENT:
--          `public.monde_ct_referencias_pendentes(integer)` (sincroniza a memória e ESCOLHE; não marca tentativa) e
--          `public.monde_ct_referencias_tentadas(uuid[])` (marca a tentativa só do que a rota de fato consultou).
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: nenhuma tabela, coluna, view, função ou dado pré-existente é
--     alterado. Nenhum DROP/TRUNCATE/UPDATE/DELETE no nível de topo (o DELETE/UPDATE que existe é de corpo de RPC —
--     runtime, sobre a tabela NOVA). O único contato com objetos da 0313 é de LEITURA (`monde.conta`, `monde.conta_cartao_item`,
--     `monde.conta_movimento`, `monde.movimentacao`, `monde.conta_fila`). Nenhum índice novo além da PK da tabela nova:
--     a tabela tem ~1 mil linhas e `tipo` só 2 valores (índice não ajudaria). As varreduras de ausência são anti-joins
--     (NOT EXISTS) por PK: `monde.conta` (id) e `monde.movimentacao` (id) são consultadas pela PK; os demais lados
--     (conta_cartao_item, movimentacao, conta_movimento) são lidos por varredura — não se afirma índice parcial aqui,
--     pois o filtro `excluida_em IS NULL` de `movimentacao` pode não casar com os parciais da 0313.
--   • POR QUE EXISTE (medido em produção em 11/12): (A) itens de fatura apontam para compras ausentes de `monde.conta`
--     (liquidadas antes da janela do histórico); (B) movimentos com detalhe lido apontam para conta ausente (criada depois,
--     com data retroativa); (C) vínculos `conta_movimento` apontam para movimento ausente de `monde.movimentacao` (o dia foi
--     listado antes do pagamento ser lançado). Nenhum passo da carga enfileirava o que só é referenciado.
--   • NÃO entra `conta_cartao_item.movimento_id`: movimento em conta de cartão sai da Movimentação do upload — buscar seria
--     custo sem efeito.
--   • BASE PARALELA, SEM FK (mesma regra da 0313). As RPCs NÃO enfileiram nem gravam conta/movimento: só devolvem ids
--     e registram tentativa; quem enfileira (`monde_ct_fila_enfileirar`) e lê o detalhe do movimento é a rota, sob o lock
--     e o orçamento da API.
--   • RPCs DE MÁQUINA: sem `app.exigir_acesso` (quem chama é `/api/monde/ingest`, service_role); a proteção é o GRANT
--     (REVOKE de PUBLIC/anon/authenticated, EXECUTE só a service_role). `SET search_path = ''`.
--   • TRAVA: sem advisory lock próprio — a serialização é o `monde_ingest_claim` da rota (como as demais `monde_ct_*`).
--   • RETENTATIVA LIMITADA, SÓ DO CONSULTADO: `pendentes` não marca nada. A rota chama `tentadas` com os ids que
--     efetivamente consultou (enfileirou / fez o GET); o que ficou sem consulta (orçamento, erro de infra) mantém a
--     elegibilidade. Elegível: nunca tentada; ou `tentativas < 3` e > 1 h da última; ou `tentativas >= 3` e > 7 dias —
--     um 404 persistente não gira a cada tick.
--   • DOWN (manual, destrutivo — comentário `--`; só objetos NOVOS, sem dado a restaurar):
--       DROP FUNCTION public.monde_ct_referencias_tentadas(uuid[]);
--       DROP FUNCTION public.monde_ct_referencias_pendentes(integer);
--       DROP TABLE monde.conta_referencia_ausente;
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS monde.conta_referencia_ausente (
  id          uuid        PRIMARY KEY,
  tipo        text        NOT NULL,
  tentativas  integer     NOT NULL DEFAULT 0,
  primeira_em timestamptz NOT NULL DEFAULT now(),
  ultima_em   timestamptz,
  CONSTRAINT conta_referencia_ausente_tipo_check CHECK (tipo IN ('conta', 'movimento'))
);
ALTER TABLE monde.conta_referencia_ausente ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta_referencia_ausente FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta_referencia_ausente IS
  'v6.6.2: memoria de tentativa das referencias AUSENTES do espelho de contas (conta citada por fatura/movimento e ausente de monde.conta; movimento citado por conta e ausente de monde.movimentacao). tentativas/ultima_em (NULL = nunca tentada) limitam a retentativa de referencia que da 404; so a rota os atualiza, via monde_ct_referencias_tentadas, para o que de fato consultou. Linha sai quando a referencia deixa de estar ausente (monde_ct_referencias_pendentes). Sem FK. Escrita so por RPC (service_role).';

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
BEGIN
  IF p_limite IS NULL OR p_limite < 1 OR p_limite > 500 THEN
    RAISE EXCEPTION 'LIMITE_INVALIDO: p_limite deve estar entre 1 e 500 (recebido %)', p_limite USING ERRCODE = '22023';
  END IF;

  -- Contas citadas (item de fatura não excluída; movimento não excluído pela conta ou pela fatura) e ausentes.
  v_ac := ARRAY(
    SELECT r.id
      FROM (
        SELECT ci.conta_id AS id
          FROM monde.conta_cartao_item ci
          JOIN monde.conta f ON f.id = ci.fatura_id AND f.excluida_em IS NULL
         WHERE ci.conta_id IS NOT NULL
        UNION
        SELECT m.conta_id FROM monde.movimentacao m WHERE m.excluida_em IS NULL AND m.conta_id IS NOT NULL
        UNION
        SELECT m.fatura_id FROM monde.movimentacao m WHERE m.excluida_em IS NULL AND m.fatura_id IS NOT NULL
      ) r
     WHERE NOT EXISTS (SELECT 1 FROM monde.conta c WHERE c.id = r.id)
  );
  -- Movimentos citados por conta não excluída e ausentes de monde.movimentacao.
  v_am := ARRAY(
    SELECT DISTINCT cm.movimento_id
      FROM monde.conta_movimento cm
      JOIN monde.conta c ON c.id = cm.conta_id AND c.excluida_em IS NULL
     WHERE NOT EXISTS (SELECT 1 FROM monde.movimentacao m WHERE m.id = cm.movimento_id)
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
  'v6.6.2: referencias VIVAS ausentes do espelho — contas citadas por conta_cartao_item (fatura nao excluida), movimentacao.conta_id e movimentacao.fatura_id e ausentes de monde.conta; movimentos citados por conta_movimento (conta nao excluida) e ausentes de monde.movimentacao. Sincroniza a memoria monde.conta_referencia_ausente e ESCOLHE ate p_limite (1..500) ids no total, nunca conta ja em conta_fila: nunca tentadas primeiro (mais novas antes); tentada so volta com tentativas < 3 e > 1 h, ou tentativas >= 3 e > 7 dias. NAO marca tentativa (ver monde_ct_referencias_tentadas). Retorna {contas: [uuid], movimentos: [uuid], ausentes: {contas, movimentos}} (ausentes = total vivo). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

CREATE OR REPLACE FUNCTION public.monde_ct_referencias_tentadas(p_ids uuid[])
RETURNS integer
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_n integer;
BEGIN
  IF p_ids IS NULL THEN
    RAISE EXCEPTION 'IDS_OBRIGATORIOS: monde_ct_referencias_tentadas exige p_ids' USING ERRCODE = '22023';
  END IF;
  IF cardinality(p_ids) > 500 THEN
    RAISE EXCEPTION 'LIMITE_INVALIDO: p_ids aceita ate 500 ids (recebido %)', cardinality(p_ids) USING ERRCODE = '22023';
  END IF;
  IF cardinality(p_ids) = 0 THEN
    RETURN 0;
  END IF;

  UPDATE monde.conta_referencia_ausente r
     SET tentativas = r.tentativas + 1, ultima_em = now()
   WHERE r.id IN (SELECT DISTINCT u.id FROM unnest(p_ids) AS u(id));
  GET DIAGNOSTICS v_n = ROW_COUNT;
  RETURN v_n;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_referencias_tentadas(uuid[]) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_referencias_tentadas(uuid[]) TO service_role;
COMMENT ON FUNCTION public.monde_ct_referencias_tentadas(uuid[]) IS
  'v6.6.2: marca a tentativa (tentativas + 1, ultima_em = now()) das referencias ausentes que a rota de fato consultou (conta enfileirada; movimento com GET feito), so dos ids passados que estao em monde.conta_referencia_ausente. Retorna quantas marcou. p_ids NULL ou > 500 ids = 22023; vazio = 0. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';
