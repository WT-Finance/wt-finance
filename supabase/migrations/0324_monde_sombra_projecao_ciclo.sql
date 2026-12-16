-- ---------------------------------------------------------------------------
-- 0324 — feat(v6.6.3/M6a): Fonte API, etapa 3 — CUSTO POR TICK da sombra (D4): PROJEÇÃO ESTREITA do espelho
--        (`monde.sb_conta`, `monde.sb_venda`), mantida pelo próprio ciclo; as duas regenerações passam a ler a projeção;
--        CICLO agendado de hora em hora (minuto 14; ver item 6) (`monde.sb_ciclo` + `public.monde_sb_ciclo()`), que só regenera quando o
--        espelho mudou. Schema `monde` / RPCs `public.monde_sb_*`. Briefing §12.1–§12.3.
--
-- POR QUE: a regeneração (73–97 s principal, 32–48 s Operação) é quase toda leitura FRIA de disco (~7–10 MB/s): o heap largo
--   de `monde.conta` (142 MB; o JSON `raw` é 1,36 KB de 1,66 KB por linha, e as regenerações só leem 18 colunas tipadas) e o
--   TOAST de `monde.venda` (a Operação lê `raw -> 'operation'`, `raw ->> 'operation_id'`, `raw ->> 'status'`, `raw -> 'payments'`).
--   Solução: projeção estreita (sem JSON), atualizada por incremental barato, e um ciclo a cada 15 min que só regenera se a
--   MARCA do espelho mudou. Sem gatilho no espelho vivo (gatilho que falha derrubaria a gravação do tick).
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ:
--       1. TRÊS tabelas LOGGED novas: `monde.sb_conta` (as 18 colunas de `monde.conta` que as regenerações leem + `atualizado_em`
--          do espelho + `projetada_em`), `monde.sb_venda` (`id`, `venda_numero`, `sale_id`, `status`, `status_raw` = `raw->>'status'`,
--          `operacao_raw` = a expressão de operação da 0322/0323, `pagamentos` = `raw->'payments'` SÓ quando é objeto/array e cita
--          "vendor" — senão NULL —, `raw_hash`, `projetada_em`) e `monde.sb_ciclo` (log). RLS ligada, sem policy, REVOKE ALL de
--          PUBLIC/anon/authenticated. SEM FK (a promoção do upload faz TRUNCATE CASCADE — 0278 —; mesma convenção da 0319).
--       2. `public.monde_sb_projecao_sincronizar(p_completa boolean)` — SECURITY DEFINER, só service_role. Incremental: contas
--          com `atualizado_em` >= (maior `atualizado_em` já projetado − 1 h) e vendas cujo `raw_hash` difere; só grava linha que
--          mudou (`IS DISTINCT FROM`). Completa: tudo + remove da projeção o id que não existe mais no espelho. Devolve contagens
--          (inseridas/atualizadas/removidas por tabela) e ms. Toma o lock consultivo 4017090 (reentrante na mesma sessão).
--          `sb_conta` VAZIA + incremental NÃO vira carga completa por acidente: a marca d'água é NULL e nenhuma conta é lida
--          (fail-closed; quem decide a completa é o ciclo). Já as VENDAS são incrementais por `raw_hash`: com `sb_venda` vazia o
--          incremental carrega todas. Carimbos da projeção (`projetada_em`) usam `clock_timestamp()` (não `now()`), para que a 2ª
--          sincronização da mesma transação do ciclo deixe a marca maior que a da 1ª.
--       3. `CREATE OR REPLACE public.monde_sb_regenerar()` (corpo VIVO de 11/12, catálogo de produção) e
--          `public.monde_sb_regenerar_operacao()` (corpo VIVO = 0323 + conferido no catálogo): `monde.conta` -> `monde.sb_conta`;
--          as leituras de `monde.venda` -> `monde.sb_venda`. NENHUMA regra muda (a saída — todas as tabelas-sombra, contagens e
--          avisos — é a mesma sobre o mesmo retrato do espelho; prova por hash em ensaio revertido). Cada uma: lock 4017090 ->
--          sincronização incremental (passo `sincronizacao` em `passos`) -> recusa `{situacao:'pulado', motivo:'projecao_vazia'}`
--          se `sb_conta` OU `sb_venda` estiver vazia (ANTES do TRUNCATE: nada a desfazer) -> TRUNCATE com teto de 5 s -> resto igual.
--          A regra de status cancelado do `payments` (0322) continua NA regeneração, sobre `status`/`status_raw` (a projeção só
--          guarda `pagamentos` quando a regra viva o usaria: venda não cancelada + objeto/array que cita "vendor"; a regeneração
--          reaplica o predicado de cancelada — redundante, mesma saída).
--       4. `monde.sb_marca()` (interna, sem EXECUTE para ninguém) e `public.monde_sb_ciclo()` — SECURITY DEFINER, só service_role.
--          Ciclo: `pg_try_advisory_xact_lock(4017090)` (ocupado => `pulado`, loga) -> sincroniza (COMPLETA na 1ª execução do dia SP
--          ou se a projeção estiver vazia; senão incremental) -> calcula a MARCA do espelho -> regenera as DUAS sombras se a
--          1ª regeneração do dia (SP) de qualquer das duas ainda não aconteceu OU a marca difere da gravada no último ciclo que
--          regenerou; senão `sem_mudanca`. Só conta como "regenerou" se as DUAS voltaram `ok`; uma `pulado` => ciclo `pulado` e
--          a marca de referência NÃO avança (o próximo tick refaz). Ponto de extensão da promoção (M6b) marcado no corpo.
--          Sem `EXCEPTION WHEN OTHERS`: erro de regeneração reverte o ciclo inteiro (o log do ciclo também) e o pg_cron registra;
--          o alarme de "regeneração parada" (28 h) é a rede.
--       5. Índice `idx_monde_conta_atualizado_em` em `monde.conta (atualizado_em)` (o incremental não varre o heap largo).
--          ⚠ `CREATE INDEX` (sem CONCURRENTLY) toma SHARE e BLOQUEIA ESCRITA em `monde.conta` pelo tempo do build — e, como o
--          arquivo roda numa transação, até o commit. Por isso é o ÚLTIMO comando do arquivo, e a aplicação tem de ser feita
--          FORA da janela do tick de contas (ticks em :10/:25/:40/:55, ~3,8 min cada; janela segura: logo depois de :14).
--       6. Job `pg_cron` `monde-sb-ciclo` ('14 * * * *' UTC — HORÁRIO, logo depois do tick de contas das :10; nenhum cron do
--          mapa do ADR-0187 usa o minuto 14; o ciclo não chama a API nem pega o lock dela). CADÊNCIA: o desenho (briefing §12.2,
--          decisão 2) pedia cada tick (14,29,44,59) com teto de 30 s quente, e horária acima disso. Ensaio revertido de 11/12:
--          tick que regenera = 46 s quente (principal 33,5 s + Operação 13 s); `sem_mudanca` = 2 s; ciclo com completa = 87 s.
--          Logo, HORÁRIO, e a escolha (cada tick × horária × otimizar) vai ao Yan antes da 1ª chave em `api` — com todas as
--          chaves em `upload`, nenhuma tela depende da cadência. Voltar a cada tick = `cron.alter_job(schedule := ...)`. `SET statement_timeout =
--          '10min'` no comando (o default do banco é 120 s; provado na 0323 que o SET do 1º statement vale para o 2º). TETO:
--          pior caso FRIO medido = sincronização completa (~60–90 s: varredura de `monde.conta` 19 s + TOAST de `monde.venda`)
--          + regeneração principal (73–97 s) + Operação (32–48 s) = ~250 s no pior; 10 min = 2,4x esse pior caso e abaixo até de
--          15 min, se a cadência voltar a cada tick (um ciclo preso não sobrepõe o seguinte: o lock 4017090 o faz sair `pulado`).
--          Unschedule idempotente.
--       7. Os jobs `monde-sb-regenerar` e `monde-sb-regenerar-operacao` da 0323 passam a INATIVOS por `cron.alter_job(..., active :=
--          false)` — REVERSÍVEL (não unschedule). Mexe só em metadado de agenda criado pela 0323; nenhum dado de negócio.
--       8. A migration POPULA a projeção (carga completa, `statement_timeout` local de 10 min) e roda ANALYZE nas duas tabelas
--          (sem estatística o ensaio revertido mediria planos errados), para nenhuma regeneração rodar sobre projeção vazia.
--   • A MARCA DO ESPELHO (`monde.sb_marca()`, jsonb comparado com `IS DISTINCT FROM`) — o que as regenerações leem, e o sinal de
--     mudança de cada fonte (a remoção na completa não move o máximo, por isso max + count):
--       - `sb_conta` e `sb_venda`: max(`projetada_em`) + count (carimbo da PROJEÇÃO: só sobe quando a linha projetada mudou).
--         Os filhos de conta (`conta_categoria`, `conta_rateio`, `conta_item`, `conta_cartao_item`, `conta_movimento`) NÃO têm
--         carimbo, mas só são reescritos por `monde_ct_contas_detalhe_upsert`, que sempre sobe `conta.atualizado_em` (coberto).
--       - `monde.movimentacao`: HASH DO CONTEÚDO sem as colunas voláteis — `monde_ct_movimentacoes_upsert` sobe `atualizado_em`
--         em todo upsert (o tick relê os movimentos do dia ~1x/h) e faria a marca andar sem mudança (achado do revisor-db);
--         `monde.sb_nome` (max `atualizado_em` + count; só sobe quando o nome muda),
--         `monde.pessoa`: HASH de (id, nome) — `monde_pessoa_registrar` sobe o carimbo a cada registro (~3/h, mesmo sem
--         mudança) e as regenerações só leem o nome (fallback),
--         `monde.sb_venda_operacao` (max `lido_em` + count — só sobe quando muda).
--       - `monde.categoria`: HASH DO CONTEÚDO (id, descricao, natureza) — o `atualizado_em` dela sobe a cada upsert, mesmo sem
--         mudança, o que faria a marca andar sempre.
--       - `financeiro.dim_categoria`, `dim_conta_bancaria` e `centro_custo` (lidas para casar nome/id; SEM carimbo): HASH DO
--         CONTEÚDO (ids inclusos — `categoria_id`/`conta_bancaria_id` do fato vêm deles).
--       - "Hoje" (a data decide realizado × previsto e a foto diária): coberto pela regra da 1ª regeneração do dia SP.
--     Com hash de conteúdo em movimentação/pessoa/categoria/dimensões, commit atrasado não escapa da marca nessas fontes; na
--     projeção de contas, a sobreposição de 1 h da marca d'água cobre o commit atrasado de `monde.conta`.
--     CADÊNCIA REAL: `monde_ct_contas_detalhe_upsert` sobe `conta.atualizado_em` a cada detalhe relido (mesmo sem mudança), e
--     isso TEM de mover a projeção (os filhos da conta não têm carimbo). Em horário comercial quase todo tick vai regenerar;
--     o `sem_mudanca` é sobretudo fora do expediente. O teto de 30 s quente (D4) vale para o tick que regenera.
--   • ACHADO FORA DE ESCOPO (0313, `monde_ct_contas_lista_upsert`): conta que VOLTA à lista com o mesmo hash tem `excluida_em`
--     zerado SEM subir `atualizado_em` — o incremental não a vê NESSE momento. A mesma upsert a enfileira (`ant.mudou` inclui
--     `excluida_em IS NOT NULL`, 0313:713) e o detalhe relido sobe `atualizado_em`, então a janela de erro é "até o detalhe ser
--     relido" (a completa diária é a rede final).
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: só objetos NOVOS (3 tabelas, 1 índice, 3 funções) + `CREATE OR REPLACE`
--     de duas funções da sombra (mesma assinatura, mesmo retorno; a sombra é UNLOGGED, refeita inteira a cada regeneração, e nenhuma
--     tela a lê) + `cron.alter_job` nos dois jobs da própria sombra (0323). NADA escreve em `raw.*`, `financeiro.*`, `analytics.*`,
--     nas dimensões nem nas tabelas do espelho (só LÊ). A única escrita é em tabelas NOVAS (carga da projeção, log do ciclo) e nas
--     `sb_*` da sombra (como já era). Nenhum DROP/TRUNCATE/UPDATE/DELETE/ALTER ... DROP no nível de topo (os únicos ALTER são os
--     `ALTER TABLE ... ENABLE ROW LEVEL SECURITY` das tabelas novas): os que existem estão em CORPO de função (TRUNCATE da
--     regeneração — idêntico ao vivo; DELETE da completa sobre a projeção nova).
--   • RPCs DE MÁQUINA: nenhuma chama `app.exigir_acesso` (sem sessão de usuário; chamadas pelo pg_cron/rota com service_role) — a
--     proteção é o GRANT (REVOKE de PUBLIC/anon/authenticated, EXECUTE só a service_role), como `monde_sb_*` da 0319.
--     `SET search_path = ''`, nomes qualificados. "Hoje" = `(now() AT TIME ZONE 'America/Sao_Paulo')::date` explícito (o cron roda
--     como postgres, em UTC).
--   • PÓS-APLICAÇÃO: mudou `cron.job` e o catálogo ⇒ regenerar o baseline de schema (`npm run db:baseline`) e `database.ts`
--     no mesmo commit. Crescimento: `sb_regeneracao`, `sb_regeneracao_operacao` e `sb_ciclo` ganham até 24 linhas/dia cada (96 se o ciclo voltar a cada tick) (sem
--     poda; poda por DELETE é destrutiva — registrar a retenção).
--   • DOWN (manual, destrutivo — comentário `--`):
--       SELECT cron.unschedule('monde-sb-ciclo');
--       SELECT cron.alter_job(jobid, active := true) FROM cron.job
--        WHERE jobname IN ('monde-sb-regenerar', 'monde-sb-regenerar-operacao');
--       -- 1º os corpos anteriores (reaplicar o CREATE OR REPLACE + REVOKE/GRANT/COMMENT de cada um):
--       --   monde_sb_regenerar():          supabase/migrations/0319_monde_sombra_bases_financeiras.sql, "CREATE OR REPLACE
--       --                                  FUNCTION public.monde_sb_regenerar()" (única definição nas migrations = corpo vivo;
--       --                                  cópia do catálogo de 11/12 em relatorios-janus/sonda-v6-6-3/m6a-corpos/).
--       --   monde_sb_regenerar_operacao(): supabase/migrations/0323_monde_sombra_conferencia.sql, "CREATE OR REPLACE FUNCTION
--       --                                  public.monde_sb_regenerar_operacao()" (a última definição; NÃO a da 0322).
--       -- SÓ DEPOIS:
--       DROP FUNCTION public.monde_sb_ciclo();
--       DROP FUNCTION public.monde_sb_projecao_sincronizar(boolean);
--       DROP FUNCTION monde.sb_marca();
--       DROP TABLE monde.sb_ciclo, monde.sb_venda, monde.sb_conta;
--       DROP INDEX monde.idx_monde_conta_atualizado_em;
-- ---------------------------------------------------------------------------

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 1. Tabelas
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 1.1 Projeção de `monde.conta` — só o que as duas regenerações leem (nenhum JSON). Tipos idênticos aos do espelho.
CREATE TABLE IF NOT EXISTS monde.sb_conta (
  id                 uuid          PRIMARY KEY,
  numero             text,
  natureza           text          NOT NULL,
  tipo               text          NOT NULL,
  valor              numeric(16,2),
  valor_final        numeric(16,2),
  emissao            date,
  vencimento         date,
  liquidacao         date,
  cancelada          boolean       NOT NULL,
  descricao          text,
  venda_id           uuid,
  pessoa_id          uuid,
  conta_bancaria_id  uuid,
  operacao_id        uuid,
  conferido          text,
  detalhe_lido_em    timestamptz,
  excluida_em        timestamptz,
  atualizado_em      timestamptz   NOT NULL,   -- o do espelho (sobe a cada detalhe lido: cobre os filhos sem carimbo)
  projetada_em       timestamptz   NOT NULL DEFAULT now()   -- quando ESTA linha mudou na projeção (entra na marca)
);
ALTER TABLE monde.sb_conta ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_conta FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_conta IS
  'v6.6.3 (M6a): projecao estreita de monde.conta (18 colunas lidas pelas regeneracoes da sombra + atualizado_em do espelho + projetada_em), sem o JSON raw. Mantida por monde_sb_projecao_sincronizar (incremental por atualizado_em com 1 h de sobreposicao; completa 1x/dia e remove o que saiu do espelho). LOGGED: nao e refeita por TRUNCATE. SEM FK. Leitores: monde_sb_regenerar e monde_sb_regenerar_operacao.';

