-- ---------------------------------------------------------------------------
-- 0320 — feat(v6.6.3/M4a): Fonte API, etapa 3 — FILAS que deixam o tick de contas alimentar a sombra das bases
--        financeiras (0319): quais movimentos ainda não tiveram o detalhe lido, quais pessoas citadas pela sombra ainda
--        não têm nome, a tentativa/espera de cada pendência e o nome das operações extraído das vendas.
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ — só objetos NOVOS, mais UM `CREATE OR REPLACE`:
--       1. UMA tabela `monde.sb_pendencia_tentativa` (PK `(tipo, id)`): quantas vezes a leitura de uma pendência falhou e
--          quando foi a última — o molde de `monde.conta_referencia_ausente`/`monde_ct_referencias_tentadas` (0315). RLS
--          ligada, sem policy, REVOKE ALL de PUBLIC/anon/authenticated. SEM FK. `tipo` (movimento_detalhe | pessoa_nome)
--          e `ultimo_motivo` (nao_encontrado | sem_nome | erro) são validados NAS RPCs, não por CHECK (ampliar CHECK é
--          destrutivo — skill banco-e-rpc §5; tipo novo = ampliar o array da função, aditivo). Mesmo critério de `sb_nome`.
--       2. UM índice parcial novo: `monde.movimentacao (data DESC, id) WHERE detalhe_lido_em IS NULL AND excluida_em IS NULL`
--          (a fila de movimentos sem detalhe, em ordem). O `EXISTS` por movimento já é servido por índices da 0313
--          (`idx_monde_conta_movimento_movimento` em `conta_movimento (movimento_id)` e
--          `idx_monde_conta_cartao_item_movimento` em `conta_cartao_item (movimento_id) WHERE movimento_id IS NOT NULL`,
--          que o `=` implica) — NENHUM índice extra neles.
--       3. CINCO RPCs `SECURITY DEFINER` service_role-only:
--            `monde_sb_movimentos_pendentes(integer)` (STABLE), `monde_sb_pessoas_pendentes(integer)` (VOLATILE: lock consultivo; lê a SOMBRA),
--            `monde_sb_pendencia_falha(text, uuid[], text)` (VOLATILE), `monde_sb_nomes_operacao_relatorio()` (VOLATILE)
--            e o `CREATE OR REPLACE` de `monde_sb_nomes_upsert(text, jsonb)` (ver 4).
--       4. `monde_sb_nomes_upsert` (0319, aplicada) é REDEFINIDA a partir do corpo vivo da 0319 mudando SÓ isto: o item SEM a
--          chave `extra` preserva o `extra` já gravado no UPDATE (e insere `'{}'`); `"extra": null` continua gravando `'{}'`;
--          objeto grava o objeto. Validações, assinatura, retorno e ACLs iguais. Implementação: dois INSERT … ON CONFLICT
--          encadeados (itens com `extra` × itens sem), sobre o lote já deduplicado por id (vale o ÚLTIMO) — o `WHERE …
--          IS DISTINCT FROM` de cada ramo compara exatamente o que aquele ramo escreve, então "atualizado" não conta à toa.
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: nenhuma tabela, coluna, view ou dado pré-existente é alterado;
--     as quatro RPCs são novas. O REPLACE de `monde_sb_nomes_upsert` só muda o caso "item sem chave `extra`" — nenhum
--     código em produção chama a RPC ainda (a 0319 acabou de entrar; o chamador nasce na M4), e para item COM `extra`
--     (inclusive null) o comportamento é idêntico ao da 0319. Nada aqui escreve em `raw.*`, `financeiro.*`, `analytics.*`
--     nem no espelho de contas/vendas: o contato com `monde.movimentacao`, `conta_movimento`, `conta_cartao_item`,
--     `conta`, `pessoa` e `vendas_produto_linha` é só de LEITURA; as escritas são em tabelas NOVAS (`sb_pendencia_tentativa`)
--     e em `sb_nome` (tabela da 0319, povoada só pelas RPCs de nomes). Nenhum DROP/TRUNCATE/UPDATE/DELETE no nível de topo
--     (DML só em corpo de função).
--   • RPCs DE MÁQUINA: nenhuma chama `app.exigir_acesso` — POR DESENHO: rota de ingestão (service_role), sem sessão de
--     usuário; a proteção é o GRANT (REVOKE de PUBLIC/anon/authenticated, EXECUTE só a service_role), a mesma classe de
--     `monde_ct_*` (0313) e `monde_sb_*` (0319). Todas `SET search_path = ''`, nomes qualificados. Erros nomeados `22023`
--     citando posição/limite, NUNCA conteúdo. D6: as filas devolvem SÓ ids (nenhum nome, documento ou descrição sai).
--   • HISTÓRICO: a fila de movimentos filtra por `v_inicio` = `DATE '2024-01-01'` — a MESMA constante de
--     `monde_sb_regenerar` (0319); mudou lá, mude aqui. A fila de pessoas lê a própria sombra e herda o recorte dela.
--     Sombra vazia (UNLOGGED após crash, antes da próxima regeneração) ⇒ fila de pessoas com 0 pendentes até a
--     regeneração seguinte — risco aceito (some sozinho; a regeneração registra o crash no log).
--   • ESPERA/TRAVA: pendência com 5+ tentativas está TRAVADA (sai da fila e é só contada); com a última tentativa há menos de
--     6 horas está em ESPERA (sai da fila, continua contada em `pendentes`). `pendentes` = o que ainda falta ler, fora os
--     travados (inclui os em espera); `travados` = com 5+ tentativas. Os dois números não dependem do `p_limite`.
--   • DOWN (manual, destrutivo — comentário `--`; objetos NOVOS + o corpo anterior de `monde_sb_nomes_upsert` = o da 0319):
--       DROP FUNCTION public.monde_sb_nomes_operacao_relatorio();
--       DROP FUNCTION public.monde_sb_pendencia_falha(text, uuid[], text);
--       DROP FUNCTION public.monde_sb_pessoas_pendentes(integer);
--       DROP FUNCTION public.monde_sb_movimentos_pendentes(integer);
--       DROP INDEX monde.idx_monde_movimentacao_sem_detalhe;
--       DROP TABLE monde.sb_pendencia_tentativa;
--       -- e reaplicar o CREATE OR REPLACE FUNCTION public.monde_sb_nomes_upsert(text, jsonb) da 0319 (§3.1), que grava
--       -- sempre `'{}'` quando falta `extra`.
-- ---------------------------------------------------------------------------

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 1. Tabela e índice
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS monde.sb_pendencia_tentativa (
  tipo          text        NOT NULL,
  id            uuid        NOT NULL,
  tentativas    integer     NOT NULL DEFAULT 0,
  ultima_em     timestamptz NOT NULL DEFAULT now(),
  ultimo_motivo text,
  PRIMARY KEY (tipo, id)
);
ALTER TABLE monde.sb_pendencia_tentativa ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_pendencia_tentativa FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_pendencia_tentativa IS
  'v6.6.3: tentativas de leitura que falharam por pendencia (tipo movimento_detalhe | pessoa_nome, id = movimento ou pessoa). 5+ tentativas = travada (sai da fila); ultima tentativa ha menos de 6 h = em espera. Tipo e motivo (nao_encontrado | sem_nome | erro) validados em monde_sb_pendencia_falha, nao por CHECK. Sem FK. Escrita so por monde_sb_pendencia_falha (service_role).';

