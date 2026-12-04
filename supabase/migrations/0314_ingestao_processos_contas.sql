-- ---------------------------------------------------------------------------
-- PATCH DESTRUTIVO (v6.6.2/M3) — registra no vigia os dois processos novos do espelho de contas:
--   `monde-contas` (carga) e `monde-contas-conferencia` (conferência por carga aplicada) — e corrige a descrição
--   da expectativa `monde-vendas-conferencia` (horário mudou na 0312)
--
-- ⚠️ ESTE ARQUIVO NÃO ESTÁ em supabase/migrations/ DE PROPÓSITO. `db push` aplica TODO o conjunto pendente da pasta,
-- e o wrapper `db:migrate` classifica o pendente inteiro: com este arquivo lá, o `--aditiva` da 0313 viraria
-- exigência de confirmação em TTY (um agente não aplica) e, pior, a barreira "destrutiva só com humano" seria a única
-- coisa entre este arquivo e a produção (skill banco-e-rpc §1, v5.2.0). Ele só entra na pasta na hora de aplicar, pelas
-- mãos do Yan — mesmo caminho dos precedentes 0298/0305/0311.
--
-- CLASSIFICAÇÃO: DESTRUTIVA — por classificação do backup-gate (scripts/db-gate/classificar.mjs), por DOIS motivos:
--   (a) `ALTER TABLE … DROP CONSTRAINT` (o regex não distingue DROP COLUMN de DROP CONSTRAINT — skill banco-e-rpc §5):
--       os dois CHECKs são recriados, idênticos, com DOIS processos a mais;
--   (b) um `UPDATE` em dado existente (a descrição da expectativa `monde-vendas-conferencia`, que dizia 16:30 UTC depois
--       da 0312 mover o cron para 16:20 UTC — achado BAIXO do revisor-db na 0312; mora aqui porque é UPDATE de linha
--       existente e a 0312 é aditiva). Nenhuma linha é apagada; nenhum outro valor é alterado.
--
-- O QUE FAZ
--   1. Recria `ingestao_execucao_processo_valido` em ingestao.execucao com os 8 processos (os 6 de hoje, copiados do
--      baseline vivo schema-v6.json, mais os 2 novos por ÚLTIMO).
--   2. Recria `ingestao_expectativa_alvo_valido` em ingestao.expectativa: ramo 'processo' com os mesmos 8; ramo 'base'
--      IDÊNTICO ao vivo (5 bases — contas-receber e lancamentos-centro-custo ficam fora por decisão declarada, não é
--      omissão); ELSE false preservado (CASE sem ELSE é fail-open sob CHECK).
--   3. `CREATE OR REPLACE` de public.ingestao_execucao_abrir(text) com os 8 processos no array aceito. Última definição
--      no repositório: 0311 (a 0280 é a de origem; nenhuma migration posterior à 0311 a redefine). ⚠️ O baseline guarda só
--      o hash do corpo, não o texto: ANTES de aplicar, conferir o corpo vivo com
--        npx supabase@2.122.1 db query --linked "SELECT pg_get_functiondef('public.ingestao_execucao_abrir(text)'::regprocedure)"
--      e confirmar que é a 0311 byte a byte, salvo a lista de processos. ACL, dono, SECURITY DEFINER e search_path
--      redeclarados (o dia em que isto virar DROP+CREATE, o default privilege do Supabase abriria anon em silêncio).
--   4. INSERT das duas expectativas, INATIVAS (ativo = false), como todas as de seed da 0280: `monde-contas` = 60 min
--      (4 ciclos de 15 min), `monde-contas-conferencia` = 3 h (cron de hora em hora, que só age quando há carga
--      aplicada nova; a folga cobre a espera pelo portão). Ligar depois, por RPC, sem migration:
--        SELECT public.ingestao_expectativa_definir('monde-contas', true);
--        SELECT public.ingestao_expectativa_definir('monde-contas-conferencia', true);
--      (só depois do deploy da v6.6.2, da ativação dos crons — `SELECT public.monde_ct_cron_definir(true)` — e da 1ª
--      execução registrada de cada processo).
--   5. UPDATE da descrição da expectativa `monde-vendas-conferencia`: 16:30 UTC → 16:20 UTC (13:20 de Brasília), citando
--      a 0312. Só `descricao` muda (`WHERE tipo = 'processo' AND alvo = 'monde-vendas-conferencia'`, uma linha).
--   6. `CREATE OR REPLACE` de public.ingestao_vigia_estado() (corpo VIVO conferido em 04/12 = 0280): para
--      `monde-vendas-conferencia` e `monde-contas-conferencia`, só execução `ok` é sinal — `pulado` deixa de contar.
--      Muda o COMPORTAMENTO do vigia (por isso também mora neste patch humano): a conferência diária de Vendas que
--      pular por lock ocupado passa a acender "sem resultado" na tolerância de 30 h, em vez de ficar muda. ANTES de
--      aplicar, conferir o corpo vivo: `SELECT pg_get_functiondef('public.ingestao_vigia_estado()'::regprocedure)`.
--      DOWN: o corpo da 0280 (status IN ('ok', 'pulado') para todo processo).
--
-- A v6.6.2 FUNCIONA SEM ESTE PATCH: a rota abre execução por `abrirExecucao`, que NUNCA lança — sem o patch o
-- `ingestao_execucao_abrir` recusa o nome (PROCESSO_INVALIDO) e a execução simplesmente não é registrada. Carga e
-- conferência rodam igual; o que falta é o vigia enxergá-las (log de execução, expectativa, alarme "sem resultado").
-- O alarme de DIVERGÊNCIA da conferência vai por `ingestao.alarme.tipo`, que não tem CHECK fechado (0280) — independe
-- deste patch.
--
-- COMO APLICAR (ato HUMANO, em terminal interativo — agente não consegue: stdin não-TTY aborta)
--   1. Conferir a numeração real: `ls supabase/migrations/ | tail -3` e as worktrees irmãs
--      (`ls ../*/supabase/migrations/ | tail -3`). A 0313 (aditiva) deve estar aplicada; o próximo livre é 0314
--      — VERIFICAR, não confiar.
--   2. Conferir o corpo vivo de ingestao_execucao_abrir (item 3 acima).
--   3. Copiar este arquivo para `supabase/migrations/<NNNN>_ingestao_processos_contas.sql`.
--      (As listas dos dois CHECKs são lidas por src/lib/ingestao/bases-paridade.test.ts por NOME de arquivo — hoje
--      a 0311, que afirma `toHaveLength(6)`; ao copiar, reapontar aquele bloco para a migration nova e ajustar para 8,
--      e atualizar `PROCESSOS_AGENDADOS` em src/lib/ingestao/processos.ts — re-exportado por execucao.ts —, além do
--      rótulo amigável de cada processo novo em src/components/admin/ingestao/tipos.ts (`rotuloProcesso`), que o mesmo
--      teste exige — conferido em 04/12 no repo.
--      A lista do CHECK pode ocupar várias linhas: o teste lê com `[\s\S]*?`.)
--   4. `npm run db:migrate -- --destrutiva`   (backup-gate → confirmação humana em TTY → push).
--   5. `npm run db:baseline` e commitar o JSON junto da migration.
--
-- PRÉ-CONDIÇÕES: o ADD CONSTRAINT valida as linhas existentes de ingestao.execucao (uma por execução de cron; os
--   valores vivos são os 6 antigos — passam). `lock_timeout` curto: se o cron `monde-incremental` (a cada 15 min)
--   estiver gravando em ingestao.execucao agora, o patch ABORTA em vez de enfileirar — repetir em seguida.
--
-- DOWN: no FIM deste arquivo (depois do NOTIFY) — fica lá para que o teste de paridade, que casa o PRIMEIRO
-- `CONSTRAINT <nome> CHECK (` do arquivo copiado para migrations/, ache a definição viva e não o comentário.
-- ---------------------------------------------------------------------------

