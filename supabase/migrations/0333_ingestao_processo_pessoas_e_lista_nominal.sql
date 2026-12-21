-- ---------------------------------------------------------------------------
-- PATCH DESTRUTIVO (v6.6.5) — (A) registra no vigia o processo novo `monde-pessoas` (tick de Pessoas pela API, D3)
-- e (B) apaga da lista nominal do Demonstrativo as 5 linhas de 2024–25 que as regras 1 e 2 da 0331 explicaram
-- (decisão do Yan, 21/12: "Apagar (você roda no terminal)").
--
-- ⚠️ ESTE ARQUIVO NASCEU em supabase/patches/ (movido para supabase/migrations/ em 21/12, com a 0332 já aplicada, só para o
-- Yan aplicar em TTY; nada mais fica pendente na pasta). Regra que o manteve fora até a hora: `db push` aplica TODO o conjunto pendente da pasta, e
-- o wrapper `db:migrate` classifica o pendente inteiro: com este arquivo lá, o `--aditiva` da 0332 viraria exigência de
-- confirmação em TTY e a barreira "destrutiva só com humano" seria a única coisa entre este arquivo e a produção (skill
-- banco-e-rpc §1, v5.2.0). Ele só entra na pasta na hora de aplicar — mesmo caminho dos precedentes 0298/0305/0311/0314.
--
-- CLASSIFICAÇÃO: DESTRUTIVA — por classificação do backup-gate (scripts/db-gate/classificar.mjs), por DOIS motivos:
--   (a) `ALTER TABLE … DROP CONSTRAINT` (o regex não distingue DROP COLUMN de DROP CONSTRAINT): os dois CHECKs do vigia
--       são recriados, idênticos ao vivo (conferido em 21/12), com UM processo a mais no fim;
--   (b) `DELETE` de 5 linhas existentes de monde.sb_lista_nominal_dem, cada uma pela chave primária inteira
--       (competencia, grupo, descricao) E pelo valor guardado (diferenca) E pela origem — se alguma não bater, o DO
--       final aborta o patch inteiro (nada é apagado). ⚠️ O classificador NÃO enxerga DML dentro de `DO $$` (lição da
--       v6.4.2) — aqui não importa, porque (a) já classifica o arquivo como destrutivo; registrado para quem copiar.
--
-- PRÉ-CONDIÇÃO DE (B): a 0331 (regras 1 e 2) APLICADA — está desde 21/12 16:32 UTC. Com as regras, a diferença desses
-- 5 meses deixou de existir (conferência de 21/12: real 4, lista_nominal 29 = as 34 menos estas 5); a linha não faz nada
-- hoje, só polui a lista. Se a regra for revertida um dia, a diferença volta como REAL (e não aceita) — o certo.
--
-- O QUE FAZ
--   1. Recria `ingestao_execucao_processo_valido` em ingestao.execucao com os 9 processos (os 8 vivos + `monde-pessoas`).
--   2. Recria `ingestao_expectativa_alvo_valido` em ingestao.expectativa: ramo 'processo' com os mesmos 9; ramo 'base'
--      IDÊNTICO ao vivo (5 bases; contas-receber, lancamentos-centro-custo e pessoas ficam fora por decisão declarada —
--      Pessoas tem expectativa de PROCESSO, não de base: o upload de Pessoas é esporádico); ELSE false preservado.
--   3. `CREATE OR REPLACE` de public.ingestao_execucao_abrir(text) — corpo VIVO de 21/12 (= 0314) com `monde-pessoas`
--      no fim do array. ACL, dono, SECURITY DEFINER e search_path redeclarados.
--   4. INSERT da expectativa `monde-pessoas` INATIVA (ativo = false), tolerância 2 h (tick a cada 15 min; a folga cobre
--      um tick que pula por trava ocupada). Ligar depois, por RPC, sem migration — só depois do deploy da v6.6.5, da
--      ativação do cron (`SELECT public.monde_pessoa_cron_definir(true);`) e da 1ª execução registrada:
--        SELECT public.ingestao_expectativa_definir('monde-pessoas', true);
--      `pulado` conta como sinal saudável para ele (é tick de 15 min, como monde-contas) — ingestao_vigia_estado NÃO muda.
--   5. DELETE das 5 linhas da lista nominal (abaixo), com contagem exata conferida no fim.
--
-- A v6.6.5 FUNCIONA SEM ESTE PATCH: `abrirExecucao` nunca lança — sem o patch, `ingestao_execucao_abrir` recusa o nome
-- (PROCESSO_INVALIDO) e a execução do tick de Pessoas simplesmente não é registrada. Carga e conferência rodam igual.
--
-- COMO APLICAR (ato HUMANO, em terminal interativo — agente não consegue: stdin não-TTY aborta)
--   O agente deixa tudo pronto na worktree (git mv para supabase/migrations/<NNNN>_…, PROCESSOS_AGENDADOS, rótulo do
--   painel e o teste de paridade apontado para o arquivo novo). O Yan roda, na worktree da v6.6.5:
--     npm run db:migrate -- --destrutiva
--   Depois: `npm run db:baseline` (o agente faz) e commit.
--
-- PRÉ-CONDIÇÕES: o ADD CONSTRAINT valida as linhas existentes de ingestao.execucao (valores vivos = os 8 — passam).
--   `lock_timeout` curto: se um cron estiver gravando em ingestao.execucao agora, o patch ABORTA em vez de enfileirar —
--   repetir em seguida (melhor logo depois de :00/:15/:30/:45 + 3 min, fora de :05/:07/:10).
--
-- DOWN: no FIM deste arquivo (comentado).
-- ---------------------------------------------------------------------------

