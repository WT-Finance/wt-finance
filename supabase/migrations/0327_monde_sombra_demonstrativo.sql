-- ---------------------------------------------------------------------------
-- 0327 — feat(v6.6.4/M4): Fonte API, etapa 4 — DEMONSTRATIVO (competência) pela API Monde, ATRÁS DA CHAVE (nasce em `upload`).
--        Espelhos novos (vendas com cancelados, reembolsos), SOMBRA (`monde.sb_demonstrativo`) com regeneração horária própria,
--        cópia LOGGED `monde.api_demonstrativo`, promoção, troca de chave e conferência diária. Schema `monde` / RPCs `public.monde_*`.
--        Spec: docs/specs/v6-6-4-m4-m6-desenho.md §0–§4. A visão de fonte e os leitores são a 0328 (NÃO aqui).
--
-- NENHUMA TELA MUDA: a chave `demonstrativo-competencia` nasce em `upload`; nada na DRE lê `monde.api_demonstrativo`/`sb_demonstrativo`
--   (os leitores só são repontados na 0328, e com a chave em `upload` a saída é idêntica). Ligar a chave é ato do Yan, fora da versão.
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ (objetos criados):
--       1. Tabelas LOGGED de espelho: `monde.dem_venda_produto` (itens do relatório sales_by_products com cancelados; PK produto_venda_id),
--          `monde.dem_venda_pendencia` (dias a reler; semente `inicial` de 2024-01-01 até hoje SP), `monde.dem_reembolso` (lista de /refunds).
--       2. Tabelas LOGGED de configuração, com seed: `monde.dem_regra_exclusao` (18 regras conta×categoria), `monde.dem_categoria_grupo`
--          (exceção Welcome Labs), `monde.dem_grupo_tipo` (16 grupos → Receitas/Despesas).
--       3. Sombra e log: `monde.sb_demonstrativo` (UNLOGGED, refeita por TRUNCATE), `monde.sb_regeneracao_demonstrativo` (log LOGGED).
--       4. Cópia e conferência: `monde.api_demonstrativo` (LOGGED; MESMAS colunas e tipos de `raw.demonstrativo_competencia`),
--          `monde.sb_lista_nominal_dem` (VAZIA aqui; a semente é da M7), `monde.sb_dem_soma_ano` (foto D6).
--       5. Gatilho `AFTER INSERT OR UPDATE ON monde.vendas_produto_pendencia` (função `monde.dem_venda_pendencia_espelhar`, SECURITY DEFINER,
--          `search_path = ''`): espelha cada marcação de dia da v6.6.0 para `dem_venda_pendencia` (a v6.6.0 não é tocada).
--       6. Seeds em tabela NOVA ou linha nova: os 16 grupos, as 18 regras, a exceção Welcome Labs, a linha `demonstrativo-competencia` em
--          `monde.sb_fonte` (ON CONFLICT DO NOTHING, fonte `upload`) e as pendências `inicial`.
--       7. RPCs novas (SECURITY DEFINER, `SET search_path = ''`, REVOKE de PUBLIC/anon/authenticated, GRANT só a service_role):
--          `public.monde_dem_venda_pendencias(integer)`, `public.monde_dem_venda_substituir(date, date, jsonb, timestamptz)`,
--          `public.monde_dem_reembolso_gravar(jsonb, bigint)`, `public.monde_dem_reembolso_fechar_passada(bigint, integer)`,
--          `public.monde_sb_regenerar_demonstrativo()`, `public.monde_sb_ciclo_demonstrativo()`, `public.monde_sb_conferir_demonstrativo()`,
--          `public.monde_sb_dem_ano_fechado()`, `public.monde_dem_promocoes_desde(bigint)`. Internas (REVOKE de todos, inclusive service_role,
--          como `monde.sb_promover_bases`): `monde.sb_promover_demonstrativo(boolean, boolean)`, `monde.sb_fonte_definir_demonstrativo(text,
--          text, boolean)`, `monde.dem_venda_pendencia_espelhar()`. NENHUMA chama `app.exigir_acesso`: rota de ingestão/cron por
--          service_role, protegida por GRANT (como as da v6.6.3).
--       8. Cron `monde-sb-demonstrativo` (`44 * * * *`, `SET statement_timeout = '5min'`), NASCE ATIVO (unschedule-if-exists + schedule).
--   • COSTURAS NA v6.6.3 — `CREATE OR REPLACE` a partir do CORPO VIVO de produção de 17/12 (pg_get_functiondef), cada trecho novo marcado
--     com `-- 0327:`; assinatura, atributos, ACL e demais linhas idênticos; COMMENT reescrito acrescentando o que a 0327 mudou:
--       a. `public.monde_sb_fonte_definir(text, text, text, boolean)` — SÓ a 1ª instrução do corpo (delegação da base nova).
--       b. `public.monde_sb_pode_ligar(text)` — SÓ: `v_bases` += a base; `v_sb` += `demonstrativo-competencia` → `demonstrativo`; bloco próprio
--          (`dem_meses_fechados_ao_centavo`, `dem_leituras_completas`); e `v_pode` falha FECHADA (`jsonb_array_length(v_crit) > 0 AND NOT EXISTS
--          (critério reprovado ou com `ok` nulo)`).
--       c. `public.fonte_bases()` — SÓ a 6ª linha `('demonstrativo-competencia', 6)`.
--       d. `public.monde_sb_conferencia_gravar(text, jsonb)` — SÓ: aceita a base `demonstrativo` (lista e mensagem de erro).
--     Nenhuma outra função da v6.6.3 é alterada (`monde_sb_promover`, `monde_sb_ciclo` etc. intactas: `monde_sb_promover` varre
--     `sb_fonte WHERE fonte = 'api'` e passa as bases a `monde.sb_promover_bases`, que só avalia as 5 que conhece — a linha nova é
--     inofensiva ali; a promoção do Demonstrativo é a do ciclo próprio).
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: só objetos NOVOS + `CREATE OR REPLACE` com a MESMA assinatura/retorno das 4
--     costuras (a única diferença observável: `fonte_bases` ganha uma 6ª linha — Zod de leitura em array não estrito — e a RPC de gravação
--     aceita uma base a mais). Nenhum DDL que remove/reescreve objeto; o gatilho é `CREATE OR REPLACE TRIGGER` (sem DROP); nenhum DML
--     top-level fora de INSERT em tabela nova ou de INSERT de linha NOVA em `sb_fonte` com ON CONFLICT DO NOTHING; os DELETE/UPDATE/TRUNCATE
--     estão em CORPO de função (runtime), todos com WHERE (`WHERE true` quando é a tabela inteira — pg_safeupdate do `authenticator`).
--   • CUSTO ESPERADO da regeneração: set-based, um INSERT ... SELECT sobre `sb_conta ⋈ conta_categoria ⋈ categoria` (dezenas de milhares de
--     contas) + os itens de venda e os reembolsos: da ordem de SEGUNDOS (medir na M7). O cron roda a cada hora no minuto 44 (livre no mapa do
--     ADR-0187: incremental 0/15/30/45, vendas-produto 7/22/37/52, contas 10/25/40/55, `monde-sb-ciclo` 14); sem chave api o ciclo só regenera.
--   • LOCKS: 4017090 (sombra/ciclo; try, ocupado ⇒ `pulado`) e 4017010 (promoção do Demonstrativo — o MESMO do upload; try do lado API,
--     ocupado ⇒ `pulado/upload_em_curso`). Ordem única: 4017090 → 4017010; o upload só toma o 4017010. Nunca espera advisory lock.
--     O TRUNCATE da sombra tem `lock_timeout` de 5 s (`pulado/tabela_em_uso`); a conferência lê a sombra sob o lock COMPARTILHADO 4017090.
--   • pg_safeupdate: todo DELETE de função tem WHERE (`WHERE true` para a tabela inteira). O ensaio por conexão direta não pega isso; a prova
--     é a chamada REST pós-push com service_role.
--   • PRIVACIDADE: as tabelas novas guardam ids, datas, valores e NOMES DE CATEGORIA/PRODUTO/LINHA do Demonstrativo — nunca pagante,
--     passageiro, nem descrição livre de reembolso (a coluna `description` do /refunds NÃO é guardada).
--   • PÓS-APLICAÇÃO: mudou o catálogo ⇒ regenerar o baseline de schema (`npm run db:baseline`) e `database.ts` no mesmo commit; RPCs novas
--     em caso de contrato ⇒ `derivar-allowlist.mjs`. A semente de `sb_lista_nominal_dem` (D3) e a medição entram na M7.
--   • DOWN (manual, DESTRUTIVO — fica FORA de migrations/ de propósito): `supabase/patches/0327-down-sombra-demonstrativo.sql` (restaura o
--     corpo vivo das 4 costuras com ACL/COMMENT, tira o cron e o gatilho, dropa as funções e tabelas novas). Só por humano em TTY, com a
--     chave em `upload` e a 0328 já desfeita.
-- ---------------------------------------------------------------------------

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 1. Configuração (LOGGED) + seeds
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS monde.dem_regra_exclusao (
  categoria   text NOT NULL,
  tipo_conta  text NOT NULL,
  origem      text NOT NULL,
  nota        text,
  PRIMARY KEY (categoria, tipo_conta),
  CONSTRAINT dem_regra_exclusao_origem_check CHECK (origem IN ('estudo', 'ajuste'))
);
ALTER TABLE monde.dem_regra_exclusao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.dem_regra_exclusao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.dem_regra_exclusao IS
  'v6.6.4: pares (categoria, tipo de conta) FORA do Demonstrativo da sombra. origem estudo = regra congelada do estudo (3.1); ajuste = regra achada por ajuste na sondagem M2 e validada fora da amostra — NAO e metadado: a conferencia diaria as mantem honestas. So nomes de categoria e tipos de conta.';