BEGIN;

SET LOCAL lock_timeout = '5s';

-- ── ingestao.execucao ────────────────────────────────────────────────────────────────────
ALTER TABLE ingestao.execucao DROP CONSTRAINT IF EXISTS ingestao_execucao_processo_valido;

-- Mesma ordem dos 6 vivos + os 2 novos. (Formato mantido: bases-paridade.test.ts casa
-- `CONSTRAINT <nome> CHECK ( processo IN (` sem nada entre o parêntese e `processo`.)
ALTER TABLE ingestao.execucao ADD CONSTRAINT ingestao_execucao_processo_valido CHECK (
  processo IN (
    'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
    'monde-vendas-produto', 'monde-vendas-conferencia',
    'monde-contas', 'monde-contas-conferencia'
  )
);

-- ── ingestao.expectativa ─────────────────────────────────────────────────────────────────
ALTER TABLE ingestao.expectativa DROP CONSTRAINT IF EXISTS ingestao_expectativa_alvo_valido;

ALTER TABLE ingestao.expectativa ADD CONSTRAINT ingestao_expectativa_alvo_valido CHECK (
  CASE tipo
    WHEN 'processo' THEN alvo IN (
      'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
      'monde-vendas-produto', 'monde-vendas-conferencia',
      'monde-contas', 'monde-contas-conferencia'
    )
    WHEN 'base' THEN alvo IN (
      'demonstrativo-competencia', 'vendas-produto', 'lancamentos-movimentacao',
      'lancamentos-aberto', 'lancamentos-operacao'
    )
    ELSE false
  END
);