BEGIN;

SET LOCAL lock_timeout = '5s';

-- ── ingestao.execucao ────────────────────────────────────────────────────────────────────
ALTER TABLE ingestao.execucao DROP CONSTRAINT IF EXISTS ingestao_execucao_processo_valido;

-- Mesma ordem dos 8 vivos + o novo. (Formato mantido: bases-paridade.test.ts casa
-- `CONSTRAINT <nome> CHECK ( processo IN (` sem nada entre o parêntese e `processo`.)
ALTER TABLE ingestao.execucao ADD CONSTRAINT ingestao_execucao_processo_valido CHECK (
  processo IN (
    'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
    'monde-vendas-produto', 'monde-vendas-conferencia',
    'monde-contas', 'monde-contas-conferencia',
    'monde-pessoas'
  )
);

-- ── ingestao.expectativa ─────────────────────────────────────────────────────────────────
ALTER TABLE ingestao.expectativa DROP CONSTRAINT IF EXISTS ingestao_expectativa_alvo_valido;

ALTER TABLE ingestao.expectativa ADD CONSTRAINT ingestao_expectativa_alvo_valido CHECK (
  CASE tipo
    WHEN 'processo' THEN alvo IN (
      'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
      'monde-vendas-produto', 'monde-vendas-conferencia',
      'monde-contas', 'monde-contas-conferencia',
      'monde-pessoas'
    )
    WHEN 'base' THEN alvo IN (
      'demonstrativo-competencia', 'vendas-produto', 'lancamentos-movimentacao',
      'lancamentos-aberto', 'lancamentos-operacao'
    )
    ELSE false
  END
);

