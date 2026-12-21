-- ---------------------------------------------------------------------------
-- ROLLBACK MANUAL da 0332 — os 6 corpos VIVOS de antes (21/12): monde_webhook_registrar (0331), monde_sb_conferencia_gravar,
-- monde_sb_pode_ligar, monde_sb_fonte_definir, fonte_bases e buscar_pessoas. CREATE OR REPLACE preserva os grants.
-- Os objetos novos (tabelas monde.pessoa_api/pessoa_visto/cidade/pessoa_pendencia, app.cliente_pessoa_vinculo e as
-- funções novas) ficam inertes sem quem os chame; tirá-los é DROP (destrutivo, Yan em TTY). A linha 'pessoas' de
-- monde.sb_fonte fica (com a chave em upload, nada a lê). Efeito colateral: com o buscar_pessoas antigo a chave é ignorada.
-- PRÉ-CONDIÇÃO: se a chave pessoas estiver em api, PRIMEIRO voltar para upload com o corpo NOVO ainda vivo —
--   SELECT public.monde_sb_fonte_definir('pessoas', 'upload', 'rollback 0332', false); — e só depois aplicar este arquivo
--   (o corpo antigo de monde_sb_fonte_definir recusa a base pessoas, e o buscar_pessoas antigo ignora a chave).
-- NÃO mover para supabase/migrations/.
-- ---------------------------------------------------------------------------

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