-- ── public.ingestao_execucao_abrir — corpo da 0311 (última definição), lista de processos ampliada ──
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
       'monde-vendas-produto', 'monde-vendas-conferencia',
       'monde-contas', 'monde-contas-conferencia'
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
  'v6.0.0/M6 (lista ampliada na v6.6.0 e na v6.6.2): abre uma execução (status=em_curso) para um processo agendado conhecido (monde-incremental, monde-reconciliacao, cdi-mensal, ingestao-vigia, monde-vendas-produto, monde-vendas-conferencia, monde-contas, monde-contas-conferencia) e devolve o id (uuid) para a chamada seguinte a ingestao_execucao_concluir. SEM exigir_acesso no corpo POR DESENHO: chamada pela rota do cron/vigia (service_role), sem sessão de usuário; protegida só por GRANT, service_role-only.';

-- ── Expectativas dos dois processos — INATIVAS (ligar por RPC, ver cabeçalho) ───────────────────────
INSERT INTO ingestao.expectativa (tipo, alvo, tolerancia, ativo, descricao) VALUES
  ('processo', 'monde-contas', interval '60 minutes', false,
   'Carga do espelho de contas do Monde (contas, categorias, movimentação), a cada 15 min (cron monde-contas, migration 0313, minutos 10/25/40/55). Tolerância = 4x a cadência: "pulado" (lock ocupado) já conta como saudável, então só uma sequência de falhas reais ultrapassa isto. Ligar depois do deploy da v6.6.2, da ativação dos crons e da 1ª execução registrada.'),
  ('processo', 'monde-contas-conferencia', interval '3 hours', false,
   'Conferência do espelho de contas contra as bases de upload (Lançamentos em aberto, Lançamentos por movimentação, Contas a receber), de hora em hora no minuto 5 (cron monde-contas-conferencia, migration 0313); só age quando há carga aplicada nova desde a última conferência. Tolerância = 3 h (cadência de 1 h + folga para o portão). Ligar depois da 1ª execução registrada.')
ON CONFLICT (alvo) DO NOTHING;

-- ── Descrição da expectativa da conferência de Vendas: o cron saiu de 16:30 para 16:20 UTC na 0312 ───────────────
UPDATE ingestao.expectativa
   SET descricao = 'Conferência diária da base de Vendas da API contra o upload, 16:20 UTC = 13:20 de Brasília (cron monde-vendas-conferencia: criado na migration 0310 às 16:30 UTC e movido para 16:20 UTC pela 0312, para sair do minuto 30 do incremental do espelho). Tolerância = 24h de cadência + 6h de folga (mesma regra da reconciliação do espelho). Ligar depois da 1ª conferência ok no horário novo.'
 WHERE tipo = 'processo' AND alvo = 'monde-vendas-conferencia';