-- ── public.ingestao_execucao_abrir — corpo VIVO (21/12, = 0314), lista de processos ampliada ──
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
       'monde-contas', 'monde-contas-conferencia',
       'monde-pessoas'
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
ALTER FUNCTION public.ingestao_execucao_abrir(text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.ingestao_execucao_abrir(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.ingestao_execucao_abrir(text) TO service_role;
COMMENT ON FUNCTION public.ingestao_execucao_abrir(text) IS
  'v6.0.0/M6 (lista ampliada na v6.6.0, na v6.6.2 e na v6.6.5): abre uma execução (status=em_curso) para um processo agendado conhecido (monde-incremental, monde-reconciliacao, cdi-mensal, ingestao-vigia, monde-vendas-produto, monde-vendas-conferencia, monde-contas, monde-contas-conferencia, monde-pessoas) e devolve o id (uuid) para a chamada seguinte a ingestao_execucao_concluir. SEM exigir_acesso no corpo POR DESENHO: chamada pela rota do cron/vigia (service_role), sem sessão de usuário; protegida só por GRANT, service_role-only.';

-- ── expectativa do processo novo, INATIVA ────────────────────────────────────────────────
INSERT INTO ingestao.expectativa (tipo, alvo, tolerancia, ativo, descricao)
VALUES ('processo', 'monde-pessoas', interval '2 hours', false,
        'Tick de Pessoas pela API do Monde (v6.6.5): cron 1/16/31/46 — webhook people.*, cidades e a releitura diária em pedaços. Ligar só depois do deploy, do cron ligado e da 1ª execução registrada.')
ON CONFLICT DO NOTHING;

-- ── (B) lista nominal do Demonstrativo: as 5 linhas que as regras 1 e 2 (0331) explicaram ──
DO $$
DECLARE
  v_n int;
BEGIN
  WITH alvo(competencia, grupo, descricao, diferenca) AS (
    VALUES (DATE '2024-04-01', 'Descontos da venda', 'Desconto', -536.00::numeric),
           (DATE '2024-04-01', 'Impostos e Deduções da Receita Bruta', 'Reembolso / Carta de Crédito', -3.18::numeric),
           (DATE '2024-07-01', 'Descontos da venda', 'Desconto', -1257.67::numeric),
           (DATE '2024-09-01', 'Descontos da venda', 'Desconto', -4989.32::numeric),
           (DATE '2025-07-01', 'Descontos da venda', 'Desconto', -388.00::numeric)
  ), apagadas AS (
    DELETE FROM monde.sb_lista_nominal_dem l
     USING alvo a
     WHERE l.competencia = a.competencia AND l.grupo = a.grupo AND l.descricao = a.descricao
       AND l.diferenca = a.diferenca AND l.origem = 'd3_2024_2025'
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM apagadas;
  IF v_n <> 5 THEN
    RAISE EXCEPTION 'LISTA_NOMINAL_DIVERGIU: esperava apagar 5 linhas, apagaria % — nada foi aplicado', v_n
      USING ERRCODE = '55000';
  END IF;
END;
$$;

-- ── Guard de EFETIVIDADE (revisor-db, molde 0314) ───────────────────────────────────────────
-- Confere o CONJUNTO EXATO de literais dos dois CHECKs (de pg_get_constraintdef, em ordem COLLATE "C"), o ELSE false,
-- que a função aceita `monde-pessoas` (assinatura provada por to_regprocedure) e que a expectativa nova existe inativa.
-- Uma lista copiada à mão com um nome trocado ou um espaço a mais aborta aqui, com tudo revertido.
DO $$
DECLARE
  v_exec_esperado text[] := ARRAY[
    'cdi-mensal', 'ingestao-vigia', 'monde-contas', 'monde-contas-conferencia', 'monde-incremental',
    'monde-pessoas', 'monde-reconciliacao', 'monde-vendas-conferencia', 'monde-vendas-produto'
  ];   -- já em ordem COLLATE "C"
  v_expec_esperado text[] := ARRAY[
    'base', 'cdi-mensal', 'demonstrativo-competencia', 'ingestao-vigia', 'lancamentos-aberto',
    'lancamentos-movimentacao', 'lancamentos-operacao', 'monde-contas', 'monde-contas-conferencia',
    'monde-incremental', 'monde-pessoas', 'monde-reconciliacao', 'monde-vendas-conferencia', 'monde-vendas-produto',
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
    RAISE EXCEPTION 'patch pessoas: constraint ingestao_execucao_processo_valido ausente';
  END IF;
  v_lits := ARRAY(SELECT m.g[1] FROM regexp_matches(v_def, '''([^'']+)''', 'g') AS m(g) ORDER BY m.g[1] COLLATE "C");
  IF v_lits IS DISTINCT FROM v_exec_esperado THEN
    RAISE EXCEPTION 'patch pessoas: ingestao_execucao_processo_valido não tem EXATAMENTE os 9 processos (literais: %; def: %)', v_lits, v_def;
  END IF;

  SELECT pg_get_constraintdef(c.oid) INTO v_def
    FROM pg_constraint c
   WHERE c.conname = 'ingestao_expectativa_alvo_valido' AND c.conrelid = to_regclass('ingestao.expectativa');
  IF v_def IS NULL THEN
    RAISE EXCEPTION 'patch pessoas: constraint ingestao_expectativa_alvo_valido ausente';
  END IF;
  v_lits := ARRAY(SELECT m.g[1] FROM regexp_matches(v_def, '''([^'']+)''', 'g') AS m(g) ORDER BY m.g[1] COLLATE "C");
  IF v_lits IS DISTINCT FROM v_expec_esperado THEN
    RAISE EXCEPTION 'patch pessoas: ingestao_expectativa_alvo_valido não tem EXATAMENTE os literais esperados (literais: %; def: %)', v_lits, v_def;
  END IF;
  IF v_def !~ 'ELSE false' THEN
    RAISE EXCEPTION 'patch pessoas: ingestao_expectativa_alvo_valido perdeu o ELSE false (fail-open): %', v_def;
  END IF;

  v_proc := to_regprocedure('public.ingestao_execucao_abrir(text)');
  IF v_proc IS NULL THEN
    RAISE EXCEPTION 'patch pessoas: public.ingestao_execucao_abrir(text) não encontrada';
  END IF;
  IF pg_get_functiondef(v_proc) NOT LIKE '%''monde-pessoas''%'
     OR pg_get_functiondef(v_proc) NOT LIKE '%''monde-contas-conferencia''%'
     OR pg_get_functiondef(v_proc) NOT LIKE '%''monde-vendas-produto''%'
     OR pg_get_functiondef(v_proc) NOT LIKE '%''ingestao-vigia''%' THEN
    RAISE EXCEPTION 'patch pessoas: ingestao_execucao_abrir não aceita os processos esperados';
  END IF;

  SELECT count(*) INTO v_n FROM ingestao.expectativa
   WHERE tipo = 'processo' AND alvo = 'monde-pessoas' AND NOT ativo;
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'patch pessoas: esperada 1 expectativa inativa de monde-pessoas, achei %', v_n;
  END IF;
END
$$;

COMMIT;

NOTIFY pgrst, 'reload schema';

-- ---------------------------------------------------------------------------
-- DOWN (manual, se precisar desfazer) — mesma classe destrutiva: aplicação HUMANA em TTY. SQL literal (revisor-db):
-- (A) volta aos 8 processos (corpo e comentário da 0314) e tira a expectativa; só passa se NÃO houver execução de
--     monde-pessoas — apagá-las antes (são registros técnicos do tick, sem dado de pessoa), senão o ADD CONSTRAINT falha.
-- (B) devolve as 5 linhas da lista nominal com o motivo/origem IDÊNTICOS aos da 0330 (linhas 17, 18, 23, 28 e 44).
--     Só faça (B) se as regras 1 e 2 da 0331 também forem desfeitas: com elas no ar, essas linhas não casam nada.
--
--   BEGIN;
--   SET LOCAL lock_timeout = '5s';
--   DELETE FROM ingestao.execucao WHERE processo = 'monde-pessoas';
--   DELETE FROM ingestao.expectativa WHERE tipo = 'processo' AND alvo = 'monde-pessoas';
--   ALTER TABLE ingestao.execucao DROP CONSTRAINT IF EXISTS ingestao_execucao_processo_valido;
--   ALTER TABLE ingestao.execucao ADD CONSTRAINT ingestao_execucao_processo_valido CHECK (
--     processo IN (
--       'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
--       'monde-vendas-produto', 'monde-vendas-conferencia',
--       'monde-contas', 'monde-contas-conferencia'
--     )
--   );
--   ALTER TABLE ingestao.expectativa DROP CONSTRAINT IF EXISTS ingestao_expectativa_alvo_valido;
--   ALTER TABLE ingestao.expectativa ADD CONSTRAINT ingestao_expectativa_alvo_valido CHECK (
--     CASE tipo
--       WHEN 'processo' THEN alvo IN (
--         'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
--         'monde-vendas-produto', 'monde-vendas-conferencia',
--         'monde-contas', 'monde-contas-conferencia'
--       )
--       WHEN 'base' THEN alvo IN (
--         'demonstrativo-competencia', 'vendas-produto', 'lancamentos-movimentacao',
--         'lancamentos-aberto', 'lancamentos-operacao'
--       )
--       ELSE false
--     END
--   );
--   CREATE OR REPLACE FUNCTION public.ingestao_execucao_abrir(p_processo text)
--   RETURNS uuid LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = '' AS $$
--   DECLARE
--     v_id uuid;
--   BEGIN
--     IF p_processo IS NULL OR NOT (p_processo = ANY (ARRAY[
--          'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
--          'monde-vendas-produto', 'monde-vendas-conferencia',
--          'monde-contas', 'monde-contas-conferencia'
--        ]::text[])) THEN
--       RAISE EXCEPTION 'PROCESSO_INVALIDO: % não é um processo agendado conhecido (anexo v6.0.0/M6 §3)', p_processo
--         USING ERRCODE = '22023';
--     END IF;
--     INSERT INTO ingestao.execucao (processo, status) VALUES (p_processo, 'em_curso') RETURNING id INTO v_id;
--     RETURN v_id;
--   END;
--   $$;
--   ALTER FUNCTION public.ingestao_execucao_abrir(text) OWNER TO postgres;
--   REVOKE ALL ON FUNCTION public.ingestao_execucao_abrir(text) FROM PUBLIC, anon, authenticated;
--   GRANT EXECUTE ON FUNCTION public.ingestao_execucao_abrir(text) TO service_role;
--   COMMENT ON FUNCTION public.ingestao_execucao_abrir(text) IS
--     'v6.0.0/M6 (lista ampliada na v6.6.0 e na v6.6.2): abre uma execução (status=em_curso) para um processo agendado conhecido (monde-incremental, monde-reconciliacao, cdi-mensal, ingestao-vigia, monde-vendas-produto, monde-vendas-conferencia, monde-contas, monde-contas-conferencia) e devolve o id (uuid) para a chamada seguinte a ingestao_execucao_concluir. SEM exigir_acesso no corpo POR DESENHO: chamada pela rota do cron/vigia (service_role), sem sessão de usuário; protegida só por GRANT, service_role-only.';
--   INSERT INTO monde.sb_lista_nominal_dem (competencia, grupo, descricao, diferenca, motivo, origem) VALUES
--     (DATE '2024-04-01', 'Descontos da venda', 'Desconto', -536.00, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload -580123.53 × sombra -580659.53', 'd3_2024_2025'),
--     (DATE '2024-04-01', 'Impostos e Deduções da Receita Bruta', 'Reembolso / Carta de Crédito', -3.18, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload -165.00 × sombra -168.18', 'd3_2024_2025'),
--     (DATE '2024-07-01', 'Descontos da venda', 'Desconto', -1257.67, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload -849715.55 × sombra -850973.22', 'd3_2024_2025'),
--     (DATE '2024-09-01', 'Descontos da venda', 'Desconto', -4989.32, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload -482241.64 × sombra -487230.96', 'd3_2024_2025'),
--     (DATE '2025-07-01', 'Descontos da venda', 'Desconto', -388.00, 'D3: diferença de 2025 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload -1016845.88 × sombra -1017233.88', 'd3_2024_2025')
--   ON CONFLICT DO NOTHING;
--   COMMIT;
--   NOTIFY pgrst, 'reload schema';
-- ---------------------------------------------------------------------------
