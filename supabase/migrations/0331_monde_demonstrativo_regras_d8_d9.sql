-- ---------------------------------------------------------------------------
-- 0331 — feat(v6.6.5): Demonstrativo pela API — regras 1 e 2 (D10), reembolsos gravam só o que mudou + webhook refunds.*
--        (D8), trânsito da venda só por mudança (D9). Schema `monde` / RPCs `public.monde_*`.
--
-- ACHADOS (v6.6.4, reinvestigados em 18/12 e aprovados pelo Yan no briefing da v6.6.5, §4-bis):
--   • REGRA 1: desconto de produto que é OPERAÇÃO (produto_catalogo.kind = 'operation') já está embutido no valor líquido que
--     entra em "Operação própria"; o upload não o lança de novo na linha Desconto. A sombra lançava (contava duas vezes).
--     Mesmo predicado da Taxa de Serviço. Medido: Desconto 35/35 meses ao centavo (antes 28/35); zera jul/26 −21.846,44,
--     mai/26 −15.495,25, jun/26 −1,58 e dá causa a 4 linhas de 2024–25 da lista nominal.
--   • REGRA 2: conta `sale_payment` na categoria "Reembolso / Carta de Crédito" fica fora (o upload não a conta). Só 2 casos
--     em 2024–2026 (abr/24 R$ 3,18; mar/26 R$ 857,00), nenhum contra. 19ª linha de monde.dem_regra_exclusao (origem ajuste).
--   • D8: a passada de reembolsos regravava as ~10 mil linhas a cada volta (~200 mil UPDATEs/dia) só para marcar "visto".
--     O disco do banco falhou duas vezes em dezembro (11/12 e 17/12).
--   • D9: o "em trânsito" da venda marcava o mês inteiro sempre que um item do mês era RELIDO depois do corte, mesmo igual,
--     e escondeu por um dia uma diferença estável (v6.6.4, out-briefing).
--
-- O QUE FAZ:
--   1. `monde_sb_regenerar_demonstrativo()`: linha Desconto = 0 para produto de operação (regra 1). Frescor dos reembolsos:
--      com o webhook ativo (chave `dem_reemb_webhook_desde`), a passada completa vale por 26 h (antes 6 h), e pendência de
--      webhook marcada há mais de 12 h tira o `completa`. Avisos ganham `webhook_reembolso_desde` e `pendencias_reembolso`.
--   2. `monde.dem_regra_exclusao`: + ('Reembolso / Carta de Crédito', 'sale_payment', 'ajuste') — regra 2.
--   3. Reembolsos (D8): `monde.dem_reembolso_visto` (UNLOGGED) marca o visto por passada; `monde.dem_reembolso.faltas` conta
--      passadas completas seguidas sem o item (2 = sai, a regra de antes); `monde.dem_reembolso_upsert` (interna) escreve só
--      o novo/mudado; `monde_dem_reembolso_gravar` e `monde_dem_reembolso_fechar_passada` reescritas sobre isso (mesmas
--      assinaturas; o gravar devolve também `inalterados`, o fechar também `faltaram`).
--   4. Webhook refunds.* (D8): `monde.webhook_entrega` (dedup das entregas fora de contas), `monde.dem_reembolso_pendencia`,
--      `monde_webhook_registrar` (só sinal), `monde_dem_reembolso_pendencias` e `monde_dem_reembolso_aplicar` (resultado da
--      releitura por id). `monde.dem_reembolso_excluido`: rastro de 7 dias do que saiu (404 ou 2 faltas), para a conferência
--      marcar o mês em trânsito. `monde_ct_podar` também poda `monde.webhook_entrega` (30 dias).
--   5. D9: `monde.dem_venda_produto.mudou_em` (anulável); `monde_dem_venda_substituir` herda o mudou_em do item que voltou
--      IGUAL (nenhum herda se algum item do intervalo sumiu); `monde_sb_conferir_demonstrativo` marca a venda em trânsito por
--      COALESCE(mudou_em, lido_em) > corte e o reembolso avisado e ainda não relido.
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • `SET LOCAL lock_timeout = '10s'` (ALTER TABLE falha rápido em vez de enfileirar). CREATE TABLE (3 novas + 1 UNLOGGED), ADD COLUMN anulável (2; `faltas` com DEFAULT 0 constante, sem reescrita), INSERT
--     de 1 regra nova (ON CONFLICT DO NOTHING) e de vistos da passada EM CURSO numa tabela NOVA (lê dem_reembolso, não a
--     altera), CREATE OR REPLACE FUNCTION (corpos = catálogo VIVO de 21/12 via pg_get_functiondef + as linhas marcadas
--     `0331`, nas funções que existiam), funções NOVAS, REVOKE/GRANT, COMMENT. Nenhum DDL remove ou reescreve objeto; nenhum
--     UPDATE/DELETE top-level em dado existente.
--   • RETROCOMPATÍVEL com a main viva: assinaturas inalteradas; o retorno do gravar/fechar ganha chaves (o TS de hoje lê
--     `gravados`/`situacao`, que seguem). Com o código atual (sem webhook) o comportamento é o de hoje: passada horária,
--     frescor de 6 h. A sombra é UNLOGGED e refeita pelo cron do minuto 44; nenhuma tela a lê (chave em `upload`).
--   • SEM exigir_acesso no corpo POR DESENHO (rota de ingestão/webhook, service_role; proteção = GRANT), como na 0327/0313.
--   • APLICAÇÃO: depois do push, chamar `monde_sb_regenerar_demonstrativo()` via REST (service_role) e conferir Desconto e
--     "Reembolso / Carta de Crédito" contra o upload antes do patch destrutivo das 5 linhas da lista nominal (D10).
--   • DOWN (manual): `supabase/patches/0331-rollback-corpos-vivos.sql` (os 6 corpos vivos anteriores + REVOKE/GRANT; FORA de
--     `supabase/migrations/`). Objetos novos ficam inertes sem quem os chame; a regra 2 sai por DELETE pontual (destrutivo).
-- ---------------------------------------------------------------------------