CREATE TABLE IF NOT EXISTS monde.dem_categoria_grupo (
  categoria  text NOT NULL,
  natureza   text NOT NULL,
  grupo      text NOT NULL,
  nota       text,
  PRIMARY KEY (categoria, natureza),
  CONSTRAINT dem_categoria_grupo_natureza_check CHECK (natureza IN ('revenue', 'expense'))
);
ALTER TABLE monde.dem_categoria_grupo ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.dem_categoria_grupo FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.dem_categoria_grupo IS
  'v6.6.4: excecao ao financeiro.dim_categoria por (categoria, natureza). A API tem duas categorias homonimas (Welcome Labs: uma revenue, uma expense); o dim_categoria tem uma linha so.';

CREATE TABLE IF NOT EXISTS monde.dem_grupo_tipo (
  grupo  text PRIMARY KEY,
  tipo   text NOT NULL,
  CONSTRAINT dem_grupo_tipo_tipo_check CHECK (tipo IN ('Receitas', 'Despesas'))
);
ALTER TABLE monde.dem_grupo_tipo ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.dem_grupo_tipo FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.dem_grupo_tipo IS
  'v6.6.4: os 16 grupos do Demonstrativo do upload de 17/12 e o tipo (Receitas/Despesas) de cada um. Grupo fora da lista cai no tipo pela natureza da categoria.';

INSERT INTO monde.dem_grupo_tipo (grupo, tipo) VALUES
  ('Receita de Vendas',                          'Receitas'),
  ('Receitas da venda',                          'Receitas'),
  ('Receitas e Rendimentos Financeiros',         'Receitas'),
  ('Receitas Não Operacionais',                  'Receitas'),
  ('Custo dos Serviços Prestados',               'Despesas'),
  ('Descontos da venda',                         'Despesas'),
  ('Despesas Administrativas',                   'Despesas'),
  ('Despesas com Investimentos e Empréstimos',   'Despesas'),
  ('Despesas Comerciais',                        'Despesas'),
  ('Despesas Financeiras',                       'Despesas'),
  ('Despesas Marketing',                         'Despesas'),
  ('Despesas não Operacionais',                  'Despesas'),
  ('Despesas Operacionais de Estrutura',         'Despesas'),
  ('Despesas Operacionais de RH',                'Despesas'),
  ('Despesas Operacionais de RH Benefícios',     'Despesas'),
  ('Impostos e Deduções da Receita Bruta',       'Despesas')
ON CONFLICT (grupo) DO NOTHING;

INSERT INTO monde.dem_regra_exclusao (categoria, tipo_conta, origem, nota) VALUES
  ('Comissão',                              'customer_invoice',  'estudo',  'regra congelada do estudo (3.1)'),
  ('Comissão',                              'vendor_invoice',    'estudo',  'regra congelada do estudo (3.1)'),
  ('Comissão',                              'vendor_standalone', 'estudo',  'regra congelada do estudo (3.1)'),
  ('Reembolso Fornecedor - C',              'customer_invoice',  'estudo',  'regra congelada do estudo (3.1)'),
  ('Reembolso Fornecedor - C',              'vendor_invoice',    'estudo',  'regra congelada do estudo (3.1)'),
  ('Reembolso Fornecedor - C',              'vendor_standalone', 'estudo',  'regra congelada do estudo (3.1)'),
  ('Reembolso / Carta de Crédito',          'customer_invoice',  'estudo',  'regra congelada do estudo (3.1)'),
  ('Reembolso / Carta de Crédito',          'vendor_invoice',    'estudo',  'regra congelada do estudo (3.1)'),
  ('Reembolso / Carta de Crédito',          'vendor_standalone', 'estudo',  'regra congelada do estudo (3.1)'),
  ('Diferença Taxa de Câmbio Dia C',        'vendor_standalone', 'ajuste',  'sondagem M2 17/12, validada fora da amostra'),
  ('Diferença Taxa de Câmbio Dia C',        'sale_payment',      'ajuste',  'sondagem M2 17/12, validada fora da amostra'),
  ('Diferença Apuração de Baixas C',        'sale_payment',      'ajuste',  'sondagem M2 17/12, validada fora da amostra'),
  ('Reversão de Perdas Financeiras',        'vendor_standalone', 'ajuste',  'sondagem M2 17/12, validada fora da amostra'),
  ('Reversão de Perdas Financeiras',        'vendor_invoice',    'ajuste',  'sondagem M2 17/12, validada fora da amostra'),
  ('Carta de Crédito',                      'vendor_invoice',    'ajuste',  'sondagem M2 17/12, validada fora da amostra'),
  ('Carta de Crédito',                      'sale_payment',      'ajuste',  'sondagem M2 17/12, validada fora da amostra'),
  ('Reembolso',                             'customer_invoice',  'ajuste',  'sondagem M2 17/12, validada fora da amostra'),
  ('Ações Judiciais e Extrajudiciais - C',  'customer_invoice',  'ajuste',  'sondagem M2 17/12, validada fora da amostra')
ON CONFLICT (categoria, tipo_conta) DO NOTHING;

INSERT INTO monde.dem_categoria_grupo (categoria, natureza, grupo, nota) VALUES
  ('Welcome Labs', 'expense', 'Custo dos Serviços Prestados', 'categoria homonima: a de despesa vai em Custo dos Servicos Prestados; a de receita segue o dim_categoria (Receitas Nao Operacionais)')
ON CONFLICT (categoria, natureza) DO NOTHING;

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 2. Espelho de vendas com cancelados (relatório sales_by_products, product_status = active,canceled)
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS monde.dem_venda_produto (
  produto_venda_id   uuid          PRIMARY KEY,
  venda_id           uuid          NOT NULL,
  venda_numero       integer,
  data_venda         date          NOT NULL,
  produto_id         uuid,
  produto_situacao   text          NOT NULL,
  comissao           numeric(14,2) NOT NULL DEFAULT 0,
  over_valor         numeric(14,2) NOT NULL DEFAULT 0,
  taxa_du            numeric(14,2) NOT NULL DEFAULT 0,
  taxa_rav           numeric(14,2) NOT NULL DEFAULT 0,
  taxa_cc_du         numeric(14,2) NOT NULL DEFAULT 0,
  taxa_cc_rav        numeric(14,2) NOT NULL DEFAULT 0,
  desconto           numeric(14,2) NOT NULL DEFAULT 0,
  valor_total        numeric(14,2) NOT NULL DEFAULT 0,
  taxa_servico       numeric(14,2) NOT NULL DEFAULT 0,
  lido_em            timestamptz   NOT NULL DEFAULT now(),
  CONSTRAINT dem_venda_produto_situacao_check CHECK (produto_situacao IN ('active', 'canceled'))
);
CREATE INDEX IF NOT EXISTS idx_dem_venda_produto_data ON monde.dem_venda_produto (data_venda);
ALTER TABLE monde.dem_venda_produto ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.dem_venda_produto FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.dem_venda_produto IS
  'v6.6.4: itens do relatorio sales_by_products (date_field sale_date, status closed, product_status active+canceled): so ids, datas e valores (sem pagante/passageiro). Insumo do bloco da venda do Demonstrativo (sombra). Escrita so por monde_dem_venda_substituir (service_role). SEM FK.';

