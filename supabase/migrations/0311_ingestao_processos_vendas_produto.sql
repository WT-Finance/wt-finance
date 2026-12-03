-- ---------------------------------------------------------------------------
-- PATCH DESTRUTIVO (v6.6.0/M2) — registra no vigia os dois processos novos da base de Vendas da API:
--   `monde-vendas-produto` (carga) e `monde-vendas-conferencia` (conferência diária)
--
-- ⚠️ ESTE ARQUIVO NÃO ESTÁ em supabase/migrations/ DE PROPÓSITO (a delegação pedia
-- `supabase/migrations/0311_ingestao_processos_vendas_produto.sql`; desviado — ver abaixo). `db push` aplica TODO
-- o conjunto pendente da pasta, e o wrapper `db:migrate` classifica o pendente inteiro: com este arquivo lá, o
-- `--aditiva` da 0310 viraria exigência de confirmação em TTY (um agente não aplica) e, pior, a barreira "destrutiva só com
-- humano" seria a única coisa entre este arquivo e a produção (skill banco-e-rpc §1, v5.2.0). Ele só entra na
-- pasta na hora de aplicar, pelas mãos do Yan — mesmo caminho dos precedentes 0298/0305 (v6.4.0, v6.5.1).
--
-- CLASSIFICAÇÃO: DESTRUTIVA — por classificação do backup-gate (scripts/db-gate/classificar.mjs), NÃO por perda
-- de dado: o regex casa `ALTER TABLE … DROP` sem distinguir DROP COLUMN de DROP CONSTRAINT (skill banco-e-rpc §5).
-- Nenhuma linha é lida, alterada ou apagada: os dois CHECKs são recriados, idênticos, com DOIS processos a mais.
--
-- O QUE FAZ
--   1. Recria `ingestao_execucao_processo_valido` em ingestao.execucao com os 6 processos (os 4 de hoje, copiados do
--      baseline vivo schema-v6.json, mais os 2 novos por ÚLTIMO).
--   2. Recria `ingestao_expectativa_alvo_valido` em ingestao.expectativa: ramo 'processo' com os mesmos 6; ramo
--      'base' IDÊNTICO ao vivo (5 bases — contas-receber e lancamentos-centro-custo ficam fora por decisão declarada,
--      não é omissão); ELSE false preservado (CASE sem ELSE é fail-open sob CHECK).
--   3. `CREATE OR REPLACE` de public.ingestao_execucao_abrir(text) com os 6 processos no array aceito. Única
--      definição no repositório: 0280 (a 0295/0304 não a redefinem). ⚠️ O baseline guarda só o hash do corpo
--      (6147b35b…), não o texto: ANTES de aplicar, conferir o corpo vivo com
--        npx supabase@2.122.1 db query --linked "SELECT pg_get_functiondef('public.ingestao_execucao_abrir(text)'::regprocedure)"
--      e confirmar que é a 0280 byte a byte, salvo a lista de processos. ACL, dono, SECURITY DEFINER e search_path
--      redeclarados (o dia em que isto virar DROP+CREATE, o default privilege do Supabase abriria anon em silêncio).
--   4. INSERT das duas expectativas, INATIVAS (ativo = false), como todas as de seed da 0280: carga = 60 min (4 ciclos
--      de 15 min), conferência = 30 h (diária + folga). Ligar depois, por RPC, sem migration:
--        SELECT public.ingestao_expectativa_definir('monde-vendas-produto', true);
--        SELECT public.ingestao_expectativa_definir('monde-vendas-conferencia', true);
--      (só depois do deploy da v6.6.0, da ativação dos crons — `SELECT public.monde_vp_cron_definir(true)` — e da 1ª
--      execução registrada de cada processo).
--
-- A v6.6.0 FUNCIONA SEM ESTE PATCH: a rota abre execução por `abrirExecucao`, que NUNCA lança — sem o patch o
-- `ingestao_execucao_abrir` recusa o nome (PROCESSO_INVALIDO) e a execução simplesmente não é registrada. Carga e
-- conferência rodam igual; o que falta é o vigia enxergá-las (log de execução, expectativa, alarme "sem resultado").
-- O alarme de DIVERGÊNCIA da conferência vai por `ingestao.alarme.tipo`, que não tem CHECK fechado (0280) — independe
-- deste patch.
--
-- COMO APLICAR (ato HUMANO, em terminal interativo — agente não consegue: stdin não-TTY aborta)
--   1. Conferir a numeração real: `ls supabase/migrations/ | tail -3` e as worktrees irmãs
--      (`ls ../*/supabase/migrations/ | tail -3`). A 0310 (aditiva) deve estar aplicada; o próximo livre seria 0311
--      — VERIFICAR, não confiar.
--   2. Conferir o corpo vivo de ingestao_execucao_abrir (item 3 acima).
--   3. Copiar este arquivo para `supabase/migrations/<NNNN>_ingestao_processos_vendas_produto.sql`.
--      (As listas dos dois CHECKs são lidas por src/lib/ingestao/bases-paridade.test.ts por NOME de arquivo — hoje
--      a 0280, que afirma `toHaveLength(4)`; ao copiar, reapontar aquele bloco para a migration nova e ajustar para 6,
--      e atualizar `PROCESSOS_AGENDADOS` em src/lib/ingestao/execucao.ts.)
--   4. `npm run db:migrate -- --destrutiva`   (backup-gate → confirmação humana em TTY → push).
--   5. `npm run db:baseline` e commitar o JSON junto da migration.
--
-- PRÉ-CONDIÇÕES: o ADD CONSTRAINT valida as linhas existentes de ingestao.execucao (uma por execução de cron; os
--   valores vivos são os 4 antigos — passam). `lock_timeout` curto: se o cron `monde-incremental` (a cada 15 min)
--   estiver gravando em ingestao.execucao agora, o patch ABORTA em vez de enfileirar — repetir em seguida.
--
-- DOWN: no FIM deste arquivo (depois do NOTIFY) — fica lá para que o teste de paridade, que casa o PRIMEIRO
-- `CONSTRAINT <nome> CHECK (` do arquivo copiado para migrations/, ache a definição viva e não o comentário.
-- ---------------------------------------------------------------------------