CREATE OR REPLACE FUNCTION public.monde_sb_conferencia_gravar(p_base text, p_resultado jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  -- 0327: + 'demonstrativo' (lista e mensagem)
  IF p_base IS NULL OR NOT (p_base = ANY (ARRAY['fluxo', 'centro', 'contas-receber', 'operacao', 'demonstrativo']::text[])) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base conferivel (fluxo, centro, contas-receber, operacao, demonstrativo)', p_base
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
$function$
;

CREATE OR REPLACE FUNCTION public.monde_sb_pode_ligar(p_base text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  c_d12_aberta constant boolean := true;   -- D12 (escopo da Operação: todas as operações ou só as do robô) SEGUE ABERTA; muda por migration futura
  v_bases  constant text[] := ARRAY['lancamentos-movimentacao', 'lancamentos-aberto', 'contas-receber',
                                    'lancamentos-centro-custo', 'lancamentos-operacao',
                                    'demonstrativo-competencia'];   -- 0327: 6ª base
  v_hoje   date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_ini    date;
  v_fim    date;
  v_sb     text;     -- base da conferência da SOMBRA (sb_conferencia); NULL = não há
  v_esp    text;     -- base da conferência do ESPELHO (contas_conferencia); NULL = não há
  v_crit   jsonb := '[]'::jsonb;
  v_n      integer;
  v_m      integer;
  v_amostra jsonb;
  v_ult    record;
  v_pode   boolean;
BEGIN
  IF p_base IS NULL OR NOT (p_base = ANY (v_bases)) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base da chave de fonte', p_base USING ERRCODE = '22023';
  END IF;
  -- Janela: os 14 dias SP que terminam ONTEM (hoje pode ainda não ter conferência; a frescor da última é critério à parte).
  v_ini := v_hoje - 14;
  v_fim := v_hoje - 1;
  -- Em aberto também é conferido pela sombra `fluxo` (o fato de fluxo tem o previsto, que vem dele) — revisor-db M7.
  v_sb  := CASE p_base WHEN 'lancamentos-movimentacao' THEN 'fluxo'
                       WHEN 'lancamentos-aberto'       THEN 'fluxo'
                       WHEN 'lancamentos-centro-custo' THEN 'centro'
                       WHEN 'contas-receber'           THEN 'contas-receber'
                       WHEN 'lancamentos-operacao'     THEN 'operacao'
                       WHEN 'demonstrativo-competencia' THEN 'demonstrativo' END;   -- 0327: base da conferência do Demonstrativo
  v_esp := CASE WHEN p_base IN ('lancamentos-movimentacao', 'lancamentos-aberto', 'contas-receber') THEN p_base END;

  -- ── Sombra (sb_conferencia / sb_divergencia) ───────────────────────────────────────────────────
  IF v_sb IS NOT NULL THEN
    SELECT count(DISTINCT (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date) INTO v_n
      FROM monde.sb_conferencia k
     WHERE k.base = v_sb AND k.situacao = 'ok'
       AND (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN v_ini AND v_fim;
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'sombra_conferencias_diarias', 'ok', v_n = 14,
      'evidencia', jsonb_build_object('base_conferencia', v_sb, 'dias_com_conferencia_ok', v_n, 'dias_na_janela', 14)));

    SELECT count(*) INTO v_n
      FROM monde.sb_divergencia d
     WHERE d.base = v_sb AND d.classe = 'real' AND NOT d.lista_nominal
       AND (d.ultima_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_ini;
    SELECT COALESCE(jsonb_agg(z.chave), '[]'::jsonb) INTO v_amostra
      FROM (SELECT d.chave FROM monde.sb_divergencia d
             WHERE d.base = v_sb AND d.classe = 'real' AND NOT d.lista_nominal
               AND (d.ultima_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_ini
             ORDER BY d.ultima_em DESC, d.chave LIMIT 5) z;
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'sombra_sem_real_fora_da_lista_nominal', 'ok', v_n = 0,
      'evidencia', jsonb_build_object('reais_vistos_na_janela', v_n, 'chaves_amostra', v_amostra)));

    SELECT k.id, k.executada_em, k.divergentes_n, k.truncado INTO v_ult
      FROM monde.sb_conferencia k
     WHERE k.base = v_sb AND k.situacao = 'ok'
     ORDER BY k.executada_em DESC, k.id DESC LIMIT 1;
    IF v_ult.id IS NULL THEN
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'sombra_ultima_conferencia_limpa', 'ok', false, 'evidencia', jsonb_build_object('motivo', 'sem_conferencia_ok')));
    ELSE
      -- a divergência da última execução é a que tem ultima_em = executada_em (a gravação usa o mesmo instante nas duas)
      SELECT count(*) INTO v_n
        FROM monde.sb_divergencia d
       WHERE d.base = v_sb AND d.ultima_em = v_ult.executada_em AND d.classe NOT IN ('em_transito', 'lista_nominal');
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'sombra_ultima_conferencia_limpa',
        'ok', v_n = 0 AND NOT v_ult.truncado AND (v_ult.executada_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_hoje - 1,
        'evidencia', jsonb_build_object('executada_em', v_ult.executada_em, 'divergentes_na_execucao', v_ult.divergentes_n,
                                        'alem_de_em_transito_e_lista_nominal', v_n, 'truncado', v_ult.truncado)));
    END IF;
  END IF;

  -- ── Movimentação: nenhuma linha provisória na sombra (a sombra é UNLOGGED/TRUNCATE: lê sob o lock compartilhado) ──
  -- Sem esperar (revisor-db B2): o ciclo segura o 4017090 por 1–2 min e o `authenticator` tem lock_timeout de 8 s. Dentro de
  -- monde_sb_fonte_definir o lock é da própria sessão (reentrante). Ocupado => critério reprovado com o motivo, não erro.
  IF p_base = 'lancamentos-movimentacao' THEN
    IF pg_try_advisory_xact_lock_shared(4017090) THEN
      SELECT count(*) FILTER (WHERE s.provisoria)::integer, count(*)::integer INTO v_n, v_m FROM monde.sb_movimentacao s;
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'sombra_sem_linhas_provisorias', 'ok', v_n = 0 AND v_m > 0,
        'evidencia', jsonb_build_object('provisorias', v_n, 'linhas_da_sombra', v_m)));
    ELSE
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'sombra_sem_linhas_provisorias', 'ok', false,
        'evidencia', jsonb_build_object('motivo', 'ciclo_em_curso_tente_de_novo')));
    END IF;
  END IF;

  -- ── Espelho (monde.contas_conferencia, v6.6.2) ─────────────────────────────────────────────────
  IF v_esp IS NOT NULL THEN
    SELECT count(DISTINCT (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date) FILTER (WHERE k.situacao = 'completa')::integer,
           count(DISTINCT (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date)::integer
      INTO v_n, v_m
      FROM monde.contas_conferencia k
     WHERE k.base = v_esp
       AND (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date BETWEEN v_ini AND v_fim;
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'espelho_conferencias_diarias', 'ok', v_n = 14,
      'evidencia', jsonb_build_object('base_conferencia', v_esp, 'dias_com_execucao_completa', v_n,
                                      'dias_com_alguma_execucao', v_m, 'dias_na_janela', 14)));

    SELECT COALESCE(max(monde.sb_espelho_reais_fora(k.id)), 0) INTO v_n
      FROM monde.contas_conferencia k
     WHERE k.base = v_esp AND (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_ini;
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'espelho_sem_real_fora_da_lista_nominal', 'ok', v_n = 0,
      'evidencia', jsonb_build_object('maior_numero_de_reais_nao_explicados_numa_execucao_da_janela', v_n)));

    SELECT k.id, k.executada_em, k.situacao, k.nao_classificadas, k.atrasadas INTO v_ult
      FROM monde.contas_conferencia k
     WHERE k.base = v_esp
     ORDER BY k.executada_em DESC, k.id DESC LIMIT 1;
    IF v_ult.id IS NULL THEN
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'espelho_ultima_conferencia_limpa', 'ok', false, 'evidencia', jsonb_build_object('motivo', 'sem_conferencia')));
    ELSE
      v_n := monde.sb_espelho_reais_fora(v_ult.id);
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'espelho_ultima_conferencia_limpa',
        'ok', v_ult.situacao = 'completa' AND v_ult.nao_classificadas = 0 AND v_ult.atrasadas = 0 AND v_n = 0
              AND (v_ult.executada_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_hoje - 1,
        'evidencia', jsonb_build_object('executada_em', v_ult.executada_em, 'situacao', v_ult.situacao,
                                        'nao_classificadas', v_ult.nao_classificadas, 'atrasadas', v_ult.atrasadas,
                                        'reais_nao_explicados', v_n)));
    END IF;
  END IF;

  -- ── Operação: reprova enquanto a D12 estiver aberta (critério explícito, constante) ────────────
  IF p_base = 'lancamentos-operacao' THEN
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'd12_resolvida', 'ok', NOT c_d12_aberta,
      'evidencia', jsonb_build_object('d12_aberta', c_d12_aberta,
                                      'motivo', 'D12 aberta: escopo da Operacao (todas as operacoes ou so as do robo) ainda sem decisao')));
  END IF;

  -- 0327: Demonstrativo — (a) meses FECHADOS ao centavo: na última conferência ok (não truncada, de hoje ou ontem) nenhuma divergência
  -- fora da lista nominal em mês anterior ao corrente (SP); (b) leituras completas: a última regeneração ok é completa e de hoje (SP).
  IF p_base = 'demonstrativo-competencia' THEN
    SELECT k.id, k.executada_em, k.truncado INTO v_ult
      FROM monde.sb_conferencia k
     WHERE k.base = v_sb AND k.situacao = 'ok'
     ORDER BY k.executada_em DESC, k.id DESC LIMIT 1;
    IF v_ult.id IS NULL THEN
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'dem_meses_fechados_ao_centavo', 'ok', false, 'evidencia', jsonb_build_object('motivo', 'sem_conferencia_ok')));
    ELSE
      SELECT count(*) INTO v_n
        FROM monde.sb_divergencia d
       WHERE d.base = v_sb AND d.ultima_em = v_ult.executada_em AND NOT d.lista_nominal AND d.classe <> 'lista_nominal'
         AND d.mes < to_char(v_hoje, 'YYYY-MM');
      v_crit := v_crit || jsonb_build_array(jsonb_build_object(
        'nome', 'dem_meses_fechados_ao_centavo',
        'ok', v_n = 0 AND NOT v_ult.truncado AND (v_ult.executada_em AT TIME ZONE 'America/Sao_Paulo')::date >= v_hoje - 1,
        'evidencia', jsonb_build_object('executada_em', v_ult.executada_em, 'divergencias_em_mes_fechado', v_n,
                                        'truncado', v_ult.truncado)));
    END IF;

    SELECT r.id, r.concluida_em, r.completa INTO v_ult
      FROM monde.sb_regeneracao_demonstrativo r
     WHERE r.situacao = 'ok'
     ORDER BY r.id DESC LIMIT 1;
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'dem_leituras_completas',
      'ok', COALESCE(v_ult.id IS NOT NULL AND v_ult.completa
                     AND (v_ult.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje, false),
      'evidencia', jsonb_build_object('regeneracao_id', v_ult.id, 'concluida_em', v_ult.concluida_em, 'completa', v_ult.completa)));
  END IF;

  -- 0327: falha FECHADA — sem nenhum critério avaliado, ou com critério reprovado ou de `ok` nulo, não pode ligar.
  SELECT jsonb_array_length(v_crit) > 0
         AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_crit) c WHERE NOT COALESCE((c ->> 'ok')::boolean, false)) INTO v_pode;

  RETURN jsonb_build_object(
    'base', p_base, 'pode', v_pode,
    'janela', jsonb_build_object('inicio', v_ini, 'fim', v_fim, 'dias', 14),
    'criterios', v_crit);