-- ALTER TABLE pede ACCESS EXCLUSIVE: falha rápido em vez de enfileirar atrás da regeneração/tick (revisor-db M-1).
SET LOCAL lock_timeout = '10s';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 1. Regra 2 (D10): conta sale_payment em "Reembolso / Carta de Crédito" fica fora
-- ═════════════════════════════════════════════════════════════════════════════════════
INSERT INTO monde.dem_regra_exclusao (categoria, tipo_conta, origem, nota) VALUES
  ('Reembolso / Carta de Crédito', 'sale_payment', 'ajuste',
   'v6.6.5 (0331): o upload nao conta pagamento de venda nesta categoria; 2 casos 2024-2026 (abr/24 3,18; mar/26 857,00), nenhum contra.')
ON CONFLICT DO NOTHING;

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 2. Reembolsos: visto por passada (UNLOGGED), faltas, webhook
-- ═════════════════════════════════════════════════════════════════════════════════════
ALTER TABLE monde.dem_reembolso ADD COLUMN IF NOT EXISTS faltas smallint DEFAULT 0;
COMMENT ON COLUMN monde.dem_reembolso.faltas IS
  'v6.6.5 (0331): passadas COMPLETAS seguidas sem o item (fechamento ok); zera quando volta; 2 = saiu da lista e e apagado.';
COMMENT ON COLUMN monde.dem_reembolso.lido_em IS
  'v6.6.5 (0331): ultima ESCRITA do item (novo ou mudado). Item relido igual nao e tocado; o visto por passada vive em monde.dem_reembolso_visto.';

CREATE UNLOGGED TABLE IF NOT EXISTS monde.dem_reembolso_visto (
  passada  bigint  NOT NULL,
  id       text    NOT NULL,
  PRIMARY KEY (passada, id)
);
ALTER TABLE monde.dem_reembolso_visto ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.dem_reembolso_visto FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.dem_reembolso_visto IS
  'v6.6.5 (0331): ids vistos na passada de /refunds em curso (UNLOGGED, sem WAL: substitui a regravacao de toda linha). Escrita por monde_dem_reembolso_gravar; lida e limpa por monde_dem_reembolso_fechar_passada. Esvaziada por crash => se perdeu mais de 10% dos vistos, o fechamento cai na guarda "encolheu" (nao apaga nada); abaixo disso os itens nao vistos levam 1 falta e se recuperam na passada seguinte (so 2 faltas seguidas apagam).';

-- Vistos da passada EM CURSO na hora do push (linhas com passada = a do controle), para ela fechar "ok" e não "encolheu".
INSERT INTO monde.dem_reembolso_visto (passada, id)
SELECT r.passada, r.id
  FROM monde.dem_reembolso r
 WHERE r.passada = (SELECT NULLIF(btrim(c.valor), '')::bigint FROM monde.ingest_control c WHERE c.chave = 'dem_reemb_passada')
ON CONFLICT DO NOTHING;