BEGIN;

SET LOCAL lock_timeout = '5s';

-- ── ingestao.execucao ────────────────────────────────────────────────────────────────────
ALTER TABLE ingestao.execucao DROP CONSTRAINT IF EXISTS ingestao_execucao_processo_valido;

-- Mesma ordem dos 4 vivos + os 2 novos. (Formato mantido: bases-paridade.test.ts casa
-- `CONSTRAINT <nome> CHECK ( processo IN (` sem nada entre o parêntese e `processo`.)
ALTER TABLE ingestao.execucao ADD CONSTRAINT ingestao_execucao_processo_valido CHECK (
  processo IN (
    'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
    'monde-vendas-produto', 'monde-vendas-conferencia'
  )
);

-- ── ingestao.expectativa ─────────────────────────────────────────────────────────────────
ALTER TABLE ingestao.expectativa DROP CONSTRAINT IF EXISTS ingestao_expectativa_alvo_valido;

ALTER TABLE ingestao.expectativa ADD CONSTRAINT ingestao_expectativa_alvo_valido CHECK (
  CASE tipo
    WHEN 'processo' THEN alvo IN (
      'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
      'monde-vendas-produto', 'monde-vendas-conferencia'
    )
    WHEN 'base' THEN alvo IN (
      'demonstrativo-competencia', 'vendas-produto', 'lancamentos-movimentacao',
      'lancamentos-aberto', 'lancamentos-operacao'
    )
    ELSE false
  END
);