-- ── Vigia: para as CONFERÊNCIAS, só `ok` é sinal (incidente de 04/12) ───────────────────────────────────────────
-- Corpo = o VIVO (pg_get_functiondef em 04/12, idêntico à 0280; nenhuma migration posterior o redefine), com UMA
-- mudança: o `status IN ('ok', 'pulado')` do ramo 'processo'. `pulado` (lock ocupado) continua saudável para quem
-- roda a cada 15 min — o próximo ciclo cobre —, mas não para conferência: a de Vendas é DIÁRIA e saiu `pulado` às
-- 13:30 de 04/12 (colisão com o incremental); contado como sinal, o alarme ficaria mudo com a conferência nunca
-- rodando. A de contas (de hora em hora) segue a mesma regra. ACL, dono, STABLE, SECURITY DEFINER e search_path
-- redeclarados.
CREATE OR REPLACE FUNCTION public.ingestao_vigia_estado()
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_result jsonb;
BEGIN
  SELECT jsonb_build_object(
    -- O vigia compara ultimo_sinal_em/aberto_em contra ESTE valor, nunca contra o relógio da
    -- rota da Vercel que o chama — dois relógios num cálculo de tolerância é fonte de alarme
    -- falso irreproduzível.
    'agora', now(),
    'expectativas', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'alvo', x.alvo,
        'tipo', x.tipo,
        'ativo', x.ativo,
        -- Segundos (numeric), não o `interval` cru — o TypeScript não precisa parsear
        -- "HH:MM:SS"/"P...T..." nem confiar no formato de saída do driver.
        'tolerancia_segundos', extract(epoch FROM x.tolerancia),
        -- Processo: última execução ok OU pulado (pulado é saudável para quem roda a cada 15 min) —
        -- EXCETO as conferências, para as quais só `ok` conta (0314: pulado diário = conferência que
        -- nunca roda). Base: última carga aplicada. NULL = nunca houve sinal (estado inicial legítimo,
        -- não erro). Cada subconsulta é uma busca indexada, não uma varredura.
        'ultimo_sinal_em', CASE x.tipo
          WHEN 'processo' THEN (
            SELECT max(e.concluido_em) FROM ingestao.execucao e
             WHERE e.processo = x.alvo
               AND (e.status = 'ok'
                    OR (e.status = 'pulado'
                        AND x.alvo <> ALL (ARRAY['monde-vendas-conferencia', 'monde-contas-conferencia']::text[])))
          )
          WHEN 'base' THEN (
            SELECT max(c.concluido_em) FROM ingestao.carga c
             WHERE c.base = x.alvo AND c.status = 'aplicada'
          )
        END
      ) ORDER BY x.tipo, x.alvo)
      FROM ingestao.expectativa x
    ), '[]'::jsonb),
    -- Topo do que o vigia trata como "já sei disso" — incidente aberto, de qualquer tipo.
    'alarmes_abertos', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'id', a.id, 'tipo', a.tipo, 'chave', a.chave, 'aberto_em', a.aberto_em,
        'notificado_em', a.notificado_em, 'detalhe', a.detalhe
      ) ORDER BY a.aberto_em DESC)
      FROM ingestao.alarme a
      WHERE a.resolvido_em IS NULL
    ), '[]'::jsonb),
    -- Resistência a falha TRANSITÓRIA de SMTP: se o e-mail de um incidente falhou,
    -- ingestao_alarme_marcar_notificado nunca roda, notificado_em fica NULL, e o incidente
    -- aparece aqui para nova tentativa — independente de já estar resolvido (um alarme de
    -- EVENTO pode ter sido resolvido pelo chamador sem nunca ter notificado ninguém, se o
    -- e-mail falhou entre abrir e notificar; ESSE caso precisa reaparecer aqui também).
    'pendentes_notificacao', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
        'id', a.id, 'tipo', a.tipo, 'chave', a.chave, 'aberto_em', a.aberto_em,
        'resolvido_em', a.resolvido_em, 'detalhe', a.detalhe
      ) ORDER BY a.aberto_em DESC)
      FROM ingestao.alarme a
      WHERE a.notificado_em IS NULL
    ), '[]'::jsonb)
  ) INTO v_result;

  RETURN v_result;
END;
$function$;

