-- ---------------------------------------------------------------------------
-- 0323 — feat(v6.6.3/M5): Fonte API, etapa 3 — AGENDA das regenerações da sombra (pg_cron direto no banco), conferência
--        da Operação, prova por número, saúde da sombra e ampliação de `monde_sb_conferencia_gravar` (base `operacao`,
--        classes `agregado`/`sem_operacao`, promoção da 3ª execução, contagem por classe). Schema `monde` / RPCs
--        `public.monde_sb_*`. Briefing §11.
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ:
--       1. DOIS jobs `pg_cron` que chamam a função SQL DIRETO (sem `pg_net`, sem rota HTTP — a regeneração leva ~75–110 s e
--          não cabe no gateway, M-1 do `revisor-db` da 0319): `monde-sb-regenerar` ('13 3,4,5 * * *' UTC ⇒ 00:13/01:13/02:13 em
--          SP) chama `monde_sb_regenerar()`; `monde-sb-regenerar-operacao` ('19 3,4,5 * * *') chama
--          `monde_sb_regenerar_operacao()`. Cada comando põe `SET statement_timeout = '15min'` e só chama a função SE a
--          regeneração daquele tipo ainda NÃO concluiu no dia de São Paulo (guarda pelo log próprio: `monde.sb_regeneracao` /
--          `monde.sb_regeneracao_operacao` — só ganham linha as regenerações que RODARAM e commitaram; `pulado` não loga e erro
--          reverte o log junto). 03:13 e 03:19 são minutos livres do mapa do ADR-0187, distintos entre si (as duas usam o MESMO
--          lock 4017090) e fora do múltiplo de 15 (o */15 do espelho). Nascem ATIVOS: só escrevem nas tabelas-sombra.
--          `cron.schedule`/`cron.unschedule` NÃO são classificados como destrutivos pelo gate (0280 afirma isso; é a mesma
--          classe de SELECT que a 0313 usa). Idempotente ao reaplicar (unschedule antes, se existir).
--       2. `public.monde_sb_conferir_operacao()` — SÓ LEITURA. Compara `raw.lancamentos_operacao` (filtro da promoção) com
--          `monde.sb_operacao` nos meses FECHADOS em relação ao upload, só nas operações presentes no upload (por id); "Sem operação"
--          (D7/D11), o que está fora do robô (D12 em aberto) e a linha do upload sem `operacao_id` (`upload_sem_operacao_id`;
--          0 em 11/12) só CONTADOS. Mesmo envelope de `monde_sb_conferir` (0319) +
--          `t_upload`. Lock consultivo COMPARTILHADO 4017090 (a sombra é UNLOGGED e refeita por TRUNCATE).
--       3. `public.monde_sb_prova(text, text[])` — SÓ LEITURA. Por número: ids das contas do espelho, alteração conhecida,
--          detalhe lido e se alguma é comissão. Embrulha `monde.ct_prova` (sem EXECUTE para service_role) para a rota.
--       4. `public.monde_sb_saude()` — SÓ LEITURA. Últimas regenerações e última conferência por base.
--       5. `CREATE OR REPLACE public.monde_sb_conferencia_gravar(text, jsonb)` — mesma assinatura, partindo do CORPO VIVO
--          (conferido nas migrations: a última definição é a da 0319 §3.4; nenhuma migration posterior a redefine). Muda SÓ:
--          base aceita também `operacao`; classes aceitam também `agregado` e `sem_operacao`; promoção da 3ª execução
--          (regra do ADR-0187 item 4, como na 0313, só com TENTATIVA de prova: coluna nova `execucoes_sem_prova`; item
--          `nao_classificada` COM número ⇒ se a linha existente está aberta e é `real`, continua `real`; senão contador =
--          base (da linha aberta; resolvida/nova = 0) + 1 se o item traz `prova_tentada = true`, e ao chegar a 3 grava
--          `real`; qualquer outra classe zera o contador; a resolução também zera); o retorno ganha `por_classe`, `reais`,
--          `reais_novos`, `promovidas` e `reais_sem_prova`. O resto idêntico (lock 4017091, resolução só com
--          `situacao = 'ok'` e não truncado, amostra de 50).
--       6. `ALTER TABLE monde.sb_divergencia ADD COLUMN IF NOT EXISTS execucoes_sem_prova integer NOT NULL DEFAULT 0`
--          (aditiva: ADD COLUMN com default constante, sem reescrita; tabela nova da 0319, só gravada pela `_gravar`).
--       7. `monde.sb_t_upload(text)` — auxiliar interna (sem EXECUTE para anon/authenticated/service_role): critério ÚNICO
--          de t_upload das quatro bases (última carga `aplicada` em `ingestao.carga`, `COALESCE(extraido_em, concluido_em)`,
--          fallback `max(carregado_em)` da raw), usado por `monde_sb_prova` e `monde_sb_conferir_operacao`.
--       8. `CREATE OR REPLACE public.monde_sb_regenerar_operacao()` — mesma assinatura, a partir do CORPO VIVO (= 0322 §2,
--          conferido no catálogo). Muda SÓ a regra de valor: conta avulsa/fatura (`vendor_standalone`, `vendor_invoice`,
--          `customer_invoice`) entra por |valor|; o resto segue por |valor_final|. Medido contra o upload de 24/11 (só
--          leitura + simulação revertida, briefing §11.1): onde valor ≠ valor final, o robô usa `valor` em 290 de 291 contas
--          desses tipos e `valor_final` em 21.994 de 21.996 `sale_payment`; a amostra de `/logs` (12 contas) não mostrou
--          nenhuma alteração depois do upload — é regra, não trânsito. Na simulação somem 240 divergências número × mês e 95
--          do agregado, e não nasce nenhuma. Escreve só nas tabelas-sombra (UNLOGGED, refeitas por TRUNCATE). `valor` nulo
--          (0 contas em 11/12) cai em `valor_final` (COALESCE) — nunca grava linha sem valor.
--   • D6: nenhum nome de pessoa, de operação nem descrição em chave, item, amostra ou contagem. A conferência da Operação
--     casa as operações por ID (`lower(btrim(operacao_id))`, nos dois lados — operação renomeada no Monde não cai em "fora
--     do robô") e NÃO lê o nome da operação em lugar nenhum; o grão `operacao_tipo_mes` usa
--     `operacao_ref = left(md5(<id normalizado>), 12)`. Corrigido o texto: o conjunto de comparação são as "operações
--     presentes no upload (por id)", não "operações que o robô conhece".
--   • PROVISÓRIA na Operação (grão `numero_mes`): `provisoria = true` quando existe conta viva (`excluida_em IS NULL AND NOT
--     cancelada`) com aquele número cuja `venda_id` própria, ou a de algum `monde.conta_item` dela, está em
--     `monde.sb_venda_ausente` (a regeneração descarta a linha sem operação resolvida: a sombra sabe que está incompleta ali).
--     `contagens.<grao>.provisorias` = células divergentes com o flag. Teto POR GRÃO (3000/1000/3000), `truncado` por grão e
--     no envelope (algum grão estourou).
--   • PROVA DO `SET statement_timeout` DO CRON (achado ALTO do `revisor-db`): medido em produção (PG 17.6,
--     `cron.use_background_workers = off` ⇒ o pg_cron envia o comando por libpq como mensagem simples com VÁRIOS statements):
--     o `SET statement_timeout` do 1º statement vale para o 2º — com a sessão em 1 s, `SET statement_timeout='10s';
--     SELECT pg_sleep(3)` terminou ok em 3,1 s; e `SET '2s'; pg_sleep(4)` caiu com 57014 em 2,07 s. O default do banco é
--     120 s, por isso o SET de 15 min é necessário (a regeneração leva ~75–110 s).
--   • PREMISSA: `p_com_faturas = true` para `centro` em `monde_sb_prova` (o centro lê a Movimentação) — sem molde na 0313
--     (a v6.6.2 não conferia centro).
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: nenhuma tabela, coluna, view ou dado pré-existente é alterado.
--     Os jobs são NOVOS e escrevem só em `monde.sb_*` (tabelas-sombra novas da 0319/0322); nenhum job vivo é tocado. As três
--     funções novas são `CREATE OR REPLACE` de nomes inéditos. `monde_sb_conferencia_gravar` já existe, mas só da 0319 (grep em `src/`:
--     o único código que a chama é `src/lib/monde/contas/conferencia-sombra.ts`, desta versão, ainda sem deploy; o resto
--     é `src/types/database.ts`, gerado) e o `CREATE OR REPLACE` mantém assinatura e chaves do retorno (só acrescenta chaves).
--     `monde_sb_regenerar_operacao` (item 8) mantém assinatura, retorno e trava; muda o valor gravado na tabela-sombra
--     (UNLOGGED, refeita inteira a cada regeneração — nenhum dado de negócio).
--     O único ALTER é o ADD COLUMN do item 6. Nenhum DROP/TRUNCATE/UPDATE/DELETE/ALTER ... DROP no nível de topo; o UPDATE que a `_gravar` tem é de CORPO de função, sobre `monde.sb_divergencia` (tabela nova).
--     NADA escreve em `raw.*`, `financeiro.*`, `analytics.*` nem nas dimensões.
--   • RPCs DE MÁQUINA: nenhuma chama `app.exigir_acesso` (sem sessão de usuário; chamadas pela rota/cron com service_role) —
--     a proteção é o GRANT (REVOKE de PUBLIC/anon/authenticated, EXECUTE só a service_role), como `monde_sb_*` da 0319.
--     `SET search_path = ''`, nomes qualificados. Erro 22023 cita só posição/nome de campo, nunca conteúdo.
--   • PÓS-APLICAÇÃO: mudou `cron.job` ⇒ regenerar o baseline de schema (`npm run db:baseline`) no mesmo commit.
--   • DOWN (manual, destrutivo — comentário `--`):
--       SELECT cron.unschedule('monde-sb-regenerar');
--       SELECT cron.unschedule('monde-sb-regenerar-operacao');
--       DROP FUNCTION public.monde_sb_saude();
--       DROP FUNCTION public.monde_sb_prova(text, text[]);
--       DROP FUNCTION public.monde_sb_conferir_operacao();
--       -- monde_sb_regenerar_operacao(): reaplicar o CREATE OR REPLACE + REVOKE/GRANT/COMMENT da §2 da 0322
--       -- (supabase/migrations/0322_monde_sombra_operacao.sql, "2. Regeneração da sombra de Operação").
--       -- 1º o corpo anterior de monde_sb_conferencia_gravar(text, jsonb) (ele ainda grava a coluna nova): reaplicar o
--       -- CREATE OR REPLACE da §3.4 da 0319 (supabase/migrations/0319_monde_sombra_bases_financeiras.sql, "3.4 Grava a
--       -- execução e as divergências") — é o corpo vivo antes desta migration (base fluxo|centro|contas-receber, 5 classes,
--       -- sem promoção, retorno sem por_classe/reais). Reaplicar também o REVOKE/GRANT/COMMENT daquela seção.
--       -- SÓ DEPOIS:
--       DROP FUNCTION monde.sb_t_upload(text);
--       ALTER TABLE monde.sb_divergencia DROP COLUMN execucoes_sem_prova;
-- ---------------------------------------------------------------------------

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 0. Coluna do contador de "sem prova" e auxiliar do t_upload
-- ═════════════════════════════════════════════════════════════════════════════════════

ALTER TABLE monde.sb_divergencia ADD COLUMN IF NOT EXISTS execucoes_sem_prova integer NOT NULL DEFAULT 0;
COMMENT ON COLUMN monde.sb_divergencia.execucoes_sem_prova IS
'v6.6.3 (M5): execucoes da chave como nao_classificada (com numero) COM tentativa de prova (item.prova_tentada); +1 por execucao assim, zerada em qualquer outra classe e na resolucao; ao chegar a 3 a classe vira real (ADR-0187 item 4, como monde_ct_conferencia_gravar na 0313); real aberto nao e rebaixado por nao_classificada.';

-- t_upload da base: última carga APLICADA da base-fonte, COALESCE(extraido_em, concluido_em) (mesmo T_upload das conferências
-- da v6.6.2, 0318), desempate fechado; fallback max(carregado_em) da raw se a carga não for achada. Auxiliar interna: sem
-- EXECUTE para ninguém (as RPCs públicas são SECURITY DEFINER do mesmo dono).
CREATE OR REPLACE FUNCTION monde.sb_t_upload(p_base text)
RETURNS timestamptz
LANGUAGE plpgsql
STABLE
SET search_path = ''
AS $fn$
DECLARE
  v_cb text;
  v_t  timestamptz;
BEGIN
  v_cb := CASE p_base WHEN 'fluxo'          THEN 'lancamentos-movimentacao'
                      WHEN 'centro'         THEN 'lancamentos-centro-custo'
                      WHEN 'contas-receber' THEN 'contas-receber'
                      WHEN 'operacao'       THEN 'lancamentos-operacao' END;
  IF v_cb IS NULL THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base de t_upload (fluxo, centro, contas-receber, operacao)', p_base
      USING ERRCODE = '22023';
  END IF;
  SELECT COALESCE(c.extraido_em, c.concluido_em) INTO v_t
    FROM ingestao.carga c
   WHERE c.base = v_cb AND c.status = 'aplicada'
   ORDER BY c.concluido_em DESC NULLS LAST, c.recebido_em DESC, c.carga_id DESC
   LIMIT 1;
  IF v_t IS NULL THEN
    v_t := CASE p_base
             WHEN 'fluxo'          THEN (SELECT max(u.carregado_em) FROM raw.lancamentos_movimentacao u)
             WHEN 'centro'         THEN (SELECT max(u.carregado_em) FROM raw.lancamentos_centro_custo u)
             WHEN 'contas-receber' THEN (SELECT max(u.carregado_em) FROM raw.contas_receber u)
             ELSE (SELECT max(u.carregado_em) FROM raw.lancamentos_operacao u
                    WHERE u.valor IS NOT NULL AND u.operacao IS NOT NULL AND u.tipo IN ('Entrada', 'Saída'))
           END;
  END IF;
  RETURN v_t;
END;
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_t_upload(text) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_t_upload(text) IS
  'v6.6.3 (M5): auxiliar de monde_sb_prova e monde_sb_conferir_operacao. t_upload da base (fluxo|centro|contas-receber|operacao): ultima carga aplicada da base-fonte em ingestao.carga, COALESCE(extraido_em, concluido_em); fallback max(carregado_em) da raw. Sem EXECUTE para anon/authenticated/service_role.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 1. Conferência da Operação (SÓ LEITURA)
-- ═════════════════════════════════════════════════════════════════════════════════════

-- Upload = raw.lancamentos_operacao com o filtro da promoção (0278: valor e operacao não nulos, tipo Entrada/Saída).
-- Mês = coalesce(liquidacao, vencimento); janela = 2022-10-01 até o último dia do mês ANTERIOR ao do upload (SP).
-- Só as operações presentes no upload, por ID (lower(btrim(operacao_id))). Número normalizado: btrim, vazio/'NA' = sem número.
-- Sinal: Entrada +, Saída −. Três grãos: numero_mes, sem_numero_venda_mes (quase só "Direto no Fornecedor") e o agregado
-- operacao_tipo_mes (valor sem sinal por operação × tipo × mês).
CREATE OR REPLACE FUNCTION public.monde_sb_conferir_operacao()
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE   -- NÃO é STABLE: toma lock consultivo (abaixo) e cada comando precisa de snapshot tirado DEPOIS dele
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_ini       constant date := DATE '2022-10-01';
  v_cap_nm    constant integer := 3000;   -- teto por grão: numero_mes
  v_cap_sv    constant integer := 1000;   -- sem_numero_venda_mes
  v_cap_ot    constant integer := 3000;   -- operacao_tipo_mes
  v_zero      constant jsonb := jsonb_build_object('celulas', 0, 'iguais', 0, 'divergentes', 0, 'so_upload', 0,
                                                   'so_sombra', 0, 'soma_abs_dif', 0, 'total_upload', 0, 'total_sombra', 0,
                                                   'provisorias', 0, 'truncado', false);
  v_trunc     boolean;
  v_fim       date;
  v_t         timestamptz;
  v_sombra_em timestamptz;
  v_lt        text;
  v_est       jsonb;
  v_fora      jsonb;
  v_semop     jsonb;
  v_up_semid  jsonb;
  v_div       integer;
  v_lista     jsonb;
  v_nops      integer;
  v_lin_up    integer;
  v_lin_sb    integer;
BEGIN
  -- Lock consultivo COMPARTILHADO do mesmo número das regenerações (4017090) — razão e teto de 30 s como na 0319.
  v_lt := current_setting('lock_timeout');
  PERFORM set_config('lock_timeout', '30s', true);
  PERFORM pg_advisory_xact_lock_shared(4017090);
  PERFORM set_config('lock_timeout', v_lt, true);

  SELECT max(r.concluida_em) INTO v_sombra_em FROM monde.sb_regeneracao_operacao r;
  -- A sombra é UNLOGGED: depois de um crash volta vazia com o log ainda cheio ⇒ sem sombra.
  IF v_sombra_em IS NULL OR NOT EXISTS (SELECT 1 FROM monde.sb_operacao) THEN
    RETURN jsonb_build_object('situacao', 'sem_sombra');
  END IF;

  IF NOT EXISTS (SELECT 1 FROM raw.lancamentos_operacao u
                  WHERE u.valor IS NOT NULL AND u.operacao IS NOT NULL AND u.tipo IN ('Entrada', 'Saída')) THEN
    RETURN jsonb_build_object('situacao', 'sem_upload');
  END IF;
  v_t := monde.sb_t_upload('operacao');
  IF v_t IS NULL THEN
    RETURN jsonb_build_object('situacao', 'sem_upload');
  END IF;
  -- Último dia do mês ANTERIOR ao mês do upload (em SP): o mês corrente não é fechado.
  v_fim := (date_trunc('month', v_t AT TIME ZONE 'America/Sao_Paulo')::date - 1);
  IF v_fim < v_ini THEN
    RETURN jsonb_build_object('situacao', 'sem_janela',
                              'janela', jsonb_build_object('inicio', v_ini, 'fim', NULL));
  END IF;

  -- A operação casa por ID (lower(btrim(operacao_id)), uuid em texto), nunca por nome: operação renomeada no Monde cairia em
  -- "fora do robô" por nome. O nome da operação não é lido em lugar nenhum desta função (D6).
  WITH ro AS MATERIALIZED (
    SELECT DISTINCT NULLIF(lower(btrim(u.operacao_id)), '') AS op
      FROM raw.lancamentos_operacao u
     WHERE u.valor IS NOT NULL AND u.operacao IS NOT NULL AND u.tipo IN ('Entrada', 'Saída')
       AND NULLIF(lower(btrim(u.operacao_id)), '') IS NOT NULL
  ), aus AS MATERIALIZED (
    SELECT a.sale_id FROM monde.sb_venda_ausente a
  ), pv AS MATERIALIZED (
    -- números "provisórios": conta viva que cita (própria ou por item) uma venda ainda não lida (fila sb_venda_ausente) —
    -- a regeneração descarta a linha sem operação resolvida, a sombra sabe que está incompleta ali.
    SELECT DISTINCT btrim(c.numero) AS num
      FROM monde.conta c
     WHERE c.excluida_em IS NULL AND NOT c.cancelada AND c.numero IS NOT NULL
       AND (c.venda_id IN (SELECT aus.sale_id FROM aus)
            OR c.id IN (SELECT i.conta_id FROM monde.conta_item i WHERE i.venda_id IN (SELECT aus.sale_id FROM aus)))
  ), up AS MATERIALIZED (
    SELECT CASE WHEN btrim(COALESCE(u.lancamento_numero, '')) = '' OR upper(btrim(u.lancamento_numero)) = 'NA' THEN NULL
                ELSE btrim(u.lancamento_numero) END AS num,
           COALESCE(btrim(u.venda_numero), '') AS vk,
           to_char(COALESCE(u.liquidacao, u.vencimento), 'YYYY-MM') AS mes,
           COALESCE(NULLIF(lower(btrim(u.operacao_id)), ''), '') AS op, u.tipo, u.valor AS v0,
           CASE WHEN u.tipo = 'Entrada' THEN u.valor ELSE -u.valor END AS v
      FROM raw.lancamentos_operacao u
     WHERE u.valor IS NOT NULL AND u.operacao IS NOT NULL AND u.tipo IN ('Entrada', 'Saída')
       AND COALESCE(u.liquidacao, u.vencimento) BETWEEN v_ini AND v_fim
       -- linha do upload SEM operacao_id não tem com quem casar (a sombra casa por id): sai da comparação e é só contada
       -- (`upload_sem_operacao_id`) — senão viraria divergência permanente e falsa (achado do revisor-db; 0 linhas em 11/12).
       AND NULLIF(lower(btrim(u.operacao_id)), '') IS NOT NULL
  ), sb AS MATERIALIZED (
    SELECT CASE WHEN btrim(COALESCE(s.lancamento_numero, '')) = '' OR upper(btrim(s.lancamento_numero)) = 'NA' THEN NULL
                ELSE btrim(s.lancamento_numero) END AS num,
           COALESCE(btrim(s.venda_numero), '') AS vk,
           to_char(COALESCE(s.liquidacao, s.vencimento), 'YYYY-MM') AS mes,
           NULLIF(lower(btrim(s.operacao_id)), '') AS op, s.tipo, s.valor AS v0,
           CASE WHEN s.tipo = 'Entrada' THEN s.valor WHEN s.tipo = 'Saída' THEN -s.valor END AS v,
           s.regra
      FROM monde.sb_operacao s
     WHERE COALESCE(s.liquidacao, s.vencimento) BETWEEN v_ini AND v_fim
  ), sbc AS MATERIALIZED (
    -- o que entra na comparação: operações (por id) presentes no upload, fora "Sem operação" (D7/D11)
    SELECT * FROM sb
     WHERE NOT starts_with(sb.regra, 'sem_operacao') AND sb.tipo IN ('Entrada', 'Saída')
       AND sb.op IN (SELECT ro.op FROM ro)
  ), cel AS (
    SELECT 'numero_mes'::text AS grao,
           COALESCE(a.num, b.num) || '|' || COALESCE(a.mes, b.mes) AS chave,
           COALESCE(a.num, b.num) AS num, NULL::text AS vk, COALESCE(a.mes, b.mes) AS mes,
           NULL::text AS op, NULL::text AS tipo, a.v AS vu, b.v AS vs,
           (COALESCE(a.num, b.num) IN (SELECT pv.num FROM pv)) AS prov
      FROM (SELECT x.num, x.mes, sum(x.v) AS v FROM up x WHERE x.num IS NOT NULL GROUP BY x.num, x.mes) a
      FULL JOIN (SELECT y.num, y.mes, sum(y.v) AS v FROM sbc y WHERE y.num IS NOT NULL GROUP BY y.num, y.mes) b
        ON a.num = b.num AND a.mes = b.mes
    UNION ALL
    SELECT 'sem_numero_venda_mes',
           'sv|' || COALESCE(a.vk, b.vk) || '|' || COALESCE(a.mes, b.mes),
           NULL, COALESCE(a.vk, b.vk), COALESCE(a.mes, b.mes), NULL, NULL, a.v, b.v, false
      FROM (SELECT x.vk, x.mes, sum(x.v) AS v FROM up x WHERE x.num IS NULL GROUP BY x.vk, x.mes) a
      FULL JOIN (SELECT y.vk, y.mes, sum(y.v) AS v FROM sbc y WHERE y.num IS NULL GROUP BY y.vk, y.mes) b
        ON a.vk = b.vk AND a.mes = b.mes
    UNION ALL
    SELECT 'operacao_tipo_mes',
           'op|' || left(md5(COALESCE(a.op, b.op)), 12) || '|' || COALESCE(a.tipo, b.tipo) || '|' || COALESCE(a.mes, b.mes),
           NULL, NULL, COALESCE(a.mes, b.mes), COALESCE(a.op, b.op), COALESCE(a.tipo, b.tipo), a.v, b.v, false
      FROM (SELECT x.op, x.tipo, x.mes, sum(x.v0) AS v FROM up x GROUP BY x.op, x.tipo, x.mes) a
      FULL JOIN (SELECT y.op, y.tipo, y.mes, sum(y.v0) AS v FROM sbc y GROUP BY y.op, y.tipo, y.mes) b
        ON a.op = b.op AND a.tipo = b.tipo AND a.mes = b.mes
  ), est AS (
    SELECT c.grao,
           jsonb_build_object(
             'celulas', count(*),
             'iguais', count(*) FILTER (WHERE abs(COALESCE(c.vs, 0) - COALESCE(c.vu, 0)) <= 0.005),
             'divergentes', count(*) FILTER (WHERE abs(COALESCE(c.vs, 0) - COALESCE(c.vu, 0)) > 0.005),
             'so_upload', count(*) FILTER (WHERE c.vs IS NULL AND abs(COALESCE(c.vu, 0)) > 0.005),
             'so_sombra', count(*) FILTER (WHERE c.vu IS NULL AND abs(COALESCE(c.vs, 0)) > 0.005),
             'soma_abs_dif', round(COALESCE(sum(abs(COALESCE(c.vs, 0) - COALESCE(c.vu, 0))), 0), 2),
             'total_upload', round(COALESCE(sum(c.vu), 0), 2),
             'total_sombra', round(COALESCE(sum(c.vs), 0), 2),
             'provisorias', count(*) FILTER (WHERE c.prov AND abs(COALESCE(c.vs, 0) - COALESCE(c.vu, 0)) > 0.005),
             'truncado', count(*) FILTER (WHERE abs(COALESCE(c.vs, 0) - COALESCE(c.vu, 0)) > 0.005)
                         > CASE c.grao WHEN 'numero_mes' THEN v_cap_nm WHEN 'sem_numero_venda_mes' THEN v_cap_sv ELSE v_cap_ot END
           ) AS j
      FROM cel c
     GROUP BY c.grao
  ), dv AS (
    -- teto POR GRÃO (cada grão ordenado por |diferença| desc): um grão cheio não tira vaga dos outros
    SELECT c.*, row_number() OVER (PARTITION BY c.grao ORDER BY abs(COALESCE(c.vs, 0) - COALESCE(c.vu, 0)) DESC, c.chave) AS rn,
           CASE c.grao WHEN 'numero_mes' THEN 1 WHEN 'sem_numero_venda_mes' THEN 2 ELSE 3 END AS ord
      FROM cel c
     WHERE abs(COALESCE(c.vs, 0) - COALESCE(c.vu, 0)) > 0.005
  )
  SELECT
    (SELECT jsonb_object_agg(e.grao, e.j) FROM est e),
    (SELECT jsonb_build_object('linhas', count(*), 'valor', round(COALESCE(sum(s.v0), 0), 2),
                               'operacoes', count(DISTINCT s.op))
       FROM sb s
      WHERE NOT starts_with(s.regra, 'sem_operacao') AND (s.op IS NULL OR s.op NOT IN (SELECT ro.op FROM ro))),   -- por id; id nulo = fora
    (SELECT jsonb_build_object('linhas', count(*), 'valor', round(COALESCE(sum(s.v0), 0), 2))
       FROM sb s WHERE starts_with(s.regra, 'sem_operacao')),
    (SELECT count(*) FROM dv),
    (SELECT COALESCE(jsonb_agg(
              jsonb_build_object(
                'chave', d.chave, 'grao', d.grao, 'numero', d.num, 'mes', d.mes,
                'valor_upload', round(COALESCE(d.vu, 0), 2), 'valor_sombra', round(COALESCE(d.vs, 0), 2),
                'diferenca', round(COALESCE(d.vs, 0) - COALESCE(d.vu, 0), 2),
                'lista_nominal', false, 'provisoria', d.prov)
              || CASE d.grao
                   WHEN 'sem_numero_venda_mes' THEN jsonb_build_object('venda_numero', NULLIF(d.vk, ''))
                   WHEN 'operacao_tipo_mes' THEN jsonb_build_object('operacao_ref', left(md5(d.op), 12), 'tipo', d.tipo)
                   ELSE '{}'::jsonb
                 END
              ORDER BY d.ord, d.rn), '[]'::jsonb)
       FROM dv d
      WHERE d.rn <= CASE d.grao WHEN 'numero_mes' THEN v_cap_nm WHEN 'sem_numero_venda_mes' THEN v_cap_sv ELSE v_cap_ot END),
    (SELECT count(*) FROM ro),
    (SELECT count(*) FROM up),
    (SELECT count(*) FROM sbc),
    (SELECT COALESCE(bool_or((e.j ->> 'truncado')::boolean), false) FROM est e),
    (SELECT jsonb_build_object('linhas', count(*), 'valor', round(COALESCE(sum(u.valor), 0), 2))
       FROM raw.lancamentos_operacao u
      WHERE u.valor IS NOT NULL AND u.operacao IS NOT NULL AND u.tipo IN ('Entrada', 'Saída')
        AND COALESCE(u.liquidacao, u.vencimento) BETWEEN v_ini AND v_fim
        AND NULLIF(lower(btrim(u.operacao_id)), '') IS NULL)
  INTO v_est, v_fora, v_semop, v_div, v_lista, v_nops, v_lin_up, v_lin_sb, v_trunc, v_up_semid;

  RETURN jsonb_build_object(
    'situacao', 'ok', 'base', 'operacao', 'sombra_em', v_sombra_em, 't_upload', v_t,
    'janela', jsonb_build_object('inicio', v_ini, 'fim', v_fim),
    'contagens', jsonb_build_object(
      'numero_mes', COALESCE(v_est -> 'numero_mes', v_zero),
      'sem_numero_venda_mes', COALESCE(v_est -> 'sem_numero_venda_mes', v_zero),
      'operacao_tipo_mes', COALESCE(v_est -> 'operacao_tipo_mes', v_zero),
      'fora_do_robo', COALESCE(v_fora, jsonb_build_object('linhas', 0, 'valor', 0, 'operacoes', 0)),
      'sem_operacao', COALESCE(v_semop, jsonb_build_object('linhas', 0, 'valor', 0)),
      'upload_sem_operacao_id', COALESCE(v_up_semid, jsonb_build_object('linhas', 0, 'valor', 0)),
      'operacoes_robo', v_nops, 'linhas_upload', v_lin_up, 'linhas_sombra_comparadas', v_lin_sb,
      'divergentes', v_div),
    'divergentes', v_lista,
    'truncado', v_trunc);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_conferir_operacao() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_conferir_operacao() TO service_role;
COMMENT ON FUNCTION public.monde_sb_conferir_operacao() IS
  'v6.6.3 (M5): SO LEITURA. Compara raw.lancamentos_operacao (filtro da promocao) com monde.sb_operacao nos meses FECHADOS em relacao ao upload (2022-10-01 ate o fim do mes anterior ao do upload, SP), so nas operacoes presentes no upload, casadas por ID (lower(btrim(operacao_id))), nunca por nome. Graos numero_mes (soma com sinal; provisoria = conta viva do numero cita venda em sb_venda_ausente), sem_numero_venda_mes e o agregado operacao_tipo_mes; divergencia = |dif| > 0,005; teto POR GRAO (3000/1000/3000) por |diferenca| desc, contagens.<grao>.truncado e truncado do envelope = algum grao estourou. Linhas Sem operacao (D7/D11) e fora do robo (D12) so contadas. Lock consultivo compartilhado 4017090. Devolve {situacao ok|sem_sombra|sem_upload|sem_janela, base, sombra_em, t_upload, janela, contagens, divergentes, truncado}. t_upload = monde.sb_t_upload(operacao). Nunca devolve nome de pessoa, de operacao nem descricao (D6: o grao agregado leva operacao_ref = left(md5(id normalizado), 12); o nome da operacao nao e lido). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role), protegida so por GRANT, service_role-only.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 2. Prova por número (SÓ LEITURA) — embrulha monde.ct_prova (sem EXECUTE para service_role)
-- ═════════════════════════════════════════════════════════════════════════════════════

-- t_upload = monde.sb_t_upload(p_base) (seção 1, critério único para as quatro bases).
-- p_com_faturas = true em fluxo e centro (as duas leem a Movimentação, cuja linha de fatura de cartão leva o número da
--   COMPRA — ct_prova inclui as faturas ligadas), false em contas-receber e operacao. Para `centro` é PREMISSA (centro lê a
--   Movimentação), sem molde na 0313 (a v6.6.2 não conferia centro).
CREATE OR REPLACE FUNCTION public.monde_sb_prova(p_base text, p_numeros text[])
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_t   timestamptz;
  v_fat boolean;
  v_res jsonb;
BEGIN
  IF p_base IS NULL OR NOT (p_base = ANY (ARRAY['fluxo', 'centro', 'contas-receber', 'operacao']::text[])) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base de prova (fluxo, centro, contas-receber, operacao)', p_base
      USING ERRCODE = '22023';
  END IF;
  IF p_numeros IS NULL THEN
    RAISE EXCEPTION 'NUMEROS_INVALIDOS: p_numeros deve ser um array de textos' USING ERRCODE = '22023';
  END IF;
  IF cardinality(p_numeros) > 2000 THEN
    RAISE EXCEPTION 'NUMEROS_DEMAIS: no maximo 2000 numeros por chamada (recebidos %)', cardinality(p_numeros)
      USING ERRCODE = '22023';
  END IF;
  -- Elemento nulo ou vazio é IGNORADO (não derruba o passo inteiro): só o contrato recusa array nulo ou > 2000.

  v_fat := p_base IN ('fluxo', 'centro');
  v_t := monde.sb_t_upload(p_base);

  SELECT jsonb_build_object(
           'base', p_base, 't_upload', v_t,
           'provas', COALESCE(jsonb_agg(
                       jsonb_build_object(
                         'numero', n.n,
                         'conta_ids', COALESCE(to_jsonb(p.contas_ids), '[]'::jsonb),
                         'alt_inicio', p.alt_inicio, 'alt_fim', p.alt_fim, 'alt_fonte', p.alt_fonte,
                         'det_lido_em', p.det_lido_em,
                         'comissao', EXISTS (SELECT 1 FROM monde.conta c WHERE c.numero = n.n AND c.tipo = 'commission'))
                       ORDER BY n.pos), '[]'::jsonb))
    INTO v_res
    FROM (SELECT DISTINCT ON (btrim(x.n)) btrim(x.n) AS n, x.pos
            FROM unnest(p_numeros) WITH ORDINALITY AS x(n, pos)
           WHERE x.n IS NOT NULL AND btrim(x.n) <> ''
           ORDER BY btrim(x.n), x.pos) n
    LEFT JOIN LATERAL monde.ct_prova(n.n, v_fat) p ON true;

  RETURN v_res;
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_prova(text, text[]) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_prova(text, text[]) TO service_role;
COMMENT ON FUNCTION public.monde_sb_prova(text, text[]) IS
  'v6.6.3 (M5): SO LEITURA. Por numero (ate 2000, sem repetidos, na ordem da primeira ocorrencia; elemento nulo ou vazio e ignorado): {numero, conta_ids uuid[], alt_inicio, alt_fim, alt_fonte, det_lido_em, comissao} via monde.ct_prova (fluxo/centro com faturas de cartao; contas-receber e operacao sem) + t_upload da base (monde.sb_t_upload: ultima carga aplicada da base-fonte). Numero sem conta no espelho volta com conta_ids vazio. So numeros, ids e instantes: nunca nome. p_base: fluxo|centro|contas-receber|operacao (22023 senao). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role), protegida so por GRANT, service_role-only.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 3. Saúde da sombra (SÓ LEITURA)
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.monde_sb_saude()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT jsonb_build_object(
    'agora', now(),
    'regeneracao', jsonb_build_object('ultimas', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('concluida_em', r.concluida_em, 'ms', r.ms, 'contagens', r.contagens, 'avisos', r.avisos)
                       ORDER BY r.concluida_em DESC, r.id DESC)
        FROM (SELECT g.* FROM monde.sb_regeneracao g ORDER BY g.concluida_em DESC, g.id DESC LIMIT 2) r), '[]'::jsonb)),
    'operacao', jsonb_build_object('ultimas', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('concluida_em', r.concluida_em, 'ms', r.ms, 'contagens', r.contagens, 'avisos', r.avisos)
                       ORDER BY r.concluida_em DESC, r.id DESC)
        FROM (SELECT g.* FROM monde.sb_regeneracao_operacao g ORDER BY g.concluida_em DESC, g.id DESC LIMIT 2) r), '[]'::jsonb)),
    'conferencias', jsonb_build_object(
      'fluxo',          (SELECT max(k.executada_em) FROM monde.sb_conferencia k WHERE k.base = 'fluxo'),
      'centro',         (SELECT max(k.executada_em) FROM monde.sb_conferencia k WHERE k.base = 'centro'),
      'contas-receber', (SELECT max(k.executada_em) FROM monde.sb_conferencia k WHERE k.base = 'contas-receber'),
      'operacao',       (SELECT max(k.executada_em) FROM monde.sb_conferencia k WHERE k.base = 'operacao')))
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_saude() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_saude() TO service_role;
COMMENT ON FUNCTION public.monde_sb_saude() IS
  'v6.6.3 (M5): SO LEITURA. {agora, regeneracao:{ultimas}, operacao:{ultimas}, conferencias:{fluxo, centro, contas-receber, operacao}}: as 2 regeneracoes mais recentes de cada log (monde.sb_regeneracao e sb_regeneracao_operacao so ganham linha quando RODAM) com {concluida_em, ms, contagens, avisos}, e max(executada_em) de monde.sb_conferencia por base (null se nunca). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role), protegida so por GRANT, service_role-only.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 4. monde_sb_conferencia_gravar — CREATE OR REPLACE a partir do corpo vivo (0319 §3.4)