-- ── public.ingestao_execucao_abrir — corpo da 0280 (única definição), lista de processos ampliada ──
CREATE OR REPLACE FUNCTION public.ingestao_execucao_abrir(p_processo text)
RETURNS uuid
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id uuid;
BEGIN
  IF p_processo IS NULL OR NOT (p_processo = ANY (ARRAY[
       'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
       'monde-vendas-produto', 'monde-vendas-conferencia'
     ]::text[])) THEN
    RAISE EXCEPTION 'PROCESSO_INVALIDO: % não é um processo agendado conhecido (anexo v6.0.0/M6 §3)', p_processo
      USING ERRCODE = '22023';
  END IF;

  INSERT INTO ingestao.execucao (processo, status)
  VALUES (p_processo, 'em_curso')
  RETURNING id INTO v_id;

  RETURN v_id;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.ingestao_execucao_abrir(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.ingestao_execucao_abrir(text) TO service_role;
COMMENT ON FUNCTION public.ingestao_execucao_abrir(text) IS
  'v6.0.0/M6 (lista ampliada na v6.6.0): abre uma execução (status=em_curso) para um processo agendado conhecido (monde-incremental, monde-reconciliacao, cdi-mensal, ingestao-vigia, monde-vendas-produto, monde-vendas-conferencia) e devolve o id (uuid) para a chamada seguinte a ingestao_execucao_concluir. SEM exigir_acesso no corpo POR DESENHO: chamada pela rota do cron/vigia (service_role), sem sessão de usuário; protegida só por GRANT, service_role-only.';

-- ── Expectativas dos dois processos — INATIVAS (ligar por RPC, ver cabeçalho) ───────────────────────
INSERT INTO ingestao.expectativa (tipo, alvo, tolerancia, ativo, descricao) VALUES
  ('processo', 'monde-vendas-produto', interval '60 minutes', false,
   'Carga da base de Vendas lida da API do Monde, a cada 15 min (cron monde-vendas-produto, migration 0310, minutos 7/22/37/52). Tolerância = 4x a cadência: "pulado" (lock ocupado) já conta como saudável, então só uma sequência de falhas reais ultrapassa isto. Ligar depois do deploy da v6.6.0, da ativação dos crons e da 1ª execução registrada.'),
  ('processo', 'monde-vendas-conferencia', interval '30 hours', false,
   'Conferência diária da base de Vendas da API contra o upload, 16:30 UTC (cron monde-vendas-conferencia, migration 0310). Tolerância = 24h de cadência + 6h de folga (mesma regra da reconciliação do espelho). Ligar depois da 1ª execução registrada.')
ON CONFLICT (alvo) DO NOTHING;

-- ── Guard de EFETIVIDADE ─────────────────────────────────────────────────────────────────
-- Confere o CONJUNTO EXATO de literais dos dois CHECKs (extraídos de pg_get_constraintdef, em ordem COLLATE "C"),
-- que a função aceita o nome novo (assinatura PROVADA por to_regprocedure — NULL passaria cego) e que as duas
-- expectativas existem e estão inativas.
DO $$
DECLARE
  v_exec_esperado text[] := ARRAY[
    'cdi-mensal', 'ingestao-vigia', 'monde-incremental', 'monde-reconciliacao',
    'monde-vendas-conferencia', 'monde-vendas-produto'
  ];   -- já em ordem COLLATE "C"
  v_expec_esperado text[] := ARRAY[
    'base', 'cdi-mensal', 'demonstrativo-competencia', 'ingestao-vigia', 'lancamentos-aberto',
    'lancamentos-movimentacao', 'lancamentos-operacao', 'monde-incremental', 'monde-reconciliacao',
    'monde-vendas-conferencia', 'monde-vendas-produto', 'processo', 'vendas-produto'
  ];   -- os literais do CASE inteiro ('processo'/'base' inclusive), em ordem COLLATE "C"
  v_def  text;
  v_lits text[];
  v_proc regprocedure;
  v_n    integer;
BEGIN
  SELECT pg_get_constraintdef(c.oid) INTO v_def
    FROM pg_constraint c
   WHERE c.conname = 'ingestao_execucao_processo_valido' AND c.conrelid = to_regclass('ingestao.execucao');
  IF v_def IS NULL THEN
    RAISE EXCEPTION 'patch vendas-produto: constraint ingestao_execucao_processo_valido ausente';
  END IF;
  v_lits := ARRAY(SELECT m.g[1] FROM regexp_matches(v_def, '''([^'']+)''', 'g') AS m(g) ORDER BY m.g[1] COLLATE "C");
  IF v_lits IS DISTINCT FROM v_exec_esperado THEN
    RAISE EXCEPTION 'patch vendas-produto: ingestao_execucao_processo_valido não tem EXATAMENTE os 6 processos (literais: %; def: %)', v_lits, v_def;
  END IF;

  SELECT pg_get_constraintdef(c.oid) INTO v_def
    FROM pg_constraint c
   WHERE c.conname = 'ingestao_expectativa_alvo_valido' AND c.conrelid = to_regclass('ingestao.expectativa');
  IF v_def IS NULL THEN
    RAISE EXCEPTION 'patch vendas-produto: constraint ingestao_expectativa_alvo_valido ausente';
  END IF;
  v_lits := ARRAY(SELECT m.g[1] FROM regexp_matches(v_def, '''([^'']+)''', 'g') AS m(g) ORDER BY m.g[1] COLLATE "C");
  IF v_lits IS DISTINCT FROM v_expec_esperado THEN
    RAISE EXCEPTION 'patch vendas-produto: ingestao_expectativa_alvo_valido não tem EXATAMENTE os literais esperados (literais: %; def: %)', v_lits, v_def;
  END IF;
  IF v_def !~ 'ELSE false' THEN
    RAISE EXCEPTION 'patch vendas-produto: ingestao_expectativa_alvo_valido perdeu o ELSE false (fail-open): %', v_def;
  END IF;

  v_proc := to_regprocedure('public.ingestao_execucao_abrir(text)');
  IF v_proc IS NULL THEN
    RAISE EXCEPTION 'patch vendas-produto: public.ingestao_execucao_abrir(text) não encontrada';
  END IF;
  IF pg_get_functiondef(v_proc) NOT LIKE '%monde-vendas-produto%'
     OR pg_get_functiondef(v_proc) NOT LIKE '%monde-vendas-conferencia%' THEN
    RAISE EXCEPTION 'patch vendas-produto: ingestao_execucao_abrir não aceita os processos novos';
  END IF;

  SELECT count(*) INTO v_n FROM ingestao.expectativa
   WHERE tipo = 'processo' AND alvo IN ('monde-vendas-produto', 'monde-vendas-conferencia') AND NOT ativo;
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'patch vendas-produto: esperadas 2 expectativas inativas dos processos novos, achei %', v_n;
  END IF;
END
$$;

COMMIT;

NOTIFY pgrst, 'reload schema';

-- ---------------------------------------------------------------------------
-- DOWN (voltar aos 4 processos) — só é possível se NÃO houver execução dos processos novos; o DO reprova antes. Por
-- ser a mesma classe destrutiva, também é aplicação HUMANA em TTY. Corpo de ingestao_execucao_abrir de volta: o da
-- 0280 (array de 4 nomes, 0280 linhas 390-412); as duas linhas de expectativa saem pelo DELETE abaixo.
--
--   BEGIN;
--   SET LOCAL lock_timeout = '5s';
--   DO $$
--   BEGIN
--     IF EXISTS (SELECT 1 FROM ingestao.execucao WHERE processo IN ('monde-vendas-produto', 'monde-vendas-conferencia')) THEN
--       RAISE EXCEPTION 'DOWN abortado: existem execuções dos processos de vendas da API';
--     END IF;
--   END
--   $$;
--   DELETE FROM ingestao.expectativa WHERE alvo IN ('monde-vendas-produto', 'monde-vendas-conferencia');
--   ALTER TABLE ingestao.execucao DROP CONSTRAINT IF EXISTS ingestao_execucao_processo_valido;
--   ALTER TABLE ingestao.execucao ADD CONSTRAINT ingestao_execucao_processo_valido CHECK (
--     processo IN ('monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia')
--   );
--   ALTER TABLE ingestao.expectativa DROP CONSTRAINT IF EXISTS ingestao_expectativa_alvo_valido;
--   ALTER TABLE ingestao.expectativa ADD CONSTRAINT ingestao_expectativa_alvo_valido CHECK (
--     CASE tipo
--       WHEN 'processo' THEN alvo IN ('monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia')
--       WHEN 'base' THEN alvo IN (
--         'demonstrativo-competencia', 'vendas-produto', 'lancamentos-movimentacao',
--         'lancamentos-aberto', 'lancamentos-operacao'
--       )
--       ELSE false
--     END
--   );
--   -- e CREATE OR REPLACE FUNCTION public.ingestao_execucao_abrir(text) com o array de 4 nomes
--   COMMIT;
-- ---------------------------------------------------------------------------