ALTER FUNCTION public.ingestao_vigia_estado() OWNER TO postgres;
REVOKE EXECUTE ON FUNCTION public.ingestao_vigia_estado() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.ingestao_vigia_estado() TO service_role;
COMMENT ON FUNCTION public.ingestao_vigia_estado() IS
  'v6.0.0/M6 (+ v6.6.2/0314): o sinal que o VIGIA lê para decidir alarme de ESTADO — uma entrada por linha de ingestao.expectativa (alvo, tipo, ativo, tolerancia_segundos, ultimo_sinal_em: última execução ok/pulado para processo — EXCETO monde-vendas-conferencia e monde-contas-conferencia, para as quais só ok conta (0314: pulado de conferência = conferência que não rodou) —, última carga aplicada para base; agregação por alvo sobre a tabela INTEIRA, nunca um recorte), mais agora (now() do banco, para o vigia nunca comparar contra o próprio relógio), alarmes_abertos e pendentes_notificacao (notificado_em IS NULL, de qualquer tipo — é o que torna o envio resistente a falha transitória de SMTP). NÃO é ingestao_painel(): aquela devolve um recorte por LINHAS mais recentes. SEM exigir_acesso no corpo POR DESENHO: o vigia roda com a chave de cron/service_role, sem sessão de usuário; protegida só por GRANT, service_role-only.';

