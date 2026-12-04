-- ---------------------------------------------------------------------------
-- 0312 — fix(v6.6.2): a conferência diária de Vendas sai do minuto :30 (16:30 UTC → 16:20 UTC = 13:20 BRT)
--
-- DECLARAÇÃO (CLAUDE.md): ADITIVA / retrocompatível com a `main` viva.
--   • UMA instrução de mudança: `cron.alter_job(<jobid>, schedule := '20 16 * * *')` no job EXISTENTE
--     `monde-vendas-conferencia` (criado pela 0310, ligado em 03/12 14:44 por `monde_vp_cron_definir(true)`).
--     Só o HORÁRIO muda: comando, banco, usuário e `active` não são passados ao `alter_job` e ficam como estão.
--   • Nenhuma tabela, coluna, view, função, permissão ou dado de negócio é tocado. A rota chamada
--     (`/api/monde/ingest?mode=vendas-conferencia`) é a mesma, já em produção desde a v6.6.0 — nada depende de
--     deploy novo para este horário funcionar.
--   • Classificação do backup-gate: `cron.alter_job` não casa nenhum padrão DESTRUTIVO/WARN de
--     `scripts/db-gate/classificar.mjs` (confirmado na 0280 §1). Pelo critério do projeto também não é destrutiva:
--     altera ESTADO DE AGENDAMENTO (o mesmo `cron.job` que `monde_vp_cron_definir` e `ingestao_vigia_definir` já
--     alteram como operação, por RPC), não remove nem reescreve dado; reverter é a mesma instrução com '30 16 * * *'.
--
-- POR QUÊ (incidente de 04/12/2026): a 1ª conferência agendada (04/12 13:30:02 BRT) saiu `pulado` /
--   `lock_ocupado` em 0,3 s. O `monde-incremental` do espelho roda em */15 (0182) e disparou no MESMO segundo
--   (13:30:02), segurou o lock da rota por 46 s e a conferência perdeu. O minuto 30 é múltiplo de 15: a colisão
--   se repetiria TODO DIA. Pior: o vigia trata `pulado` como sinal saudável de processo (vigia.ts — "lock ocupado é
--   cron saudável", certo para quem roda a cada 15 min), então ligar a expectativa da conferência com esse horário
--   deixaria o alarme mudo para sempre com a conferência nunca rodando. Foi o que impediu ligar a expectativa
--   em 04/12.
--
-- O MINUTO 20: medido em produção (03–04/12), o incremental leva p50 26 s e no máximo ~231 s (para por orçamento,
--   PRAZO_API_MS = 230 s), então o de :15 termina até ~:18:50; a carga `monde-vendas-produto` dispara em :22
--   (7/22/37/52, 0310); a reconciliação só roda às 06h UTC (0236). A conferência levou ~29 s na medição da v6.6.0
--   (out-briefing da v6.6.0) — cabe entre :20 e :22. Continua depois da RPA de Vendas das 11h BRT.
--   O mapa de minutos do lock compartilhado com os crons da v6.6.2 (`monde-contas`, `monde-contas-conferencia`) é
--   desenhado na migration seguinte e deixa o :20 livre.
--
-- O QUE ESTA MIGRATION NÃO RESOLVE (fica no código da v6.6.2, M6): uma conferência que encontre o lock ocupado
--   continua pulando. A correção de raiz é ela ESPERAR o lock (curto, com teto) e o vigia não contar `pulado` como
--   saudável para processos de conferência. Este horário tira a colisão sistemática; aquilo tira a eventual.
--
-- Pós-aplicação: regenerar o baseline (`npm run db:baseline`) — `cron.job.schedule` faz parte dele
--   (supabase/baseline/schema-v6.json guarda "30 16 * * *" hoje).
-- Ligar a expectativa SÓ depois da 1ª conferência `ok` no horário novo (05/12 13:20 BRT):
--   SELECT public.ingestao_expectativa_definir('monde-vendas-conferencia', true);
-- ---------------------------------------------------------------------------

-- Falha alto se o job não existir: jobid NULL faz o cron.alter_job recusar (sem job novo criado por engano).
SELECT cron.alter_job(
  (SELECT jobid FROM cron.job WHERE jobname = 'monde-vendas-conferencia'),
  schedule := '20 16 * * *'
);

-- Conferência do estado pedido (só leitura): horário novo gravado e o `active` de antes preservado.
DO $$
DECLARE
  v_schedule text;
  v_ativo    boolean;
BEGIN
  SELECT schedule, active INTO v_schedule, v_ativo FROM cron.job WHERE jobname = 'monde-vendas-conferencia';
  IF v_schedule IS DISTINCT FROM '20 16 * * *' THEN
    RAISE EXCEPTION 'CRON_ALTERACAO_NAO_APLICADA: monde-vendas-conferencia ficou com schedule=% (pedido 20 16 * * *)', v_schedule;
  END IF;
  IF v_ativo IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'CRON_ESTADO_INESPERADO: monde-vendas-conferencia active=% (ligado desde 03/12; esta migration nao muda o active)', v_ativo;
  END IF;
END
$$;