CREATE TABLE IF NOT EXISTS monde.webhook_entrega (
  entrega_id   text         PRIMARY KEY,
  evento       text         NOT NULL,
  ocorrida_em  timestamptz  NOT NULL,
  recebida_em  timestamptz  NOT NULL DEFAULT now(),
  ids          integer      NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_monde_webhook_entrega_recebida ON monde.webhook_entrega (recebida_em);
ALTER TABLE monde.webhook_entrega ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.webhook_entrega FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.webhook_entrega IS
  'v6.6.5 (0331): entregas de webhook do Monde FORA do espelho de contas (refunds.*; people.* na M4), para dedup por X-Monde-Delivery. Guarda so evento, instante e quantos ids — nunca o corpo. Escrita por monde_webhook_registrar; podada em 30 dias por monde_ct_podar.';

CREATE TABLE IF NOT EXISTS monde.dem_reembolso_excluido (
  id           text         PRIMARY KEY,
  emissao      date         NOT NULL,
  excluido_em  timestamptz  NOT NULL DEFAULT now()
);
ALTER TABLE monde.dem_reembolso_excluido ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.dem_reembolso_excluido FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.dem_reembolso_excluido IS
  'v6.6.5 (0331): rastro de reembolso que SAIU (404 do webhook ou 2 passadas completas sem ele): id, mes (emissao) e instante. A conferencia do Demonstrativo marca o mes como em transito se saiu depois do corte. Escrita por monde_dem_reembolso_aplicar/fechar_passada; podada em 7 dias no fechamento.';

CREATE TABLE IF NOT EXISTS monde.dem_reembolso_pendencia (
  id          text         PRIMARY KEY,
  evento      text         NOT NULL,
  marcado_em  timestamptz  NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_monde_dem_reembolso_pendencia_marcado ON monde.dem_reembolso_pendencia (marcado_em);
ALTER TABLE monde.dem_reembolso_pendencia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.dem_reembolso_pendencia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.dem_reembolso_pendencia IS
  'v6.6.5 (0331): reembolsos avisados pelo webhook (refunds.changed/deleted) e ainda nao relidos em GET /refunds/{id}. Escrita por monde_webhook_registrar; limpa por monde_dem_reembolso_aplicar (so o que foi marcado ate o inicio da leitura).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 3. Venda (D9): mudou_em
-- ═════════════════════════════════════════════════════════════════════════════════════
ALTER TABLE monde.dem_venda_produto ADD COLUMN IF NOT EXISTS mudou_em timestamptz;
COMMENT ON COLUMN monde.dem_venda_produto.mudou_em IS
  'v6.6.5 (0331): quando os VALORES do item mudaram pela ultima vez (herdado na substituicao se o item voltou igual; NULL = linha anterior a 0331, vale lido_em). A conferencia marca a venda em transito por COALESCE(mudou_em, lido_em) > corte.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 4. Funções
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION monde.dem_reembolso_upsert(p_itens jsonb, p_passada bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
-- 0331 (D8): validação + escrita SÓ do que é novo ou mudou. Interna: chamada por monde_dem_reembolso_gravar (passada) e
-- monde_dem_reembolso_aplicar (webhook), que já seguram o advisory lock de monde.dem_reembolso. Item igual NÃO é tocado
-- (nem lido_em): antes, cada passada regravava as ~10 mil linhas.
DECLARE
  v_pos     bigint;
  v_campo   text;
  v_receb   integer;
  v_novos   integer;
  v_mudados integer;
BEGIN
  IF p_passada IS NULL THEN
    RAISE EXCEPTION 'PASSADA_OBRIGATORIA: monde.dem_reembolso_upsert exige p_passada' USING ERRCODE = '22023';
  END IF;
  IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: p_itens deve ser um array json' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_itens) AS x WHERE jsonb_typeof(x) <> 'object') THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: todo elemento de p_itens deve ser um objeto json' USING ERRCODE = '22023';
  END IF;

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

  -- Mesmo id repetido no payload: vale o ÚLTIMO. Valor na escala da coluna (14,2) antes de comparar, senão um valor com
  -- mais casas pareceria "mudado" a cada passada.
  WITH e AS (
    SELECT DISTINCT ON (r.id) r.id, r.tipo, round(r.valor, 2) AS valor, r.emissao, r.vencimento
      FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
           LATERAL jsonb_to_record(t.x) AS r(id text, tipo text, valor numeric, emissao date, vencimento date)
     ORDER BY r.id, t.pos DESC
  ), m AS (
    SELECT e.* FROM e
      LEFT JOIN monde.dem_reembolso d ON d.id = e.id
     WHERE d.id IS NULL
        OR (d.tipo, d.valor, d.emissao, d.vencimento) IS DISTINCT FROM (e.tipo, e.valor, e.emissao, e.vencimento)
  ), up AS (
    INSERT INTO monde.dem_reembolso AS d (id, tipo, valor, emissao, vencimento, passada, lido_em, mudou_em, faltas)
    SELECT m.id, m.tipo, m.valor, m.emissao, m.vencimento, p_passada, now(), now(), 0 FROM m
    ON CONFLICT (id) DO UPDATE SET
      tipo       = EXCLUDED.tipo,
      valor      = EXCLUDED.valor,
      emissao    = EXCLUDED.emissao,
      vencimento = EXCLUDED.vencimento,
      passada    = GREATEST(d.passada, EXCLUDED.passada),
      lido_em    = now(),
      mudou_em   = now()
    RETURNING (xmax = 0) AS novo
  )
  SELECT (SELECT count(*) FROM e)::integer, (count(*) FILTER (WHERE novo))::integer, (count(*) FILTER (WHERE NOT novo))::integer
    INTO v_receb, v_novos, v_mudados
    FROM up;

  RETURN jsonb_build_object('recebidos', v_receb, 'novos', v_novos, 'mudados', v_mudados,
                            'inalterados', v_receb - v_novos - v_mudados);
END;
$function$
;
REVOKE ALL ON FUNCTION monde.dem_reembolso_upsert(jsonb, bigint) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.monde_dem_reembolso_gravar(p_itens jsonb, p_passada bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_up jsonb;
BEGIN
  IF p_passada IS NULL THEN
    RAISE EXCEPTION 'PASSADA_OBRIGATORIA: monde_dem_reembolso_gravar exige p_passada' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('monde.dem_reembolso', 0));

  -- 0331 (D8): grava só o novo/mudado (valida tudo antes) ...
  v_up := monde.dem_reembolso_upsert(p_itens, p_passada);

  -- ... e marca como visto NESTA passada numa tabela UNLOGGED (sem WAL), que o fechamento lê e limpa.
  INSERT INTO monde.dem_reembolso_visto (passada, id)
  SELECT DISTINCT p_passada, x ->> 'id' FROM jsonb_array_elements(p_itens) AS x
  ON CONFLICT DO NOTHING;

  RETURN jsonb_build_object('gravados', v_up -> 'recebidos', 'novos', v_up -> 'novos', 'mudados', v_up -> 'mudados',
                            'inalterados', v_up -> 'inalterados');
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_dem_reembolso_gravar(jsonb, bigint) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_reembolso_gravar(jsonb, bigint) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_dem_reembolso_fechar_passada(p_passada bigint, p_paginas integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_vistos  integer;
  v_total   integer;
  v_faltou  integer;
  v_rem     integer;
BEGIN
  IF p_passada IS NULL OR p_paginas IS NULL THEN
    RAISE EXCEPTION 'PASSADA_OBRIGATORIA: monde_dem_reembolso_fechar_passada exige p_passada e p_paginas' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('monde.dem_reembolso', 0));

  -- Rastro de exclusão (trânsito na conferência) vive 7 dias.
  DELETE FROM monde.dem_reembolso_excluido x WHERE x.excluido_em < now() - interval '7 days';

  -- 0331 (D8): "visto nesta passada" vem de monde.dem_reembolso_visto (antes: a coluna passada, regravada em toda linha).
  SELECT (count(*) FILTER (WHERE EXISTS (SELECT 1 FROM monde.dem_reembolso_visto v
                                           WHERE v.passada = p_passada AND v.id = r.id)))::integer,
         count(*)::integer
    INTO v_vistos, v_total
    FROM monde.dem_reembolso r;

  -- Guarda "encolheu": passada que viu < 90% do que a tabela tem (ou nada) NÃO apaga, NÃO conta falta e NÃO conta como
  -- completa. A tabela de vistos é UNLOGGED: se um crash do banco a esvaziar no meio da passada, cai aqui (falha segura).
  IF v_vistos = 0 OR v_vistos < 0.9 * v_total THEN
    DELETE FROM monde.dem_reembolso_visto v WHERE v.passada <= p_passada;
    RETURN jsonb_build_object('situacao', 'encolheu', 'vistos', v_vistos, 'total', v_total);
  END IF;

  -- Falta nesta passada: +1. Voltou: zera (só toca quem tinha falta). Duas passadas completas seguidas sem o item = saiu
  -- da lista (mesma regra de antes). O reembolso excluído avisado pelo webhook sai na hora (monde_dem_reembolso_aplicar).
  UPDATE monde.dem_reembolso r SET faltas = COALESCE(r.faltas, 0) + 1
   WHERE NOT EXISTS (SELECT 1 FROM monde.dem_reembolso_visto v WHERE v.passada = p_passada AND v.id = r.id);
  GET DIAGNOSTICS v_faltou = ROW_COUNT;
  UPDATE monde.dem_reembolso r SET faltas = 0
   WHERE COALESCE(r.faltas, 0) > 0
     AND EXISTS (SELECT 1 FROM monde.dem_reembolso_visto v WHERE v.passada = p_passada AND v.id = r.id);
  WITH d AS (DELETE FROM monde.dem_reembolso r WHERE COALESCE(r.faltas, 0) >= 2 RETURNING r.id, r.emissao)
  INSERT INTO monde.dem_reembolso_excluido AS x (id, emissao, excluido_em)
  SELECT d.id, d.emissao, now() FROM d
  ON CONFLICT (id) DO UPDATE SET emissao = EXCLUDED.emissao, excluido_em = EXCLUDED.excluido_em;
  GET DIAGNOSTICS v_rem = ROW_COUNT;

  DELETE FROM monde.dem_reembolso_visto v WHERE v.passada <= p_passada;

  INSERT INTO monde.ingest_control (chave, valor, atualizado_em) VALUES
    ('dem_reemb_passada_completa_em', now()::text,        now()),
    ('dem_reemb_passada_completa',    p_passada::text,    now()),
    ('dem_reemb_paginas_ultima',      p_paginas::text,    now())
  ON CONFLICT (chave) DO UPDATE SET valor = EXCLUDED.valor, atualizado_em = EXCLUDED.atualizado_em;

  RETURN jsonb_build_object('situacao', 'ok', 'removidos', v_rem, 'faltaram', v_faltou, 'vistos', v_vistos, 'total', v_total);
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_dem_reembolso_fechar_passada(bigint, integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_reembolso_fechar_passada(bigint, integer) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_dem_reembolso_aplicar(p_itens jsonb, p_excluidos uuid[], p_inicio_leitura timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0331 (D8): resultado da releitura dos reembolsos avisados pelo webhook (GET /refunds/{id}). p_itens = os que voltaram
-- (mesmo formato de monde_dem_reembolso_gravar); p_excluidos = os que deram 404 ou perderam a emissão (fora do
-- Demonstrativo). Limpa a pendência só de quem foi lido e foi marcado ATÉ p_inicio_leitura: aviso que chegou durante a
-- leitura sobrevive e vira releitura.
DECLARE
  v_passada bigint;
  v_up      jsonb;
  v_rem     integer;
  v_limp    integer;
BEGIN
  IF p_excluidos IS NULL OR cardinality(p_excluidos) > 1000 THEN
    RAISE EXCEPTION 'EXCLUIDOS_INVALIDOS: p_excluidos ausente ou com mais de 1000 ids' USING ERRCODE = '22023';
  END IF;
  IF p_inicio_leitura IS NULL OR p_inicio_leitura > now() + interval '2 minutes' THEN
    RAISE EXCEPTION 'INICIO_LEITURA_INVALIDO: p_inicio_leitura ausente ou adiante do relogio do banco' USING ERRCODE = '22023';
  END IF;
  IF p_itens IS NOT NULL AND jsonb_typeof(p_itens) = 'array' AND EXISTS (
       SELECT 1 FROM jsonb_array_elements(p_itens) AS x
        WHERE jsonb_typeof(x) = 'object' AND (x ->> 'id') = ANY (SELECT e::text FROM unnest(p_excluidos) AS e)) THEN
    RAISE EXCEPTION 'ID_EM_DOBRO: um mesmo id veio em p_itens e em p_excluidos' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('monde.dem_reembolso', 0));

  -- passada da linha NOVA = a passada em curso (a coluna não decide mais exclusão; fica como rastro).
  SELECT COALESCE(NULLIF(btrim(c.valor), '')::bigint, 0) INTO v_passada
    FROM monde.ingest_control c WHERE c.chave = 'dem_reemb_passada';
  v_up := monde.dem_reembolso_upsert(p_itens, COALESCE(v_passada, 0));

  -- Saiu: apaga e deixa rastro (mês + instante) para a conferência marcar o mês como em trânsito.
  WITH d AS (DELETE FROM monde.dem_reembolso r WHERE r.id IN (SELECT e::text FROM unnest(p_excluidos) AS e)
             RETURNING r.id, r.emissao)
  INSERT INTO monde.dem_reembolso_excluido AS x (id, emissao, excluido_em)
  SELECT d.id, d.emissao, now() FROM d
  ON CONFLICT (id) DO UPDATE SET emissao = EXCLUDED.emissao, excluido_em = EXCLUDED.excluido_em;
  GET DIAGNOSTICS v_rem = ROW_COUNT;

  -- Confirmado pela API: zera a falta (senão a próxima ausência na lista o apagaria logo depois da confirmação).
  UPDATE monde.dem_reembolso r SET faltas = 0
   WHERE COALESCE(r.faltas, 0) > 0 AND r.id IN (SELECT x ->> 'id' FROM jsonb_array_elements(p_itens) AS x);

  DELETE FROM monde.dem_reembolso_pendencia p
   WHERE p.marcado_em <= p_inicio_leitura
     AND (p.id IN (SELECT x ->> 'id' FROM jsonb_array_elements(p_itens) AS x)
          OR p.id IN (SELECT e::text FROM unnest(p_excluidos) AS e));
  GET DIAGNOSTICS v_limp = ROW_COUNT;

  RETURN jsonb_build_object('novos', v_up -> 'novos', 'mudados', v_up -> 'mudados', 'inalterados', v_up -> 'inalterados',
                            'removidos', v_rem, 'pendencias_limpas', v_limp);
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_dem_reembolso_aplicar(jsonb, uuid[], timestamptz) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_reembolso_aplicar(jsonb, uuid[], timestamptz) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_dem_reembolso_pendencias(p_limite integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0331 (D8): ids de reembolso avisados pelo webhook e ainda não relidos, mais antigo primeiro.
BEGIN
  IF p_limite IS NULL OR p_limite < 1 OR p_limite > 500 THEN
    RAISE EXCEPTION 'LIMITE_INVALIDO: p_limite deve estar entre 1 e 500' USING ERRCODE = '22023';
  END IF;
  RETURN jsonb_build_object(
    'ids', COALESCE((SELECT jsonb_agg(z.id ORDER BY z.marcado_em, z.id)
                       FROM (SELECT p.id, p.marcado_em FROM monde.dem_reembolso_pendencia p
                              ORDER BY p.marcado_em, p.id LIMIT p_limite) z), '[]'::jsonb),
    'total', (SELECT count(*) FROM monde.dem_reembolso_pendencia));
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_dem_reembolso_pendencias(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_reembolso_pendencias(integer) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_webhook_registrar(p_entrega_id text, p_evento text, p_ocorrida_em timestamp with time zone, p_ids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0331 (D8): entregas de webhook FORA do espelho de contas (que segue em monde_ct_webhook_registrar). Hoje: refunds.*;
-- a M4 da v6.6.5 acrescenta people.*. Só sinal: o corpo nunca é guardado, só os ids viram pendência.
DECLARE
  v_ids  uuid[];
  v_novo boolean;
  v_enf  integer := 0;
BEGIN
  IF p_entrega_id IS NULL OR btrim(p_entrega_id) = '' OR length(p_entrega_id) > 200 THEN
    RAISE EXCEPTION 'ENTREGA_INVALIDA: p_entrega_id deve ser texto nao vazio de ate 200 caracteres' USING ERRCODE = '22023';
  END IF;
  IF p_evento IS NULL OR p_evento NOT IN ('refunds.changed', 'refunds.deleted') THEN
    RAISE EXCEPTION 'EVENTO_NAO_SUPORTADO: monde_webhook_registrar trata refunds.changed e refunds.deleted' USING ERRCODE = '22023';
  END IF;
  IF p_ocorrida_em IS NULL OR p_ocorrida_em > now() + interval '1 hour' THEN
    RAISE EXCEPTION 'OCORRIDA_INVALIDA: p_ocorrida_em ausente ou adiante do relogio do banco (+1 h)' USING ERRCODE = '22023';
  END IF;
  IF p_ids IS NULL OR cardinality(p_ids) > 1000 THEN
    RAISE EXCEPTION 'IDS_INVALIDOS: p_ids ausente ou com mais de 1000 ids' USING ERRCODE = '22023';
  END IF;

  v_ids := ARRAY(SELECT DISTINCT i FROM unnest(p_ids) AS i WHERE i IS NOT NULL);

  INSERT INTO monde.webhook_entrega (entrega_id, evento, ocorrida_em, ids)
  VALUES (p_entrega_id, p_evento, p_ocorrida_em, cardinality(v_ids))
  ON CONFLICT (entrega_id) DO NOTHING;
  GET DIAGNOSTICS v_enf = ROW_COUNT;
  v_novo := v_enf > 0;
  v_enf  := 0;

  IF v_novo THEN
    -- 1ª entrega de reembolsos vista: daqui em diante a passada completa é diária (TS) e a regeneração aceita 26 h.
    INSERT INTO monde.ingest_control (chave, valor, atualizado_em)
    VALUES ('dem_reemb_webhook_desde', now()::text, now())
    ON CONFLICT (chave) DO NOTHING;

    IF cardinality(v_ids) > 0 THEN
      INSERT INTO monde.dem_reembolso_pendencia AS p (id, evento, marcado_em)
      SELECT i::text, p_evento, now() FROM unnest(v_ids) AS i
      ON CONFLICT (id) DO UPDATE SET evento = EXCLUDED.evento, marcado_em = EXCLUDED.marcado_em;
      GET DIAGNOSTICS v_enf = ROW_COUNT;
    END IF;
  END IF;

  RETURN jsonb_build_object('duplicada', NOT v_novo, 'enfileiradas', v_enf);
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_webhook_registrar(text, text, timestamptz, uuid[]) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_webhook_registrar(text, text, timestamptz, uuid[]) TO service_role;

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
  v_antes     jsonb;    -- 0331 (D9): {produto_venda_id: {v: valores, m: mudou_em}} do que sai
  v_sumiu     boolean;  -- 0331 (D9): algum item do intervalo não voltou no payload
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
                      AND a.attnum > 0 AND NOT a.attisdropped AND a.attname NOT IN ('lido_em', 'mudou_em'))  -- 0331: mudou_em é do banco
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

  -- 0331 (D9): retrato do que sai (mesmo predicado do DELETE), para o item que voltar IGUAL herdar o mudou_em. Linha
  -- anterior à 0331 não tem mudou_em: vale o lido_em dela.
  SELECT COALESCE(jsonb_object_agg(l.produto_venda_id::text,
           jsonb_build_object('v', to_jsonb(l) - 'lido_em' - 'mudou_em', 'm', COALESCE(l.mudou_em, l.lido_em))), '{}'::jsonb)
    INTO v_antes
    FROM monde.dem_venda_produto l
   WHERE l.data_venda BETWEEN p_de AND p_ate
      OR l.produto_venda_id IN (
           SELECT r.produto_venda_id FROM jsonb_populate_recordset(NULL::monde.dem_venda_produto, p_linhas) AS r
         );

  -- 0331 (D9): item que estava no intervalo e NÃO voltou ⇒ o intervalo mudou; ninguém herda (conservador).
  SELECT EXISTS (
    SELECT k FROM jsonb_object_keys(v_antes) AS k
    EXCEPT
    SELECT r.produto_venda_id::text FROM jsonb_populate_recordset(NULL::monde.dem_venda_produto, p_linhas) AS r
  ) INTO v_sumiu;

  -- Apaga o intervalo E os ids do payload (item que mudou de dia colidiria na PK).
  DELETE FROM monde.dem_venda_produto l
   WHERE l.data_venda BETWEEN p_de AND p_ate
      OR l.produto_venda_id IN (
           SELECT r.produto_venda_id FROM jsonb_populate_recordset(NULL::monde.dem_venda_produto, p_linhas) AS r
         );
  GET DIAGNOSTICS v_removidas = ROW_COUNT;

  -- 0331 (D9): `n` tem exatamente as colunas de valor da tabela (sem lido_em/mudou_em), com os mesmos tipos — a
  -- comparação com o retrato é jsonb x jsonb (números comparados por valor).
  WITH n AS (
    SELECT r.produto_venda_id, r.venda_id, r.venda_numero, r.data_venda, r.produto_id, r.produto_situacao,
           COALESCE(r.comissao, 0) AS comissao, COALESCE(r.over_valor, 0) AS over_valor, COALESCE(r.taxa_du, 0) AS taxa_du,
           COALESCE(r.taxa_rav, 0) AS taxa_rav, COALESCE(r.taxa_cc_du, 0) AS taxa_cc_du,
           COALESCE(r.taxa_cc_rav, 0) AS taxa_cc_rav, COALESCE(r.desconto, 0) AS desconto,
           COALESCE(r.valor_total, 0) AS valor_total, COALESCE(r.taxa_servico, 0) AS taxa_servico
      FROM jsonb_populate_recordset(NULL::monde.dem_venda_produto, p_linhas) AS r
  ), ins AS (
    INSERT INTO monde.dem_venda_produto (
      produto_venda_id, venda_id, venda_numero, data_venda, produto_id, produto_situacao, comissao, over_valor,
      taxa_du, taxa_rav, taxa_cc_du, taxa_cc_rav, desconto, valor_total, taxa_servico, mudou_em
    )
    SELECT n.produto_venda_id, n.venda_id, n.venda_numero, n.data_venda, n.produto_id, n.produto_situacao,
           n.comissao, n.over_valor, n.taxa_du, n.taxa_rav, n.taxa_cc_du, n.taxa_cc_rav, n.desconto, n.valor_total,
           n.taxa_servico,
           CASE WHEN NOT v_sumiu AND (v_antes -> (n.produto_venda_id::text) -> 'v') = to_jsonb(n)
                THEN (v_antes -> (n.produto_venda_id::text) ->> 'm')::timestamptz
                ELSE now() END
      FROM n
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
  v_webhook  timestamptz;  -- 0331 (D8): 1ª entrega de refunds.* vista (passada completa passa a ser diária)
  v_pr_n     integer;      -- 0331 (D8): reembolsos avisados pelo webhook e ainda não relidos
  v_pr_vel   integer;      -- 0331 (D8): desses, marcados há mais de 12 h (releitura parada)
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
        ('Descontos da venda',       'Desconto',               CASE WHEN COALESCE(pc.kind = 'operation', false) THEN 0::numeric ELSE -v.desconto END),  -- 0331 regra 1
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
  -- 0331 (D8): com o webhook de reembolsos ativo, a passada completa é diária (26 h de folga) e a releitura dos avisados
  -- não pode estar parada.
  SELECT NULLIF(btrim(c.valor), '')::timestamptz INTO v_webhook
    FROM monde.ingest_control c WHERE c.chave = 'dem_reemb_webhook_desde';
  SELECT count(*)::integer, (count(*) FILTER (WHERE p.marcado_em < now() - interval '12 hours'))::integer
    INTO v_pr_n, v_pr_vel
    FROM monde.dem_reembolso_pendencia p;

  SELECT count(*)::integer INTO v_misto FROM monde.sb_demonstrativo s WHERE s.bloco = 'misto';

  v_completa := v_pend_ini = 0 AND v_pend_vel = 0 AND v_venda_n > 0
                AND COALESCE(v_passada >= now() - CASE WHEN v_webhook IS NULL THEN interval '6 hours' ELSE interval '26 hours' END, false)  -- 0331
                AND v_pr_vel = 0  -- 0331
                AND COALESCE(v_proj_em >= now() - interval '3 hours', false);

  v_av := jsonb_build_object(
    'categorias_sem_grupo', jsonb_build_object('n', v_sem_cat, 'nomes', v_nomes),
    'itens_sem_catalogo', v_n,
    'pendencias_venda', jsonb_build_object('n', v_pend_n, 'mais_antiga', v_pend_ant, 'inicial', v_pend_ini,
                                           'marcadas_ha_mais_de_12h', v_pend_vel),
    'projecao_sb_conta_em', v_proj_em,
    'tipos_reembolso_desconhecidos', v_desc,
    'ultima_passada_reembolso', v_passada,
    'webhook_reembolso_desde', v_webhook,
    'webhook_reembolso_ultima_entrega', (SELECT max(w.recebida_em) FROM monde.webhook_entrega w WHERE w.evento LIKE 'refunds.%'),
    'pendencias_reembolso', jsonb_build_object('n', v_pr_n, 'marcadas_ha_mais_de_12h', v_pr_vel),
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
    -- venda em trânsito: dia pendente no mês, item do mês que MUDOU depois do corte (0331), ou venda com data entre os dois dias (0329)
    SELECT date_trunc('month', p.data::timestamp)::date AS competencia FROM monde.dem_venda_pendencia p
    UNION
    SELECT date_trunc('month', v.data_venda::timestamp)::date FROM monde.dem_venda_produto v
     WHERE COALESCE(v.mudou_em, v.lido_em) > v_corte   -- 0331 (D9): relido IGUAL não marca trânsito
        OR (v.data_venda > LEAST(v_dia_up, v_dia_reg) AND v.data_venda <= GREATEST(v_dia_up, v_dia_reg))
  ), tr AS MATERIALIZED (
    -- reembolso em trânsito: item do mês que mudou depois do corte, ou com emissão entre os dois dias (0329)
    SELECT DISTINCT date_trunc('month', r.emissao::timestamp)::date AS competencia
      FROM monde.dem_reembolso r
     WHERE r.mudou_em > v_corte
        OR (r.emissao > LEAST(v_dia_up, v_dia_reg) AND r.emissao <= GREATEST(v_dia_up, v_dia_reg))
        OR EXISTS (SELECT 1 FROM monde.dem_reembolso_pendencia p WHERE p.id = r.id)   -- 0331 (D8): avisado, não relido
    UNION   -- 0331 (D8): reembolso que SAIU (404 do webhook ou 2 faltas) depois do corte: o mês dele está num lado só
    SELECT date_trunc('month', x.emissao::timestamp)::date FROM monde.dem_reembolso_excluido x WHERE x.excluido_em > v_corte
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
  v_api integer;  -- 0331: entregas de refunds.* (e, na M4, people.*)
  v_cnf integer;
  v_div integer;
BEGIN
  DELETE FROM monde.conta_webhook_entrega w WHERE w.recebida_em < now() - interval '30 days';
  GET DIAGNOSTICS v_ent = ROW_COUNT;
  DELETE FROM monde.webhook_entrega w WHERE w.recebida_em < now() - interval '30 days';  -- 0331
  GET DIAGNOSTICS v_api = ROW_COUNT;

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

  RETURN jsonb_build_object('webhook_entregas', v_ent, 'webhook_entregas_api', v_api, 'conferencias', v_cnf, 'divergencias', v_div);
END;
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_podar() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_podar() TO service_role;

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 5. Comentários
-- ═════════════════════════════════════════════════════════════════════════════════════

COMMENT ON FUNCTION monde.dem_reembolso_upsert(jsonb, bigint) IS
  'v6.6.5 (0331): INTERNA (sem EXECUTE para ninguem alem do dono). Valida itens de reembolso ({id, tipo, valor, emissao, vencimento}; chave fora da lista e recusada; [] e legitimo; id repetido: vale o ultimo) e escreve SO o novo ou mudado (tipo, valor na escala 14,2, emissao, vencimento); item igual nao e tocado. Devolve {recebidos, novos, mudados, inalterados}. Quem chama segura o advisory lock de monde.dem_reembolso.';

COMMENT ON FUNCTION public.monde_dem_reembolso_gravar(jsonb, bigint) IS
  'v6.6.5 (0331): pagina da passada p_passada de /refunds: grava so o novo/mudado (monde.dem_reembolso_upsert) e marca os ids como vistos em monde.dem_reembolso_visto (UNLOGGED). Devolve {gravados (itens distintos recebidos), novos, mudados, inalterados}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

COMMENT ON FUNCTION public.monde_dem_reembolso_fechar_passada(bigint, integer) IS
  'v6.6.5 (0331): fecha a passada p_passada. Guarda encolheu (vistos < 90% do total, ou 0): nao apaga, nao conta falta, nao marca completa. Ok: faltas + 1 em quem nao foi visto, zera em quem voltou, apaga quem chegou a 2 faltas (duas passadas completas seguidas sem o item), limpa os vistos e grava dem_reemb_passada_completa(_em)/paginas_ultima. Devolve {situacao, removidos, faltaram, vistos, total}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

COMMENT ON FUNCTION public.monde_dem_reembolso_aplicar(jsonb, uuid[], timestamptz) IS
  'v6.6.5 (0331): resultado da releitura por id dos reembolsos avisados pelo webhook. p_itens (formato do gravar) grava so o novo/mudado; p_excluidos (404 ou sem emissao) sai na hora; um mesmo id nos dois e recusado. Limpa as pendencias dos ids lidos marcadas ate p_inicio_leitura (aviso durante a leitura sobrevive). Devolve {novos, mudados, inalterados, removidos, pendencias_limpas}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

COMMENT ON FUNCTION public.monde_dem_reembolso_pendencias(integer) IS
  'v6.6.5 (0331): SO LEITURA. Ate p_limite (1..500) ids de reembolso avisados pelo webhook e nao relidos, mais antigo primeiro, e o total pendente: {ids, total}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

COMMENT ON FUNCTION public.monde_webhook_registrar(text, text, timestamptz, uuid[]) IS
  'v6.6.5 (0331): registra uma entrega de webhook fora do espelho de contas (hoje refunds.changed/deleted). Dedup por p_entrega_id em monde.webhook_entrega (repetida => {duplicada: true, enfileiradas: 0}). Nova: grava dem_reemb_webhook_desde no controle na 1a vez e marca cada id em monde.dem_reembolso_pendencia (marcado_em = agora). So sinal: o corpo nunca e guardado. Max 1000 ids; p_ocorrida_em no futuro (+1 h) e recusada; outro evento e recusado (EVENTO_NAO_SUPORTADO). Retorna {duplicada, enfileiradas}. SEM exigir_acesso no corpo POR DESENHO: rota de webhook (service_role); protegida so por GRANT.';

COMMENT ON FUNCTION public.monde_ct_podar() IS
  'v6.6.2 (+0331): poda — entregas de webhook com mais de 30 dias (monde.conta_webhook_entrega e, desde a 0331, monde.webhook_entrega), contas_divergencia de cargas com conferencia COMPLETA ha mais de 30 dias (ou parada ha 90 dias) e contas_conferencia com mais de 180 dias. Retorna {webhook_entregas, webhook_entregas_api, conferencias, divergencias}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

COMMENT ON FUNCTION public.monde_sb_regenerar_demonstrativo() IS
  'v6.6.4: refaz monde.sb_demonstrativo (sombra do Demonstrativo competencia) so da API, janela 2024-01-01 ate dezembro do ano corrente (SP), cortada no DIA da regeneracao (0329: emissao/data da venda <= hoje SP, como o upload, exportado com emissao ate o dia). (1) categorias: sb_conta x conta_categoria x categoria, nao cancelada/excluida, categoria nao repasse, sem par em dem_regra_exclusao (categoria, tipo da conta), mes = emissao, valor +cc.valor (receita) ou -cc.valor (despesa), grupo = dem_categoria_grupo (descricao, natureza) > financeiro.dim_categoria > Sem grupo, tipo = dem_grupo_tipo > natureza; (2) venda: dem_venda_produto x produto_catalogo (operacao = kind operation): Receitas da venda (Comissao, Over, Taxa DU, Taxa RAV, Taxa de Servico so de nao-operacao, Operacao propria so de operacao) e Descontos da venda (Desconto so de nao-operacao (0331, regra 1), Taxa CC DU, Taxa CC RAV), mes = data da venda, linha so se algum item contribuiu <> 0; (3) reembolsos por item (Reembolso Cliente se tipo customer, senao Fornecedor; >= 0 Receitas da venda, < 0 Descontos da venda; mes = emissao); agrega por (competencia, grupo, descricao) com bloco misto. TRUNCATE com lock_timeout 5 s (pulado/tabela_em_uso); projecao vazia => pulado antes de tocar a sombra. Log em sb_regeneracao_demonstrativo com avisos e completa (0 pendencias inicial, nenhuma pendencia de venda marcada ha mais de 12 h, dem_venda_produto nao vazia, passada completa de reembolso nas ultimas 6 h, ou 26 h com o webhook de reembolsos ativo (0331), sem pendencia de webhook marcada ha mais de 12 h, projecao sb_conta regenerada nas ultimas 3 h). Lock 4017090 (try). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao/cron (service_role).';


COMMENT ON FUNCTION public.monde_sb_conferir_demonstrativo() IS
  'v6.6.4: SO LEITURA. Sombra (monde.sb_demonstrativo, da ultima regeneracao ok) x upload (raw.demonstrativo_competencia), FULL JOIN em (competencia, grupo, descricao), ausente = 0, diferenca = sombra - upload, |dif| >= 0,005. Corte = LEAST(iniciada_em da regeneracao, max(carregado_em) do upload) - 30 min. Classe, nesta ordem: lista_nominal (chave em sb_lista_nominal_dem com a MESMA diferenca ao centavo); em_transito (insumo da linha mudou depois do corte: conta x categoria com atualizado_em/excluida_em > corte; venda: dia pendente no mes ou item do mes que MUDOU depois do corte (0331: COALESCE(mudou_em, lido_em)); reembolso: item do mes com mudou_em > corte ou avisado pelo webhook e ainda nao relido (0331); 0329: conta, venda ou reembolso com data em (LEAST, GREATEST] do dia SP da exportacao do upload (max(carregado_em) - 30 min) e do dia SP da regeneracao); real (o resto; sem tolerancia em R$). Devolve {situacao, janela, contagens, divergentes: [{chave AAAA-MM|grupo|descricao, grao dem_linha_mes, mes, classe, lista_nominal, valor_upload, valor_sombra, diferenca}], truncado, regeneracao: {agora, ultima_completa_em}}: ate 500, reais primeiro e depois por |dif| decrescente. A chave regeneracao vem em TODA situacao (o chamador a retira antes de monde_sb_conferencia_gravar). Sem sombra/upload: situacao sem_sombra | sem_upload; lock da sombra ou do upload ocupado: pulado (motivo lock_ocupado | upload_em_curso). Le sob os locks compartilhados 4017090 e 4017010. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