CREATE TABLE IF NOT EXISTS monde.dem_venda_pendencia (
  data        date        PRIMARY KEY,
  motivo      text        NOT NULL,
  marcado_em  timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE monde.dem_venda_pendencia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.dem_venda_pendencia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.dem_venda_pendencia IS
  'v6.6.4: dias (data da venda) a reler com cancelados. Semente inicial = todos os dias de 2024-01-01 a hoje (motivo inicial); depois o gatilho de monde.vendas_produto_pendencia espelha toda marcacao da v6.6.0 (incremental, mensal, manual). Limpa por monde_dem_venda_substituir (so marcado_em <= inicio da leitura).';

-- Gatilho: cada marcação de dia da v6.6.0 vale também para o espelho com cancelados. Caso-limite aceito: venda cuja sale_date muda E que só
-- tem produtos cancelados (a v6.6.0 não tem linha dela, então não marca o dia antigo) — a releitura mensal corrige.
CREATE OR REPLACE FUNCTION monde.dem_venda_pendencia_espelhar()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
BEGIN
  IF NEW.data >= DATE '2024-01-01' THEN
    INSERT INTO monde.dem_venda_pendencia AS d (data, motivo, marcado_em)
    VALUES (NEW.data, NEW.motivo, NEW.marcado_em)
    ON CONFLICT (data) DO UPDATE
      -- revisor-db M-1: dia da semente ainda não lido continua `inicial` (a re-marcação da v6.6.0 não o rebaixa a incremental;
      -- `completa` conta os `inicial`). A linha só sai por monde_dem_venda_substituir.
      SET motivo = CASE WHEN d.motivo = 'inicial' THEN 'inicial' ELSE EXCLUDED.motivo END,
          marcado_em = GREATEST(d.marcado_em, EXCLUDED.marcado_em);
  END IF;
  RETURN NULL;
END;
$fn$;
REVOKE EXECUTE ON FUNCTION monde.dem_venda_pendencia_espelhar() FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.dem_venda_pendencia_espelhar() IS
  'v6.6.4: funcao do gatilho em monde.vendas_produto_pendencia (AFTER INSERT OR UPDATE, por linha): espelha (data, motivo, marcado_em) para monde.dem_venda_pendencia quando data >= 2024-01-01 (ON CONFLICT: motivo novo, marcado_em = o maior). Interna.';

CREATE OR REPLACE TRIGGER trg_dem_venda_pendencia_espelhar
  AFTER INSERT OR UPDATE ON monde.vendas_produto_pendencia
  FOR EACH ROW EXECUTE FUNCTION monde.dem_venda_pendencia_espelhar();

-- Semente: todos os dias de 2024-01-01 até hoje (SP), motivo `inicial` (a 1ª leitura com cancelados as limpa).
INSERT INTO monde.dem_venda_pendencia (data, motivo)
SELECT DATE '2024-01-01' + g, 'inicial'
  FROM generate_series(0, ((now() AT TIME ZONE 'America/Sao_Paulo')::date - DATE '2024-01-01')) AS g
ON CONFLICT (data) DO NOTHING;

-- 2.1 Faixas de dias pendentes contíguos, cada uma dentro de UM mês civil, mais recente primeiro: [{de, ate, dias}].
CREATE OR REPLACE FUNCTION public.monde_dem_venda_pendencias(p_limite integer DEFAULT 30)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT COALESCE(jsonb_agg(jsonb_build_object('de', z.de, 'ate', z.ate, 'dias', z.dias) ORDER BY z.de DESC), '[]'::jsonb)
    FROM (
      SELECT min(t.data) AS de, max(t.data) AS ate, count(*)::integer AS dias
        FROM (
          SELECT p.data,
                 date_trunc('month', p.data::timestamp) AS mes,
                 p.data - (row_number() OVER (PARTITION BY date_trunc('month', p.data::timestamp) ORDER BY p.data))::integer AS grupo
            FROM monde.dem_venda_pendencia p
        ) t
       GROUP BY t.mes, t.grupo
       ORDER BY min(t.data) DESC
       LIMIT LEAST(GREATEST(COALESCE(p_limite, 30), 1), 1000)
    ) z
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_dem_venda_pendencias(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_venda_pendencias(integer) TO service_role;
COMMENT ON FUNCTION public.monde_dem_venda_pendencias(integer) IS
  'v6.6.4: faixas [{de, ate, dias}] de dias pendentes CONTIGUOS de monde.dem_venda_pendencia (cada faixa dentro de um unico mes civil), mais recente primeiro, ate p_limite (1..1000, padrao 30). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

-- 2.2 Substitui, numa transação, os itens de [p_de, p_ate] pelos do payload (molde monde_vp_substituir_intervalo, 0310).
--     [] é legítimo (dia sem venda); NULL / não-array não. Devolve {removidas, inseridas, centavos_comissao, centavos_valor_total}.
CREATE OR REPLACE FUNCTION public.monde_dem_venda_substituir(
  p_de             date,
  p_ate            date,
  p_linhas         jsonb,
  p_inicio_leitura timestamptz
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_pos       bigint;
  v_campo     text;
  v_dup_n     integer;
  v_dup_id    uuid;
  v_removidas integer;
  v_inseridas integer;
  v_cc        bigint;
  v_cv        bigint;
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
                      AND a.attnum > 0 AND NOT a.attisdropped AND a.attname <> 'lido_em')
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

  -- Apaga o intervalo E os ids do payload (item que mudou de dia colidiria na PK).
  DELETE FROM monde.dem_venda_produto l
   WHERE l.data_venda BETWEEN p_de AND p_ate
      OR l.produto_venda_id IN (
           SELECT r.produto_venda_id FROM jsonb_populate_recordset(NULL::monde.dem_venda_produto, p_linhas) AS r
         );
  GET DIAGNOSTICS v_removidas = ROW_COUNT;

  WITH ins AS (
    INSERT INTO monde.dem_venda_produto (
      produto_venda_id, venda_id, venda_numero, data_venda, produto_id, produto_situacao, comissao, over_valor,
      taxa_du, taxa_rav, taxa_cc_du, taxa_cc_rav, desconto, valor_total, taxa_servico
    )
    SELECT r.produto_venda_id, r.venda_id, r.venda_numero, r.data_venda, r.produto_id, r.produto_situacao,
           COALESCE(r.comissao, 0), COALESCE(r.over_valor, 0), COALESCE(r.taxa_du, 0), COALESCE(r.taxa_rav, 0),
           COALESCE(r.taxa_cc_du, 0), COALESCE(r.taxa_cc_rav, 0), COALESCE(r.desconto, 0), COALESCE(r.valor_total, 0),
           COALESCE(r.taxa_servico, 0)
      FROM jsonb_populate_recordset(NULL::monde.dem_venda_produto, p_linhas) AS r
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
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_dem_venda_substituir(date, date, jsonb, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_venda_substituir(date, date, jsonb, timestamptz) TO service_role;
COMMENT ON FUNCTION public.monde_dem_venda_substituir(date, date, jsonb, timestamptz) IS
  'v6.6.4: substitui, numa transacao, os itens de monde.dem_venda_produto em [p_de, p_ate] (maximo 32 dias) pelos do payload (array de objetos com as chaves das colunas, menos lido_em, que vem de now()). [] e legitimo; NULL nao. Valida chaves (lista fechada), obrigatorios (produto_venda_id, venda_id, data_venda, produto_situacao), data no intervalo, situacao active/canceled e id repetido — citando so posicao e campo. Colunas numericas ausentes valem 0. Apaga o intervalo E os ids do payload; limpa as pendencias do intervalo com marcado_em <= p_inicio_leitura. Devolve {removidas, inseridas, centavos_comissao, centavos_valor_total}. Lock hashtextextended(monde.dem_venda_produto). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 3. Espelho de reembolsos (GET /refunds não tem filtro incremental: lista inteira, dividida pelos ticks, com cursor guardado no TS)
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS monde.dem_reembolso (
  id          text          PRIMARY KEY,
  tipo        text          NOT NULL,
  valor       numeric(14,2) NOT NULL,
  emissao     date          NOT NULL,
  vencimento  date,
  passada     bigint        NOT NULL,
  lido_em     timestamptz   NOT NULL DEFAULT now(),
  mudou_em    timestamptz   NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_dem_reembolso_emissao ON monde.dem_reembolso (emissao);
ALTER TABLE monde.dem_reembolso ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.dem_reembolso FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.dem_reembolso IS
  'v6.6.4: lista de /refunds da API Monde: id, tipo (refund_type), valor (com sinal), emissao (issue_date), vencimento e a passada em que foi visto. SEM description (pode trazer nome de pessoa). mudou_em so muda se (tipo, valor, emissao, vencimento) mudou ou o item e novo. Escrita so por monde_dem_reembolso_gravar/fechar_passada (service_role). SEM FK.';

CREATE OR REPLACE FUNCTION public.monde_dem_reembolso_gravar(p_itens jsonb, p_passada bigint)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_pos     bigint;
  v_campo   text;
  v_grav    integer;
  v_novos   integer;
  v_mudados integer;
BEGIN
  IF p_passada IS NULL THEN
    RAISE EXCEPTION 'PASSADA_OBRIGATORIA: monde_dem_reembolso_gravar exige p_passada' USING ERRCODE = '22023';
  END IF;
  IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: p_itens deve ser um array json' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_itens) AS x WHERE jsonb_typeof(x) <> 'object') THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: todo elemento de p_itens deve ser um objeto json' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('monde.dem_reembolso', 0));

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

  -- Mesmo id repetido no payload (a lista pagina por cursor e pode repetir um item entre páginas): vale o ÚLTIMO.
  WITH e AS (
    SELECT DISTINCT ON (r.id) r.id, r.tipo, r.valor, r.emissao, r.vencimento
      FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
           LATERAL jsonb_to_record(t.x) AS r(id text, tipo text, valor numeric, emissao date, vencimento date)
     ORDER BY r.id, t.pos DESC
  ), up AS (
    INSERT INTO monde.dem_reembolso AS d (id, tipo, valor, emissao, vencimento, passada, lido_em, mudou_em)
    SELECT e.id, e.tipo, e.valor, e.emissao, e.vencimento, p_passada, now(), now() FROM e
    ON CONFLICT (id) DO UPDATE SET
      mudou_em   = CASE WHEN (d.tipo, d.valor, d.emissao, d.vencimento)
                              IS DISTINCT FROM (EXCLUDED.tipo, EXCLUDED.valor, EXCLUDED.emissao, EXCLUDED.vencimento)
                        THEN now() ELSE d.mudou_em END,
      tipo       = EXCLUDED.tipo,
      valor      = EXCLUDED.valor,
      emissao    = EXCLUDED.emissao,
      vencimento = EXCLUDED.vencimento,
      passada    = GREATEST(d.passada, EXCLUDED.passada),
      lido_em    = now()
    RETURNING (xmax = 0) AS novo, (mudou_em = now()) AS tocou
  )
  SELECT count(*)::integer, (count(*) FILTER (WHERE novo))::integer, (count(*) FILTER (WHERE NOT novo AND tocou))::integer
    INTO v_grav, v_novos, v_mudados
    FROM up;

  RETURN jsonb_build_object('gravados', v_grav, 'novos', v_novos, 'mudados', v_mudados);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_dem_reembolso_gravar(jsonb, bigint) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_reembolso_gravar(jsonb, bigint) TO service_role;
COMMENT ON FUNCTION public.monde_dem_reembolso_gravar(jsonb, bigint) IS
  'v6.6.4: upsert dos reembolsos lidos na passada p_passada (array de {id, tipo, valor, emissao, vencimento}; chave fora da lista e recusada; [] e legitimo). mudou_em so muda se (tipo, valor, emissao, vencimento) mudou ou o item e novo. id repetido no payload: vale o ultimo. Devolve {gravados, novos, mudados}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

CREATE OR REPLACE FUNCTION public.monde_dem_reembolso_fechar_passada(p_passada bigint, p_paginas integer)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_vistos integer;
  v_total  integer;
  v_rem    integer;
BEGIN
  IF p_passada IS NULL OR p_paginas IS NULL THEN
    RAISE EXCEPTION 'PASSADA_OBRIGATORIA: monde_dem_reembolso_fechar_passada exige p_passada e p_paginas' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('monde.dem_reembolso', 0));

  SELECT (count(*) FILTER (WHERE r.passada = p_passada))::integer, count(*)::integer
    INTO v_vistos, v_total
    FROM monde.dem_reembolso r;

  -- Guarda "encolheu": passada que viu < 90% do que a tabela tem (ou nada) NÃO apaga e NÃO conta como completa.
  IF v_vistos = 0 OR v_vistos < 0.9 * v_total THEN
    RETURN jsonb_build_object('situacao', 'encolheu', 'vistos', v_vistos, 'total', v_total);
  END IF;

  -- O que faltou em DUAS passadas seguidas saiu da lista.
  DELETE FROM monde.dem_reembolso r WHERE r.passada < p_passada - 1;
  GET DIAGNOSTICS v_rem = ROW_COUNT;

  INSERT INTO monde.ingest_control (chave, valor, atualizado_em) VALUES
    ('dem_reemb_passada_completa_em', now()::text,        now()),
    ('dem_reemb_passada_completa',    p_passada::text,    now()),
    ('dem_reemb_paginas_ultima',      p_paginas::text,    now())
  ON CONFLICT (chave) DO UPDATE SET valor = EXCLUDED.valor, atualizado_em = EXCLUDED.atualizado_em;

  RETURN jsonb_build_object('situacao', 'ok', 'removidos', v_rem, 'vistos', v_vistos, 'total', v_total);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_dem_reembolso_fechar_passada(bigint, integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_reembolso_fechar_passada(bigint, integer) TO service_role;
COMMENT ON FUNCTION public.monde_dem_reembolso_fechar_passada(bigint, integer) IS
  'v6.6.4: fecha a passada p_passada da lista de /refunds. Guarda encolheu: itens vistos na passada (passada = p_passada) < 90% do total da tabela (ou zero) => NAO apaga e devolve {situacao: encolheu, vistos, total}. Senao apaga os que faltaram em DUAS passadas (passada < p_passada - 1) e grava em monde.ingest_control dem_reemb_passada_completa_em (now), dem_reemb_passada_completa (p_passada) e dem_reemb_paginas_ultima (p_paginas); devolve {situacao: ok, removidos, vistos, total} (total = antes de apagar). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 4. Sombra (UNLOGGED) + log + regeneração + ciclo
-- ═════════════════════════════════════════════════════════════════════════════════════

CREATE UNLOGGED TABLE IF NOT EXISTS monde.sb_demonstrativo (
  tipo         text,
  grupo        text          NOT NULL,
  descricao    text          NOT NULL,
  ano          integer       NOT NULL,
  mes          text,
  mes_num      integer       NOT NULL,
  competencia  date          NOT NULL,
  valor        numeric(18,2) NOT NULL,
  bloco        text          NOT NULL,
  PRIMARY KEY (competencia, grupo, descricao),
  CONSTRAINT sb_demonstrativo_bloco_check CHECK (bloco IN ('categoria', 'venda', 'reembolso', 'misto'))
);
ALTER TABLE monde.sb_demonstrativo ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_demonstrativo FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_demonstrativo IS
  'v6.6.4: SOMBRA do Demonstrativo (competencia) montado so da API: categorias das contas (regra do estudo 3.1), bloco da venda (dem_venda_produto) e reembolsos (dem_reembolso). Grao (competencia, grupo, descricao) = a chave unica do upload. UNLOGGED e refeita por TRUNCATE a cada regeneracao (monde_sb_regenerar_demonstrativo): quem a le toma o lock 4017090; apos crash volta vazia (a conferencia devolve sem_sombra). bloco = origem da linha (misto = mais de um). So nomes de categoria/linha e valores.';

CREATE TABLE IF NOT EXISTS monde.sb_regeneracao_demonstrativo (
  id            bigserial    PRIMARY KEY,
  iniciada_em   timestamptz  NOT NULL,
  concluida_em  timestamptz  NOT NULL,
  ms            integer      NOT NULL,
  situacao      text         NOT NULL,
  motivo        text,
  completa      boolean      NOT NULL DEFAULT false,
  contagens     jsonb        NOT NULL DEFAULT '{}'::jsonb,
  avisos        jsonb        NOT NULL DEFAULT '{}'::jsonb,
  passos        jsonb        NOT NULL DEFAULT '{}'::jsonb,
  promocao      jsonb
);
CREATE INDEX IF NOT EXISTS idx_monde_sb_regen_dem_fim ON monde.sb_regeneracao_demonstrativo (concluida_em DESC);
ALTER TABLE monde.sb_regeneracao_demonstrativo ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_regeneracao_demonstrativo FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_regeneracao_demonstrativo IS
  'v6.6.4: uma linha por tentativa do ciclo do Demonstrativo (monde_sb_ciclo_demonstrativo): situacao ok | pulado (motivo lock_ocupado, tabela_em_uso, projecao_vazia). completa = 0 pendencias inicial E nenhuma pendencia de venda marcada ha mais de 12 h E dem_venda_produto nao vazia E passada completa de reembolso nas ultimas 6 h E projecao sb_conta (monde.sb_regeneracao) concluida nas ultimas 3 h. promocao = o retorno da promocao feita no mesmo ciclo (so com a chave api). Sem poda (24 linhas/dia).';

-- 4.1 Regeneração: refaz a sombra inteira, set-based (ver spec §2).
CREATE OR REPLACE FUNCTION public.monde_sb_regenerar_demonstrativo()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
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
        ('Descontos da venda',       'Desconto',               -v.desconto),
        ('Descontos da venda',       'Taxa CC DU',             -v.taxa_cc_du),
        ('Descontos da venda',       'Taxa CC RAV',            -v.taxa_cc_rav)
      ) AS l(grupo, descricao, valor)
     WHERE v.data_venda >= c_ini AND v.data_venda < v_fim AND l.valor <> 0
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
     WHERE r.emissao >= c_ini AND r.emissao < v_fim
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
   WHERE v.data_venda >= c_ini AND v.data_venda < v_fim AND pc.id IS NULL;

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

  SELECT count(*)::integer INTO v_misto FROM monde.sb_demonstrativo s WHERE s.bloco = 'misto';

  v_completa := v_pend_ini = 0 AND v_pend_vel = 0 AND v_venda_n > 0
                AND COALESCE(v_passada >= now() - interval '6 hours', false)
                AND COALESCE(v_proj_em >= now() - interval '3 hours', false);

  v_av := jsonb_build_object(
    'categorias_sem_grupo', jsonb_build_object('n', v_sem_cat, 'nomes', v_nomes),
    'itens_sem_catalogo', v_n,
    'pendencias_venda', jsonb_build_object('n', v_pend_n, 'mais_antiga', v_pend_ant, 'inicial', v_pend_ini,
                                           'marcadas_ha_mais_de_12h', v_pend_vel),
    'projecao_sb_conta_em', v_proj_em,
    'tipos_reembolso_desconhecidos', v_desc,
    'ultima_passada_reembolso', v_passada,
    'chaves_mistas', v_misto);

  v_passos := v_passos || jsonb_build_object('avisos', (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer);
  v_ms := (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer;

  INSERT INTO monde.sb_regeneracao_demonstrativo (iniciada_em, concluida_em, ms, situacao, completa, contagens, avisos, passos)
  VALUES (v_t0, clock_timestamp(), v_ms, 'ok', v_completa, v_cont, v_av, v_passos)
  RETURNING id INTO v_id;

  RETURN jsonb_build_object('situacao', 'ok', 'regeneracao_id', v_id, 'ms', v_ms, 'completa', v_completa,
                            'contagens', v_cont, 'avisos', v_av, 'passos', v_passos);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_regenerar_demonstrativo() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_regenerar_demonstrativo() TO service_role;
COMMENT ON FUNCTION public.monde_sb_regenerar_demonstrativo() IS
  'v6.6.4: refaz monde.sb_demonstrativo (sombra do Demonstrativo competencia) so da API, janela 2024-01-01 ate dezembro do ano corrente (SP). (1) categorias: sb_conta x conta_categoria x categoria, nao cancelada/excluida, categoria nao repasse, sem par em dem_regra_exclusao (categoria, tipo da conta), mes = emissao, valor +cc.valor (receita) ou -cc.valor (despesa), grupo = dem_categoria_grupo (descricao, natureza) > financeiro.dim_categoria > Sem grupo, tipo = dem_grupo_tipo > natureza; (2) venda: dem_venda_produto x produto_catalogo (operacao = kind operation): Receitas da venda (Comissao, Over, Taxa DU, Taxa RAV, Taxa de Servico so de nao-operacao, Operacao propria so de operacao) e Descontos da venda (Desconto, Taxa CC DU, Taxa CC RAV), mes = data da venda, linha so se algum item contribuiu <> 0; (3) reembolsos por item (Reembolso Cliente se tipo customer, senao Fornecedor; >= 0 Receitas da venda, < 0 Descontos da venda; mes = emissao); agrega por (competencia, grupo, descricao) com bloco misto. TRUNCATE com lock_timeout 5 s (pulado/tabela_em_uso); projecao vazia => pulado antes de tocar a sombra. Log em sb_regeneracao_demonstrativo com avisos e completa (0 pendencias inicial, nenhuma pendencia de venda marcada ha mais de 12 h, dem_venda_produto nao vazia, passada completa de reembolso nas ultimas 6 h, projecao sb_conta regenerada nas ultimas 3 h). Lock 4017090 (try). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao/cron (service_role).';

-- 4.2 Ciclo horário (pg_cron `monde-sb-demonstrativo`): regenera e, com a chave em api e a regeneração completa, promove.
CREATE OR REPLACE FUNCTION public.monde_sb_ciclo_demonstrativo()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_t0    timestamptz := clock_timestamp();
  v_r     jsonb;
  v_id    bigint;
  v_prom  jsonb := NULL;
  v_comp  boolean;
BEGIN
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    INSERT INTO monde.sb_regeneracao_demonstrativo (iniciada_em, concluida_em, ms, situacao, motivo)
    VALUES (v_t0, clock_timestamp(), (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer, 'pulado', 'lock_ocupado');
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado');
  END IF;

  v_r := public.monde_sb_regenerar_demonstrativo();
  IF v_r ->> 'situacao' IS DISTINCT FROM 'ok' THEN
    INSERT INTO monde.sb_regeneracao_demonstrativo (iniciada_em, concluida_em, ms, situacao, motivo)
    VALUES (v_t0, clock_timestamp(), (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer,
            'pulado', COALESCE(v_r ->> 'motivo', 'regeneracao_nao_ok'));
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', COALESCE(v_r ->> 'motivo', 'regeneracao_nao_ok'));
  END IF;

  v_id := (v_r ->> 'regeneracao_id')::bigint;
  v_comp := COALESCE((v_r ->> 'completa')::boolean, false);

  IF v_comp AND monde.sb_fonte_de('demonstrativo-competencia') = 'api' THEN
    v_prom := monde.sb_promover_demonstrativo(false, false);
    UPDATE monde.sb_regeneracao_demonstrativo g SET promocao = v_prom WHERE g.id = v_id;
  END IF;

  RETURN jsonb_build_object('situacao', 'ok', 'regeneracao_id', v_id, 'completa', v_comp,
                            'ms', (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer,
                            'promocao', v_prom);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_ciclo_demonstrativo() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_ciclo_demonstrativo() TO service_role;
COMMENT ON FUNCTION public.monde_sb_ciclo_demonstrativo() IS
  'v6.6.4: ciclo horario do Demonstrativo (job monde-sb-demonstrativo, minuto 44). Lock 4017090 (ocupado => log pulado); regenera (monde_sb_regenerar_demonstrativo; pulado vira log pulado com o motivo); se ok E completa E a chave demonstrativo-competencia esta em api => monde.sb_promover_demonstrativo(false, false), gravando o retorno na coluna promocao do log. Cron proprio: o monde_sb_ciclo da v6.6.3 nao e tocado. Sem EXCEPTION WHEN OTHERS: erro reverte o ciclo. SEM exigir_acesso no corpo POR DESENHO: cron (service_role).';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 5. Chave (seed), cópia LOGGED, promoção e troca de chave
-- ═════════════════════════════════════════════════════════════════════════════════════

INSERT INTO monde.sb_fonte (base, fonte, alterada_por)
VALUES ('demonstrativo-competencia', 'upload', '0327')
ON CONFLICT (base) DO NOTHING;

-- Mesmas colunas e tipos de raw.demonstrativo_competencia (0255). SEM FK; sem serial (o id vem da promoção).
CREATE TABLE IF NOT EXISTS monde.api_demonstrativo (
  id              bigint        PRIMARY KEY,
  arquivo_origem  text          NOT NULL,
  carregado_em    timestamptz   NOT NULL,
  tipo            text,
  grupo           text          NOT NULL,
  descricao       text          NOT NULL,
  ano             integer       NOT NULL,
  mes             text,
  mes_num         integer       NOT NULL,
  competencia     date          NOT NULL,
  valor           numeric(18,2) NOT NULL
);
CREATE INDEX IF NOT EXISTS api_demonstrativo_ano_idx  ON monde.api_demonstrativo (ano);
CREATE INDEX IF NOT EXISTS api_demonstrativo_comp_idx ON monde.api_demonstrativo (competencia);
CREATE INDEX IF NOT EXISTS api_demonstrativo_par_idx  ON monde.api_demonstrativo (grupo, descricao);
ALTER TABLE monde.api_demonstrativo ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.api_demonstrativo FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.api_demonstrativo IS
  'v6.6.4: copia LOGGED de monde.sb_demonstrativo (promocao: DELETE + INSERT, nunca TRUNCATE) quando a chave demonstrativo-competencia e api; MESMAS colunas e tipos de raw.demonstrativo_competencia (lida pela visao de fonte da 0328). arquivo_origem = api-monde; carregado_em = iniciada_em da regeneracao copiada (o carimbo, D4). SEM FK.';

CREATE TABLE IF NOT EXISTS monde.sb_lista_nominal_dem (
  competencia  date          NOT NULL,
  grupo        text          NOT NULL,
  descricao    text          NOT NULL,
  diferenca    numeric(18,2) NOT NULL,
  motivo       text          NOT NULL,
  origem       text          NOT NULL,
  incluida_em  timestamptz   NOT NULL DEFAULT now(),
  PRIMARY KEY (competencia, grupo, descricao),
  CONSTRAINT sb_lista_nominal_dem_origem_check CHECK (origem IN ('d3_2024_2025', 'causa'))
);
ALTER TABLE monde.sb_lista_nominal_dem ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_lista_nominal_dem FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_lista_nominal_dem IS
  'v6.6.4: lista nominal do Demonstrativo (D3): chave (competencia, grupo, descricao) + a DIFERENCA medida (sombra - upload) que a conferencia aceita ao centavo. origem d3_2024_2025 = diferenca de 2024-2025 mesmo sem causa; causa = de 2026 em diante, so com causa. VAZIA na 0327: a semente entra numa migration da M7, medida em producao. So categoria/linha e valores.';

CREATE TABLE IF NOT EXISTS monde.sb_dem_soma_ano (
  ano        integer     PRIMARY KEY,
  linhas     integer     NOT NULL,
  centavos   bigint      NOT NULL,
  medido_em  timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE monde.sb_dem_soma_ano ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.sb_dem_soma_ano FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.sb_dem_soma_ano IS
  'v6.6.4: foto (D6) das somas por ano FECHADO de monde.api_demonstrativo (linhas e centavos): monde_sb_dem_ano_fechado compara a foto com o vivo e a atualiza. So com a chave em api.';

-- 5.1 Promoção da sombra para api_demonstrativo (interna). Molde: monde.sb_promover_bases (0325).
CREATE OR REPLACE FUNCTION monde.sb_promover_demonstrativo(p_forcar boolean, p_ligar boolean)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  c_base     constant text := 'demonstrativo-competencia';
  v_t0       timestamptz := clock_timestamp();
  v_tp       timestamptz;
  v_hoje     date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_reg      record;
  v_lin      integer;
  v_hash     text;
  v_desde    timestamptz;
  v_ult_lin  integer;
  v_ult_hash text;
  v_achou    boolean;
  v_ok_hoje  boolean;
  v_dec      text;
  v_mot      text;
  v_ms_copia integer;
  v_prov     jsonb;
  v_pares    integer;
  v_sit      text;
BEGIN
  -- Reentrante: o ciclo e a troca de chave já seguram o 4017090 (a sombra é UNLOGGED/TRUNCATE: ninguém regenera enquanto lemos).
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'lock_ocupado');
  END IF;
  -- O MESMO lock da promoção do upload (4017010): ocupado ⇒ upload em curso, nada copiado (o próximo ciclo refaz).
  IF NOT pg_try_advisory_xact_lock(4017010) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'upload_em_curso');
  END IF;

  -- A sombra tem de vir de uma regeneração ok E completa (as leituras estão em dia).
  SELECT g.id, g.iniciada_em, g.completa INTO v_reg
    FROM monde.sb_regeneracao_demonstrativo g
   WHERE g.situacao = 'ok'
   ORDER BY g.id DESC LIMIT 1;
  IF v_reg.id IS NULL OR NOT COALESCE(v_reg.completa, false) THEN
    RETURN jsonb_build_object('situacao', 'pulado', 'motivo', 'sem_regeneracao_completa');
  END IF;

  -- 1. Avalia (só leitura): hash do conteúdo (sem o rótulo de bloco, que não é copiado) e guarda "encolheu".
  SELECT count(*)::integer, md5(COALESCE(string_agg(x.h, '' ORDER BY x.h), ''))
    INTO v_lin, v_hash
    FROM (SELECT md5((to_jsonb(s) - 'bloco')::text) AS h FROM monde.sb_demonstrativo s) x;

  -- Referência: a última promoção ok/sem_mudanca DESDE A ÚLTIMA TROCA DE CHAVE; na 1ª vez, o upload.
  SELECT f.alterada_em INTO v_desde FROM monde.sb_fonte f WHERE f.base = c_base;
  SELECT p.linhas, p.hash INTO v_ult_lin, v_ult_hash
    FROM monde.sb_promocao p
   WHERE p.base = c_base AND p.situacao IN ('ok', 'sem_mudanca')
     AND p.promovida_em >= COALESCE(v_desde, '-infinity'::timestamptz)
   ORDER BY p.id DESC LIMIT 1;
  v_achou := FOUND;
  SELECT EXISTS (SELECT 1 FROM monde.sb_promocao p
                  WHERE p.base = c_base AND p.situacao = 'ok'
                    AND (p.promovida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje) INTO v_ok_hoje;
  IF NOT v_achou THEN
    SELECT count(*)::integer INTO v_ult_lin FROM raw.demonstrativo_competencia;   -- lock 4017010 em mãos: o upload não está em TRUNCATE
    v_ult_hash := NULL;
  END IF;

  IF v_lin = 0 THEN
    v_dec := 'encolheu'; v_mot := 'sombra_vazia';
  ELSIF v_achou AND v_ok_hoje AND v_ult_hash IS NOT DISTINCT FROM v_hash AND NOT COALESCE(p_forcar, false) THEN
    v_dec := 'sem_mudanca';
  ELSIF v_lin < 0.9 * COALESCE(v_ult_lin, 0) THEN
    v_dec := 'encolheu'; v_mot := 'abaixo_de_90_por_cento_da_referencia';
  ELSE
    v_dec := 'copiar';
  END IF;

  -- 2. Cópia (DELETE + INSERT: o leitor vê o retrato anterior até o commit; nunca TRUNCATE numa tabela lida pela visão de fonte).
  IF v_dec = 'copiar' THEN
    v_tp := clock_timestamp();
    DELETE FROM monde.api_demonstrativo WHERE true;   -- pg_safeupdate
    INSERT INTO monde.api_demonstrativo (id, arquivo_origem, carregado_em, tipo, grupo, descricao, ano, mes, mes_num, competencia, valor)
    SELECT (row_number() OVER (ORDER BY s.competencia, s.grupo, s.descricao))::bigint,
           'api-monde', v_reg.iniciada_em, s.tipo, s.grupo, s.descricao, s.ano, s.mes, s.mes_num, s.competencia, s.valor
      FROM monde.sb_demonstrativo s;
    ANALYZE monde.api_demonstrativo;   -- estatística da cópia já no commit (o leitor não planeja contra a tabela de antes)
    v_ms_copia := (EXTRACT(epoch FROM (clock_timestamp() - v_tp)) * 1000)::integer;

    -- 3. Liga a chave (só se a cópia ocorreu) ANTES da derivação de pares.
    IF COALESCE(p_ligar, false) THEN
      INSERT INTO monde.sb_fonte (base, fonte, alterada_em, alterada_por)
      VALUES (c_base, 'api', now(), 'monde_sb_fonte_definir')
      ON CONFLICT (base) DO UPDATE SET fonte = 'api', alterada_em = now(), alterada_por = 'monde_sb_fonte_definir';
    END IF;

    -- 4. Com a chave em api: pares novos vão à bandeja (D5). Os pares vêm de raw até a 0328 repontar o núcleo para a visão de fonte.
    IF monde.sb_fonte_de(c_base) = 'api' THEN
      v_prov := public.provisionar_dre_comp_par__nucleo();
      v_pares := (v_prov ->> 'novos')::integer;
    END IF;
  END IF;

  -- 5. Registro.
  v_sit := CASE v_dec WHEN 'copiar' THEN 'ok' ELSE v_dec END;
  INSERT INTO monde.sb_promocao (base, situacao, linhas, linhas_antes, hash, espelho_ate, regeneracao_id, detalhe, promovida_em)
  VALUES (c_base, v_sit, v_lin, v_ult_lin, v_hash, v_reg.iniciada_em, v_reg.id,
          jsonb_strip_nulls(jsonb_build_object(
            'motivo', v_mot,
            'regeneracao_tabela', 'sb_regeneracao_demonstrativo',
            'ms_copia', v_ms_copia,
            'pares_novos', v_pares,
            'provisionar', v_prov,
            'forcar_copia', COALESCE(p_forcar, false))),
          clock_timestamp());

  RETURN jsonb_strip_nulls(jsonb_build_object(
    'situacao', v_sit, 'motivo', v_mot, 'linhas', v_lin, 'linhas_antes', v_ult_lin, 'pares_novos', v_pares,
    'ms', (EXTRACT(epoch FROM (clock_timestamp() - v_t0)) * 1000)::integer));
END;
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_promover_demonstrativo(boolean, boolean) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_promover_demonstrativo(boolean, boolean) IS
  'v6.6.4: promocao da sombra do Demonstrativo para monde.api_demonstrativo. Try-lock 4017090 e 4017010 (o do upload): ocupado => pulado (lock_ocupado | upload_em_curso). Exige a ultima regeneracao ok E completa (senao pulado/sem_regeneracao_completa). Decide: sombra vazia => encolheu; hash igual ao da ultima promocao ok/sem_mudanca desde a ultima troca de chave E ja houve ok hoje (SP) E nao forcar => sem_mudanca; < 90% da referencia (a ultima promovida; na 1a vez, o upload) => encolheu (vale mesmo com forcar); senao copia (DELETE + INSERT, id = row_number, arquivo_origem api-monde, carregado_em = iniciada_em da regeneracao = o carimbo, D4) + ANALYZE. p_ligar grava a chave api depois da copia. Com a chave em api roda provisionar_dre_comp_par__nucleo e guarda pares_novos no detalhe. Registra em sb_promocao (base demonstrativo-competencia). Devolve {situacao, motivo, linhas, linhas_antes, pares_novos, ms}. Interna: monde_sb_ciclo_demonstrativo e monde.sb_fonte_definir_demonstrativo.';

-- 5.2 Troca de chave do Demonstrativo (interna; chamada por monde_sb_fonte_definir). Molde: o corpo vivo de monde_sb_fonte_definir.
CREATE OR REPLACE FUNCTION monde.sb_fonte_definir_demonstrativo(p_fonte text, p_motivo text, p_forcar boolean)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  c_base    constant text := 'demonstrativo-competencia';
  v_hoje    date := (now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_motivo  text := NULLIF(btrim(COALESCE(p_motivo, '')), '');
  v_atual   text;
  v_pode    jsonb;
  v_forcado boolean := false;
  v_reg     boolean;
  v_promo   jsonb;
  v_res     jsonb;
BEGIN
  IF p_fonte IS NULL OR NOT (p_fonte = ANY (ARRAY['upload', 'api']::text[])) THEN
    RAISE EXCEPTION 'FONTE_INVALIDA: % nao e uma fonte (upload, api)', p_fonte USING ERRCODE = '22023';
  END IF;

  -- Ordem única de locks (a do ciclo): 4017090 primeiro, depois 4017010. Nunca espera.
  IF NOT pg_try_advisory_xact_lock(4017090) THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'lock_ocupado');
  END IF;

  v_atual := monde.sb_fonte_de(c_base);
  IF v_atual = p_fonte THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'ja_em_' || p_fonte);
  END IF;

  IF p_fonte = 'api' THEN
    v_pode := public.monde_sb_pode_ligar(c_base);
    IF NOT (v_pode ->> 'pode')::boolean THEN
      IF NOT COALESCE(p_forcar, false) THEN
        RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'criterio_nao_atendido', 'criterio', v_pode);
      ELSIF v_motivo IS NULL THEN
        RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'forcar_exige_motivo', 'criterio', v_pode);
      END IF;
      v_forcado := true;
    END IF;

    -- A sombra tem de ser de HOJE (SP): regeneração ok E completa.
    SELECT EXISTS (SELECT 1 FROM monde.sb_regeneracao_demonstrativo r
                    WHERE r.situacao = 'ok' AND r.completa
                      AND (r.concluida_em AT TIME ZONE 'America/Sao_Paulo')::date = v_hoje) INTO v_reg;
    IF NOT v_reg THEN
      RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'sem_regeneracao_ok_hoje', 'criterio', v_pode);
    END IF;

    -- Cópia + liga a chave + derivação de pares, NA MESMA transação (a guarda "encolheu" vale mesmo com forçar; copia mesmo com hash igual).
    v_promo := monde.sb_promover_demonstrativo(true, true);
    IF v_promo ->> 'situacao' IS DISTINCT FROM 'ok' THEN
      RETURN jsonb_build_object('situacao', 'recusado',
                                'motivo', 'promocao_' || COALESCE(v_promo ->> 'situacao', 'nao_executada'),
                                'promocao', v_promo, 'criterio', v_pode);
    END IF;

    INSERT INTO monde.sb_fonte_troca (base, de, para, motivo, forcado, criterio, resultado)
    VALUES (c_base, v_atual, 'api', v_motivo, v_forcado, v_pode, v_promo);
    RETURN jsonb_build_object('situacao', 'ok', 'base', c_base, 'de', v_atual, 'para', 'api',
                              'forcado', v_forcado, 'promocao', v_promo);
  END IF;

  -- Volta a upload: crua não vazia (rederivar de uma crua vazia apagaria o que a tela lê), lock do upload em try, grava a chave e
  -- provisiona os pares a partir do raw.
  IF NOT pg_try_advisory_xact_lock(4017010) THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'upload_em_curso');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM raw.demonstrativo_competencia) THEN
    RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'upload_vazio');
  END IF;

  INSERT INTO monde.sb_fonte (base, fonte, alterada_em, alterada_por)
  VALUES (c_base, 'upload', now(), 'monde_sb_fonte_definir')
  ON CONFLICT (base) DO UPDATE SET fonte = 'upload', alterada_em = now(), alterada_por = 'monde_sb_fonte_definir';

  v_res := jsonb_build_object('derivacao', 'provisionar_dre_comp_par__nucleo',
                              'resultado', public.provisionar_dre_comp_par__nucleo());

  INSERT INTO monde.sb_fonte_troca (base, de, para, motivo, forcado, criterio, resultado)
  VALUES (c_base, v_atual, 'upload', v_motivo, false, NULL, v_res);
  RETURN jsonb_build_object('situacao', 'ok', 'base', c_base, 'de', v_atual, 'para', 'upload', 'rederivacao', v_res);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION monde.sb_fonte_definir_demonstrativo(text, text, boolean) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.sb_fonte_definir_demonstrativo(text, text, boolean) IS
  'v6.6.4: troca de chave da base demonstrativo-competencia (chamada por monde_sb_fonte_definir). Fonte valida; try 4017090; ja na fonte => recusado. Para api: monde_sb_pode_ligar OU (p_forcar E motivo, registrado), regeneracao ok E completa hoje (SP), monde.sb_promover_demonstrativo(true, true) tem de voltar ok (copia, liga a chave e provisiona pares na mesma transacao), so entao grava sb_fonte_troca. Para upload: try 4017010 (upload em curso => recusado), crua nao vazia, grava a chave, provisionar_dre_comp_par__nucleo e sb_fonte_troca. Recusa devolve {situacao: recusado, motivo} sem mudar a chave. Interna.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 6. Conferência diária (sombra × upload), foto D6 e promoções com par novo
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 6.1 Só leitura. Sombra (última regeneração ok) × upload (raw.demonstrativo_competencia), FULL JOIN na chave, ausente = 0.
--     EM TODA situação o envelope traz `regeneracao: {agora, ultima_completa_em}` (o TS o retira antes de gravar a conferência).
CREATE OR REPLACE FUNCTION public.monde_sb_conferir_demonstrativo()
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $fn$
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
    -- categoria em trânsito: conta × categoria cuja conta mudou (ou foi excluída) depois do corte
    SELECT DISTINCT date_trunc('month', s.emissao::timestamp)::date AS competencia, btrim(ct.descricao) AS descricao
      FROM monde.sb_conta s
      JOIN monde.conta_categoria cc ON cc.conta_id = s.id
      JOIN monde.categoria ct       ON ct.id = cc.categoria_id
     WHERE (s.atualizado_em > v_corte OR s.excluida_em > v_corte) AND s.emissao IS NOT NULL
  ), tv AS MATERIALIZED (
    -- venda em trânsito: dia pendente no mês, ou item do mês lido depois do corte
    SELECT date_trunc('month', p.data::timestamp)::date AS competencia FROM monde.dem_venda_pendencia p
    UNION
    SELECT date_trunc('month', v.data_venda::timestamp)::date FROM monde.dem_venda_produto v WHERE v.lido_em > v_corte
  ), tr AS MATERIALIZED (
    -- reembolso em trânsito: item do mês que mudou depois do corte
    SELECT DISTINCT date_trunc('month', r.emissao::timestamp)::date AS competencia
      FROM monde.dem_reembolso r WHERE r.mudou_em > v_corte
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
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_conferir_demonstrativo() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_conferir_demonstrativo() TO service_role;
COMMENT ON FUNCTION public.monde_sb_conferir_demonstrativo() IS
  'v6.6.4: SO LEITURA. Sombra (monde.sb_demonstrativo, da ultima regeneracao ok) x upload (raw.demonstrativo_competencia), FULL JOIN em (competencia, grupo, descricao), ausente = 0, diferenca = sombra - upload, |dif| >= 0,005. Corte = LEAST(iniciada_em da regeneracao, max(carregado_em) do upload) - 30 min. Classe, nesta ordem: lista_nominal (chave em sb_lista_nominal_dem com a MESMA diferenca ao centavo); em_transito (insumo da linha mudou depois do corte: conta x categoria com atualizado_em/excluida_em > corte; venda: dia pendente no mes ou item do mes lido depois do corte; reembolso: item do mes com mudou_em > corte); real (o resto; sem tolerancia em R$). Devolve {situacao, janela, contagens, divergentes: [{chave AAAA-MM|grupo|descricao, grao dem_linha_mes, mes, classe, lista_nominal, valor_upload, valor_sombra, diferenca}], truncado, regeneracao: {agora, ultima_completa_em}}: ate 500, reais primeiro e depois por |dif| decrescente. A chave regeneracao vem em TODA situacao (o chamador a retira antes de monde_sb_conferencia_gravar). Sem sombra/upload: situacao sem_sombra | sem_upload; lock da sombra ou do upload ocupado: pulado (motivo lock_ocupado | upload_em_curso). Le sob os locks compartilhados 4017090 e 4017010. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

-- 6.2 D6: soma por ANO FECHADO de api_demonstrativo × a foto anterior. Só com a chave em api.
--     Cada item de `alterados`: {ano, antes: {linhas, centavos}, depois: {linhas, centavos}} (centavos = round(sum(valor) * 100)).
CREATE OR REPLACE FUNCTION public.monde_sb_dem_ano_fechado()
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $fn$
DECLARE
  v_ano  integer := EXTRACT(year FROM (now() AT TIME ZONE 'America/Sao_Paulo')::date)::integer;
  v_prim boolean;
  v_alt  jsonb;
BEGIN
  IF monde.sb_fonte_de('demonstrativo-competencia') IS DISTINCT FROM 'api' THEN
    RETURN jsonb_build_object('situacao', 'upload');
  END IF;

  v_prim := NOT EXISTS (SELECT 1 FROM monde.sb_dem_soma_ano);

  -- Ano que já tinha foto e hoje difere (ou sumiu). Ano sem foto (acabou de fechar) não é alteração: só é fotografado.
  WITH atual AS (
    SELECT a.ano, count(*)::integer AS linhas, round(sum(a.valor) * 100)::bigint AS centavos
      FROM monde.api_demonstrativo a
     WHERE a.ano < v_ano
     GROUP BY a.ano
  ), dif AS (
    SELECT f.ano,
           jsonb_build_object('linhas', f.linhas, 'centavos', f.centavos) AS antes,
           jsonb_build_object('linhas', COALESCE(a.linhas, 0), 'centavos', COALESCE(a.centavos, 0)) AS depois
      FROM monde.sb_dem_soma_ano f
      LEFT JOIN atual a ON a.ano = f.ano
     WHERE f.linhas IS DISTINCT FROM COALESCE(a.linhas, 0) OR f.centavos IS DISTINCT FROM COALESCE(a.centavos, 0)
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object('ano', z.ano, 'antes', z.antes, 'depois', z.depois) ORDER BY z.ano), '[]'::jsonb)
    INTO v_alt
    FROM dif z;

  -- Atualiza a foto: anos fechados de hoje; ano da foto que sumiu vira zero (para o alarme não repetir todo dia).
  INSERT INTO monde.sb_dem_soma_ano AS f (ano, linhas, centavos, medido_em)
  SELECT a.ano, count(*)::integer, round(sum(a.valor) * 100)::bigint, now()
    FROM monde.api_demonstrativo a
   WHERE a.ano < v_ano
   GROUP BY a.ano
  ON CONFLICT (ano) DO UPDATE SET linhas = EXCLUDED.linhas, centavos = EXCLUDED.centavos, medido_em = EXCLUDED.medido_em;

  UPDATE monde.sb_dem_soma_ano f
     SET linhas = 0, centavos = 0, medido_em = now()
   WHERE NOT EXISTS (SELECT 1 FROM monde.api_demonstrativo a WHERE a.ano = f.ano AND a.ano < v_ano)
     AND (f.linhas <> 0 OR f.centavos <> 0);

  RETURN jsonb_build_object(
    'situacao', CASE WHEN v_prim THEN 'primeira_foto' WHEN jsonb_array_length(v_alt) > 0 THEN 'alterado' ELSE 'ok' END,
    'alterados', v_alt);