--    Muda SÓ: base `operacao`; classes `agregado`/`sem_operacao`; promoção da 3ª execução; retorno com
--    por_classe / reais / reais_novos / promovidas. O resto é idêntico.
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.monde_sb_conferencia_gravar(p_base text, p_resultado jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_agora  timestamptz := clock_timestamp();
  v_pos    bigint;
  v_divs   jsonb;
  v_id     bigint;
  v_ok     boolean;
  v_trunc  boolean;
  v_novas  integer := 0;
  v_vistas integer := 0;
  v_resol  integer := 0;
  v_n      integer;
  v_prom   integer := 0;
  v_por    jsonb;
  v_reais  integer := 0;
  v_reais_novos integer := 0;
  v_reais_sp    integer := 0;
BEGIN
  IF p_base IS NULL OR NOT (p_base = ANY (ARRAY['fluxo', 'centro', 'contas-receber', 'operacao']::text[])) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base conferivel (fluxo, centro, contas-receber, operacao)', p_base
      USING ERRCODE = '22023';
  END IF;
  IF p_resultado IS NULL OR jsonb_typeof(p_resultado) <> 'object' THEN
    RAISE EXCEPTION 'RESULTADO_INVALIDO: p_resultado deve ser um objeto json' USING ERRCODE = '22023';
  END IF;
  v_divs := COALESCE(p_resultado -> 'divergentes', '[]'::jsonb);
  IF jsonb_typeof(v_divs) <> 'array' THEN
    RAISE EXCEPTION 'RESULTADO_INVALIDO: "divergentes" deve ser um array json' USING ERRCODE = '22023';
  END IF;
  -- Gravações serializadas (lock próprio 4017091): a resolução "não veio nesta execução" só vale entre execuções em ordem.
  PERFORM pg_advisory_xact_lock(4017091);
  v_agora := clock_timestamp();

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x) <> 'object'
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'DIVERGENTE_INVALIDO: o item na posicao % nao e um objeto', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x -> 'chave') IS DISTINCT FROM 'string' OR btrim(t.x ->> 'chave') = ''
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'CHAVE_INVALIDA: item na posicao %, chave "chave" deve ser um texto nao vazio', v_pos USING ERRCODE = '22023';
  END IF;

  -- classe validada no CORPO (não por CHECK): valor novo é aditivo.
  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
   WHERE (t.x ->> 'classe') IS NULL
      OR NOT ((t.x ->> 'classe') = ANY (ARRAY['em_transito', 'real', 'provisoria', 'lista_nominal', 'nao_classificada',
                                              'agregado', 'sem_operacao']::text[]))
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'CLASSE_INVALIDA: item na posicao %, "classe" deve ser em_transito, real, provisoria, lista_nominal, nao_classificada, agregado ou sem_operacao', v_pos
      USING ERRCODE = '22023';
  END IF;

  v_ok := COALESCE(p_resultado ->> 'situacao', 'ok') = 'ok';
  v_trunc := COALESCE((p_resultado ->> 'truncado')::boolean, false);

  -- Promoção da 3ª execução (regra do ADR-0187 item 4, como monde_ct_conferencia_gravar na 0313), só com TENTATIVA DE
  -- PROVA. Item `nao_classificada` COM número:
  --   (a) linha existente ABERTA com classe `real` ⇒ continua `real` e o contador fica como está (nao_classificada nunca
  --       rebaixa um real: evita o alarme piscar quando o orçamento da prova não alcança um real já provado);
  --   (b) senão, contador = base + (1 se `prova_tentada` = true, senão 0), em que base = contador da linha existente SE ela
  --       está aberta (resolvida ⇒ 0; chave nova ⇒ 0); se o contador ≥ 3 grava `real`.
  -- `prova_tentada` (boolean, opcional; ausente = false) é mandado `true` pelo TS só quando a Fase B de fato tentou provar o
  -- número e ele seguiu sem prova. Item de qualquer outra classe (ou sem número) ⇒ contador 0. O contador segue no item
  -- (chave interna `sem_prova`) até o upsert. `promovidas` = itens que chegaram a 3 NESTA execução por incremento. Feita
  -- ANTES de gravar a execução para que a amostra e o retorno já reflitam a classe final. Só em execução `ok`.
  IF v_ok THEN
    WITH marc AS (
      SELECT t.pos, t.x,
             ((t.x ->> 'classe') = 'nao_classificada' AND NULLIF(btrim(t.x ->> 'numero'), '') IS NOT NULL) AS nc,
             (e.chave IS NOT NULL AND e.resolvida_em IS NULL) AS aberta,
             COALESCE(e.classe = 'real', false) AS e_real,
             CASE WHEN e.chave IS NOT NULL AND e.resolvida_em IS NULL THEN e.execucoes_sem_prova ELSE 0 END AS base,
             CASE WHEN jsonb_typeof(t.x -> 'prova_tentada') = 'boolean' THEN (t.x ->> 'prova_tentada')::boolean
                  ELSE false END AS tent
        FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
        LEFT JOIN monde.sb_divergencia e ON e.base = p_base AND e.chave = (t.x ->> 'chave')
    ), calc AS (
      SELECT m.pos, m.x,
             CASE WHEN NOT m.nc THEN 0
                  WHEN m.aberta AND m.e_real THEN m.base
                  ELSE m.base + CASE WHEN m.tent THEN 1 ELSE 0 END END AS sp,
             (m.nc AND NOT (m.aberta AND m.e_real) AND m.tent) AS inc,
             (m.nc AND m.aberta AND m.e_real) AS mantem_real
        FROM marc m
    )
    SELECT COALESCE(jsonb_agg(CASE WHEN k.mantem_real OR (k.nc2 AND k.sp >= 3)
                                   THEN k.x || jsonb_build_object('classe', 'real', 'sem_prova', k.sp)
                                   ELSE k.x || jsonb_build_object('sem_prova', k.sp) END
                              ORDER BY k.pos), '[]'::jsonb),
           count(*) FILTER (WHERE k.inc AND k.sp = 3)
      INTO v_divs, v_prom
      FROM (SELECT c.*, ((c.x ->> 'classe') = 'nao_classificada' AND NULLIF(btrim(c.x ->> 'numero'), '') IS NOT NULL) AS nc2
              FROM calc c) k;
  END IF;

  INSERT INTO monde.sb_conferencia (executada_em, base, janela_inicio, janela_fim, situacao, contagens, divergentes_n, truncado, amostra)
  VALUES (
    v_agora, p_base,
    NULLIF(p_resultado -> 'janela' ->> 'inicio', '')::date,
    NULLIF(p_resultado -> 'janela' ->> 'fim', '')::date,
    COALESCE(p_resultado ->> 'situacao', 'ok'),
    COALESCE(p_resultado -> 'contagens', '{}'::jsonb),
    jsonb_array_length(v_divs),
    v_trunc,
    -- só campos sem texto livre: nunca nome/descrição/documento
    (SELECT COALESCE(jsonb_agg(jsonb_build_object(
              'chave', t.x ->> 'chave', 'numero', t.x ->> 'numero', 'mes', t.x ->> 'mes', 'grao', t.x ->> 'grao',
              'valor_upload', t.x -> 'valor_upload', 'valor_sombra', t.x -> 'valor_sombra', 'classe', t.x ->> 'classe')
            ORDER BY t.pos), '[]'::jsonb)
       FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
      WHERE t.pos <= 50)
  )
  RETURNING id INTO v_id;

  -- Execução parcial (sem_sombra/sem_upload/sem_janela) não mexe nas divergências.
  IF v_ok THEN
    -- Mesma chave repetida no lote: vale a ÚLTIMA (senão o ON CONFLICT atingiria a mesma linha 2x).
    WITH itens AS (
      SELECT DISTINCT ON (t.x ->> 'chave')
             t.x ->> 'chave' AS chave, t.x ->> 'grao' AS grao, t.x ->> 'numero' AS numero, t.x ->> 'mes' AS mes,
             t.x ->> 'classe' AS classe,
             COALESCE((t.x ->> 'lista_nominal')::boolean, false) AS lista_nominal,
             COALESCE((t.x ->> 'provisoria')::boolean, false) AS provisoria,
             (t.x ->> 'valor_upload')::numeric AS valor_upload,
             (t.x ->> 'valor_sombra')::numeric AS valor_sombra,
             (t.x ->> 'diferenca')::numeric AS diferenca,
             COALESCE((t.x ->> 'sem_prova')::integer, 0) AS sem_prova
        FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
       ORDER BY t.x ->> 'chave', t.pos DESC
    ), up AS (
      INSERT INTO monde.sb_divergencia AS d (
        base, chave, grao, numero, mes, classe, lista_nominal, provisoria, valor_upload, valor_sombra, diferenca,
        primeira_em, ultima_em, execucoes, resolvida_em, execucoes_sem_prova
      )
      SELECT p_base, i.chave, i.grao, i.numero, i.mes, i.classe, i.lista_nominal, i.provisoria,
             i.valor_upload, i.valor_sombra, i.diferenca, v_agora, v_agora, 1, NULL, i.sem_prova
        FROM itens i
      ON CONFLICT (base, chave) DO UPDATE
        SET grao = EXCLUDED.grao, numero = EXCLUDED.numero, mes = EXCLUDED.mes, classe = EXCLUDED.classe,
            lista_nominal = EXCLUDED.lista_nominal, provisoria = EXCLUDED.provisoria,
            valor_upload = EXCLUDED.valor_upload, valor_sombra = EXCLUDED.valor_sombra, diferenca = EXCLUDED.diferenca,
            ultima_em = EXCLUDED.ultima_em, execucoes = d.execucoes + 1, resolvida_em = NULL,
            execucoes_sem_prova = EXCLUDED.execucoes_sem_prova
            -- primeira_em fica como estava
      RETURNING (xmax = 0) AS nova
    )
    SELECT count(*) FILTER (WHERE up.nova), count(*) INTO v_novas, v_vistas FROM up;

    -- Resolve as chaves da base que NÃO vieram nesta execução — só se a lista veio completa (sem truncar).
    IF NOT v_trunc THEN
      UPDATE monde.sb_divergencia d
         SET resolvida_em = v_agora, execucoes_sem_prova = 0
       WHERE d.base = p_base AND d.resolvida_em IS NULL AND d.ultima_em < v_agora;
      GET DIAGNOSTICS v_resol = ROW_COUNT;
    END IF;

    -- Reais desta execução (depois da promoção) e os que nasceram nela (primeira_em = esta execução).
    SELECT count(*) FILTER (WHERE d.classe = 'real'),
           count(*) FILTER (WHERE d.classe = 'real' AND d.primeira_em = v_agora),
           count(*) FILTER (WHERE d.classe = 'real' AND d.execucoes_sem_prova >= 3)
      INTO v_reais, v_reais_novos, v_reais_sp
      FROM monde.sb_divergencia d
     WHERE d.base = p_base AND d.ultima_em = v_agora;
  END IF;

  SELECT count(*) INTO v_n FROM monde.sb_divergencia WHERE base = p_base AND resolvida_em IS NULL;

  -- Itens desta execução por classe FINAL (uma contagem por chave: vale a última repetição, como na gravação).
  SELECT COALESCE(jsonb_object_agg(z.classe, z.n), '{}'::jsonb)
    INTO v_por
    FROM (SELECT y.classe, count(*) AS n
            FROM (SELECT DISTINCT ON (t.x ->> 'chave') t.x ->> 'classe' AS classe
                    FROM jsonb_array_elements(v_divs) WITH ORDINALITY AS t(x, pos)
                   ORDER BY t.x ->> 'chave', t.pos DESC) y
           GROUP BY y.classe) z;

  RETURN jsonb_build_object('conferencia_id', v_id, 'base', p_base, 'divergentes_na_execucao', v_vistas,
                            'novas', v_novas, 'resolvidas', v_resol, 'abertas', v_n,
                            'resolucao_aplicada', (v_ok AND NOT v_trunc),
                            'por_classe', v_por, 'reais', v_reais, 'reais_novos', v_reais_novos,
                            'promovidas', v_prom, 'reais_sem_prova', v_reais_sp);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_conferencia_gravar(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_conferencia_gravar(text, jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_sb_conferencia_gravar(text, jsonb) IS
  'v6.6.3: grava a execucao em sb_conferencia e faz upsert de cada divergente em sb_divergencia (primeira_em preservada, execucoes + 1; classe validada no corpo: em_transito, real, provisoria, lista_nominal, nao_classificada, agregado, sem_operacao). Base fluxo|centro|contas-receber|operacao. Promocao da 3a execucao (regra do ADR-0187 item 4, como na 0313) so com tentativa de prova: item nao_classificada com numero => se a linha existente esta aberta e real, continua real (contador mantido); senao execucoes_sem_prova = base (da linha aberta; resolvida/nova = 0) + 1 se o item traz prova_tentada = true, e ao chegar a 3 grava real; qualquer outra classe zera o contador. Marca resolvida_em (e zera o contador) nas chaves da base que nao vieram — exceto se a execucao veio truncada ou nao-ok. Retorna tambem por_classe, reais, reais_novos, promovidas e reais_sem_prova. Idempotente por INSERT ... ON CONFLICT. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role), protegida so por GRANT, service_role-only.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 4-bis. monde_sb_regenerar_operacao — CREATE OR REPLACE a partir do corpo vivo (0322 §2, conferido idêntico ao
--        catálogo em 11/12: prosrc 13.928 caracteres, 1 sobrecarga). Muda SÓ a regra de VALOR (coluna `valor_robo` no
--        `ct`, usada nas seis ocorrências que eram `abs(ct.valor_final)`).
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
    SELECT c.id, btrim(c.numero) AS numero, c.natureza, c.tipo, c.valor_final,
           -- 0323: a Análise de Operações mostra conta avulsa/fatura pelo valor ORIGINAL e conta de venda pelo valor final
           -- (medido: onde os dois diferem, vendor_standalone 150/0, vendor_invoice 104/1, customer_invoice 36/0 usam `valor`;
           -- sale_payment 2/21.994 usa `valor_final`). Tipo fora da lista segue em `valor_final` (comportamento da 0322).
           CASE WHEN c.tipo IN ('vendor_standalone', 'vendor_invoice', 'customer_invoice') THEN COALESCE(c.valor, c.valor_final) ELSE c.valor_final END AS valor_robo, c.venda_id, c.operacao_id,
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
           CASE WHEN iv.nv = 1 THEN abs(ct.valor_robo) ELSE COALESCE(abs(iv.soma), abs(ct.valor_robo)) END AS valor,
           CASE WHEN iv.soma IS NULL THEN CASE ct.natureza WHEN 'credit' THEN 'Entrada' ELSE 'Saída' END
                WHEN iv.soma >= 0 THEN 'Entrada' ELSE 'Saída' END AS tipo,
           (iv.soma IS NULL) AS item_sem_valor
      FROM ct JOIN iv ON iv.conta_id = ct.id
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
  'v6.6.3: refaz monde.sb_operacao (sombra de raw.lancamentos_operacao) do espelho de contas e de vendas: uma linha por conta x venda; valor = |valor| em conta avulsa/fatura (vendor_standalone, vendor_invoice, customer_invoice) e |valor_final| nas demais (0323) (regras itens | venda_da_conta | operacao_da_conta | direto_fornecedor | sem_operacao_comissao | sem_operacao_itens) + refaz sb_venda_ausente (fila). Universo: nao excluida/cancelada, tipo <> credit_card_invoice, liquidacao >= 2022-10-01 ou em aberto; todas as operacoes (D12). Lock 4017090 (o mesmo de monde_sb_regenerar): ocupado ou tabela em uso => {situacao: pulado}. Log em sb_regeneracao_operacao (NAO em sb_regeneracao). Devolve {situacao, ms, contagens, avisos, passos}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 5. Agenda — pg_cron direto no banco (sem pg_net). Nascem ATIVOS: só escrevem nas tabelas-sombra.
--    Idempotente ao reaplicar (unschedule antes). Retentativa às 04h/05h só se a do dia (SP) ainda não concluiu.
--    O `statement_timeout` (15 min) vale para a sessão do job; o `postgres` do cron não tem o limite de role do PostgREST.
-- ═════════════════════════════════════════════════════════════════════════════════════

SELECT cron.unschedule('monde-sb-regenerar')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'monde-sb-regenerar');

SELECT cron.schedule(
  'monde-sb-regenerar',
  '13 3,4,5 * * *',
  $cron$
    SET statement_timeout = '15min';
    SELECT public.monde_sb_regenerar()
     WHERE NOT EXISTS (
       SELECT 1 FROM monde.sb_regeneracao r
        WHERE (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = (now() AT TIME ZONE 'America/Sao_Paulo')::date);
  $cron$
);

SELECT cron.unschedule('monde-sb-regenerar-operacao')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'monde-sb-regenerar-operacao');

SELECT cron.schedule(
  'monde-sb-regenerar-operacao',
  '19 3,4,5 * * *',
  $cron$
    SET statement_timeout = '15min';
    SELECT public.monde_sb_regenerar_operacao()
     WHERE NOT EXISTS (
       SELECT 1 FROM monde.sb_regeneracao_operacao r
        WHERE (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = (now() AT TIME ZONE 'America/Sao_Paulo')::date);
  $cron$
);

-- DOWN dos crons (comentario de LINHA, nao de bloco — precedente 0236):
--   SELECT cron.unschedule('monde-sb-regenerar');
--   SELECT cron.unschedule('monde-sb-regenerar-operacao');

NOTIFY pgrst, 'reload schema';
