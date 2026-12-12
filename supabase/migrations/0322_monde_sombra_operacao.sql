-- ---------------------------------------------------------------------------
-- 0322 — feat(v6.6.3/M4c): Fonte API, etapa 3 — SOMBRA da base Operação (hoje `raw.lancamentos_operacao`, vinda do robô),
--        montada só do espelho de CONTAS e de VENDAS do Monde, mais a fila das vendas que o espelho de vendas não tem e a
--        tabela permanente com a operação delas. Schema `monde`, prefixo `sb_`; RPCs `public.monde_sb_*`.
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ — só objetos NOVOS, mais UM `CREATE OR REPLACE`:
--       1. QUATRO tabelas: `monde.sb_operacao` (UNLOGGED, refeita a cada regeneração: as colunas de `raw.lancamentos_operacao`
--          + rastreio `conta_id`/`venda_id`/`regra`), `monde.sb_venda_ausente` (UNLOGGED, refeita junto: as vendas citadas
--          que o espelho de vendas não tem, a fila da M4), `monde.sb_venda_operacao` (LOGGED, permanente: a operação das
--          vendas que o espelho de vendas NÃO tem) e `monde.sb_regeneracao_operacao` (log próprio). RLS ligada, sem
--          policy, REVOKE ALL de PUBLIC/anon/authenticated em todas. SEM FK.
--       2. QUATRO RPCs `SECURITY DEFINER` service_role-only: `monde_sb_regenerar_operacao()`,
--          `monde_sb_vendas_ausentes_pendentes(integer)` (VOLATILE: lock consultivo; lê a sombra),
--          `monde_sb_vendas_operacao_upsert(jsonb)` e o
--          `CREATE OR REPLACE` de `monde_sb_pendencia_falha(text, uuid[], text)` (ver 3).
--       3. `monde_sb_pendencia_falha` (0320, aplicada — é o corpo VIVO) é REDEFINIDA mudando SÓ a lista de tipos aceitos:
--          `movimento_detalhe`, `pessoa_nome` + `venda_operacao`. Mensagem do erro de tipo atualizada; assinatura, retorno,
--          validações restantes e ACLs iguais.
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: tabelas e RPCs novas; o REPLACE só ACRESCENTA um valor à lista
--     de tipos (quem chamava com os dois tipos antigos continua igual). Nada aqui escreve em `raw.*`, `financeiro.*`,
--     `analytics.*` nem no espelho de contas/vendas: o contato com `monde.conta`, `conta_item`, `venda`, `pessoa`, `sb_nome`
--     é só de LEITURA; as escritas são em tabelas NOVAS. Nenhuma tela muda; nenhum leitor da sombra de Operação existe
--     nesta migration (a chave `sb_fonte` de `lancamentos-operacao` segue em `upload`). Nenhum DROP/TRUNCATE/UPDATE/DELETE
--     no nível de topo: os TRUNCATE que existem (`sb_operacao` e `sb_venda_ausente`, no mesmo comando) são de CORPO de função,
--     sobre tabelas NOVAS.
--   • BASE PARALELA, SEM FK: a promoção do upload faz `TRUNCATE … CASCADE` (0278) — uma FK seria varrida junto.
--   • REGRA (briefing §8 itens 3–8, §9.1, D7/D9/D11/D12). UNIVERSO: contas não excluídas, não canceladas, tipo ≠
--     `credit_card_invoice`, com liquidação ≥ 2022-10-01 (D9) ou em aberto. Uma linha por CONTA × VENDA:
--       itens          — conta com itens que trazem venda: uma linha por venda distinta dos itens; valor = |valor_final| se a
--                        conta tem UMA venda nos itens, senão |Σ valor dos itens daquela venda|; tipo = Entrada se a soma dos
--                        itens daquela venda ≥ 0, senão Saída (99,6% dos pares do robô, §9.1);
--       venda_da_conta — sem itens com venda, com `conta.venda_id`: |valor_final|, tipo pela natureza (credit = Entrada);
--       operacao_da_conta — sem itens com venda, sem venda, com `conta.operacao_id` (e não comissão): |valor_final|, natureza;
--       sem_operacao_comissao — TODA conta tipo `commission` (qualquer item/venda/operação que traga): UMA linha, operação NULL (D11);
--       sem_operacao_itens — conta com itens, nenhum com venda, sem venda e sem operação: operação NULL (D7);
--       direto_fornecedor — (§8 item 5) pagamento do cliente direto ao fornecedor, SEM conta: de `monde.venda.raw->'payments'`,
--                        todo objeto SOB uma chave `vendor` (qualquer profundidade; cada nó visitado uma vez) com `due_date` e
--                        `products[]` soma Σ products[].(payment_amount, senão amount, senão 0) no dia `due_date`; por venda ×
--                        dia, Σ ≠ 0 gera DUAS linhas iguais (Entrada e Saída), `lancamento_numero` NULL, `conta_id` NULL,
--                        descrição 'Direto no Fornecedor', pessoa NULL, vencimento NULL. Só vendas não canceladas, com
--                        operação da PRÓPRIA venda (sem operação não entra; contada), dia entre 2022-10-01 e hoje (SP).
--     Operação da linha = a da venda no espelho (`raw`: `operation` objeto/texto, senão a antiga `operation_id`), senão
--     `sb_venda_operacao`, senão a da CONTA. Conta de outro tipo sem nenhum vínculo NÃO entra. Linha de venda (itens /
--     venda_da_conta) cuja operação não se resolve em lugar nenhum NÃO entra: venda sem operação não pertence à base
--     "lançamentos por operação" (o robô não a mostra, §8 item 8; medido no ensaio: 46 mil linhas / R$ 114 mi de vendas
--     comuns). A venda AUSENTE ainda não lida também fica fora até o tick ler a operação dela. As duas são CONTADAS em
--     `avisos`. "Sem operação" (D7/D11) = lançamento da base que a API não liga a operação: comissões e conta com itens
--     sem venda (D12: calcula TODAS as operações, sem recorte por operação).
--   • RPCs DE MÁQUINA: nenhuma chama `app.exigir_acesso` — POR DESENHO (rota de ingestão, service_role, sem sessão de
--     usuário); a proteção é o GRANT (REVOKE de PUBLIC/anon/authenticated; EXECUTE só a service_role). Mesma classe de
--     `monde_ct_*` (0313) e `monde_sb_*` (0319/0320). Todas `SET search_path = ''`, nomes qualificados. Erros nomeados
--     `22023` citando posição/nome do campo/limite, NUNCA conteúdo (D6: nenhum nome, documento ou descrição sai das filas).
--   • TRAVA: `monde_sb_regenerar_operacao()` usa o MESMO `pg_try_advisory_xact_lock(4017090)` da `monde_sb_regenerar`
--     (0319): ocupado ⇒ `pulado`; o TRUNCATE espera no máximo 5 s (tabela em uso ⇒ `pulado`) e o `lock_timeout` do chamador é
--     restaurado. As duas regenerações se excluem entre si (e quem LÊ `sb_operacao` — UNLOGGED, TRUNCATE não é MVCC-safe —
--     toma o lock COMPARTILHADO 4017090, como nas outras sombras). Não escreve em `sb_regeneracao`: a
--     `monde_sb_conferir` lê `max(concluida_em)` dela como frescor das OUTRAS bases; o log desta é `sb_regeneracao_operacao`.
--   • DEPENDÊNCIA: `monde.conta.tipo` = `kind` da API; a comissão é `tipo = 'commission'` (briefing §8 item 6).
--   • DOWN (manual, destrutivo — comentário `--`; objetos NOVOS + o corpo anterior de `monde_sb_pendencia_falha` = o da 0320 §2.3,
--     que aceita só movimento_detalhe e pessoa_nome):
--       DROP FUNCTION public.monde_sb_vendas_operacao_upsert(jsonb);
--       DROP FUNCTION public.monde_sb_vendas_ausentes_pendentes(integer);
--       DROP FUNCTION public.monde_sb_regenerar_operacao();
--       DROP TABLE monde.sb_regeneracao_operacao, monde.sb_venda_operacao, monde.sb_venda_ausente, monde.sb_operacao;
--       -- ⚠ `sb_venda_operacao` guarda dado LIDO DA API (detalhe de cada venda ausente): dropar perde a leitura, que só volta
--       --   relendo a fila inteira (~850 detalhes). As outras três são regeneráveis.
--       -- e reaplicar o CREATE OR REPLACE FUNCTION public.monde_sb_pendencia_falha(text, uuid[], text) da 0320 (§2.3).
-- ---------------------------------------------------------------------------

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 1. Tabelas
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 1.1 A sombra: o formato de raw.lancamentos_operacao (menos id/carregado_em) + rastreio. UNLOGGED: refeita INTEIRA a cada
--     regeneração (num crash volta VAZIA; a próxima regeneração a refaz).
CREATE UNLOGGED TABLE IF NOT EXISTS monde.sb_operacao (
  arquivo_origem     text          NOT NULL DEFAULT 'api',
  linha_origem       integer       NOT NULL,
  lancamento_numero  text,
  venda_numero       text,
  pessoa             text,
  descricao          text,
  liquidacao         date,
  vencimento         date,
  valor              numeric(18,2),
  operacao           text,
  tipo               text,
  operacao_id        text,
  -- rastreio
  conta_id           uuid,                         -- NULL na regra direto_fornecedor (não há conta)
  venda_id           uuid,
  regra              text          NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_operacao_numero   ON monde.sb_operacao (lancamento_numero);
CREATE INDEX IF NOT EXISTS idx_monde_sb_operacao_operacao ON monde.sb_operacao (operacao_id);
CREATE INDEX IF NOT EXISTS idx_monde_sb_operacao_conta    ON monde.sb_operacao (conta_id);
ALTER TABLE monde.sb_operacao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_operacao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_operacao IS
  'v6.6.3: sombra de raw.lancamentos_operacao (formato do robo) montada do espelho de contas e de vendas: uma linha por conta x venda. regra: itens | venda_da_conta | operacao_da_conta | direto_fornecedor (sem conta: conta_id NULL, numero NULL) | sem_operacao_comissao | sem_operacao_itens (as duas ultimas com operacao/operacao_id NULL = "Sem operacao", D7/D11; venda sem operacao nao entra). arquivo_origem = api; linha_origem = ordem estavel (numero, conta, venda, regra). Universo: liquidacao >= 2022-10-01 ou em aberto (D9). Reconstruida por monde_sb_regenerar_operacao; leitor toma o lock consultivo compartilhado 4017090.';

-- 1.1b Fila: vendas citadas que o espelho de vendas não tem. Refeita pela regeneração a partir do MESMO cand (uma só
--      definição do universo). UNLOGGED como a sb_operacao; quem lê toma o lock compartilhado 4017090.
CREATE UNLOGGED TABLE IF NOT EXISTS monde.sb_venda_ausente (
  sale_id  uuid  PRIMARY KEY,
  ref      date
);
ALTER TABLE monde.sb_venda_ausente ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_venda_ausente FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_venda_ausente IS
  'v6.6.3: vendas citadas pelo universo da Operacao que NAO estao em monde.venda nem em sb_venda_operacao na ultima regeneracao; ref = data (liquidacao, senao vencimento) mais recente das contas que as citam. Refeita por monde_sb_regenerar_operacao; lida por monde_sb_vendas_ausentes_pendentes sob o lock compartilhado 4017090. Venda ausente nova so entra aqui na proxima regeneracao.';

-- 1.2 A operação das vendas que o espelho de vendas NÃO tem (lida do detalhe, uma vez). Permanente.
CREATE TABLE IF NOT EXISTS monde.sb_venda_operacao (
  sale_id       uuid        PRIMARY KEY,
  venda_numero  text,
  operacao_id   uuid,
  lido_em       timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE monde.sb_venda_operacao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_venda_operacao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_venda_operacao IS
  'v6.6.3: operacao (operacao_id NULL = a venda nao tem) e numero das vendas citadas pelas contas que NAO estao em monde.venda (buraco do espelho de vendas, fora do escopo corrigir). Escrita so por monde_sb_vendas_operacao_upsert (service_role). Permanente (LOGGED), sem FK.';

-- 1.3 Log de cada regeneração da Operação (mesmo formato de sb_regeneracao, que NÃO é tocada).
CREATE TABLE IF NOT EXISTS monde.sb_regeneracao_operacao (
  id            bigserial    PRIMARY KEY,
  iniciada_em   timestamptz  NOT NULL,
  concluida_em  timestamptz  NOT NULL,
  ms            integer      NOT NULL,
  contagens     jsonb        NOT NULL DEFAULT '{}'::jsonb,
  avisos        jsonb        NOT NULL DEFAULT '{}'::jsonb,
  passos        jsonb        NOT NULL DEFAULT '{}'::jsonb
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_regeneracao_operacao_fim ON monde.sb_regeneracao_operacao (concluida_em DESC);
ALTER TABLE monde.sb_regeneracao_operacao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_regeneracao_operacao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_regeneracao_operacao IS
  'v6.6.3: uma linha por regeneracao da Operacao que RODOU (nao por tick pulado): inicio, fim, ms, contagens por regra e avisos. Separada de sb_regeneracao (monde_sb_conferir le o frescor das outras bases dela).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 2. Regeneração da sombra de Operação
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.monde_sb_regenerar_operacao()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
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
    SELECT c.id, btrim(c.numero) AS numero, c.natureza, c.tipo, c.valor_final, c.venda_id, c.operacao_id,
           c.pessoa_id, c.descricao, c.liquidacao, c.vencimento
      FROM monde.conta c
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
  ), par AS MATERIALIZED (
    SELECT ct.id AS conta_id, iv.venda_id, 'itens'::text AS regra,
           CASE WHEN iv.nv = 1 THEN abs(ct.valor_final) ELSE COALESCE(abs(iv.soma), abs(ct.valor_final)) END AS valor,
           CASE WHEN iv.soma IS NULL THEN CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END
                WHEN iv.soma >= 0 THEN 'Entrada' ELSE 'Saída' END AS tipo,
           (iv.soma IS NULL) AS item_sem_valor
      FROM ct JOIN iv ON iv.conta_id = ct.id
     WHERE ct.tipo <> 'commission'
    UNION ALL
    SELECT ct.id, ct.venda_id, 'venda_da_conta', abs(ct.valor_final),
           CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END, false
      FROM ct
     WHERE ct.venda_id IS NOT NULL AND ct.tipo <> 'commission' AND NOT EXISTS (SELECT 1 FROM iv WHERE iv.conta_id = ct.id)
    UNION ALL
    -- D11: toda comissão é UMA linha "Sem operação" (a API não expõe a ligação comissão → venda), sem condição de item/venda.
    SELECT ct.id, NULL::uuid, 'sem_operacao_comissao', abs(ct.valor_final),
           CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END, false
      FROM ct
     WHERE ct.tipo = 'commission'
    UNION ALL
    SELECT ct.id, NULL::uuid, 'operacao_da_conta', abs(ct.valor_final),
           CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END, false
      FROM ct
     WHERE ct.venda_id IS NULL AND ct.operacao_id IS NOT NULL AND ct.tipo <> 'commission'
       AND NOT EXISTS (SELECT 1 FROM iv WHERE iv.conta_id = ct.id)
    UNION ALL
    SELECT ct.id, NULL::uuid, 'sem_operacao_itens', abs(ct.valor_final),
           CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END, false
      FROM ct
     WHERE ct.venda_id IS NULL AND ct.operacao_id IS NULL AND ct.tipo <> 'commission'
       AND NOT EXISTS (SELECT 1 FROM iv WHERE iv.conta_id = ct.id)
       AND EXISTS (SELECT 1 FROM monde.conta_item ci WHERE ci.conta_id = ct.id)
  ), vend AS MATERIALIZED (
    -- a venda do espelho: número e operação (chave `operation` objeto/texto; senão a antiga `operation_id`).
    -- O cast para uuid só acontece depois do teste de forma.
    -- `pay` = payments da venda só se NÃO cancelada e se cita `vendor` (pré-filtro barato para a regra direto_fornecedor).
    SELECT x.sale_id, x.venda_numero,
           CASE WHEN x.op ~ v_re THEN x.op::uuid END AS op_id,
           x.pay
      FROM (SELECT DISTINCT ON (v.sale_id) v.sale_id, v.venda_numero,
                   COALESCE(CASE jsonb_typeof(v.raw -> 'operation')
                              WHEN 'object' THEN v.raw -> 'operation' ->> 'id'
                              WHEN 'string' THEN v.raw ->> 'operation' END,
                            v.raw ->> 'operation_id') AS op,
                   CASE WHEN v.status IS DISTINCT FROM 'canceled'
                         AND COALESCE(v.raw ->> 'status', '') <> 'canceled'
                         AND jsonb_typeof(v.raw -> 'payments') IN ('object', 'array')
                         AND (v.raw -> 'payments')::text LIKE '%"vendor"%'
                        THEN v.raw -> 'payments' END AS pay
              FROM monde.venda v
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
      'contas_sem_detalhe',          (SELECT count(*) FROM monde.conta c0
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
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_regenerar_operacao() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_regenerar_operacao() TO service_role;
COMMENT ON FUNCTION public.monde_sb_regenerar_operacao() IS
  'v6.6.3: refaz monde.sb_operacao (sombra de raw.lancamentos_operacao) do espelho de contas e de vendas: uma linha por conta x venda (regras itens | venda_da_conta | operacao_da_conta | direto_fornecedor | sem_operacao_comissao | sem_operacao_itens) + refaz sb_venda_ausente (fila). Universo: nao excluida/cancelada, tipo <> credit_card_invoice, liquidacao >= 2022-10-01 ou em aberto; todas as operacoes (D12). Lock 4017090 (o mesmo de monde_sb_regenerar): ocupado ou tabela em uso => {situacao: pulado}. Log em sb_regeneracao_operacao (NAO em sb_regeneracao). Devolve {situacao, ms, contagens, avisos, passos}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 3. Fila e gravação das vendas que o espelho de vendas não tem
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 3.1 Vendas citadas pelo universo da sombra que não estão em monde.venda nem em sb_venda_operacao, lidas de
--     sb_venda_ausente (refeita pela regeneração — uma só definição do universo), fora da espera/trava de
--     sb_pendencia_tentativa ('venda_operacao'). VOLATILE: toma lock consultivo e lê tabela UNLOGGED refeita por TRUNCATE.
CREATE OR REPLACE FUNCTION public.monde_sb_vendas_ausentes_pendentes(p_limite integer)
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

  -- A fila é UNLOGGED e refeita por TRUNCATE: só se lê sob o lock consultivo COMPARTILHADO 4017090 (0319), sem esperar —
  -- regeneração em curso ⇒ fila vazia neste tick, `ocupada` = true e contagens NULL (não "zero pendentes").
  IF NOT pg_try_advisory_xact_lock_shared(4017090) THEN
    RETURN jsonb_build_object('itens', '[]'::jsonb, 'pendentes', NULL, 'travados', NULL, 'ocupada', true);
  END IF;

  RETURN (
    WITH pp AS (
      -- Venda que entrou em monde.venda ou em sb_venda_operacao DEPOIS da última regeneração já sai da fila.
      SELECT a.sale_id, a.ref
        FROM monde.sb_venda_ausente a
       WHERE NOT EXISTS (SELECT 1 FROM monde.venda v WHERE v.sale_id = a.sale_id)
         AND NOT EXISTS (SELECT 1 FROM monde.sb_venda_operacao s WHERE s.sale_id = a.sale_id)
    ), base AS (
      SELECT pp.sale_id, pp.ref,
             COALESCE(t.tentativas, 0) AS tentativas,
             COALESCE(t.ultima_em > now() - interval '6 hours', false) AS em_espera
        FROM pp
        LEFT JOIN monde.sb_pendencia_tentativa t ON t.tipo = 'venda_operacao' AND t.id = pp.sale_id
    )
    SELECT jsonb_build_object(
      'itens', COALESCE((
        SELECT jsonb_agg(jsonb_build_object('sale_id', y.sale_id) ORDER BY y.ref DESC NULLS LAST, y.sale_id)
          FROM (SELECT b.sale_id, b.ref
                  FROM base b
                 WHERE b.tentativas < 5 AND NOT b.em_espera
                 ORDER BY b.ref DESC NULLS LAST, b.sale_id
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
REVOKE EXECUTE ON FUNCTION public.monde_sb_vendas_ausentes_pendentes(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_vendas_ausentes_pendentes(integer) TO service_role;
COMMENT ON FUNCTION public.monde_sb_vendas_ausentes_pendentes(integer) IS
  'v6.6.3: fila das vendas citadas pelo universo da Operacao que NAO estao em monde.venda (sale_id) nem em sb_venda_operacao, lidas de sb_venda_ausente (refeita por monde_sb_regenerar_operacao: venda ausente nova so entra na fila apos a proxima regeneracao), fora da espera (<6 h) e da trava (5+) de sb_pendencia_tentativa (tipo venda_operacao). {itens:[{sale_id}], pendentes, travados, ocupada}; mais recentes primeiro (ref DESC, sale_id). Le sob pg_try_advisory_xact_lock_shared(4017090): regeneracao em curso => itens vazio, ocupada true, contagens NULL. p_limite 1..1000 senao 22023. D6: so ids. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';

-- 3.2 Grava a operação lida do detalhe de cada venda ausente. Itens: [{sale_id, venda_numero, operacao_id|null}].
CREATE OR REPLACE FUNCTION public.monde_sb_vendas_operacao_upsert(p_itens jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_re  constant text := '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';
  v_perm constant text[] := ARRAY['sale_id', 'venda_numero', 'operacao_id'];
  v_pos bigint;
  v_k   text;
  v_ins integer;
  v_upd integer;
  v_tot integer;
BEGIN
  IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: p_itens deve ser um array json' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_itens) > 5000 THEN
    RAISE EXCEPTION 'ITENS_DEMAIS: no maximo 5000 itens por chamada (recebidos %)', jsonb_array_length(p_itens)
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x) <> 'object'
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'ITEM_INVALIDO: o item na posicao % nao e um objeto', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT t.pos, k.key INTO v_pos, v_k
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_object_keys(t.x) AS k(key)
   WHERE k.key <> ALL (v_perm)
   ORDER BY t.pos, k.key LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'CHAVE_NAO_PERMITIDA: item na posicao %, chave "%" (so sale_id/venda_numero/operacao_id)', v_pos, v_k
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x -> 'sale_id') IS DISTINCT FROM 'string' OR (t.x ->> 'sale_id') !~ v_re
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'SALE_ID_INVALIDO: item na posicao %, chave "sale_id" deve ser um uuid', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x -> 'venda_numero') IS DISTINCT FROM 'string'
      OR btrim(t.x ->> 'venda_numero') = ''
      OR length(t.x ->> 'venda_numero') > 40
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'VENDA_NUMERO_INVALIDO: item na posicao %, chave "venda_numero" deve ser um texto nao vazio de ate 40 caracteres', v_pos
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE t.x ? 'operacao_id'
     AND jsonb_typeof(t.x -> 'operacao_id') <> 'null'
     AND (jsonb_typeof(t.x -> 'operacao_id') <> 'string' OR (t.x ->> 'operacao_id') !~ v_re)
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'OPERACAO_ID_INVALIDO: item na posicao %, chave "operacao_id" deve ser um uuid ou null', v_pos
      USING ERRCODE = '22023';
  END IF;

  -- Mesma venda repetida no lote: vale a ÚLTIMA (senão o ON CONFLICT atingiria a mesma linha 2x).
  WITH itens AS (
    SELECT DISTINCT ON ((t.x ->> 'sale_id')::uuid)
           (t.x ->> 'sale_id')::uuid AS sale_id,
           btrim(t.x ->> 'venda_numero') AS venda_numero,
           CASE WHEN jsonb_typeof(t.x -> 'operacao_id') = 'string' THEN (t.x ->> 'operacao_id')::uuid END AS operacao_id
      FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
     ORDER BY (t.x ->> 'sale_id')::uuid, t.pos DESC
  ), up AS (
    INSERT INTO monde.sb_venda_operacao AS s (sale_id, venda_numero, operacao_id, lido_em)
    SELECT i.sale_id, i.venda_numero, i.operacao_id, now() FROM itens i
    ON CONFLICT (sale_id) DO UPDATE
      SET venda_numero = EXCLUDED.venda_numero, operacao_id = EXCLUDED.operacao_id, lido_em = EXCLUDED.lido_em
      WHERE (s.venda_numero, s.operacao_id) IS DISTINCT FROM (EXCLUDED.venda_numero, EXCLUDED.operacao_id)
    RETURNING (xmax = 0) AS inserido
  )
  SELECT count(*) FILTER (WHERE up.inserido), count(*) FILTER (WHERE NOT up.inserido), (SELECT count(*) FROM itens)
    INTO v_ins, v_upd, v_tot
    FROM up;

  RETURN jsonb_build_object('recebidos', v_tot, 'inseridos', v_ins, 'atualizados', v_upd,
                            'inalterados', v_tot - v_ins - v_upd);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_vendas_operacao_upsert(jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_vendas_operacao_upsert(jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_sb_vendas_operacao_upsert(jsonb) IS
  'v6.6.3: upsert de sb_venda_operacao por sale_id. Itens [{sale_id, venda_numero, operacao_id|null}] (ate 5000; sale_id e operacao_id uuid; venda_numero texto nao vazio ate 40). Erro 22023 nomeado citando posicao e nome do campo, nunca o conteudo. Repetido no lote: vale o ultimo. Linha sem mudanca nao e reescrita (inalterados). Devolve {recebidos, inseridos, atualizados, inalterados}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 4. REPLACE de monde_sb_pendencia_falha (0320 §2.3, corpo vivo): ÚNICA mudança = + o tipo `venda_operacao`
-- ═════════════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.monde_sb_pendencia_falha(p_tipo text, p_ids uuid[], p_motivo text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_n integer;
BEGIN
  IF p_tipo IS NULL OR NOT (p_tipo = ANY (ARRAY['movimento_detalhe', 'pessoa_nome', 'venda_operacao']::text[])) THEN
    RAISE EXCEPTION 'TIPO_INVALIDO: p_tipo deve ser movimento_detalhe, pessoa_nome ou venda_operacao' USING ERRCODE = '22023';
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
  'v6.6.3: registra uma falha de leitura por pendencia: tipo (movimento_detalhe | pessoa_nome | venda_operacao) e motivo (nao_encontrado | sem_nome | erro) validados aqui; ate 500 ids por chamada (senao 22023), vazio = 0, ids repetidos contam uma vez. UPSERT: tentativas = 1 ou + 1, ultima_em = now(), ultimo_motivo. Devolve quantos tocou. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';