END;
$function$
;

CREATE OR REPLACE FUNCTION public.monde_sb_fonte_definir(p_base text, p_fonte text, p_motivo text DEFAULT NULL::text, p_forcar boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_bases   constant text[] := ARRAY['lancamentos-movimentacao', 'lancamentos-aberto', 'contas-receber',
                                     'lancamentos-centro-custo', 'lancamentos-operacao'];
  v_hoje    date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_motivo  text := NULLIF(btrim(COALESCE(p_motivo, '')), '');
  v_atual   text;
  v_pode    jsonb;
  v_forcado boolean := false;
  v_reg     boolean;
  v_promo   jsonb;
  v_pb      jsonb;
  v_res     jsonb;
BEGIN
  -- 0327: a base do Demonstrativo tem troca própria (sombra, cópia e crua distintas das 5 bases financeiras); delega antes de tudo.
  IF p_base = 'demonstrativo-competencia' THEN
    RETURN monde.sb_fonte_definir_demonstrativo(p_fonte, p_motivo, p_forcar);
  END IF;
  IF p_base IS NULL OR NOT (p_base = ANY (v_bases)) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base da chave de fonte', p_base USING ERRCODE = '22023';
  END IF;
  IF p_fonte IS NULL OR NOT (p_fonte = ANY (ARRAY['upload', 'api']::text[])) THEN
    RAISE EXCEPTION 'FONTE_INVALIDA: % nao e uma fonte (upload, api)', p_fonte USING ERRCODE = '22023';
  END IF;

  -- Ordem única de locks (a do ciclo): 4017090 primeiro, depois 4017050/4017040 (dentro da promoção ou aqui). Nunca espera.
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'lock_ocupado');
  END IF;

  v_atual := monde.sb_fonte_de(p_base);
  IF v_atual = p_fonte THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'ja_em_' || p_fonte);
  END IF;

  IF p_fonte = 'api' THEN
    v_pode := public.monde_sb_pode_ligar(p_base);
    IF NOT (v_pode ->> 'pode')::boolean THEN
      IF NOT COALESCE(p_forcar, false) THEN
        RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'criterio_nao_atendido', 'criterio', v_pode);
      ELSIF v_motivo IS NULL THEN
        RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'forcar_exige_motivo', 'criterio', v_pode);
      END IF;
      v_forcado := true;
    END IF;

    -- A sombra tem de ser de HOJE (SP): regeneração ok do tipo da base.
    IF p_base = 'lancamentos-operacao' THEN
      SELECT EXISTS (SELECT 1 FROM monde.sb_regeneracao_operacao r
                      WHERE (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje) INTO v_reg;
    ELSE
      SELECT EXISTS (SELECT 1 FROM monde.sb_regeneracao r
                      WHERE (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje) INTO v_reg;
    END IF;
    IF NOT v_reg THEN
      RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'sem_regeneracao_ok_hoje', 'criterio', v_pode);
    END IF;

    -- Cópia + liga a chave + derivação, NA MESMA transação (a guarda "encolheu" vale mesmo com forçar; copia mesmo com hash igual).
    v_promo := monde.sb_promover_bases(ARRAY[p_base], true, p_base);
    v_pb := v_promo -> 'bases' -> 0;
    IF v_pb IS NULL OR v_pb ->> 'situacao' IS DISTINCT FROM 'ok' THEN
      RETURN jsonb_build_object('situacao', 'recusado',
                                'motivo', 'promocao_' || COALESCE(v_pb ->> 'situacao', v_promo ->> 'motivo', 'nao_executada'),
                                'promocao', v_promo, 'criterio', v_pode);
    END IF;

    INSERT INTO monde.sb_fonte_troca (base, de, para, motivo, forcado, criterio, resultado)
    VALUES (p_base, v_atual, 'api', v_motivo, v_forcado, v_pode, v_promo);
    RETURN jsonb_build_object('situacao', 'ok', 'base', p_base, 'de', v_atual, 'para', 'api',
                              'forcado', v_forcado, 'promocao', v_promo);
  END IF;

  -- Volta a upload: grava a chave e REDERIVA das cruas (Movimentação/Em aberto: o fato; Operação: o fato e a dimensão).
  -- Guarda (revisor-db M2): crua do upload VAZIA => recusado (rederivar dela apagaria o fato em silêncio).
  IF monde.sb_upload_linhas(p_base) = 0 THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'upload_vazio');
  END IF;
  -- Os locks de derivação são tomados ANTES de mudar qualquer coisa (ocupado => recusado, nada alterado). As cruas de
  -- Movimentação/Em aberto, sem esperar (revisor-db A2: o upload faz TRUNCATE da crua antes de esperar o 4017050).
  IF p_base IN ('lancamentos-movimentacao', 'lancamentos-aberto') THEN
    BEGIN   -- as cruas primeiro (o mesmo motivo de sb_promover_bases): falha provável = upload em curso, sem lock retido
      LOCK TABLE raw.lancamentos_movimentacao, raw.titulos_em_aberto IN ACCESS SHARE MODE NOWAIT;
    EXCEPTION WHEN lock_not_available THEN
      RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'upload_em_curso');
    END;
    IF NOT pg_try_advisory_xact_lock(4017050) THEN
      RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'lock_derivacao_ocupado');
    END IF;
  END IF;
  IF p_base = 'lancamentos-operacao' AND NOT (pg_try_advisory_xact_lock(4017040) AND pg_try_advisory_xact_lock(4017001)) THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'lock_derivacao_ocupado');
  END IF;

  INSERT INTO monde.sb_fonte (base, fonte, alterada_em, alterada_por)
  VALUES (p_base, 'upload', now(), 'monde_sb_fonte_definir')
  ON CONFLICT (base) DO UPDATE SET fonte = 'upload', alterada_em = now(), alterada_por = 'monde_sb_fonte_definir';

  IF p_base IN ('lancamentos-movimentacao', 'lancamentos-aberto') THEN
    v_res := jsonb_build_object('derivacao', 'regenerar_fluxo_caixa', 'resultado', public.regenerar_fluxo_caixa());
  ELSIF p_base = 'lancamentos-operacao' THEN
    v_res := jsonb_build_object('derivacao', 'derivar_fato_lancamento_operacao',
                                'linhas', analytics.derivar_fato_lancamento_operacao());
  ELSE
    v_res := jsonb_build_object('derivacao', 'nenhuma');
  END IF;

  INSERT INTO monde.sb_fonte_troca (base, de, para, motivo, forcado, criterio, resultado)
  VALUES (p_base, v_atual, 'upload', v_motivo, false, NULL, v_res);
  RETURN jsonb_build_object('situacao', 'ok', 'base', p_base, 'de', v_atual, 'para', 'upload', 'rederivacao', v_res);