-- 1.2 Projeção de `monde.venda` — os FATOS que a regeneração de Operação usa, já extraídos do JSON.
CREATE TABLE IF NOT EXISTS monde.sb_venda (
  id            bigint       PRIMARY KEY,   -- o id do espelho (o DISTINCT ON da regeneração desempata por ele)
  venda_numero  text         NOT NULL,
  sale_id       uuid,
  status        text,
  status_raw    text,                       -- raw ->> 'status' (a regra de cancelada da 0322 olha os dois)
  operacao_raw  text,                       -- COALESCE(operation.id | operation (texto), operation_id): a expressão da 0322/0323
  pagamentos    jsonb,                      -- raw -> 'payments' SO se objeto/array e cita "vendor"; senao NULL
  raw_hash      text         NOT NULL,      -- o do espelho: o incremental compara por ele
  projetada_em  timestamptz  NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_venda_sale ON monde.sb_venda (sale_id, id) WHERE sale_id IS NOT NULL;
ALTER TABLE monde.sb_venda ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_venda FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_venda IS
  'v6.6.3 (M6a): projecao estreita de monde.venda: id, venda_numero, sale_id, status, status_raw, operacao_raw (expressao de operacao da 0322/0323), pagamentos (payments so quando a regra de direto_fornecedor o usaria: objeto/array que cita vendor) e raw_hash. Mantida por monde_sb_projecao_sincronizar (incremental por raw_hash diferente). LOGGED. SEM FK. Leitores: monde_sb_regenerar e monde_sb_regenerar_operacao. A regra de venda cancelada fica na regeneracao, sobre status e status_raw.';

-- 1.3 Log do ciclo (um por execução do pg_cron, inclusive `sem_mudanca` e `pulado`).
CREATE TABLE IF NOT EXISTS monde.sb_ciclo (
  id                        bigserial    PRIMARY KEY,
  iniciado_em               timestamptz  NOT NULL,
  concluido_em              timestamptz  NOT NULL,
  ms                        integer      NOT NULL,
  situacao                  text         NOT NULL,
  motivo                    text,                                  -- primeira_do_dia | marca_mudou | sem_mudanca | lock_ocupado | ...
  completa                  boolean      NOT NULL DEFAULT false,   -- a sincronizacao desta execucao foi COMPLETA
  regenerou                 boolean      NOT NULL DEFAULT false,   -- as DUAS regeneracoes voltaram ok
  marca                     jsonb,                                 -- a marca do espelho vista neste ciclo
  sincronizacao             jsonb,
  regeneracao_id            bigint,                                -- monde.sb_regeneracao.id (sem FK)
  regeneracao_operacao_id   bigint,                                -- monde.sb_regeneracao_operacao.id (sem FK)
  detalhe                   jsonb        NOT NULL DEFAULT '{}'::jsonb
  -- `situacao` (ok | sem_mudanca | pulado) é validada NO CORPO de monde_sb_ciclo, não por CHECK: ampliar CHECK é destrutivo
  -- (skill banco-e-rpc §5) e a M6b mexe neste ciclo.
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_ciclo_inicio ON monde.sb_ciclo (iniciado_em DESC);
ALTER TABLE monde.sb_ciclo ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_ciclo FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_ciclo IS
  'v6.6.3 (M6a): uma linha por execucao do job monde-sb-ciclo (horario, minuto 14): situacao ok (regenerou as duas sombras) | sem_mudanca (marca igual a do ultimo ciclo que regenerou e ja houve a 1a regeneracao do dia SP) | pulado (lock ocupado, tabela em uso ou projecao vazia). marca = monde.sb_marca() no momento; regenerou = as duas regeneracoes ok (so esse ciclo avanca a marca de referencia). Crescimento 24 linhas/dia (96 se voltar a cada tick), sem poda.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 2. Sincronização da projeção
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.monde_sb_projecao_sincronizar(p_completa boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_t0      timestamptz := clock_timestamp();
  v_tp      timestamptz;
  v_corte   timestamptz;
  v_c_ins   integer := 0;
  v_c_upd   integer := 0;
  v_c_del   integer := 0;
  v_v_ins   integer := 0;
  v_v_upd   integer := 0;
  v_v_del   integer := 0;
  v_ms_c    integer;
  v_ms_v    integer;
BEGIN
  -- Mesmo lock das regenerações (reentrante na mesma sessão: regeneração/ciclo que já o seguram passam). Chamada avulsa com o
  -- lock ocupado (regeneração ou leitor da sombra em curso) não espera: `pulado`.
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado');
  END IF;
  p_completa := COALESCE(p_completa, false);

  -- ── Contas ────────────────────────────────────────────────────────────────────────────────────────
  v_tp := clock_timestamp();
  IF p_completa THEN
    v_corte := '-infinity'::timestamptz;   -- um só predicado simples (sem `OR` com parâmetro): o plano do incremental usa o índice
  ELSE
    -- Marca d'água = maior atualizado_em JÁ projetado − 1 h. Projeção vazia => NULL => nada é lido (fail-closed; sem
    -- COALESCE para '-infinity': o incremental NÃO vira carga completa por acidente — quem decide a completa é o ciclo).
    SELECT max(s.atualizado_em) - interval '1 hour' INTO v_corte FROM monde.sb_conta s;
  END IF;

  WITH up AS (
    INSERT INTO monde.sb_conta AS s (
      id, numero, natureza, tipo, valor, valor_final, emissao, vencimento, liquidacao, cancelada, descricao,
      venda_id, pessoa_id, conta_bancaria_id, operacao_id, conferido, detalhe_lido_em, excluida_em, atualizado_em, projetada_em
    )
    SELECT c.id, c.numero, c.natureza, c.tipo, c.valor, c.valor_final, c.emissao, c.vencimento, c.liquidacao, c.cancelada, c.descricao,
           c.venda_id, c.pessoa_id, c.conta_bancaria_id, c.operacao_id, c.conferido, c.detalhe_lido_em, c.excluida_em, c.atualizado_em,
           clock_timestamp()   -- NÃO now(): dentro do ciclo, a 2ª sincronização (mesma transação) tem de produzir carimbo MAIOR que o da 1ª
      FROM monde.conta c
     WHERE c.atualizado_em >= v_corte
    ON CONFLICT (id) DO UPDATE SET
      numero = EXCLUDED.numero, natureza = EXCLUDED.natureza, tipo = EXCLUDED.tipo, valor = EXCLUDED.valor,
      valor_final = EXCLUDED.valor_final, emissao = EXCLUDED.emissao, vencimento = EXCLUDED.vencimento,
      liquidacao = EXCLUDED.liquidacao, cancelada = EXCLUDED.cancelada, descricao = EXCLUDED.descricao,
      venda_id = EXCLUDED.venda_id, pessoa_id = EXCLUDED.pessoa_id, conta_bancaria_id = EXCLUDED.conta_bancaria_id,
      operacao_id = EXCLUDED.operacao_id, conferido = EXCLUDED.conferido, detalhe_lido_em = EXCLUDED.detalhe_lido_em,
      excluida_em = EXCLUDED.excluida_em, atualizado_em = EXCLUDED.atualizado_em, projetada_em = EXCLUDED.projetada_em
    WHERE (s.numero, s.natureza, s.tipo, s.valor, s.valor_final, s.emissao, s.vencimento, s.liquidacao, s.cancelada, s.descricao,
           s.venda_id, s.pessoa_id, s.conta_bancaria_id, s.operacao_id, s.conferido, s.detalhe_lido_em, s.excluida_em, s.atualizado_em)
      IS DISTINCT FROM
          (EXCLUDED.numero, EXCLUDED.natureza, EXCLUDED.tipo, EXCLUDED.valor, EXCLUDED.valor_final, EXCLUDED.emissao,
           EXCLUDED.vencimento, EXCLUDED.liquidacao, EXCLUDED.cancelada, EXCLUDED.descricao, EXCLUDED.venda_id,
           EXCLUDED.pessoa_id, EXCLUDED.conta_bancaria_id, EXCLUDED.operacao_id, EXCLUDED.conferido,
           EXCLUDED.detalhe_lido_em, EXCLUDED.excluida_em, EXCLUDED.atualizado_em)
    RETURNING (xmax = 0) AS inserida
  )
  SELECT count(*) FILTER (WHERE up.inserida), count(*) FILTER (WHERE NOT up.inserida)
    INTO v_c_ins, v_c_upd
    FROM up;

  IF p_completa THEN
    -- Só a completa remove: id que saiu do espelho (o espelho não tem DELETE físico nos escritores, mas a rede cobre).
    DELETE FROM monde.sb_conta s
     WHERE NOT EXISTS (SELECT 1 FROM monde.conta c WHERE c.id = s.id);
    GET DIAGNOSTICS v_c_del = ROW_COUNT;
  END IF;
  v_ms_c := (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer;

  -- ── Vendas ────────────────────────────────────────────────────────────────────────────────────────
  v_tp := clock_timestamp();
  -- 1º filtra por raw_hash diferente SEM tocar o JSON (heap principal, o raw fica no TOAST); só as linhas que mudaram têm o
  -- JSON lido e os fatos extraídos. A completa relê tudo (1x/dia).
  WITH mudou AS MATERIALIZED (
    SELECT v.id
      FROM monde.venda v
      LEFT JOIN monde.sb_venda s ON s.id = v.id
     WHERE p_completa OR s.id IS NULL OR s.raw_hash IS DISTINCT FROM v.raw_hash
  ), up AS (
    INSERT INTO monde.sb_venda AS s (id, venda_numero, sale_id, status, status_raw, operacao_raw, pagamentos, raw_hash, projetada_em)
    SELECT v.id, v.venda_numero, v.sale_id, v.status, v.raw ->> 'status',
           -- a expressão de operação da 0322/0323, textual
           COALESCE(CASE jsonb_typeof(v.raw -> 'operation')
                      WHEN 'object' THEN v.raw -> 'operation' ->> 'id'
                      WHEN 'string' THEN v.raw ->> 'operation' END,
                    v.raw ->> 'operation_id'),
           -- payments só quando a regra viva (0322) o usaria: venda NÃO cancelada (status e raw.status), payments objeto/array que
           -- cita "vendor". A regeneração reaplica o predicado de cancelada sobre status/status_raw (redundante, mesma saída).
           CASE WHEN v.status IS DISTINCT FROM 'canceled'
                 AND COALESCE(v.raw ->> 'status', '') <> 'canceled'
                 AND jsonb_typeof(v.raw -> 'payments') IN ('object', 'array')
                 AND (v.raw -> 'payments')::text LIKE '%"vendor"%'
                THEN v.raw -> 'payments' END,
           v.raw_hash, clock_timestamp()   -- NÃO now() (ver contas)
      FROM monde.venda v
      JOIN mudou m ON m.id = v.id
    ON CONFLICT (id) DO UPDATE SET
      venda_numero = EXCLUDED.venda_numero, sale_id = EXCLUDED.sale_id, status = EXCLUDED.status,
      status_raw = EXCLUDED.status_raw, operacao_raw = EXCLUDED.operacao_raw, pagamentos = EXCLUDED.pagamentos,
      raw_hash = EXCLUDED.raw_hash, projetada_em = EXCLUDED.projetada_em
    WHERE (s.venda_numero, s.sale_id, s.status, s.status_raw, s.operacao_raw, s.pagamentos, s.raw_hash)
      IS DISTINCT FROM
          (EXCLUDED.venda_numero, EXCLUDED.sale_id, EXCLUDED.status, EXCLUDED.status_raw, EXCLUDED.operacao_raw,
           EXCLUDED.pagamentos, EXCLUDED.raw_hash)
    RETURNING (xmax = 0) AS inserida
  )
  SELECT count(*) FILTER (WHERE up.inserida), count(*) FILTER (WHERE NOT up.inserida)
    INTO v_v_ins, v_v_upd
    FROM up;

  IF p_completa THEN
    DELETE FROM monde.sb_venda s
     WHERE NOT EXISTS (SELECT 1 FROM monde.venda v WHERE v.id = s.id);
    GET DIAGNOSTICS v_v_del = ROW_COUNT;
  END IF;
  v_ms_v := (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer;

  RETURN jsonb_build_object(
    'situacao', 'ok',
    'completa', p_completa,
    'conta', jsonb_build_object('inseridas', v_c_ins, 'atualizadas', v_c_upd, 'removidas', v_c_del, 'ms', v_ms_c),
    'venda', jsonb_build_object('inseridas', v_v_ins, 'atualizadas', v_v_upd, 'removidas', v_v_del, 'ms', v_ms_v),
    'ms', (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer
  );
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_projecao_sincronizar(boolean) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_projecao_sincronizar(boolean) TO service_role;
COMMENT ON FUNCTION public.monde_sb_projecao_sincronizar(boolean) IS
  'v6.6.3 (M6a): mantem monde.sb_conta e monde.sb_venda a partir do espelho. Incremental (padrao): contas com atualizado_em >= (maior projetado - 1 h) e vendas com raw_hash diferente; so grava linha que mudou. Completa: tudo + remove da projecao o id que saiu do espelho. Projecao vazia + incremental nao le nada (fail-closed). Lock 4017090 (reentrante na sessao; ocupado => {situacao: pulado}). Devolve {situacao, completa, conta:{inseridas, atualizadas, removidas, ms}, venda:{...}, ms}. SEM exigir_acesso no corpo POR DESENHO: cron/rota de ingestao (service_role).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 3. Regeneração principal — corpo VIVO (catálogo de 11/12), lendo a projeção
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.monde_sb_regenerar()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_t0       timestamptz := clock_timestamp();
  v_inicio   constant date := DATE '2024-01-01';   -- início do histórico
  v_corte    constant date := DATE '2028-12-31';   -- pos_corte (regenerar_fluxo_caixa §3.4)
  v_hoje     date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_fim_ano  date;
  v_n        integer;
  v_foto     boolean := false;
  v_cont     jsonb;
  v_av       jsonb;
  v_ms       integer;
  v_prov     integer;
  v_sem_cat  jsonb;
  v_sem_cb   jsonb;
  v_cb_s_nome integer;
  v_s_conta  integer;
  v_pes_sem  integer;
  v_cen_sem  integer;
  v_cen_des  integer;
  v_cr_sem   integer;
  v_tp       timestamptz;                -- início do passo corrente
  v_passos   jsonb := '{}'::jsonb;       -- ms por passo (sb_regeneracao.passos)
  v_lt       text;                        -- lock_timeout do chamador (restaurado depois do TRUNCATE)
  v_cat_fora integer;
  v_ab_sem_valor integer;
  v_ab_sem_det integer;
  v_cr_sem_det integer;
BEGIN
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado');
  END IF;
  v_fim_ano := make_date(EXTRACT(year FROM v_hoje)::integer, 12, 31);
  v_tp := clock_timestamp();

  -- 0324: sincroniza a projeção (incremental) e recusa se ela estiver vazia — ANTES do TRUNCATE (nada a desfazer).
  PERFORM public.monde_sb_projecao_sincronizar(false);
  v_passos := v_passos || jsonb_build_object('sincronizacao', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  IF NOT EXISTS (SELECT 1 FROM monde.sb_conta) OR NOT EXISTS (SELECT 1 FROM monde.sb_venda) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'projecao_vazia');
  END IF;
  v_tp := clock_timestamp();

  -- TRUNCATE pede ACCESS EXCLUSIVE: com teto de espera (5 s), para não enfileirar atrás de um leitor longo (ex.: o dump do
  -- backup-gate) nem bloquear quem chegar depois. Tabela em uso ⇒ 'pulado' (é o 1º comando: nada a desfazer).
  v_lt := current_setting('lock_timeout');
  PERFORM set_config('lock_timeout', '5s', true);
  BEGIN
    TRUNCATE monde.sb_movimentacao, monde.sb_aberto, monde.sb_contas_receber,
             monde.sb_centro_custo_rateio, monde.sb_fato_fluxo RESTART IDENTITY;
  EXCEPTION WHEN lock_not_available THEN
    PERFORM set_config('lock_timeout', v_lt, true);
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'tabela_em_uso');
  END;
  PERFORM set_config('lock_timeout', v_lt, true);

  v_passos := v_passos || jsonb_build_object('truncate', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── A. Movimentação: a regra da 0318 × categorias da conta da linha ──────────────────────────────
  INSERT INTO monde.sb_movimentacao (
    numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao, pessoa, descricao, descricao_categoria,
    valor, categoria, grupo_categoria, conta,
    conta_id, movimento_id, ramo, conta_bancaria_fonte, provisoria, conta_bancaria_id, pessoa_id, categoria_id
  )
  WITH mv AS MATERIALIZED (
    -- Fora: contrapartida (transferência) e movimento de conta de cartão (é movement.id de algum item de fatura).
    SELECT m.id, m.data, m.valor, m.conta_bancaria_id
      FROM monde.movimentacao m
     WHERE m.excluida_em IS NULL AND m.data >= v_inicio AND m.contrapartida_id IS NULL
       AND NOT EXISTS (SELECT 1 FROM monde.conta_cartao_item ci WHERE ci.movimento_id = m.id)
  ), lig AS MATERIALIZED (
    SELECT mv.id AS movimento_id, mv.data, mv.valor, mv.conta_bancaria_id AS cb_mov,
           c.id AS conta_id, c.numero, c.tipo, c.conta_bancaria_id AS cb_conta
      FROM mv
      JOIN monde.conta_movimento cm ON cm.movimento_id = mv.id
      JOIN monde.sb_conta c ON c.id = cm.conta_id
  ), nmov AS MATERIALIZED (
    SELECT cm.conta_id, count(*) AS n
      FROM monde.conta_movimento cm
     WHERE cm.conta_id IN (SELECT l.conta_id FROM lig l WHERE l.tipo = 'credit_card_invoice')
     GROUP BY cm.conta_id
  ), f_multi AS MATERIALIZED (
    SELECT DISTINCT l.conta_id
      FROM lig l JOIN nmov n ON n.conta_id = l.conta_id
     WHERE l.tipo = 'credit_card_invoice' AND n.n > 1
  ), bruto AS (
    -- conta normal: (numero da conta, data do movimento, valor do movimento); banco = o do MOVIMENTO, senão o da conta (provisória)
    SELECT 'normal'::text AS ramo, l.numero, l.data, l.valor, l.conta_id, l.movimento_id,
           COALESCE(l.cb_mov, l.cb_conta) AS cb_id,
           CASE WHEN l.cb_mov IS NOT NULL THEN 'movimento'
                WHEN l.cb_conta IS NOT NULL THEN 'conta' ELSE 'nenhuma' END AS cb_fonte
      FROM lig l
     WHERE l.tipo <> 'credit_card_invoice'
    UNION ALL
    -- 0318: fatura de >1 movimento LIQUIDADA: compras na data de LIQUIDAÇÃO da fatura (uma vez por fatura, valor do item).
    -- Banco = o do movimento do ITEM de cartão; senão o da compra se for conta de cartão (provisória); senão nenhum (provisória).
    SELECT 'fatura_multi_liquidada', COALESCE(cp.numero, f.numero), f.liquidacao, ci.valor, COALESCE(cp.id, f.id), ci.movimento_id,
           COALESCE(im.conta_bancaria_id, CASE WHEN ncp.id IS NOT NULL THEN cp.conta_bancaria_id END),
           CASE WHEN im.conta_bancaria_id IS NOT NULL THEN 'item_cartao'
                WHEN ncp.id IS NOT NULL THEN 'compra' ELSE 'nenhuma' END
      FROM f_multi x
      JOIN monde.sb_conta f ON f.id = x.conta_id
      JOIN monde.conta_cartao_item ci ON ci.fatura_id = f.id
      LEFT JOIN monde.sb_conta cp ON cp.id = ci.conta_id
      LEFT JOIN monde.movimentacao im ON im.id = ci.movimento_id
      LEFT JOIN monde.sb_nome ncp ON ncp.tipo = 'conta_bancaria' AND ncp.id = cp.conta_bancaria_id
                                 AND ncp.extra ->> 'tipo' = 'card_account'
     WHERE f.liquidacao >= v_inicio
       AND cp.tipo IS DISTINCT FROM 'credit_card_invoice'   -- saldo transportado de outra fatura não é linha do arquivo
    UNION ALL
    -- 0318: fatura de >1 movimento SEM liquidação (aberta): (numero da fatura, data, valor do movimento). Banco = o do
    -- movimento, senão o da fatura (provisória).
    SELECT 'fatura_multi_aberta', l.numero, l.data, l.valor, l.conta_id, l.movimento_id,
           COALESCE(l.cb_mov, l.cb_conta),
           CASE WHEN l.cb_mov IS NOT NULL THEN 'movimento'
                WHEN l.cb_conta IS NOT NULL THEN 'conta' ELSE 'nenhuma' END
      FROM lig l
      JOIN nmov n ON n.conta_id = l.conta_id
      JOIN monde.sb_conta f ON f.id = l.conta_id
     WHERE l.tipo = 'credit_card_invoice' AND n.n > 1 AND f.liquidacao IS NULL
    UNION ALL
    -- fatura de UM movimento: compras na data do movimento (valor do item); banco como na fatura multi liquidada.
    SELECT 'fatura_1', COALESCE(cp.numero, l.numero), l.data, ci.valor, COALESCE(cp.id, l.conta_id), ci.movimento_id,
           COALESCE(im.conta_bancaria_id, CASE WHEN ncp.id IS NOT NULL THEN cp.conta_bancaria_id END),
           CASE WHEN im.conta_bancaria_id IS NOT NULL THEN 'item_cartao'
                WHEN ncp.id IS NOT NULL THEN 'compra' ELSE 'nenhuma' END
      FROM lig l
      JOIN nmov n ON n.conta_id = l.conta_id AND n.n = 1
      JOIN monde.conta_cartao_item ci ON ci.fatura_id = l.conta_id
      LEFT JOIN monde.sb_conta cp ON cp.id = ci.conta_id
      LEFT JOIN monde.movimentacao im ON im.id = ci.movimento_id
      LEFT JOIN monde.sb_nome ncp ON ncp.tipo = 'conta_bancaria' AND ncp.id = cp.conta_bancaria_id
                                 AND ncp.extra ->> 'tipo' = 'card_account'
     WHERE l.tipo = 'credit_card_invoice'
       AND cp.tipo IS DISTINCT FROM 'credit_card_invoice'
  ), linhas AS MATERIALIZED (
    SELECT row_number() OVER () AS lid, b.*
      FROM bruto b
     WHERE b.numero IS NOT NULL AND btrim(b.numero) <> ''
  ), cat AS MATERIALIZED (
    -- categoria da conta, com sinal: receita +, demais −
    SELECT cc.conta_id, cc.posicao, cc.categoria_id, k.descricao AS nome,
           cc.valor * CASE k.natureza WHEN 'revenue' THEN 1 ELSE -1 END AS v
      FROM monde.conta_categoria cc
      LEFT JOIN monde.categoria k ON k.id = cc.categoria_id   -- categoria fora do espelho: fica (nome NULL, sinal −) e é contada
     WHERE cc.conta_id IN (SELECT conta_id FROM linhas)
  ), tot AS MATERIALIZED (
    SELECT conta_id, sum(v) AS t FROM cat GROUP BY conta_id
  ), rep AS (
    -- Repartição: proporcional ao valor da categoria com sinal sobre o total da conta; soma zero ⇒ cada categoria inteira;
    -- sem categoria ⇒ uma linha com categoria NULL e o valor inteiro. rn_desc = 1 é a ÚLTIMA categoria por posicao.
    SELECT x.lid, x.ramo, x.numero, x.data, x.valor AS valor_linha, x.conta_id, x.movimento_id, x.cb_id, x.cb_fonte,
           k.categoria_id, k.nome AS categoria, t.t,
           CASE WHEN k.conta_id IS NULL THEN x.valor
                WHEN t.t = 0 THEN k.v
                ELSE round(k.v * x.valor / t.t, 2) END AS v1,
           row_number() OVER (PARTITION BY x.lid ORDER BY k.posicao DESC NULLS LAST) AS rn_desc
      FROM linhas x
      LEFT JOIN cat k ON k.conta_id = x.conta_id
      LEFT JOIN tot t ON t.conta_id = x.conta_id
  ), fin AS (
    -- Resto de centavos na última categoria: Σ das linhas repartidas = valor da linha (só no ramo proporcional).
    SELECT r.*,
           CASE WHEN r.t IS NOT NULL AND r.t <> 0 AND r.rn_desc = 1
                THEN r.valor_linha - (sum(r.v1) OVER (PARTITION BY r.lid) - r.v1)
                ELSE r.v1 END AS valor
      FROM rep r
  ), vend AS MATERIALIZED (
    SELECT DISTINCT ON (v.sale_id) v.sale_id, v.venda_numero
      FROM monde.sb_venda v
     WHERE v.sale_id IS NOT NULL
     ORDER BY v.sale_id, v.id
  )
  SELECT btrim(f.numero),
         CASE WHEN vd.venda_numero ~ '^[0-9]{1,18}$' THEN vd.venda_numero::bigint END,
         k.emissao, k.vencimento, k.liquidacao, f.data,
         COALESCE(pn.nome, mp.nome), k.descricao, NULL::text,
         f.valor, f.categoria, COALESCE(dc.grupo_categoria, gn.nome), cbn.nome,
         f.conta_id, f.movimento_id, f.ramo, f.cb_fonte,
         (f.cb_fonte NOT IN ('movimento', 'item_cartao')),
         f.cb_id, k.pessoa_id, f.categoria_id
    FROM fin f
    JOIN monde.sb_conta k ON k.id = f.conta_id
    LEFT JOIN vend vd ON vd.sale_id = k.venda_id
    LEFT JOIN monde.sb_nome pn ON pn.tipo = 'pessoa' AND pn.id = k.pessoa_id
    LEFT JOIN monde.pessoa mp ON mp.id = k.pessoa_id
    LEFT JOIN financeiro.dim_categoria dc ON dc.categoria = f.categoria
    LEFT JOIN monde.sb_nome gn ON gn.tipo = 'grupo_categoria' AND gn.id = f.categoria_id
    LEFT JOIN monde.sb_nome cbn ON cbn.tipo = 'conta_bancaria' AND cbn.id = f.cb_id;

  v_passos := v_passos || jsonb_build_object('A_movimentacao', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── B. Em aberto ─────────────────────────────────────────────────────────────────────────────────
  INSERT INTO monde.sb_aberto (
    numero, venda_no, emissao, vencimento, liquidacao, pessoa, descricao, descricao_categoria,
    valor, categoria, grupo_categoria, conta, conta_id, conta_bancaria_id, pessoa_id, categoria_id
  )
  WITH ab AS MATERIALIZED (
    SELECT c.id, btrim(c.numero) AS numero, c.natureza, c.valor_final, c.emissao, c.vencimento, c.descricao,
           c.venda_id, c.pessoa_id, c.conta_bancaria_id
      FROM monde.sb_conta c
     WHERE c.excluida_em IS NULL AND NOT c.cancelada AND c.liquidacao IS NULL
       AND c.tipo <> 'credit_card_invoice' AND c.numero IS NOT NULL AND btrim(c.numero) <> ''
  ), ln AS (
    SELECT ab.id AS conta_id, cc.categoria_id, k.descricao AS categoria,
           CASE k.natureza WHEN 'revenue' THEN cc.valor ELSE -cc.valor END AS valor
      FROM ab
      JOIN monde.conta_categoria cc ON cc.conta_id = ab.id
      LEFT JOIN monde.categoria k ON k.id = cc.categoria_id   -- categoria fora do espelho: fica (nome NULL, sinal −) e é contada
    UNION ALL
    SELECT ab.id, NULL::uuid, NULL::text,
           CASE ab.natureza WHEN 'credit' THEN ab.valor_final ELSE -ab.valor_final END
      FROM ab
     WHERE NOT EXISTS (SELECT 1 FROM monde.conta_categoria k WHERE k.conta_id = ab.id)
       AND (ab.valor_final IS NULL OR ab.valor_final <> 0)   -- NULL fica visível (valor NULL) e é contado; o fato o ignora
  ), vend AS MATERIALIZED (
    SELECT DISTINCT ON (v.sale_id) v.sale_id, v.venda_numero
      FROM monde.sb_venda v
     WHERE v.sale_id IS NOT NULL
     ORDER BY v.sale_id, v.id
  )
  SELECT ab.numero,
         CASE WHEN vd.venda_numero ~ '^[0-9]{1,18}$' THEN vd.venda_numero::bigint END,
         ab.emissao, ab.vencimento, NULL::date,
         COALESCE(pn.nome, mp.nome), ab.descricao, NULL::text,
         ln.valor, ln.categoria, COALESCE(dc.grupo_categoria, gn.nome), cbn.nome,
         ab.id, ab.conta_bancaria_id, ab.pessoa_id, ln.categoria_id
    FROM ln
    JOIN ab ON ab.id = ln.conta_id
    LEFT JOIN vend vd ON vd.sale_id = ab.venda_id
    LEFT JOIN monde.sb_nome pn ON pn.tipo = 'pessoa' AND pn.id = ab.pessoa_id
    LEFT JOIN monde.pessoa mp ON mp.id = ab.pessoa_id
    LEFT JOIN financeiro.dim_categoria dc ON dc.categoria = ln.categoria
    LEFT JOIN monde.sb_nome gn ON gn.tipo = 'grupo_categoria' AND gn.id = ln.categoria_id
    LEFT JOIN monde.sb_nome cbn ON cbn.tipo = 'conta_bancaria' AND cbn.id = ab.conta_bancaria_id;

  v_passos := v_passos || jsonb_build_object('B_aberto', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── C. Contas a receber ──────────────────────────────────────────────────────────────────────────
  INSERT INTO monde.sb_contas_receber (
    numero, emissao, pessoa, descricao, vencimento, liquidacao, valor_final, conferido, operacao_propria, conta_id, pessoa_id
  )
  SELECT btrim(c.numero), c.emissao, COALESCE(pn.nome, mp.nome), c.descricao, c.vencimento, c.liquidacao,
         c.valor_final, c.conferido, onm.nome, c.id, c.pessoa_id
    FROM monde.sb_conta c
    LEFT JOIN monde.sb_nome pn  ON pn.tipo = 'pessoa' AND pn.id = c.pessoa_id
    LEFT JOIN monde.pessoa mp   ON mp.id = c.pessoa_id
    LEFT JOIN monde.sb_nome onm ON onm.tipo = 'operacao' AND onm.id = c.operacao_id
   WHERE c.natureza = 'credit' AND NOT c.cancelada AND c.excluida_em IS NULL
     AND c.numero IS NOT NULL AND btrim(c.numero) <> ''
     AND c.vencimento BETWEEN v_inicio AND v_fim_ano;

  v_passos := v_passos || jsonb_build_object('C_contas_receber', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── D. Rateio por centro de custo (regras do bloco Rateio de promover_carga_centro_custo) ─────────
  INSERT INTO monde.sb_centro_custo_rateio (numero, centro, peso)
  WITH pesos_conta AS MATERIALIZED (
    -- as contas por trás de cada número da sombra e o |valor| das linhas de cada uma
    SELECT m.numero, m.conta_id, sum(abs(m.valor)) AS w
      FROM monde.sb_movimentacao m
     WHERE m.numero IS NOT NULL AND m.conta_id IS NOT NULL
     GROUP BY m.numero, m.conta_id
  ), pw AS MATERIALIZED (
    -- número com |valor| total zero: contas com peso igual
    SELECT p.numero, p.conta_id,
           CASE WHEN sum(p.w) OVER (PARTITION BY p.numero) = 0 THEN 1::numeric ELSE p.w END AS w
      FROM pesos_conta p
  ), rt AS MATERIALIZED (
    -- por conta e centro (nome do centro por btrim contra centro_custo.nome_monde; ausente/desconhecido ⇒ sem_centro)
    -- Cada linha de conta_rateio é uma alocação DISTINTA (na promoção do upload o max() só deduplicava o mesmo % repetido
    -- por movimentação): alvos que caem no mesmo centro (mesmo nome_monde, ou nomes desconhecidos ⇒ sem_centro) SOMAM.
    SELECT cr.conta_id, COALESCE(cc.id, 'sem_centro') AS centro,
           sum(cr.percentual) AS pct, bool_or(COALESCE(cr.valor, 0) <> 0) AS tem_valor
      FROM monde.conta_rateio cr
      LEFT JOIN monde.sb_nome n ON n.tipo = 'centro_custo' AND n.id = cr.alvo_id
      LEFT JOIN financeiro.centro_custo cc ON cc.nome_monde = btrim(n.nome)
     WHERE cr.tipo = 'centro_custo'
       AND cr.conta_id IN (SELECT conta_id FROM pesos_conta)
     GROUP BY cr.conta_id, COALESCE(cc.id, 'sem_centro')
  ), rt2 AS (
    -- tem_outro = a conta tem algum centro diferente de sem_centro (janela, sem subconsulta por linha)
    SELECT r.*, bool_or(r.centro <> 'sem_centro') OVER (PARTITION BY r.conta_id) AS tem_outro
      FROM rt r
  ), part AS (
    -- Sem centro sem valor numa conta que tem outro centro = sobra de arredondamento: sai.
    SELECT r.conta_id, r.centro, r.pct, r.tem_valor
      FROM rt2 r
     WHERE NOT (r.centro = 'sem_centro' AND NOT r.tem_valor AND r.tem_outro)
  ), norm AS (
    -- Σ % = 0 ⇒ partes iguais. O peso é do %, nunca do valor do centro.
    SELECT conta_id, centro,
           CASE WHEN sum(COALESCE(pct, 0)) OVER w > 0
                THEN COALESCE(pct, 0) / sum(COALESCE(pct, 0)) OVER w
                ELSE 1::numeric / count(*) OVER w
           END AS peso
      FROM part
    WINDOW w AS (PARTITION BY conta_id)
  ), todos AS (
    SELECT conta_id, centro, peso FROM norm
    UNION ALL
    -- conta SEM rateio ⇒ sem_centro com peso 1
    SELECT DISTINCT p.conta_id, 'sem_centro'::text, 1::numeric
      FROM pesos_conta p
     WHERE NOT EXISTS (SELECT 1 FROM norm n WHERE n.conta_id = p.conta_id)
  ), tw AS (
    SELECT numero, sum(w) AS s FROM pw GROUP BY numero
  ), bruto AS (
    -- combinação entre contas do mesmo número: média dos pesos ponderada pelo |valor| das linhas
    SELECT p.numero, t.centro, sum(p.w * t.peso) / w.s AS peso
      FROM pw p
      JOIN todos t ON t.conta_id = p.conta_id
      JOIN tw w ON w.numero = p.numero
     GROUP BY p.numero, t.centro, w.s
  ), ordenados AS (
    SELECT b.numero, b.centro, b.peso,
           row_number() OVER (PARTITION BY b.numero ORDER BY d.ordem DESC, b.centro DESC) AS rn_desc,
           sum(b.peso) OVER (PARTITION BY b.numero) AS soma
      FROM bruto b
      JOIN financeiro.centro_custo d ON d.id = b.centro
     WHERE b.peso > 0
  )
  -- O último centro (pela ordem) fica com o resto: Σ pesos = 1 EXATO por número.
  SELECT numero, centro, CASE WHEN rn_desc = 1 THEN 1 - (soma - peso) ELSE peso END
    FROM ordenados;

  v_passos := v_passos || jsonb_build_object('D_rateio', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── E. Fato-sombra (as regras de regenerar_fluxo_caixa; dimensões só LIDAS) ───────────────────────
  -- E1. Realizado: movimentação com data_movimentacao <= hoje.
  INSERT INTO monde.sb_fato_fluxo (
    origem, origem_id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao,
    pessoa, descricao, valor, categoria_id, conta_bancaria_id, tipo, data_competencia, pos_corte
  )
  SELECT 'movimentacao', r.id, r.numero, r.venda_no, r.emissao, r.vencimento, r.liquidacao, r.data_movimentacao,
         r.pessoa, r.descricao, r.valor, dc.id, dcb.id,
         'realizado', r.data_movimentacao, (r.data_movimentacao > v_corte)
    FROM monde.sb_movimentacao r
    LEFT JOIN financeiro.dim_categoria      dc  ON dc.categoria = r.categoria
    LEFT JOIN financeiro.dim_conta_bancaria dcb ON dcb.conta    = r.conta
   WHERE r.data_movimentacao IS NOT NULL AND r.data_movimentacao <= v_hoje AND r.valor IS NOT NULL;

  -- E2. Previsto (a): movimentação futura — vencimento = data da movimentação.
  INSERT INTO monde.sb_fato_fluxo (
    origem, origem_id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao,
    pessoa, descricao, valor, categoria_id, conta_bancaria_id, tipo, data_competencia, pos_corte
  )
  SELECT 'movimentacao', r.id, r.numero, r.venda_no, r.emissao, r.data_movimentacao, r.liquidacao, r.data_movimentacao,
         r.pessoa, r.descricao, r.valor, dc.id, dcb.id,
         'previsto', r.data_movimentacao, (r.data_movimentacao > v_corte)
    FROM monde.sb_movimentacao r
    LEFT JOIN financeiro.dim_categoria      dc  ON dc.categoria = r.categoria
    LEFT JOIN financeiro.dim_conta_bancaria dcb ON dcb.conta    = r.conta
   WHERE r.data_movimentacao IS NOT NULL AND r.data_movimentacao > v_hoje AND r.valor IS NOT NULL;

  -- E3. Previsto (b): títulos em aberto, por vencimento.
  INSERT INTO monde.sb_fato_fluxo (
    origem, origem_id, numero, venda_no, emissao, vencimento, liquidacao, data_movimentacao,
    pessoa, descricao, valor, categoria_id, conta_bancaria_id, tipo, data_competencia, pos_corte
  )
  SELECT 'em_aberto', r.id, r.numero, r.venda_no, r.emissao, r.vencimento, r.liquidacao, NULL,
         r.pessoa, r.descricao, r.valor, dc.id, dcb.id,
         'previsto', r.vencimento, (r.vencimento > v_corte)
    FROM monde.sb_aberto r
    LEFT JOIN financeiro.dim_categoria      dc  ON dc.categoria = r.categoria
    LEFT JOIN financeiro.dim_conta_bancaria dcb ON dcb.conta    = r.conta
   WHERE r.vencimento IS NOT NULL AND r.valor IS NOT NULL;

  v_passos := v_passos || jsonb_build_object('E_fato', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── F. Foto diária de Contas a receber (D5): no máximo uma por dia SP; só com a sombra povoada ─────
  -- títulos cuja conta ainda não teve o detalhe lido (índice parcial idx_monde_conta_sem_detalhe: conjunto pequeno)
  SELECT count(*) INTO v_cr_sem_det
    FROM monde.sb_contas_receber r
   WHERE r.conta_id IN (SELECT c.id FROM monde.sb_conta c WHERE c.detalhe_lido_em IS NULL AND c.excluida_em IS NULL);

  INSERT INTO monde.sb_cr_foto_dia (
    data_posicao, titulos, em_aberto, a_vencer_n, a_vencer_valor, inadimplente_n, inadimplente_valor, vencido_n, vencido_valor,
    sem_detalhe
  )
  SELECT v_hoje,
         count(*),
         count(*) FILTER (WHERE r.liquidacao IS NULL),
         count(*) FILTER (WHERE r.liquidacao IS NULL AND r.vencimento > v_hoje),
         COALESCE(sum(r.valor_final) FILTER (WHERE r.liquidacao IS NULL AND r.vencimento > v_hoje), 0),
         count(*) FILTER (WHERE r.liquidacao IS NULL AND r.conferido = 'Inadimplente'),
         COALESCE(sum(r.valor_final) FILTER (WHERE r.liquidacao IS NULL AND r.conferido = 'Inadimplente'), 0),
         count(*) FILTER (WHERE r.liquidacao IS NULL AND r.vencimento < v_hoje),
         COALESCE(sum(r.valor_final) FILTER (WHERE r.liquidacao IS NULL AND r.vencimento < v_hoje), 0),
         v_cr_sem_det
    FROM monde.sb_contas_receber r
  HAVING count(*) > 0
  ON CONFLICT (data_posicao) DO UPDATE
     SET gravado_em = now(), titulos = EXCLUDED.titulos, em_aberto = EXCLUDED.em_aberto,
         a_vencer_n = EXCLUDED.a_vencer_n, a_vencer_valor = EXCLUDED.a_vencer_valor,
         inadimplente_n = EXCLUDED.inadimplente_n, inadimplente_valor = EXCLUDED.inadimplente_valor,
         vencido_n = EXCLUDED.vencido_n, vencido_valor = EXCLUDED.vencido_valor, sem_detalhe = EXCLUDED.sem_detalhe
   WHERE monde.sb_cr_foto_dia.sem_detalhe > 0;   -- só refaz a foto do dia que nasceu provisória
  GET DIAGNOSTICS v_n = ROW_COUNT;
  IF v_n = 1 THEN
    -- Linhas: em aberto ∪ marcados Inadimplente (inclusive liquidados), como na foto da promoção. Refeita ⇒ troca o detalhe do dia.
    DELETE FROM monde.sb_cr_foto WHERE data_posicao = v_hoje;
    INSERT INTO monde.sb_cr_foto (data_posicao, numero, vencimento, liquidacao, valor_final, conferido)
    SELECT v_hoje, r.numero, r.vencimento, r.liquidacao, r.valor_final, r.conferido
      FROM monde.sb_contas_receber r
     WHERE r.liquidacao IS NULL OR r.conferido = 'Inadimplente';
    v_foto := true;
  END IF;

  v_passos := v_passos || jsonb_build_object('F_foto_cr', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();

  -- ── G. Avisos (nunca silêncio) ───────────────────────────────────────────────────────────────────
  SELECT count(*) FILTER (WHERE provisoria) INTO v_prov FROM monde.sb_movimentacao;

  -- categorias sem dim_categoria (amostra de até 20 nomes)
  WITH cats AS (
    SELECT DISTINCT x.categoria
      FROM (SELECT categoria FROM monde.sb_movimentacao UNION SELECT categoria FROM monde.sb_aberto) x
     WHERE x.categoria IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM financeiro.dim_categoria d WHERE d.categoria = x.categoria)
  )
  SELECT jsonb_build_object('n', (SELECT count(*) FROM cats),
                            'amostra', COALESCE((SELECT jsonb_agg(c.categoria ORDER BY c.categoria)
                                                   FROM (SELECT categoria FROM cats ORDER BY categoria LIMIT 20) c), '[]'::jsonb))
    INTO v_sem_cat;

  -- contas bancárias com nome mas sem dim_conta_bancaria (amostra de até 20)
  WITH cbs AS (
    SELECT DISTINCT x.conta
      FROM (SELECT conta FROM monde.sb_movimentacao UNION SELECT conta FROM monde.sb_aberto) x
     WHERE x.conta IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM financeiro.dim_conta_bancaria d WHERE d.conta = x.conta)
  )
  SELECT jsonb_build_object('n', (SELECT count(*) FROM cbs),
                            'amostra', COALESCE((SELECT jsonb_agg(c.conta ORDER BY c.conta)
                                                   FROM (SELECT conta FROM cbs ORDER BY conta LIMIT 20) c), '[]'::jsonb))
    INTO v_sem_cb;

  -- contas bancárias que existem por id mas ainda sem nome no cache (a carga de nomes é da M4)
  SELECT count(DISTINCT x.conta_bancaria_id) INTO v_cb_s_nome
    FROM (SELECT conta_bancaria_id FROM monde.sb_movimentacao WHERE conta IS NULL
          UNION ALL
          SELECT conta_bancaria_id FROM monde.sb_aberto WHERE conta IS NULL) x
   WHERE x.conta_bancaria_id IS NOT NULL;

  -- linhas sem conta bancária alguma
  SELECT (SELECT count(*) FROM monde.sb_movimentacao WHERE conta_bancaria_id IS NULL)
       + (SELECT count(*) FROM monde.sb_aberto WHERE conta_bancaria_id IS NULL)
    INTO v_s_conta;

  -- pessoas sem nome (nem no cache nem em monde.pessoa)
  SELECT count(DISTINCT x.pessoa_id) INTO v_pes_sem
    FROM (SELECT pessoa_id FROM monde.sb_movimentacao WHERE pessoa IS NULL
          UNION ALL SELECT pessoa_id FROM monde.sb_aberto WHERE pessoa IS NULL
          UNION ALL SELECT pessoa_id FROM monde.sb_contas_receber WHERE pessoa IS NULL) x
   WHERE x.pessoa_id IS NOT NULL;

  -- centros: alvo sem nome no cache; nome sem correspondente em centro_custo.nome_monde
  SELECT count(DISTINCT cr.alvo_id) FILTER (WHERE n.id IS NULL),
         count(DISTINCT cr.alvo_id) FILTER (WHERE n.id IS NOT NULL AND cc.id IS NULL)
    INTO v_cen_sem, v_cen_des
    FROM (SELECT DISTINCT conta_id FROM monde.sb_movimentacao WHERE conta_id IS NOT NULL) x
    JOIN monde.conta_rateio cr ON cr.conta_id = x.conta_id AND cr.tipo = 'centro_custo'
    LEFT JOIN monde.sb_nome n ON n.tipo = 'centro_custo' AND n.id = cr.alvo_id
    LEFT JOIN financeiro.centro_custo cc ON cc.nome_monde = btrim(n.nome);

  SELECT count(*) INTO v_cr_sem FROM monde.sb_contas_receber WHERE valor_final IS NULL;

  -- categoria citada pela conta e ausente de monde.categoria (a linha fica, com nome NULL e sinal −)
  SELECT count(DISTINCT cc.categoria_id) INTO v_cat_fora
    FROM monde.conta_categoria cc
   WHERE NOT EXISTS (SELECT 1 FROM monde.categoria k WHERE k.id = cc.categoria_id);
  -- Em aberto sem valor_final (linha visível na sombra com valor NULL, fora do fato)
  SELECT count(*) INTO v_ab_sem_valor FROM monde.sb_aberto WHERE valor IS NULL;
  -- contas abertas ainda sem detalhe lido (sem categorias: caem na linha única sem categoria) — índice parcial
  SELECT count(*) INTO v_ab_sem_det
    FROM monde.sb_conta c
   WHERE c.detalhe_lido_em IS NULL AND c.excluida_em IS NULL AND c.liquidacao IS NULL AND NOT c.cancelada;

  v_av := jsonb_build_object(
    'linhas_provisorias',             v_prov,
    'categorias_sem_dim',             v_sem_cat,
    'contas_bancarias_sem_dim',       v_sem_cb,
    'contas_bancarias_sem_nome',      v_cb_s_nome,
    'linhas_sem_conta_bancaria',      v_s_conta,
    'pessoas_sem_nome',               v_pes_sem,
    'centros_sem_nome',               v_cen_sem,
    'centros_desconhecidos',          v_cen_des,
    'contas_receber_sem_valor_final', v_cr_sem,
    'categorias_fora_do_espelho',     v_cat_fora,
    'aberto_sem_valor_final',         v_ab_sem_valor,
    'abertas_sem_detalhe',            v_ab_sem_det,
    'cr_foto_sem_detalhe',            v_cr_sem_det,
    'foto_cr_gravada',                v_foto
  );

  v_cont := jsonb_build_object(
    'data_base',              to_char(v_hoje, 'YYYY-MM-DD'),
    'movimentacao',           (SELECT count(*) FROM monde.sb_movimentacao),
    'movimentacao_numeros',   (SELECT count(DISTINCT numero) FROM monde.sb_movimentacao),
    'aberto',                 (SELECT count(*) FROM monde.sb_aberto),
    'contas_receber',         (SELECT count(*) FROM monde.sb_contas_receber),
    'rateio',                 (SELECT count(*) FROM monde.sb_centro_custo_rateio),
    'rateio_numeros',         (SELECT count(DISTINCT numero) FROM monde.sb_centro_custo_rateio),
    'fato_realizado',         (SELECT count(*) FROM monde.sb_fato_fluxo WHERE tipo = 'realizado'),
    'fato_previsto',          (SELECT count(*) FROM monde.sb_fato_fluxo WHERE tipo = 'previsto'),
    'fato_pos_corte',         (SELECT count(*) FROM monde.sb_fato_fluxo WHERE pos_corte),
    'fato_sem_categoria_id',  (SELECT count(*) FROM monde.sb_fato_fluxo WHERE categoria_id IS NULL),
    'fato_sem_conta_bancaria_id', (SELECT count(*) FROM monde.sb_fato_fluxo WHERE conta_bancaria_id IS NULL),
    'fotos_cr_dias',          (SELECT count(*) FROM monde.sb_cr_foto_dia),
    'nomes',                  COALESCE((SELECT jsonb_object_agg(tipo, n) FROM (SELECT tipo, count(*) AS n FROM monde.sb_nome GROUP BY tipo) z), '{}'::jsonb)
  );

  v_passos := v_passos || jsonb_build_object('G_avisos', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_tp := clock_timestamp();
  v_ms := (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer;

  INSERT INTO monde.sb_regeneracao (iniciada_em, concluida_em, ms, contagens, avisos, passos)
  VALUES (v_t0, clock_timestamp(), v_ms, v_cont, v_av, v_passos);

  RETURN jsonb_build_object('situacao', 'ok', 'ms', v_ms, 'passos', v_passos, 'contagens', v_cont, 'avisos', v_av);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_regenerar() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_regenerar() TO service_role;
COMMENT ON FUNCTION public.monde_sb_regenerar() IS
  'v6.6.3: reconstroi a sombra (sb_movimentacao, sb_aberto, sb_contas_receber, sb_centro_custo_rateio, sb_fato_fluxo) a partir do espelho de contas, grava a foto diaria de CR (1x/dia SP) e o log. Desde a 0324 le a PROJECAO estreita (monde.sb_conta, monde.sb_venda), sincronizada (incremental) no inicio; projecao vazia => {situacao: pulado, motivo: projecao_vazia} antes do TRUNCATE. Lock 4017090 proprio (ocupado = pulado). NAO escreve em raw/financeiro/analytics nem nas dimensoes. service_role-only.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 4. Regeneração da Operação — corpo VIVO (= 0323; catálogo de 11/12), lendo a projeção
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE OR REPLACE FUNCTION public.monde_sb_regenerar_operacao()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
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

  -- 0324: sincroniza a projeção (incremental) e recusa se ela estiver vazia — ANTES do TRUNCATE (nada a desfazer).
  PERFORM public.monde_sb_projecao_sincronizar(false);
  v_passos := v_passos || jsonb_build_object('sincronizacao', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  IF NOT EXISTS (SELECT 1 FROM monde.sb_conta) OR NOT EXISTS (SELECT 1 FROM monde.sb_venda) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'projecao_vazia');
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
      FROM monde.sb_conta c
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
    -- a venda do espelho: número e operação (a expressão `operacao_raw` — chave `operation` objeto/texto; senão a antiga
    -- `operation_id` — já vem extraída em monde.sb_venda). O cast para uuid só acontece depois do teste de forma.
    -- `pay` = payments da venda só se NÃO cancelada (regra aqui, sobre status/status_raw); a projeção já guarda `pagamentos`
    -- só quando cita `vendor` (pré-filtro barato para a regra direto_fornecedor).
    SELECT x.sale_id, x.venda_numero,
           CASE WHEN x.op ~ v_re THEN x.op::uuid END AS op_id,
           x.pay
      FROM (SELECT DISTINCT ON (v.sale_id) v.sale_id, v.venda_numero,
                   v.operacao_raw AS op,
                   CASE WHEN v.status IS DISTINCT FROM 'canceled'
                         AND COALESCE(v.status_raw, '') <> 'canceled'
                        THEN v.pagamentos END AS pay
              FROM monde.sb_venda v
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
      'contas_sem_detalhe',          (SELECT count(*) FROM monde.sb_conta c0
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
  'v6.6.3: refaz monde.sb_operacao (sombra de raw.lancamentos_operacao) do espelho de contas e de vendas: uma linha por conta x venda; valor = |valor| em conta avulsa/fatura (vendor_standalone, vendor_invoice, customer_invoice) e |valor_final| nas demais (0323) (regras itens | venda_da_conta | operacao_da_conta | direto_fornecedor | sem_operacao_comissao | sem_operacao_itens) + refaz sb_venda_ausente (fila). Universo: nao excluida/cancelada, tipo <> credit_card_invoice, liquidacao >= 2022-10-01 ou em aberto; todas as operacoes (D12). Desde a 0324 le a PROJECAO estreita (monde.sb_conta, monde.sb_venda), sincronizada (incremental) no inicio; projecao vazia => {situacao: pulado, motivo: projecao_vazia} antes do TRUNCATE. Lock 4017090 (o mesmo de monde_sb_regenerar): ocupado ou tabela em uso => {situacao: pulado}. Log em sb_regeneracao_operacao (NAO em sb_regeneracao). Devolve {situacao, ms, contagens, avisos, passos}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 5. Marca do espelho e ciclo
-- ═════════════════════════════════════════════════════════════════════════════════════

-- Marca: o retrato mínimo do que as duas regenerações leem. Interna (sem EXECUTE para ninguém; as funções públicas são
-- SECURITY DEFINER do mesmo dono). Instantes em epoch (independente do fuso da sessão). STABLE e só leitura.
CREATE OR REPLACE FUNCTION monde.sb_marca()
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = ''
AS $fn$
  SELECT jsonb_build_object(
    -- projeções: carimbo da PROJEÇÃO (só sobe quando a linha projetada mudou) + count (a remoção da completa não move o max)
    'conta',          (SELECT jsonb_build_array(extract(epoch FROM max(c.projetada_em)), count(*)) FROM monde.sb_conta c),
    'venda',          (SELECT jsonb_build_array(extract(epoch FROM max(v.projetada_em)), count(*)) FROM monde.sb_venda v),
    -- fontes lidas direto pelas regenerações
    -- monde.movimentacao: `monde_ct_movimentacoes_upsert` sobe atualizado_em = now() em TODO upsert (o tick relê os movimentos
    -- do dia ~1x/h, mesmo sem mudança) ⇒ HASH do CONTEÚDO, sem as colunas voláteis (detalhe_lido_em, lista_vista_em,
    -- atualizado_em). ~120 ms quente (66 mil linhas, medido em 11/12).
    'movimentacao',   (SELECT md5(COALESCE(string_agg(concat_ws('|', m.id, m.data, m.valor, m.natureza, m.descricao,
                                    m.conta_bancaria_id, m.conta_id, m.fatura_id, m.contrapartida_id, m.excluida_em),
                                    ';' ORDER BY m.id), ''))
                         FROM monde.movimentacao m),
    -- monde.pessoa: o atualizado_em sobe a cada registro (monde_pessoa_registrar, mesmo sem mudança) e as regenerações só leem o
    -- NOME (fallback) ⇒ hash de (id, nome); com carimbo, cada venda processada forçaria uma regeneração.
    'pessoa',         (SELECT md5(COALESCE(string_agg(concat_ws('|', p.id, p.nome), ';' ORDER BY p.id), ''))
                         FROM monde.pessoa p),
    'nome',           (SELECT jsonb_build_array(extract(epoch FROM max(n.atualizado_em)), count(*)) FROM monde.sb_nome n),
    'venda_operacao', (SELECT jsonb_build_array(extract(epoch FROM max(o.lido_em)), count(*)) FROM monde.sb_venda_operacao o),
    -- monde.categoria: o atualizado_em sobe a cada upsert mesmo sem mudança ⇒ hash do CONTEÚDO que a regeneração lê
    'categoria',      (SELECT md5(COALESCE(string_agg(concat_ws('|', k.id, k.descricao, k.natureza), ';' ORDER BY k.id), ''))
                         FROM monde.categoria k),
    -- dimensões do financeiro (sem carimbo; ids inclusos: categoria_id/conta_bancaria_id do fato vêm delas)
    'dims',           md5(
                        COALESCE((SELECT string_agg(concat_ws('|', d.id, d.categoria, d.grupo_categoria), ';' ORDER BY d.id)
                                    FROM financeiro.dim_categoria d), '') || '#' ||
                        COALESCE((SELECT string_agg(concat_ws('|', d.id, d.conta), ';' ORDER BY d.id)
                                    FROM financeiro.dim_conta_bancaria d), '') || '#' ||
                        COALESCE((SELECT string_agg(concat_ws('|', d.id, d.nome_monde, d.ordem), ';' ORDER BY d.id)
                                    FROM financeiro.centro_custo d), ''))
  );
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_marca() FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_marca() IS
  'v6.6.3 (M6a): marca do espelho para o ciclo da sombra: por fonte lida pelas regeneracoes, max do carimbo + count (projecoes: projetada_em) ou hash do conteudo (monde.categoria; dimensoes do financeiro, sem carimbo). Interna: sem EXECUTE para ninguem; usada por monde_sb_ciclo (SECURITY DEFINER).';

CREATE OR REPLACE FUNCTION public.monde_sb_ciclo()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_t0        timestamptz := clock_timestamp();
  v_hoje      date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_completa  boolean;
  v_sinc      jsonb;
  v_marca     jsonb;
  v_marca_ant jsonb;
  v_primeira  boolean;
  v_motivo    text;
  v_r1        jsonb;
  v_r2        jsonb;
  v_id1       bigint;
  v_id2       bigint;
  v_sit       text;
  v_regen     boolean := false;
  v_det       jsonb := '{}'::jsonb;
  v_ms        integer;
BEGIN
  -- Ocupado (regeneração/conferência em curso, ou ciclo anterior ainda rodando) ⇒ pulado: não espera, loga.
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    INSERT INTO monde.sb_ciclo (iniciado_em, concluido_em, ms, situacao, motivo)
    VALUES (v_t0, clock_timestamp(), (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer, 'pulado', 'lock_ocupado');
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado');
  END IF;

  -- Completa na 1ª execução do dia SP com sincronização completa (ou se a projeção estiver vazia: autocura a partir do espelho);
  -- senão incremental.
  v_completa := NOT EXISTS (SELECT 1 FROM monde.sb_ciclo c
                             WHERE c.completa AND (c.iniciado_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje)
                OR NOT EXISTS (SELECT 1 FROM monde.sb_conta);
  v_sinc := public.monde_sb_projecao_sincronizar(v_completa);
  v_det := v_det || jsonb_build_object('sincronizacao_ms', (v_sinc ->> 'ms')::integer);

  IF v_sinc ->> 'situacao' IS DISTINCT FROM 'ok' THEN
    INSERT INTO monde.sb_ciclo (iniciado_em, concluido_em, ms, situacao, motivo, sincronizacao, detalhe)
    VALUES (v_t0, clock_timestamp(), (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer, 'pulado',
            'sincronizacao_' || COALESCE(v_sinc ->> 'motivo', 'falhou'), v_sinc, v_det);
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'sincronizacao', 'sincronizacao', v_sinc);
  END IF;

  -- A marca é calculada DEPOIS da sincronização e ANTES de regenerar: mudança que chegue durante a regeneração faz o próximo
  -- ciclo regenerar de novo (conservador), nunca perde.
  v_marca := monde.sb_marca();
  SELECT c.marca INTO v_marca_ant FROM monde.sb_ciclo c WHERE c.regenerou ORDER BY c.id DESC LIMIT 1;

  -- 1ª regeneração do dia (SP): qualquer das duas sombras sem regeneração concluída hoje.
  v_primeira := NOT EXISTS (SELECT 1 FROM monde.sb_regeneracao r
                             WHERE (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje)
             OR NOT EXISTS (SELECT 1 FROM monde.sb_regeneracao_operacao r
                             WHERE (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje);

  IF v_primeira THEN
    v_motivo := 'primeira_do_dia';
  ELSIF v_marca IS DISTINCT FROM v_marca_ant THEN
    v_motivo := 'marca_mudou';
  ELSE
    v_motivo := 'sem_mudanca';
  END IF;

  IF v_motivo = 'sem_mudanca' THEN
    v_sit := 'sem_mudanca';
  ELSE
    -- As duas regenerações (cada uma sincroniza o incremental de novo — barato — e recusa projeção vazia). A 2ª só roda se a
    -- 1ª foi ok; qualquer `pulado` torna o ciclo `pulado` e NÃO avança a marca de referência (o próximo tick refaz as duas).
    v_r1 := public.monde_sb_regenerar();
    v_det := v_det || jsonb_build_object('regenerar', jsonb_build_object('situacao', v_r1 ->> 'situacao', 'motivo', v_r1 ->> 'motivo', 'ms', (v_r1 ->> 'ms')::integer));
    IF v_r1 ->> 'situacao' = 'ok' THEN
      v_r2 := public.monde_sb_regenerar_operacao();
      v_det := v_det || jsonb_build_object('regenerar_operacao', jsonb_build_object('situacao', v_r2 ->> 'situacao', 'motivo', v_r2 ->> 'motivo', 'ms', (v_r2 ->> 'ms')::integer));
    END IF;

    SELECT r.id INTO v_id1 FROM monde.sb_regeneracao r WHERE r.iniciada_em >= v_t0 ORDER BY r.id DESC LIMIT 1;
    SELECT r.id INTO v_id2 FROM monde.sb_regeneracao_operacao r WHERE r.iniciada_em >= v_t0 ORDER BY r.id DESC LIMIT 1;

    v_regen := (v_r1 ->> 'situacao' = 'ok') AND COALESCE(v_r2 ->> 'situacao' = 'ok', false);
    v_sit := CASE WHEN v_regen THEN 'ok' ELSE 'pulado' END;
    IF NOT v_regen THEN
      v_motivo := COALESCE(v_r1 ->> 'motivo', v_r2 ->> 'motivo', v_motivo);
    END IF;

    -- ┌────────────────────────────────────────────────────────────────────────────────────────────────┐
    -- │ PONTO DE EXTENSÃO (M6b, migration 0325): a promoção `monde_sb_promover()` entra AQUI, só quando  │
    -- │ v_regen é verdadeiro (as duas sombras regeneradas e commitadas junto com este ciclo).            │
    -- └────────────────────────────────────────────────────────────────────────────────────────────────┘
  END IF;

  v_ms := (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer;
  INSERT INTO monde.sb_ciclo (
    iniciado_em, concluido_em, ms, situacao, motivo, completa, regenerou, marca, sincronizacao,
    regeneracao_id, regeneracao_operacao_id, detalhe
  )
  VALUES (v_t0, clock_timestamp(), v_ms, v_sit, v_motivo, v_completa, v_regen, v_marca, v_sinc, v_id1, v_id2, v_det);

  RETURN jsonb_build_object(
    'situacao', v_sit, 'motivo', v_motivo, 'regenerou', v_regen, 'completa', v_completa, 'ms', v_ms,
    'sincronizacao', v_sinc, 'detalhe', v_det
  );
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_ciclo() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_ciclo() TO service_role;
COMMENT ON FUNCTION public.monde_sb_ciclo() IS
  'v6.6.3 (M6a): ciclo da sombra de hora em hora (job monde-sb-ciclo, minuto 14; ensaio 11/12: tick quente 46 s > teto de 30 s da D4). Lock 4017090 (ocupado => pulado, loga) -> sincroniza a projecao (completa na 1a do dia SP ou projecao vazia; senao incremental) -> marca do espelho (monde.sb_marca) -> regenera as DUAS sombras se a 1a regeneracao do dia SP de alguma ainda nao saiu OU a marca difere da do ultimo ciclo que regenerou; senao sem_mudanca. So avanca a marca se as duas voltaram ok. Log em monde.sb_ciclo. Devolve {situacao, motivo, regenerou, completa, ms, sincronizacao, detalhe}. Sem EXCEPTION WHEN OTHERS: erro reverte o ciclo inteiro. SEM exigir_acesso no corpo POR DESENHO: cron (service_role).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 6. Agenda — o ciclo (ativo) e os dois jobs diários da 0323 (inativos, reversível)
--    `statement_timeout` de 10 min no comando: o default do banco é 120 s e o pior caso frio (sincronização completa +
--    regeneração principal + Operação) mede ~250 s; 10 min < 60 min da cadência horária (ver header). Idempotente ao reaplicar.
-- ═════════════════════════════════════════════════════════════════════════════════════

SELECT cron.unschedule('monde-sb-ciclo')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'monde-sb-ciclo');

SELECT cron.schedule(
  'monde-sb-ciclo',
  '14 * * * *',
  $cron$
    SET statement_timeout = '10min';
    SELECT public.monde_sb_ciclo();
  $cron$
);

SELECT cron.alter_job(j.jobid, active := false)
  FROM cron.job j
 WHERE j.jobname IN ('monde-sb-regenerar', 'monde-sb-regenerar-operacao');

-- DOWN da agenda (comentario de LINHA, nao de bloco — precedente 0236):
--   SELECT cron.unschedule('monde-sb-ciclo');
--   SELECT cron.alter_job(j.jobid, active := true) FROM cron.job j WHERE j.jobname IN ('monde-sb-regenerar', 'monde-sb-regenerar-operacao');

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 7. Carga inicial da projeção (completa) e estatísticas — nenhuma regeneração roda sobre projeção vazia
-- ═════════════════════════════════════════════════════════════════════════════════════

-- `SET` de sessão (não `set_config(..., true)`): vale para o statement seguinte com ou sem transação envolvendo o arquivo.
SET statement_timeout = '10min';
SELECT public.monde_sb_projecao_sincronizar(true);
ANALYZE monde.sb_conta;
ANALYZE monde.sb_venda;

-- Guarda da carga: se o lock 4017090 estava ocupado a sincronização devolveu `pulado` SEM erro — a migration não pode seguir
-- com projeção vazia (as regenerações recusariam, mas a aplicação teria "dado certo" sem popular). Só RAISE; sem DML.
DO $guarda$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM monde.sb_conta) OR NOT EXISTS (SELECT 1 FROM monde.sb_venda) THEN
    RAISE EXCEPTION '0324: carga inicial da projecao ficou vazia (sb_conta ou sb_venda); lock 4017090 ocupado? Reaplicar fora de regeneracao/conferencia.';
  END IF;
END
$guarda$;

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 8. Índice em `monde.conta (atualizado_em)` — POR ÚLTIMO (toma SHARE: bloqueia escrita em monde.conta até o commit)
--    Aplicar FORA da janela do tick de contas (ver header).
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE INDEX IF NOT EXISTS idx_monde_conta_atualizado_em ON monde.conta (atualizado_em);

-- O teto de 10 min (SET de sessão da seção 7) não vaza para as migrations seguintes do mesmo push (achado do revisor-db).
RESET statement_timeout;

NOTIFY pgrst, 'reload schema';