-- A fila de movimentos sem detalhe, em ordem (mais recente primeiro; o id fecha o empate).
CREATE INDEX IF NOT EXISTS idx_monde_movimentacao_sem_detalhe
  ON monde.movimentacao (data DESC, id)
  WHERE detalhe_lido_em IS NULL AND excluida_em IS NULL;

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 2. RPCs de fila
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 2.1 Movimentos LIGADOS (a uma conta ou a um item de fatura de cartão) cujo detalhe ainda não foi lido. É o complemento
--     de `monde_ct_movimentos_sem_detalhe` (0313), que olha só os SOLTOS.
CREATE OR REPLACE FUNCTION public.monde_sb_movimentos_pendentes(p_limite integer)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_inicio constant date := DATE '2024-01-01';   -- = v_inicio de monde_sb_regenerar (0319): início do histórico
BEGIN
  IF p_limite IS NULL OR p_limite < 1 OR p_limite > 1000 THEN
    RAISE EXCEPTION 'LIMITE_INVALIDO: p_limite deve estar entre 1 e 1000' USING ERRCODE = '22023';
  END IF;

  RETURN (
    WITH base AS (
      SELECT m.id, m.data,
             COALESCE(t.tentativas, 0) AS tentativas,
             COALESCE(t.ultima_em > now() - interval '6 hours', false) AS em_espera
        FROM monde.movimentacao m
        LEFT JOIN monde.sb_pendencia_tentativa t ON t.tipo = 'movimento_detalhe' AND t.id = m.id
       WHERE m.excluida_em IS NULL
         AND m.detalhe_lido_em IS NULL
         AND m.data >= v_inicio
         AND (EXISTS (SELECT 1 FROM monde.conta_movimento cm WHERE cm.movimento_id = m.id)
              OR EXISTS (SELECT 1 FROM monde.conta_cartao_item ci WHERE ci.movimento_id = m.id))
    )
    SELECT jsonb_build_object(
      'itens', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('id', x.id, 'data', x.data) ORDER BY x.data DESC, x.id)
          FROM (SELECT b.id, b.data
                  FROM base b
                 WHERE b.tentativas < 5 AND NOT b.em_espera
                 ORDER BY b.data DESC, b.id
                 LIMIT p_limite) x
      ), '[]'::jsonb),
      'pendentes', count(*) FILTER (WHERE b2.tentativas < 5),
      'travados',  count(*) FILTER (WHERE b2.tentativas >= 5)
    )
    FROM base b2
  );
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_movimentos_pendentes(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_movimentos_pendentes(integer) TO service_role;
COMMENT ON FUNCTION public.monde_sb_movimentos_pendentes(integer) IS
  'v6.6.3: fila dos movimentos LIGADOS (conta_movimento ou conta_cartao_item) sem detalhe lido, desde 2024-01-01, fora da espera/trava de sb_pendencia_tentativa (tipo movimento_detalhe). {itens:[{id,data}], pendentes, travados}; ordem data DESC, id. p_limite 1..1000 senao 22023. Complemento de monde_ct_movimentos_sem_detalhe (so os soltos). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role). Devolve so ids/datas.';

-- 2.2 Pessoas citadas por conta e ainda sem nome. Para cada pessoa, a conta mais recente (por onde o nome é buscado).
CREATE OR REPLACE FUNCTION public.monde_sb_pessoas_pendentes(p_limite integer)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE   -- toma lock consultivo (não é STABLE)
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  IF p_limite IS NULL OR p_limite < 1 OR p_limite > 1000 THEN
    RAISE EXCEPTION 'LIMITE_INVALIDO: p_limite deve estar entre 1 e 1000' USING ERRCODE = '22023';
  END IF;

  -- Candidatos = pessoas que a SOMBRA cita sem nome (D6: só as pessoas citadas pelas bases). A sombra é UNLOGGED e
  -- refeita por TRUNCATE: só se lê sob o lock consultivo COMPARTILHADO 4017090 (0319). Sem esperar — regeneração em
  -- curso ⇒ fila vazia neste tick, com `ocupada` = true e contagens NULL (não "zero pendentes").
  -- Medido (11/12): ler `monde.conta` inteira (DISTINCT ON por pessoa) custava ~18 s por chamada (heap largo, I/O);
  -- pela sombra, ~0,1–0,3 s. Qualquer conta da pessoa traz o nome no detalhe: não precisa da mais recente.
  IF NOT pg_try_advisory_xact_lock_shared(4017090) THEN
    RETURN jsonb_build_object('itens', '[]'::jsonb, 'pendentes', NULL, 'travados', NULL, 'ocupada', true);
  END IF;

  RETURN (
    WITH cit AS (
      -- `pessoa IS NULL` na sombra = sem nome em sb_nome e em monde.pessoa na última regeneração.
      SELECT m.pessoa_id, m.conta_id, m.data_movimentacao AS ref
        FROM monde.sb_movimentacao m WHERE m.pessoa IS NULL AND m.pessoa_id IS NOT NULL
      UNION ALL
      SELECT a.pessoa_id, a.conta_id, a.vencimento
        FROM monde.sb_aberto a WHERE a.pessoa IS NULL AND a.pessoa_id IS NOT NULL
      UNION ALL
      SELECT r.pessoa_id, r.conta_id, COALESCE(r.liquidacao, r.vencimento)
        FROM monde.sb_contas_receber r WHERE r.pessoa IS NULL AND r.pessoa_id IS NOT NULL
    ), pp AS (
      -- GROUP BY (hash), não DISTINCT ON (sort de ~170 mil linhas com 2 MB de work_mem); conta = a de menor id (estável).
      SELECT x.pessoa_id, max(x.ref) AS ref, min(x.conta_id::text)::uuid AS conta_id
        FROM cit x GROUP BY x.pessoa_id
    ), base AS (
      -- Nome que chegou DEPOIS da última regeneração (sb_nome ou espelho de vendas) já tira a pessoa da fila.
      SELECT pp.pessoa_id, pp.conta_id, pp.ref,
             COALESCE(t.tentativas, 0) AS tentativas,
             COALESCE(t.ultima_em > now() - interval '6 hours', false) AS em_espera
        FROM pp
        LEFT JOIN monde.sb_pendencia_tentativa t ON t.tipo = 'pessoa_nome' AND t.id = pp.pessoa_id
       WHERE NOT EXISTS (SELECT 1 FROM monde.sb_nome n WHERE n.tipo = 'pessoa' AND n.id = pp.pessoa_id)
         AND NOT EXISTS (SELECT 1 FROM monde.pessoa p WHERE p.id = pp.pessoa_id AND btrim(COALESCE(p.nome, '')) <> '')
    )
    SELECT jsonb_build_object(
      'itens', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('pessoa_id', y.pessoa_id, 'conta_id', y.conta_id)
                         ORDER BY y.ref DESC NULLS LAST, y.pessoa_id)
          FROM (SELECT b.pessoa_id, b.conta_id, b.ref
                  FROM base b
                 WHERE b.tentativas < 5 AND NOT b.em_espera
                 ORDER BY b.ref DESC NULLS LAST, b.pessoa_id
                 LIMIT p_limite) y
      ), '[]'::jsonb),
      'pendentes', count(*) FILTER (WHERE b2.tentativas < 5),
      'travados',  count(*) FILTER (WHERE b2.tentativas >= 5),
      'ocupada',   false
    )
    FROM base b2
  );
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_pessoas_pendentes(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_pessoas_pendentes(integer) TO service_role;
COMMENT ON FUNCTION public.monde_sb_pessoas_pendentes(integer) IS
  'v6.6.3: fila das pessoas que a SOMBRA cita sem nome (sb_movimentacao, sb_aberto, sb_contas_receber com pessoa NULL; ainda sem nome em sb_nome nem em monde.pessoa), fora da espera/trava (tipo pessoa_nome). {itens:[{pessoa_id,conta_id}], pendentes, travados, ocupada}; conta = uma conta da pessoa na sombra (menor id); ordem pela data mais recente DESC, pessoa_id. Le a sombra sob pg_try_advisory_xact_lock_shared(4017090): regeneracao em curso => itens vazio, ocupada true, contagens NULL. p_limite 1..1000 senao 22023. D6: so ids. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';

-- 2.3 Registro de falha de leitura por pendência (UPSERT atômico; ids repetidos contam uma vez).
CREATE OR REPLACE FUNCTION public.monde_sb_pendencia_falha(p_tipo text, p_ids uuid[], p_motivo text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_n integer;
BEGIN
  IF p_tipo IS NULL OR NOT (p_tipo = ANY (ARRAY['movimento_detalhe', 'pessoa_nome']::text[])) THEN
    RAISE EXCEPTION 'TIPO_INVALIDO: p_tipo deve ser movimento_detalhe ou pessoa_nome' USING ERRCODE = '22023';
  END IF;
  IF p_motivo IS NULL OR NOT (p_motivo = ANY (ARRAY['nao_encontrado', 'sem_nome', 'erro']::text[])) THEN
    RAISE EXCEPTION 'MOTIVO_INVALIDO: p_motivo deve ser nao_encontrado, sem_nome ou erro' USING ERRCODE = '22023';
  END IF;
  IF p_ids IS NULL THEN
    RAISE EXCEPTION 'IDS_INVALIDOS: p_ids nao pode ser nulo' USING ERRCODE = '22023';
  END IF;
  IF cardinality(p_ids) > 500 THEN
    RAISE EXCEPTION 'IDS_DEMAIS: no maximo 500 ids por chamada (recebidos %)', cardinality(p_ids) USING ERRCODE = '22023';
  END IF;
  IF cardinality(p_ids) = 0 THEN
    RETURN 0;
  END IF;

  WITH ids AS (
    SELECT DISTINCT i FROM unnest(p_ids) AS u(i) WHERE i IS NOT NULL
  ), up AS (
    INSERT INTO monde.sb_pendencia_tentativa AS s (tipo, id, tentativas, ultima_em, ultimo_motivo)
    SELECT p_tipo, ids.i, 1, now(), p_motivo FROM ids
    ON CONFLICT (tipo, id) DO UPDATE
      SET tentativas = s.tentativas + 1, ultima_em = now(), ultimo_motivo = EXCLUDED.ultimo_motivo
    RETURNING 1
  )
  SELECT count(*)::integer INTO v_n FROM up;

  RETURN v_n;
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_pendencia_falha(text, uuid[], text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_pendencia_falha(text, uuid[], text) TO service_role;
COMMENT ON FUNCTION public.monde_sb_pendencia_falha(text, uuid[], text) IS
  'v6.6.3: registra uma falha de leitura por pendencia: tipo (movimento_detalhe | pessoa_nome) e motivo (nao_encontrado | sem_nome | erro) validados aqui; ate 500 ids por chamada (senao 22023), vazio = 0, ids repetidos contam uma vez. UPSERT: tentativas = 1 ou + 1, ultima_em = now(), ultimo_motivo. Devolve quantos tocou. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 3. Nomes
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 3.1 REPLACE de monde_sb_nomes_upsert (0319 §3.1, corpo vivo). ÚNICA mudança: item SEM a chave `extra` preserva o `extra`
--     já gravado (e insere '{}'); `"extra": null` grava '{}'; objeto grava o objeto. Dois INSERT … ON CONFLICT encadeados.
CREATE OR REPLACE FUNCTION public.monde_sb_nomes_upsert(p_tipo text, p_itens jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_re   constant text := '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';
  v_perm text[];
  v_pos  bigint;
  v_k    text;
  v_ins  integer;
  v_upd  integer;
  v_tot  integer;
BEGIN
  IF p_tipo IS NULL OR NOT (p_tipo = ANY (ARRAY['conta_bancaria', 'centro_custo', 'operacao', 'pessoa', 'grupo_categoria']::text[])) THEN
    RAISE EXCEPTION 'TIPO_INVALIDO: % nao e um tipo de nome (conta_bancaria, centro_custo, operacao, pessoa, grupo_categoria)', p_tipo
      USING ERRCODE = '22023';
  END IF;
  IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: p_itens deve ser um array json' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_itens) > 20000 THEN
    RAISE EXCEPTION 'ITENS_DEMAIS: no maximo 20000 itens por chamada (recebidos %)', jsonb_array_length(p_itens)
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x) <> 'object'
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'ITEM_INVALIDO: o item na posicao % nao e um objeto', v_pos USING ERRCODE = '22023';
  END IF;

  -- D6: pessoa = só id + nome (sem documento, e-mail, telefone). Demais tipos: id, nome e extra.
  v_perm := CASE WHEN p_tipo = 'pessoa' THEN ARRAY['id', 'nome'] ELSE ARRAY['id', 'nome', 'extra'] END;
  SELECT t.pos, k.key INTO v_pos, v_k
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_object_keys(t.x) AS k(key)
   WHERE k.key <> ALL (v_perm)
   ORDER BY t.pos, k.key LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'CHAVE_NAO_PERMITIDA: item na posicao %, chave "%" (tipo %: so %)', v_pos, v_k, p_tipo, array_to_string(v_perm, '/')
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x -> 'id') IS DISTINCT FROM 'string' OR (t.x ->> 'id') !~ v_re
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'ID_INVALIDO: item na posicao %, chave "id" deve ser um uuid', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x -> 'nome') IS DISTINCT FROM 'string' OR btrim(t.x ->> 'nome') = ''
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'NOME_INVALIDO: item na posicao %, chave "nome" deve ser um texto nao vazio', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE t.x ? 'extra' AND jsonb_typeof(t.x -> 'extra') NOT IN ('object', 'null')
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'EXTRA_INVALIDO: item na posicao %, chave "extra" deve ser um objeto', v_pos USING ERRCODE = '22023';
  END IF;

  -- Mesmo id repetido no lote: vale o ÚLTIMO (senão o ON CONFLICT atingiria a mesma linha 2x) — inclusive quanto a ter
  -- ou não a chave `extra`. `tem_extra` separa os dois ramos: com a chave (objeto ou null) o `extra` é SOBRESCRITO;
  -- sem a chave o `extra` já gravado é PRESERVADO (o UPDATE nem o menciona). Ids disjuntos entre os ramos.
  WITH itens AS (
    SELECT DISTINCT ON ((t.x ->> 'id')::uuid)
           (t.x ->> 'id')::uuid AS id,
           btrim(t.x ->> 'nome') AS nome,
           (t.x ? 'extra') AS tem_extra,
           CASE WHEN jsonb_typeof(t.x -> 'extra') = 'object' THEN t.x -> 'extra' ELSE '{}'::jsonb END AS extra
      FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
     ORDER BY (t.x ->> 'id')::uuid, t.pos DESC
  ), up_com AS (
    INSERT INTO monde.sb_nome AS s (tipo, id, nome, extra, atualizado_em)
    SELECT p_tipo, i.id, i.nome, i.extra, now() FROM itens i WHERE i.tem_extra
    ON CONFLICT (tipo, id) DO UPDATE
      SET nome = EXCLUDED.nome, extra = EXCLUDED.extra, atualizado_em = EXCLUDED.atualizado_em
      WHERE (s.nome, s.extra) IS DISTINCT FROM (EXCLUDED.nome, EXCLUDED.extra)
    RETURNING (xmax = 0) AS inserido
  ), up_sem AS (
    INSERT INTO monde.sb_nome AS s (tipo, id, nome, extra, atualizado_em)
    SELECT p_tipo, i.id, i.nome, '{}'::jsonb, now() FROM itens i WHERE NOT i.tem_extra
    ON CONFLICT (tipo, id) DO UPDATE
      SET nome = EXCLUDED.nome, atualizado_em = EXCLUDED.atualizado_em
      WHERE s.nome IS DISTINCT FROM EXCLUDED.nome
    RETURNING (xmax = 0) AS inserido
  ), up AS (
    SELECT inserido FROM up_com
    UNION ALL
    SELECT inserido FROM up_sem
  )
  SELECT count(*) FILTER (WHERE up.inserido), count(*) FILTER (WHERE NOT up.inserido), (SELECT count(*) FROM itens)
    INTO v_ins, v_upd, v_tot
    FROM up;

  RETURN jsonb_build_object('tipo', p_tipo, 'recebidos', v_tot, 'inseridos', v_ins, 'atualizados', v_upd,
                            'inalterados', v_tot - v_ins - v_upd);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_nomes_upsert(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_nomes_upsert(text, jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_sb_nomes_upsert(text, jsonb) IS
  'v6.6.3: upsert do cache de nomes por (tipo, id). Itens [{id, nome, extra?}]. Item SEM a chave extra preserva o extra ja gravado (insere {}); extra null grava {}; objeto grava o objeto (0320). Tipo fora da lista = 22023; em pessoa so id e nome (D6). Devolve inseridos/atualizados/inalterados. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';

-- 3.2 Nomes das operações a partir das vendas: own_operation.{id, name} de monde.vendas_produto_linha → sb_nome ('operacao').
--     Vale a linha mais recente por id (lido_em DESC; produto_venda_id fecha o empate). Não mexe no `extra` (preserva).
CREATE OR REPLACE FUNCTION public.monde_sb_nomes_operacao_relatorio()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_re  constant text := '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';
  v_ins integer;
  v_upd integer;
  v_tot integer;
BEGIN
  WITH cand AS (
    -- O cast só acontece dentro do CASE que já testou a forma de uuid (a ordem dos predicados do WHERE não é garantida).
    SELECT CASE WHEN (l.raw -> 'own_operation' ->> 'id') ~ v_re THEN (l.raw -> 'own_operation' ->> 'id')::uuid END AS id,
           btrim(l.raw -> 'own_operation' ->> 'name') AS nome,
           l.lido_em, l.produto_venda_id
      FROM monde.vendas_produto_linha l
     WHERE jsonb_typeof(l.raw -> 'own_operation') = 'object'
  ), itens AS (
    SELECT DISTINCT ON (c.id) c.id, c.nome
      FROM cand c
     WHERE c.id IS NOT NULL AND c.nome IS NOT NULL AND c.nome <> ''
     ORDER BY c.id, c.lido_em DESC, c.produto_venda_id
  ), up AS (
    INSERT INTO monde.sb_nome AS s (tipo, id, nome, extra, atualizado_em)
    SELECT 'operacao', i.id, i.nome, '{}'::jsonb, now() FROM itens i
    ON CONFLICT (tipo, id) DO UPDATE
      SET nome = EXCLUDED.nome, atualizado_em = EXCLUDED.atualizado_em
      WHERE s.nome IS DISTINCT FROM EXCLUDED.nome
    RETURNING (xmax = 0) AS inserido
  )
  SELECT count(*) FILTER (WHERE up.inserido), count(*) FILTER (WHERE NOT up.inserido), (SELECT count(*) FROM itens)
    INTO v_ins, v_upd, v_tot
    FROM up;

  RETURN jsonb_build_object('recebidos', v_tot, 'inseridos', v_ins, 'atualizados', v_upd,
                            'inalterados', v_tot - v_ins - v_upd);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_nomes_operacao_relatorio() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_nomes_operacao_relatorio() TO service_role;
COMMENT ON FUNCTION public.monde_sb_nomes_operacao_relatorio() IS
  'v6.6.3: grava em sb_nome (tipo operacao) o par own_operation.id x own_operation.name de monde.vendas_produto_linha (linha mais recente por id; so id em forma de uuid e nome nao vazio). Nao mexe no extra. Devolve {recebidos, inseridos, atualizados, inalterados}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';