END;
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_dem_ano_fechado() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_dem_ano_fechado() TO service_role;
COMMENT ON FUNCTION public.monde_sb_dem_ano_fechado() IS
  'v6.6.4 (D6): so com a chave demonstrativo-competencia em api. Somas por ano FECHADO (ano < ano corrente SP) de monde.api_demonstrativo (linhas integer e centavos bigint = round(sum(valor)*100)) x a foto em monde.sb_dem_soma_ano; devolve {situacao: primeira_foto | ok | alterado, alterados: [{ano, antes: {linhas, centavos}, depois: {linhas, centavos}}]} e atualiza a foto (a 1a vez so fotografa; ano que acabou de fechar so e fotografado). Com a chave em upload: {situacao: upload} (o alarme do upload segue no caminho da carga). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

-- 6.3 Promoções da base com par novo (para o e-mail da bandeja, D5).
CREATE OR REPLACE FUNCTION public.monde_dem_promocoes_desde(p_id bigint)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $fn$
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', p.id, 'promovida_em', p.promovida_em,
                                               'pares_novos', (p.detalhe ->> 'pares_novos')::integer) ORDER BY p.id), '[]'::jsonb)
    FROM monde.sb_promocao p
   WHERE p.base = 'demonstrativo-competencia'
     AND p.id > COALESCE(p_id, 0)
     AND COALESCE((p.detalhe ->> 'pares_novos')::integer, 0) > 0