-- ── Guard de EFETIVIDADE ─────────────────────────────────────────────────────────────────
-- Confere o CONJUNTO EXATO de literais dos dois CHECKs (extraídos de pg_get_constraintdef, em ordem COLLATE "C"),
-- que a função aceita os nomes novos (assinatura PROVADA por to_regprocedure — NULL passaria cego), que as duas
-- expectativas novas existem e estão inativas e que a descrição da conferência de Vendas foi corrigida.
DO $$
DECLARE
  v_exec_esperado text[] := ARRAY[
    'cdi-mensal', 'ingestao-vigia', 'monde-contas', 'monde-contas-conferencia', 'monde-incremental',
    'monde-reconciliacao', 'monde-vendas-conferencia', 'monde-vendas-produto'
  ];   -- já em ordem COLLATE "C"
  v_expec_esperado text[] := ARRAY[
    'base', 'cdi-mensal', 'demonstrativo-competencia', 'ingestao-vigia', 'lancamentos-aberto',
    'lancamentos-movimentacao', 'lancamentos-operacao', 'monde-contas', 'monde-contas-conferencia',
    'monde-incremental', 'monde-reconciliacao', 'monde-vendas-conferencia', 'monde-vendas-produto',
    'processo', 'vendas-produto'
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
    RAISE EXCEPTION 'patch contas: constraint ingestao_execucao_processo_valido ausente';
  END IF;
  v_lits := ARRAY(SELECT m.g[1] FROM regexp_matches(v_def, '''([^'']+)''', 'g') AS m(g) ORDER BY m.g[1] COLLATE "C");
  IF v_lits IS DISTINCT FROM v_exec_esperado THEN
    RAISE EXCEPTION 'patch contas: ingestao_execucao_processo_valido não tem EXATAMENTE os 8 processos (literais: %; def: %)', v_lits, v_def;
  END IF;

  SELECT pg_get_constraintdef(c.oid) INTO v_def
    FROM pg_constraint c
   WHERE c.conname = 'ingestao_expectativa_alvo_valido' AND c.conrelid = to_regclass('ingestao.expectativa');
  IF v_def IS NULL THEN
    RAISE EXCEPTION 'patch contas: constraint ingestao_expectativa_alvo_valido ausente';
  END IF;
  v_lits := ARRAY(SELECT m.g[1] FROM regexp_matches(v_def, '''([^'']+)''', 'g') AS m(g) ORDER BY m.g[1] COLLATE "C");
  IF v_lits IS DISTINCT FROM v_expec_esperado THEN
    RAISE EXCEPTION 'patch contas: ingestao_expectativa_alvo_valido não tem EXATAMENTE os literais esperados (literais: %; def: %)', v_lits, v_def;
  END IF;
  IF v_def !~ 'ELSE false' THEN
    RAISE EXCEPTION 'patch contas: ingestao_expectativa_alvo_valido perdeu o ELSE false (fail-open): %', v_def;
  END IF;

  v_proc := to_regprocedure('public.ingestao_execucao_abrir(text)');
  IF v_proc IS NULL THEN
    RAISE EXCEPTION 'patch contas: public.ingestao_execucao_abrir(text) não encontrada';
  END IF;
  IF pg_get_functiondef(v_proc) NOT LIKE '%monde-contas%'
     OR pg_get_functiondef(v_proc) NOT LIKE '%monde-contas-conferencia%'
     OR pg_get_functiondef(v_proc) NOT LIKE '%monde-vendas-produto%' THEN
    RAISE EXCEPTION 'patch contas: ingestao_execucao_abrir não aceita os processos esperados';
  END IF;

  SELECT count(*) INTO v_n FROM ingestao.expectativa
   WHERE tipo = 'processo' AND alvo IN ('monde-contas', 'monde-contas-conferencia') AND NOT ativo;
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'patch contas: esperadas 2 expectativas inativas dos processos novos, achei %', v_n;
  END IF;

  SELECT count(*) INTO v_n FROM ingestao.expectativa
   WHERE tipo = 'processo' AND alvo = 'monde-vendas-conferencia' AND descricao LIKE 'Conferência diária da base de Vendas da API contra o upload, 16:20 UTC%';
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'patch contas: a descrição da expectativa monde-vendas-conferencia não foi corrigida (linhas que casam: %)', v_n;
  END IF;

  v_proc := to_regprocedure('public.ingestao_vigia_estado()');
  IF v_proc IS NULL THEN
    RAISE EXCEPTION 'patch contas: public.ingestao_vigia_estado() não encontrada';
  END IF;
  IF pg_get_functiondef(v_proc) NOT LIKE '%monde-vendas-conferencia%'
     OR pg_get_functiondef(v_proc) NOT LIKE '%monde-contas-conferencia%'
     OR pg_get_functiondef(v_proc) LIKE '%status IN (''ok'', ''pulado'')%' THEN
    RAISE EXCEPTION 'patch contas: ingestao_vigia_estado não ganhou a regra "conferência só conta ok"';
  END IF;
END
$$;

COMMIT;

NOTIFY pgrst, 'reload schema';

-- ---------------------------------------------------------------------------
-- DOWN (voltar aos 6 processos) — só é possível se NÃO houver execução dos processos novos; o DO reprova antes. Por
-- ser a mesma classe destrutiva, também é aplicação HUMANA em TTY. Corpo de ingestao_execucao_abrir de volta: o da
-- 0311 (array de 6 nomes); as duas linhas de expectativa saem pelo DELETE abaixo. A descrição de
-- `monde-vendas-conferencia` NÃO volta ao texto de 16:30 (estava errado desde a 0312): deixar a corrigida.
-- `ingestao_vigia_estado` também NÃO volta: a regra "conferência só conta ok" vale para a de Vendas, que segue
-- existindo sem os processos novos (voltar ao `status IN ('ok', 'pulado')` da 0280 reabre o alarme mudo de 04/12).
--
--   BEGIN;
--   SET LOCAL lock_timeout = '5s';
--   DO $$
--   BEGIN
--     IF EXISTS (SELECT 1 FROM ingestao.execucao WHERE processo IN ('monde-contas', 'monde-contas-conferencia')) THEN
--       RAISE EXCEPTION 'DOWN abortado: existem execuções dos processos do espelho de contas';
--     END IF;
--   END
--   $$;
--   DELETE FROM ingestao.expectativa WHERE alvo IN ('monde-contas', 'monde-contas-conferencia');
--   ALTER TABLE ingestao.execucao DROP CONSTRAINT IF EXISTS ingestao_execucao_processo_valido;
--   ALTER TABLE ingestao.execucao ADD CONSTRAINT ingestao_execucao_processo_valido CHECK (
--     processo IN (
--       'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
--       'monde-vendas-produto', 'monde-vendas-conferencia'
--     )
--   );
--   ALTER TABLE ingestao.expectativa DROP CONSTRAINT IF EXISTS ingestao_expectativa_alvo_valido;
--   ALTER TABLE ingestao.expectativa ADD CONSTRAINT ingestao_expectativa_alvo_valido CHECK (
--     CASE tipo
--       WHEN 'processo' THEN alvo IN (
--         'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
--         'monde-vendas-produto', 'monde-vendas-conferencia'
--       )
--       WHEN 'base' THEN alvo IN (
--         'demonstrativo-competencia', 'vendas-produto', 'lancamentos-movimentacao',
--         'lancamentos-aberto', 'lancamentos-operacao'
--       )
--       ELSE false
--     END
--   );
--   -- e CREATE OR REPLACE FUNCTION public.ingestao_execucao_abrir(text) com o array de 6 nomes (0311)
--   COMMIT;
-- ---------------------------------------------------------------------------