END;
$function$
;

CREATE OR REPLACE FUNCTION public.fonte_bases()
 RETURNS json
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
BEGIN
  PERFORM app.exigir_acesso(NULL::text[]);   -- qualquer usuário ativo (o carimbo aparece em toda tela)
  RETURN COALESCE((
    SELECT json_agg(json_build_object(
             'base', b.base,
             'fonte', COALESCE(f.fonte, 'upload'),
             'espelho_ate', CASE WHEN f.fonte = 'api' THEN p.espelho_ate END,
             'promovida_em', CASE WHEN f.fonte = 'api' THEN p.promovida_em END
           ) ORDER BY b.ord)
      FROM (VALUES ('lancamentos-movimentacao', 1), ('lancamentos-aberto', 2), ('contas-receber', 3),
                   ('lancamentos-centro-custo', 4), ('lancamentos-operacao', 5),
                   ('demonstrativo-competencia', 6)) AS b(base, ord)   -- 0327: 6ª linha
      LEFT JOIN monde.sb_fonte f ON f.base = b.base
      LEFT JOIN LATERAL (
        SELECT g.espelho_ate, g.promovida_em
          FROM monde.sb_promocao g
         WHERE g.base = b.base AND g.situacao IN ('ok', 'sem_mudanca')
         ORDER BY g.id DESC LIMIT 1
      ) p ON true
  ), '[]'::json);
END;
$function$
;

CREATE OR REPLACE FUNCTION public.buscar_pessoas(p_nomes text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v jsonb;
BEGIN
  PERFORM app.exigir_acesso(ARRAY['admin/uploads', 'financeiro/faturamento-corp']);

  SELECT COALESCE(jsonb_agg(to_jsonb(p) - 'carregado_em'), '[]'::jsonb)
  INTO v
  FROM raw.pessoas p
  WHERE p.nome = ANY (SELECT TRIM(unnest(p_nomes)));

  RETURN v;
END;
$function$
;