$fn$;
REVOKE EXECUTE ON FUNCTION public.monde_dem_promocoes_desde(bigint) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_dem_promocoes_desde(bigint) TO service_role;
COMMENT ON FUNCTION public.monde_dem_promocoes_desde(bigint) IS
  'v6.6.4 (D5): promocoes da base demonstrativo-competencia com pares_novos > 0 e id > p_id (NULL = 0): [{id, promovida_em, pares_novos}] em ordem de id. Para o e-mail da bandeja. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 7. Costuras na v6.6.3 — CREATE OR REPLACE a partir do CORPO VIVO de produção (17/12). Só o trecho marcado `-- 0327:`.
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 7.1 monde_sb_fonte_definir: SÓ a primeira instrução do corpo (delegação da base nova).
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
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_fonte_definir(text, text, text, boolean) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_fonte_definir(text, text, text, boolean) TO service_role;
COMMENT ON FUNCTION public.monde_sb_fonte_definir(text, text, text, boolean) IS
  'v6.6.3 (M6b): ato do Yan (script service_role). Para api: exige monde_sb_pode_ligar OU (p_forcar E motivo nao vazio, registrado), regeneracao ok hoje (SP) do tipo da base; copia a sombra, liga a chave e deriva na MESMA transacao (guarda encolheu vale mesmo com forcar; copia mesmo com hash igual); so entao grava sb_fonte_troca. Para upload: grava a chave e rederiva das cruas (fluxo/Operacao). Recusa devolve {situacao: recusado, motivo} sem mudar nada. Locks: 4017090 primeiro, depois 4017050/4017040 (sempre try). 0327: a base demonstrativo-competencia (6a) e delegada a monde.sb_fonte_definir_demonstrativo (mesmas regras de forcar/motivo; sombra e crua proprias; lock do upload 4017010 em try). SEM exigir_acesso no corpo POR DESENHO: service_role.';

-- 7.2 monde_sb_pode_ligar: SÓ v_bases, v_sb, o bloco do Demonstrativo e a falha fechada de v_pode.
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
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_pode_ligar(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_pode_ligar(text) TO service_role;
COMMENT ON FUNCTION public.monde_sb_pode_ligar(text) IS
  'v6.6.3 (M6b): criterio D2 para ligar a base (chave api), com evidencias: {base, pode, janela:{inicio,fim,dias:14}, criterios:[{nome, ok, evidencia}]}. Janela = 14 dias SP encerrados ontem. Sombra (sb_conferencia/sb_divergencia): conferencia ok em cada dia; nenhum real fora da lista nominal visto na janela; ultima conferencia ok (hoje ou ontem, nao truncada) sem divergencia alem de em_transito/lista_nominal. Espelho (contas_conferencia): execucao completa em cada dia; nenhum real nao explicado (lista nominal) na janela; ultima completa sem nao_classificadas/atrasadas/real. Movimentacao: 0 linhas provisorias na sombra. Operacao: reprova com d12_resolvida (constante c_d12_aberta). Nao deriva: fato-sombra igual ao centavo SO nos meses fechados (a conferencia nao grava esse corte). Le a sombra sob o lock compartilhado 4017090 (reentrante dentro de monde_sb_fonte_definir). 0327: 6a base demonstrativo-competencia (conferencia da sombra = demonstrativo; os 3 criterios de sombra valem como estao) + criterios proprios dem_meses_fechados_ao_centavo (ultima conferencia ok, de hoje ou ontem, nao truncada, sem divergencia fora da lista nominal em mes anterior ao corrente SP) e dem_leituras_completas (ultima regeneracao ok completa de hoje SP); e a decisao pode agora FALHA FECHADA (exige ao menos um criterio e nenhum reprovado ou com ok nulo). SEM exigir_acesso no corpo POR DESENHO: service_role.';

-- 7.3 fonte_bases: SÓ a 6ª linha.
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
$function$;
REVOKE EXECUTE ON FUNCTION public.fonte_bases() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.fonte_bases() TO authenticated, service_role;
GRANT  EXECUTE ON FUNCTION public.fonte_bases() TO verificador;
COMMENT ON FUNCTION public.fonte_bases() IS
  'v6.6.3 (M6b): fonte vigente das bases, em ordem fixa (lancamentos-movimentacao, lancamentos-aberto, contas-receber, lancamentos-centro-custo, lancamentos-operacao e, desde a 0327, demonstrativo-competencia): [{base, fonte, espelho_ate, promovida_em}]. espelho_ate/promovida_em = os da ultima promocao ok/sem_mudanca quando a fonte e api; null quando upload (D3: carimbo Atualizado as HH:MM · API Monde). Qualquer usuario ativo (app.exigir_acesso(NULL) inline). Rapida: uma leitura indexada por base.';

-- 7.4 monde_sb_conferencia_gravar: SÓ aceita a base `demonstrativo` (lista e mensagem).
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
$function$;
REVOKE EXECUTE ON FUNCTION public.monde_sb_conferencia_gravar(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_conferencia_gravar(text, jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_sb_conferencia_gravar(text, jsonb) IS
  'v6.6.3: grava a execucao em sb_conferencia e faz upsert de cada divergente em sb_divergencia (primeira_em preservada, execucoes + 1; classe validada no corpo: em_transito, real, provisoria, lista_nominal, nao_classificada, agregado, sem_operacao). Base fluxo|centro|contas-receber|operacao|demonstrativo (0327: + demonstrativo). Promocao da 3a execucao (regra do ADR-0187 item 4, como na 0313) so com tentativa de prova: item nao_classificada com numero => se a linha existente esta aberta e real, continua real (contador mantido); senao execucoes_sem_prova = base (da linha aberta; resolvida/nova = 0) + 1 se o item traz prova_tentada = true, e ao chegar a 3 grava real; qualquer outra classe zera o contador. Marca resolvida_em (e zera o contador) nas chaves da base que nao vieram — exceto se a execucao veio truncada ou nao-ok. Retorna tambem por_classe, reais, reais_novos, promovidas e reais_sem_prova. Idempotente por INSERT ... ON CONFLICT. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role), protegida so por GRANT, service_role-only.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 8. Agenda — o ciclo do Demonstrativo (ATIVO). Idempotente ao reaplicar.
--    Minuto 44: livre no mapa do ADR-0187 (incremental 0/15/30/45, vendas-produto 7/22/37/52, contas 10/25/40/55, monde-sb-ciclo 14).
--    `statement_timeout` de 5 min no comando: o default do banco é 120 s e a regeneração + promoção cabem em segundos.
-- ═════════════════════════════════════════════════════════════════════════════════════

SELECT cron.unschedule('monde-sb-demonstrativo')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'monde-sb-demonstrativo');

SELECT cron.schedule(
  'monde-sb-demonstrativo',
  '44 * * * *',
  $cron$
    SET statement_timeout = '5min';
    SELECT public.monde_sb_ciclo_demonstrativo();
  $cron$
);

-- DOWN da agenda (comentario de LINHA — precedente 0236): SELECT cron.unschedule('monde-sb-demonstrativo');
