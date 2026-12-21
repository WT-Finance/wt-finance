-- ---------------------------------------------------------------------------
-- 0332 — feat(v6.6.5): Pessoas pela API — espelho de /people com lista fechada (D2), cache de cidades, webhook people.*
--        (D4), vínculo do Cadastro por id (D7), conferência upload × API (D5) e chave de fonte `pessoas` em upload.
--        Schemas `monde` e `app` / RPCs `public.monde_*` (service_role) e `public.faturamento_*` (authenticated, gate
--        financeiro/faturamento-corp).
--
-- DECISÕES (briefing APROVADO da v6.6.5, §4-bis; sondagem M2 em docs/specs/v6-6-5-desenho.md):
--   • D2: só as 17 colunas do upload + id, código, tipo e data de criação. NUNCA passaporte, nascimento, gênero, nome da
--     mãe, cartão, anexo, foto, contato ou payload cru. IE só de PJ (em PF o rg_ie é RG).
--   • D4: webhook people.changed/people.deleted só marca a pessoa para releitura (o corpo nunca é guardado).
--   • D5: conferência dos nomes faturados + Cadastro com par; vínculo diferente do upload é classe própria (não trava).
--   • D6: regra de homônimo (documento+endereço+CEP primeiro, depois a mais recente) SÓ atrás da chave.
--   • D7: vínculo auto (nome normalizado acha 1 pessoa) + manual (aba Cadastro, documento parcial); o faturamento só cruza
--     pelo vínculo com a chave em api; o nome dos documentos segue o da planilha.
--
-- O QUE FAZ:
--   1. `monde.pessoa_api` (+ `pessoa_visto` UNLOGGED), `monde.cidade`, `monde.pessoa_pendencia`; `app.cliente_pessoa_vinculo`
--      (chave = app.norm_nome(empresa): sobrevive à reimportação do Cadastro e ao "Apagar todos").
--   2. Carga (service_role): `monde_pessoa_gravar`, `monde_pessoa_fechar_passada` (guarda "encolheu", 2 faltas = saiu,
--      refaz o vínculo automático), `monde_pessoa_aplicar`/`monde_pessoa_pendencias` (webhook), `monde_cidade_gravar`/
--      `monde_cidade_pendentes`. Interna `monde.pessoa_upsert`: lista fechada de chaves, grava só novo/mudado.
--   3. `monde.pessoa_resolver` + `monde.pessoa_como_upload`: o que o faturamento recebe com a chave em api, no formato do
--      upload e sob o nome consultado. `public.buscar_pessoas` ramifica pela chave; o ramo upload fica IDÊNTICO.
--   4. Aba Cadastro: `faturamento_pessoa_candidatos` (máx. 20, documento parcial), `faturamento_vinculos`,
--      `faturamento_vinculo_definir` (manual; NULL desfaz).
--   5. `monde_sb_conferir_pessoas` (o TS grava por `monde_sb_conferencia_gravar('pessoas', …)`); chave da divergência SEM
--      nome nem documento ('p:' || md5 do nome normalizado), número = código do Monde.
--   6. Chave `pessoas` em `monde.sb_fonte` (nasce em upload); `monde_sb_fonte_definir` despacha para
--      `monde.sb_fonte_definir_pessoas`; `monde_sb_pode_ligar` ganha os critérios da D5; `fonte_bases` ganha a 7ª linha;
--      `monde_sb_conferencia_gravar` aceita a base `pessoas` e as classes `vinculo_manual`/`vinculo_auto`;
--      `monde_webhook_registrar` aceita people.* (e só marca `dem_reemb_webhook_desde` em refunds.*).
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • `SET LOCAL lock_timeout = '10s'`. CREATE TABLE (5 novas, 1 delas UNLOGGED) + índices em tabela NOVA, INSERT de 1 linha
--     em `monde.sb_fonte` e de 1 chave em `monde.ingest_control` (ambos ON CONFLICT DO NOTHING), CREATE OR REPLACE FUNCTION
--     (corpos = catálogo VIVO de 21/12 via pg_get_functiondef + as linhas marcadas `0332`, nas 6 funções que existiam),
--     funções NOVAS, REVOKE/GRANT, COMMENT, 1 job novo em cron.job (inativo). Nenhum DDL remove ou reescreve objeto; nenhum UPDATE/DELETE top-level em dado
--     existente. O CHECK de `app.cliente_pessoa_vinculo.origem` nasce com a tabela.
--   • RETROCOMPATÍVEL: assinaturas inalteradas; `buscar_pessoas` com a chave em upload (estado em que nasce) devolve o mesmo
--     de antes; nenhuma tela muda até a M6 (aba Cadastro) e nenhum dado de faturamento muda até o Yan ligar a chave.
--   • Processo `monde-pessoas` do vigia NÃO entra aqui: ampliar o CHECK de `ingestao.execucao` é destrutivo e vai no patch
--     que o Yan roda em TTY (junto do DELETE das 5 linhas da lista nominal — D10).
--   • Cron `monde-pessoas` (1/16/31/46, molde 0313) nasce INATIVO; `monde_pessoa_cron_definir(true)` só depois do deploy.
--     O registro da execução no vigia depende do patch destrutivo 0333 (processo `monde-pessoas` no CHECK de
--     ingestao.execucao): sem ele o tick roda igual, só não aparece no log de execuções.
--   • `monde_pessoa_*`, `monde_cidade_*` e `monde_sb_conferir_pessoas` NÃO têm `app.exigir_acesso` POR DESENHO (chamada de
--     máquina via service_role, protegidas por GRANT — molde 0327/0331); as `faturamento_*` (aba Cadastro) têm.
--   • DOWN (manual): `supabase/patches/0332-rollback-corpos-vivos.sql` (os 6 corpos anteriores; FORA de
--     `supabase/migrations/`). Objetos novos ficam inertes sem quem os chame.
-- ---------------------------------------------------------------------------

-- ALTER/CREATE pedem lock: falha rápido em vez de enfileirar atrás de um tick.
SET LOCAL lock_timeout = '10s';

-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- 1. Espelho de Pessoas (D2: lista FECHADA — nada de passaporte, nascimento, gênero, nome da mãe, cartão, anexo, foto,
--    contato, observação; e nada de payload cru). RG de PF (rg_ie) NÃO entra: a coluna de IE só aceita PJ.
-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS monde.pessoa_api (
  id                   uuid         PRIMARY KEY,
  codigo               bigint,
  tipo                 text,
  nome                 text         NOT NULL,
  razao_social         text,
  documento            text,
  email                text,
  telefone             text,
  celular              text,
  endereco             text,
  numero               text,
  complemento          text,
  bairro               text,
  cep                  text,
  cidade_id            uuid,
  inscricao_estadual   text,
  inscricao_municipal  text,
  criado_em            timestamptz,
  passada              bigint,
  lido_em              timestamptz  NOT NULL DEFAULT now(),
  mudou_em             timestamptz  NOT NULL DEFAULT now(),
  faltas               smallint     NOT NULL DEFAULT 0
);
CREATE INDEX IF NOT EXISTS pessoa_api_nome_idx      ON monde.pessoa_api (nome);
CREATE INDEX IF NOT EXISTS pessoa_api_norm_nome_idx ON monde.pessoa_api (app.norm_nome(nome));
CREATE INDEX IF NOT EXISTS pessoa_api_documento_idx ON monde.pessoa_api (documento) WHERE documento IS NOT NULL;
CREATE INDEX IF NOT EXISTS pessoa_api_cidade_idx    ON monde.pessoa_api (cidade_id) WHERE cidade_id IS NOT NULL;
ALTER TABLE monde.pessoa_api ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.pessoa_api FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.pessoa_api IS
  'v6.6.5 (0332, D2): espelho de /people do Monde com lista FECHADA de colunas — as 17 do upload (cidade/UF/pais pelo id de cidade) + id, codigo, tipo (person_kind) e criado_em. Nunca passaporte, nascimento, genero, nome da mae, cartao, anexo, foto, contato ou payload cru (teste estatico lista-fechada-pessoa-api). documento e cep so digitos; inscricao_estadual so de PJ (em PF o rg_ie e RG). Escrita so por monde.pessoa_upsert (gravar/aplicar); item igual nao e tocado. mudou_em = instante em que a mudanca foi VISTA (a API nao tem data de alteracao).';
COMMENT ON COLUMN monde.pessoa_api.faltas IS
  'Passadas completas seguidas sem a pessoa na lista. 2 = saiu (apagada no fechamento). Zera quando volta ou quando o webhook a confirma.';

CREATE UNLOGGED TABLE IF NOT EXISTS monde.pessoa_visto (
  passada  bigint  NOT NULL,
  id       uuid    NOT NULL,
  PRIMARY KEY (passada, id)
);
ALTER TABLE monde.pessoa_visto ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.pessoa_visto FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.pessoa_visto IS
  'v6.6.5 (0332): pessoas vistas na passada em curso (mesmo desenho de monde.dem_reembolso_visto). UNLOGGED: esvaziada por crash => o fechamento cai na guarda "encolheu" se perdeu mais de 10% (nada e apagado).';

CREATE TABLE IF NOT EXISTS monde.cidade (
  id       uuid         PRIMARY KEY,
  nome     text,                                 -- NULL = o Monde devolveu 404 (cidade ausente); relida após 7 dias
  ibge     text,
  uf       text,
  pais     text,
  lido_em  timestamptz  NOT NULL DEFAULT now()
);
ALTER TABLE monde.cidade ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.cidade FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.cidade IS
  'v6.6.5 (0332): cache de /cities/{id} do Monde (uf = state.acronym, pais = country.name, como no upload). Preenchido aos poucos pelo tick de Pessoas; cidade ainda nao lida fica vazia na pessoa, nunca errada.';

CREATE TABLE IF NOT EXISTS monde.pessoa_pendencia (
  id          uuid         PRIMARY KEY,
  evento      text         NOT NULL,
  marcado_em  timestamptz  NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS pessoa_pendencia_marcado_idx ON monde.pessoa_pendencia (marcado_em, id);
ALTER TABLE monde.pessoa_pendencia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.pessoa_pendencia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.pessoa_pendencia IS
  'v6.6.5 (0332, D4): pessoas avisadas pelo webhook people.changed/people.deleted e ainda nao relidas (GET /people/{id}). So o id: o corpo do aviso nunca e guardado.';

-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- 2. Vínculo do Cadastro de Clientes com a pessoa do Monde (D7). Chave = app.norm_nome(empresa): a importação do Cadastro
--    apaga e recria as linhas com id novo, e o vínculo tem de sobreviver a ela e ao "Apagar todos".
-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
CREATE TABLE IF NOT EXISTS app.cliente_pessoa_vinculo (
  chave         text         PRIMARY KEY,
  pessoa_id     uuid         NOT NULL,
  origem        text         NOT NULL CHECK (origem IN ('auto', 'manual')),
  definido_por  uuid,
  definido_em   timestamptz  NOT NULL DEFAULT now()
);
ALTER TABLE app.cliente_pessoa_vinculo ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON app.cliente_pessoa_vinculo FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE app.cliente_pessoa_vinculo IS
  'v6.6.5 (0332, D7): vinculo cliente do Cadastro -> pessoa do Monde. chave = app.norm_nome(empresa) (sobrevive a reimportacao e ao Apagar todos). origem auto = nome normalizado acha exatamente 1 pessoa (refeito a cada passada completa; nunca sobrescreve manual); manual = escolha na aba Cadastro (faturamento_vinculo_definir). So vale para o faturamento com a chave pessoas em api (D7 x chave).';

-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- 3. Chave de fonte `pessoas` (nasce em upload) e controle da passada.
-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
INSERT INTO monde.sb_fonte (base, fonte, alterada_em, alterada_por)
VALUES ('pessoas', 'upload', now(), '0332')
ON CONFLICT (base) DO NOTHING;

INSERT INTO monde.ingest_control (chave, valor, atualizado_em)
VALUES ('pessoa_passada', '1', now())
ON CONFLICT (chave) DO NOTHING;

-- M1 do revisor-db: monde_cidade_pendentes e a aba Cadastro procuram vínculo por pessoa.
CREATE INDEX IF NOT EXISTS ix_cliente_pessoa_vinculo_pessoa ON app.cliente_pessoa_vinculo (pessoa_id);

-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- 4. Carga de Pessoas (service_role; o tick `pessoas` da rota /api/monde/ingest)
-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION monde.pessoa_upsert(p_itens jsonb, p_passada bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
-- 0332: validação + escrita SÓ do que é novo ou mudou (molde de monde.dem_reembolso_upsert, 0331). Interna: chamada por
-- monde_pessoa_gravar (passada) e monde_pessoa_aplicar (webhook), que já seguram o advisory lock de monde.pessoa_api.
-- Lista FECHADA de chaves (D2): qualquer outra chave (passaporte, nascimento, ...) RECUSA o lote inteiro.
DECLARE
  v_pos     bigint;
  v_campo   text;
  v_receb   integer;
  v_novos   integer;
  v_mudados integer;
BEGIN
  IF p_passada IS NULL THEN
    RAISE EXCEPTION 'PASSADA_OBRIGATORIA: monde.pessoa_upsert exige p_passada' USING ERRCODE = '22023';
  END IF;
  IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: p_itens deve ser um array json' USING ERRCODE = '22023';
  END IF;
  IF jsonb_array_length(p_itens) > 1000 THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: no maximo 1000 itens por chamada' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_itens) AS x WHERE jsonb_typeof(x) <> 'object') THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: todo elemento de p_itens deve ser um objeto json' USING ERRCODE = '22023';
  END IF;

  SELECT t.pos, k
    INTO v_pos, v_campo
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_object_keys(t.x) AS k
   WHERE k <> ALL (ARRAY['id', 'codigo', 'tipo', 'nome', 'razao_social', 'documento', 'email', 'telefone', 'celular',
                         'endereco', 'numero', 'complemento', 'bairro', 'cep', 'cidade_id', 'inscricao_estadual',
                         'inscricao_municipal', 'criado_em']::text[])
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'CHAVE_DESCONHECIDA: item % traz a chave "%", que nao e gravavel em monde.pessoa_api', v_pos, v_campo
      USING ERRCODE = '22023';
  END IF;

  -- id e cidade_id validados como texto ANTES do cast (uuid inválido não vira erro opaco 22P02); nome obrigatório.
  SELECT t.pos,
         CASE
           WHEN (t.x ->> 'id') IS NULL OR (t.x ->> 'id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN 'id'
           WHEN NULLIF(btrim(t.x ->> 'nome'), '') IS NULL THEN 'nome'
           WHEN (t.x ->> 'cidade_id') IS NOT NULL
                AND (t.x ->> 'cidade_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN 'cidade_id'
           WHEN (t.x ->> 'codigo') IS NOT NULL AND (t.x ->> 'codigo') !~ '^[0-9]{1,15}$' THEN 'codigo'
           ELSE 'criado_em'
         END
    INTO v_pos, v_campo
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE (t.x ->> 'id') IS NULL OR (t.x ->> 'id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      OR NULLIF(btrim(t.x ->> 'nome'), '') IS NULL
      OR ((t.x ->> 'cidade_id') IS NOT NULL
          AND (t.x ->> 'cidade_id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$')
      OR ((t.x ->> 'codigo') IS NOT NULL AND (t.x ->> 'codigo') !~ '^[0-9]{1,15}$')
      OR ((t.x ->> 'criado_em') IS NOT NULL AND pg_input_is_valid(t.x ->> 'criado_em', 'timestamptz') = false)
   ORDER BY t.pos
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'ITEM_INVALIDO: item % sem o campo obrigatorio (ou com formato errado) %', v_pos, v_campo
      USING ERRCODE = '22023';
  END IF;

  -- Normalização única: texto vazio => NULL; documento/CEP só dígitos; IE só de PJ (em PF o rg_ie é RG — D2).
  -- Mesmo id repetido no lote: vale o ÚLTIMO.
  WITH e AS (
    SELECT DISTINCT ON ((t.x ->> 'id')::uuid)
           (t.x ->> 'id')::uuid                                                         AS id,
           (t.x ->> 'codigo')::bigint                                                   AS codigo,
           NULLIF(btrim(t.x ->> 'tipo'), '')                                            AS tipo,
           btrim(t.x ->> 'nome')                                                        AS nome,
           NULLIF(btrim(t.x ->> 'razao_social'), '')                                    AS razao_social,
           NULLIF(regexp_replace(COALESCE(t.x ->> 'documento', ''), '[^0-9]', '', 'g'), '') AS documento,
           NULLIF(btrim(t.x ->> 'email'), '')                                           AS email,
           NULLIF(btrim(t.x ->> 'telefone'), '')                                        AS telefone,
           NULLIF(btrim(t.x ->> 'celular'), '')                                         AS celular,
           NULLIF(btrim(t.x ->> 'endereco'), '')                                        AS endereco,
           NULLIF(btrim(t.x ->> 'numero'), '')                                          AS numero,
           NULLIF(btrim(t.x ->> 'complemento'), '')                                     AS complemento,
           NULLIF(btrim(t.x ->> 'bairro'), '')                                          AS bairro,
           NULLIF(regexp_replace(COALESCE(t.x ->> 'cep', ''), '[^0-9]', '', 'g'), '')   AS cep,
           (t.x ->> 'cidade_id')::uuid                                                  AS cidade_id,
           CASE WHEN btrim(t.x ->> 'tipo') = 'company' THEN NULLIF(btrim(t.x ->> 'inscricao_estadual'), '') END
                                                                                        AS inscricao_estadual,
           NULLIF(btrim(t.x ->> 'inscricao_municipal'), '')                             AS inscricao_municipal,
           (t.x ->> 'criado_em')::timestamptz                                           AS criado_em
      FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
     ORDER BY (t.x ->> 'id')::uuid, t.pos DESC
  ), m AS (
    SELECT e.* FROM e
      LEFT JOIN monde.pessoa_api d ON d.id = e.id
     WHERE d.id IS NULL
        OR (d.codigo, d.tipo, d.nome, d.razao_social, d.documento, d.email, d.telefone, d.celular, d.endereco, d.numero,
            d.complemento, d.bairro, d.cep, d.cidade_id, d.inscricao_estadual, d.inscricao_municipal, d.criado_em)
           IS DISTINCT FROM
           (e.codigo, e.tipo, e.nome, e.razao_social, e.documento, e.email, e.telefone, e.celular, e.endereco, e.numero,
            e.complemento, e.bairro, e.cep, e.cidade_id, e.inscricao_estadual, e.inscricao_municipal, e.criado_em)
  ), up AS (
    INSERT INTO monde.pessoa_api AS d (
      id, codigo, tipo, nome, razao_social, documento, email, telefone, celular, endereco, numero, complemento, bairro,
      cep, cidade_id, inscricao_estadual, inscricao_municipal, criado_em, passada, lido_em, mudou_em, faltas)
    SELECT m.id, m.codigo, m.tipo, m.nome, m.razao_social, m.documento, m.email, m.telefone, m.celular, m.endereco,
           m.numero, m.complemento, m.bairro, m.cep, m.cidade_id, m.inscricao_estadual, m.inscricao_municipal,
           m.criado_em, p_passada, now(), now(), 0
      FROM m
    ON CONFLICT (id) DO UPDATE SET
      codigo = EXCLUDED.codigo, tipo = EXCLUDED.tipo, nome = EXCLUDED.nome, razao_social = EXCLUDED.razao_social,
      documento = EXCLUDED.documento, email = EXCLUDED.email, telefone = EXCLUDED.telefone, celular = EXCLUDED.celular,
      endereco = EXCLUDED.endereco, numero = EXCLUDED.numero, complemento = EXCLUDED.complemento,
      bairro = EXCLUDED.bairro, cep = EXCLUDED.cep, cidade_id = EXCLUDED.cidade_id,
      inscricao_estadual = EXCLUDED.inscricao_estadual, inscricao_municipal = EXCLUDED.inscricao_municipal,
      criado_em = EXCLUDED.criado_em, passada = GREATEST(d.passada, EXCLUDED.passada),
      lido_em = now(), mudou_em = now()
    RETURNING (xmax = 0) AS novo
  )
  SELECT (SELECT count(*) FROM e)::integer, (count(*) FILTER (WHERE novo))::integer,
         (count(*) FILTER (WHERE NOT novo))::integer
    INTO v_receb, v_novos, v_mudados
    FROM up;

  RETURN jsonb_build_object('recebidos', v_receb, 'novos', v_novos, 'mudados', v_mudados,
                            'inalterados', v_receb - v_novos - v_mudados);
END;
$function$
;
REVOKE ALL ON FUNCTION monde.pessoa_upsert(jsonb, bigint) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION monde.pessoa_vincular_auto()
 RETURNS jsonb
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
-- 0332 (D7): vínculo AUTOMÁTICO = o nome normalizado do cliente do Cadastro acha EXATAMENTE 1 pessoa no espelho.
-- Refeito a cada passada completa: cria/atualiza o auto, apaga o auto de quem deixou de ter par único (o faturamento,
-- com a chave em api, volta ao nome + regra de homônimo — D6). NUNCA toca vínculo manual. Cliente que saiu do Cadastro
-- (Apagar todos) mantém o vínculo: volta a valer se o nome for reimportado. Só depois de uma passada completa (com o
-- espelho parcial, "par único" pode ser falso).
DECLARE
  v_novos integer := 0;
  v_atu   integer := 0;
  v_rem   integer := 0;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM monde.ingest_control c
                  WHERE c.chave = 'pessoa_primeira_passada_em' AND NULLIF(btrim(c.valor), '') IS NOT NULL) THEN
    RETURN jsonb_build_object('situacao', 'aguardando_passada');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('app.cliente_pessoa_vinculo', 0));

  -- Um comando só: o INSERT mexe nas chaves COM par único e o DELETE nas SEM par único (conjuntos disjuntos).
  WITH par AS (
    SELECT k.chave, (array_agg(p.id))[1] AS pessoa_id
      FROM (SELECT DISTINCT app.norm_nome(c.empresa) AS chave FROM app.cliente_corporativo c
             WHERE app.norm_nome(c.empresa) <> '') k
      JOIN monde.pessoa_api p ON app.norm_nome(p.nome) = k.chave
     GROUP BY k.chave
    HAVING count(*) = 1
  ), up AS (
    INSERT INTO app.cliente_pessoa_vinculo AS v (chave, pessoa_id, origem, definido_por, definido_em)
    SELECT par.chave, par.pessoa_id, 'auto', NULL, now() FROM par
    ON CONFLICT (chave) DO UPDATE SET pessoa_id = EXCLUDED.pessoa_id, definido_em = now()
     WHERE v.origem = 'auto' AND v.pessoa_id IS DISTINCT FROM EXCLUDED.pessoa_id
    RETURNING (xmax = 0) AS novo
  ), del AS (
    DELETE FROM app.cliente_pessoa_vinculo v
     WHERE v.origem = 'auto'
       AND EXISTS (SELECT 1 FROM app.cliente_corporativo c WHERE app.norm_nome(c.empresa) = v.chave)
       AND NOT EXISTS (SELECT 1 FROM par WHERE par.chave = v.chave)
    RETURNING 1
  )
  SELECT (SELECT count(*) FROM up WHERE novo), (SELECT count(*) FROM up WHERE NOT novo), (SELECT count(*) FROM del)
    INTO v_novos, v_atu, v_rem;

  RETURN jsonb_build_object(
    'situacao', 'ok', 'criados', v_novos, 'atualizados', v_atu, 'removidos', v_rem,
    'auto', (SELECT count(*) FROM app.cliente_pessoa_vinculo WHERE origem = 'auto'),
    'manuais', (SELECT count(*) FROM app.cliente_pessoa_vinculo WHERE origem = 'manual'));
END;
$function$
;
REVOKE ALL ON FUNCTION monde.pessoa_vincular_auto() FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.monde_pessoa_gravar(p_itens jsonb, p_passada bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0332: uma página (ou mais) da passada de /people. Grava só novo/mudado e marca como visto nesta passada.
DECLARE
  v_up jsonb;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('monde.pessoa_api', 0));
  v_up := monde.pessoa_upsert(p_itens, p_passada);
  INSERT INTO monde.pessoa_visto (passada, id)
  SELECT DISTINCT p_passada, (x ->> 'id')::uuid FROM jsonb_array_elements(p_itens) AS x
  ON CONFLICT DO NOTHING;
  RETURN jsonb_build_object('gravados', v_up -> 'recebidos', 'novos', v_up -> 'novos', 'mudados', v_up -> 'mudados',
                            'inalterados', v_up -> 'inalterados');
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_pessoa_gravar(jsonb, bigint) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_pessoa_gravar(jsonb, bigint) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_pessoa_fechar_passada(p_passada bigint, p_paginas integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0332: fim da passada completa de /people (molde de monde_dem_reembolso_fechar_passada, 0331). Guarda "encolheu"
-- (< 90% vistos: nada apagado, nada contado); falta +1 a quem não veio; 2 faltas seguidas = saiu; depois refaz o vínculo
-- automático do Cadastro (D7).
DECLARE
  v_vistos  integer;
  v_total   integer;
  v_faltou  integer;
  v_rem     integer;
  v_vinc    jsonb;
BEGIN
  IF p_passada IS NULL OR p_paginas IS NULL THEN
    RAISE EXCEPTION 'PASSADA_OBRIGATORIA: monde_pessoa_fechar_passada exige p_passada e p_paginas' USING ERRCODE = '22023';
  END IF;
  -- Só fecha a passada VIGENTE (revisor-db): número velho de um tick atrasado não pode avançar o contador nem apagar.
  IF p_passada IS DISTINCT FROM (SELECT CASE WHEN btrim(c.valor) ~ '^[0-9]{1,15}$' THEN btrim(c.valor)::bigint END
                                   FROM monde.ingest_control c WHERE c.chave = 'pessoa_passada') THEN
    RAISE EXCEPTION 'PASSADA_DESATUALIZADA: % nao e a passada vigente de pessoas', p_passada USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('monde.pessoa_api', 0));

  SELECT (count(*) FILTER (WHERE EXISTS (SELECT 1 FROM monde.pessoa_visto v
                                           WHERE v.passada = p_passada AND v.id = p.id)))::integer,
         count(*)::integer
    INTO v_vistos, v_total
    FROM monde.pessoa_api p;

  IF v_vistos = 0 OR v_vistos < 0.9 * v_total THEN
    DELETE FROM monde.pessoa_visto v WHERE v.passada <= p_passada;
    RETURN jsonb_build_object('situacao', 'encolheu', 'vistos', v_vistos, 'total', v_total);
  END IF;

  UPDATE monde.pessoa_api p SET faltas = p.faltas + 1
   WHERE NOT EXISTS (SELECT 1 FROM monde.pessoa_visto v WHERE v.passada = p_passada AND v.id = p.id);
  GET DIAGNOSTICS v_faltou = ROW_COUNT;
  UPDATE monde.pessoa_api p SET faltas = 0
   WHERE p.faltas > 0
     AND EXISTS (SELECT 1 FROM monde.pessoa_visto v WHERE v.passada = p_passada AND v.id = p.id);
  DELETE FROM monde.pessoa_api p WHERE p.faltas >= 2;
  GET DIAGNOSTICS v_rem = ROW_COUNT;

  DELETE FROM monde.pessoa_visto v WHERE v.passada <= p_passada;

  INSERT INTO monde.ingest_control (chave, valor, atualizado_em) VALUES
    ('pessoa_passada_completa_em', now()::text,          now()),
    ('pessoa_passada_completa',    p_passada::text,      now()),
    ('pessoa_paginas_ultima',      p_paginas::text,      now()),
    ('pessoa_passada',             (p_passada + 1)::text, now())
  ON CONFLICT (chave) DO UPDATE SET valor = EXCLUDED.valor, atualizado_em = EXCLUDED.atualizado_em;
  INSERT INTO monde.ingest_control (chave, valor, atualizado_em)
  VALUES ('pessoa_primeira_passada_em', now()::text, now())
  ON CONFLICT (chave) DO NOTHING;

  v_vinc := monde.pessoa_vincular_auto();

  RETURN jsonb_build_object('situacao', 'ok', 'removidos', v_rem, 'faltaram', v_faltou, 'vistos', v_vistos,
                            'total', v_total, 'vinculos', v_vinc);
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_pessoa_fechar_passada(bigint, integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_pessoa_fechar_passada(bigint, integer) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_pessoa_aplicar(p_itens jsonb, p_excluidos uuid[], p_inicio_leitura timestamp with time zone)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0332 (D4): resultado da releitura das pessoas avisadas pelo webhook (GET /people/{id}). p_itens = as que voltaram
-- (mesmo formato de monde_pessoa_gravar); p_excluidos = as que deram 404. Limpa a pendência só de quem foi lido e foi
-- marcado ATÉ p_inicio_leitura (aviso que chegou durante a leitura sobrevive). Depois refaz o vínculo automático.
DECLARE
  v_passada bigint;
  v_up      jsonb;
  v_rem     integer;
  v_limp    integer;
  v_vinc    jsonb;
BEGIN
  IF p_excluidos IS NULL OR cardinality(p_excluidos) > 1000 THEN
    RAISE EXCEPTION 'EXCLUIDOS_INVALIDOS: p_excluidos ausente ou com mais de 1000 ids' USING ERRCODE = '22023';
  END IF;
  IF p_inicio_leitura IS NULL OR p_inicio_leitura > now() + interval '2 minutes' THEN
    RAISE EXCEPTION 'INICIO_LEITURA_INVALIDO: p_inicio_leitura ausente ou adiante do relogio do banco' USING ERRCODE = '22023';
  END IF;
  IF p_itens IS NOT NULL AND jsonb_typeof(p_itens) = 'array' AND EXISTS (
       SELECT 1 FROM jsonb_array_elements(p_itens) AS x
        WHERE jsonb_typeof(x) = 'object' AND lower(x ->> 'id') = ANY (SELECT e::text FROM unnest(p_excluidos) AS e)) THEN
    RAISE EXCEPTION 'ID_EM_DOBRO: um mesmo id veio em p_itens e em p_excluidos' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('monde.pessoa_api', 0));

  SELECT COALESCE(NULLIF(btrim(c.valor), '')::bigint, 0) INTO v_passada
    FROM monde.ingest_control c WHERE c.chave = 'pessoa_passada';
  v_up := monde.pessoa_upsert(COALESCE(p_itens, '[]'::jsonb), COALESCE(v_passada, 0));

  DELETE FROM monde.pessoa_api p WHERE p.id = ANY (p_excluidos);
  GET DIAGNOSTICS v_rem = ROW_COUNT;

  UPDATE monde.pessoa_api p SET faltas = 0
   WHERE p.faltas > 0 AND p.id IN (SELECT (x ->> 'id')::uuid FROM jsonb_array_elements(p_itens) AS x);

  DELETE FROM monde.pessoa_pendencia p
   WHERE p.marcado_em <= p_inicio_leitura
     AND (p.id IN (SELECT (x ->> 'id')::uuid FROM jsonb_array_elements(p_itens) AS x)
          OR p.id = ANY (p_excluidos));
  GET DIAGNOSTICS v_limp = ROW_COUNT;

  IF (v_up ->> 'novos')::integer > 0 OR (v_up ->> 'mudados')::integer > 0 OR v_rem > 0 THEN
    v_vinc := monde.pessoa_vincular_auto();
  END IF;

  RETURN jsonb_build_object('novos', v_up -> 'novos', 'mudados', v_up -> 'mudados', 'inalterados', v_up -> 'inalterados',
                            'removidos', v_rem, 'pendencias_limpas', v_limp, 'vinculos', v_vinc);
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_pessoa_aplicar(jsonb, uuid[], timestamptz) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_pessoa_aplicar(jsonb, uuid[], timestamptz) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_pessoa_pendencias(p_limite integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0332 (D4): ids de pessoa avisados pelo webhook e ainda não relidos, mais antigo primeiro.
BEGIN
  IF p_limite IS NULL OR p_limite < 1 OR p_limite > 500 THEN
    RAISE EXCEPTION 'LIMITE_INVALIDO: p_limite deve estar entre 1 e 500' USING ERRCODE = '22023';
  END IF;
  RETURN jsonb_build_object(
    'ids', COALESCE((SELECT jsonb_agg(z.id ORDER BY z.marcado_em, z.id)
                       FROM (SELECT p.id, p.marcado_em FROM monde.pessoa_pendencia p
                              ORDER BY p.marcado_em, p.id LIMIT p_limite) z), '[]'::jsonb),
    'total', (SELECT count(*) FROM monde.pessoa_pendencia));
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_pessoa_pendencias(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_pessoa_pendencias(integer) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_cidade_gravar(p_itens jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0332: cache de cidades (/cities/{id}). Lista fechada de chaves; grava só nova ou mudada. {id, ausente: true} = o Monde
-- devolveu 404: grava a cidade SEM nome (sai da fila de pendentes por 7 dias); nunca apaga o nome de uma cidade conhecida.
DECLARE
  v_pos   bigint;
  v_campo text;
  v_n     integer;
  v_aus   integer;
BEGIN
  IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' OR jsonb_array_length(p_itens) > 500 THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: p_itens deve ser um array json de ate 500 itens' USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(p_itens) AS x WHERE jsonb_typeof(x) <> 'object') THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: todo elemento de p_itens deve ser um objeto json' USING ERRCODE = '22023';
  END IF;
  SELECT t.pos, k INTO v_pos, v_campo
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos), LATERAL jsonb_object_keys(t.x) AS k
   WHERE k <> ALL (ARRAY['id', 'nome', 'ibge', 'uf', 'pais', 'ausente']::text[])
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'CHAVE_DESCONHECIDA: item % traz a chave "%", que nao e gravavel em monde.cidade', v_pos, v_campo
      USING ERRCODE = '22023';
  END IF;
  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE (t.x ->> 'id') IS NULL OR (t.x ->> 'id') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      OR (t.x ? 'ausente' AND t.x -> 'ausente' <> 'true'::jsonb)
      OR (NULLIF(btrim(t.x ->> 'nome'), '') IS NULL) = NOT (t.x ? 'ausente')
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'ITEM_INVALIDO: item % sem id (uuid), ou sem nome, ou com nome e ausente juntos', v_pos USING ERRCODE = '22023';
  END IF;

  WITH e AS (
    SELECT DISTINCT ON ((t.x ->> 'id')::uuid)
           (t.x ->> 'id')::uuid AS id, NULLIF(btrim(t.x ->> 'nome'), '') AS nome,
           CASE WHEN t.x ? 'ausente' THEN NULL ELSE NULLIF(btrim(t.x ->> 'ibge'), '') END AS ibge,
           CASE WHEN t.x ? 'ausente' THEN NULL ELSE NULLIF(upper(btrim(t.x ->> 'uf')), '') END AS uf,
           CASE WHEN t.x ? 'ausente' THEN NULL ELSE NULLIF(btrim(t.x ->> 'pais'), '') END AS pais
      FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
     ORDER BY (t.x ->> 'id')::uuid, t.pos DESC
  ), up AS (
    INSERT INTO monde.cidade AS c (id, nome, ibge, uf, pais, lido_em)
    SELECT e.id, e.nome, e.ibge, e.uf, e.pais, now() FROM e
    ON CONFLICT (id) DO UPDATE
       SET nome = COALESCE(EXCLUDED.nome, c.nome),
           ibge = CASE WHEN EXCLUDED.nome IS NULL THEN c.ibge ELSE EXCLUDED.ibge END,
           uf   = CASE WHEN EXCLUDED.nome IS NULL THEN c.uf   ELSE EXCLUDED.uf   END,
           pais = CASE WHEN EXCLUDED.nome IS NULL THEN c.pais ELSE EXCLUDED.pais END,
           lido_em = now()
     WHERE (EXCLUDED.nome IS NULL AND c.nome IS NULL)
        OR (EXCLUDED.nome IS NOT NULL
            AND (c.nome, c.ibge, c.uf, c.pais) IS DISTINCT FROM (EXCLUDED.nome, EXCLUDED.ibge, EXCLUDED.uf, EXCLUDED.pais))
    RETURNING (c.nome IS NULL) AS ausente
  )
  SELECT count(*) FILTER (WHERE NOT up.ausente), count(*) FILTER (WHERE up.ausente) INTO v_n, v_aus FROM up;
  RETURN jsonb_build_object('gravadas', v_n, 'ausentes', v_aus);
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_cidade_gravar(jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_cidade_gravar(jsonb) TO service_role;

CREATE OR REPLACE FUNCTION public.monde_cidade_pendentes(p_limite integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0332: ids de cidade citados por alguma pessoa e ainda fora do cache. Primeiro as cidades das pessoas que o faturamento
-- consulta (nome faturado ou vínculo do Cadastro), depois as mais citadas.
BEGIN
  IF p_limite IS NULL OR p_limite < 1 OR p_limite > 500 THEN
    RAISE EXCEPTION 'LIMITE_INVALIDO: p_limite deve estar entre 1 e 500' USING ERRCODE = '22023';
  END IF;
  RETURN (
    -- Conjunto prioritário calculado UMA vez (semi-join não correlacionado — M1 do revisor-db: o EXISTS por pessoa
    -- varria fatura_emissao 66 mil vezes enquanto o cache está vazio).
    WITH prio AS (
      SELECT p.id
        FROM monde.pessoa_api p
       WHERE p.id IN (SELECT k.pessoa_id FROM app.cliente_pessoa_vinculo k)
          OR p.nome IN (SELECT btrim(e.pessoa_nome) FROM app.fatura_emissao e WHERE e.ambiente = 'producao')
    ), falta AS (
      SELECT p.cidade_id AS id, count(*) AS n, bool_or(p.id IN (SELECT pr.id FROM prio pr)) AS prioridade
        FROM monde.pessoa_api p
       WHERE p.cidade_id IS NOT NULL
         -- fora do cache, ou marcada ausente (404) há mais de 7 dias
         AND NOT EXISTS (SELECT 1 FROM monde.cidade c
                          WHERE c.id = p.cidade_id AND (c.nome IS NOT NULL OR c.lido_em > now() - interval '7 days'))
       GROUP BY p.cidade_id
    )
    SELECT jsonb_build_object(
      'ids', COALESCE((SELECT jsonb_agg(z.id ORDER BY z.prioridade DESC, z.n DESC, z.id)
                         FROM (SELECT f.id, f.n, f.prioridade FROM falta f
                                ORDER BY f.prioridade DESC, f.n DESC, f.id LIMIT p_limite) z), '[]'::jsonb),
      'total', (SELECT count(*) FROM falta))
  );
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_cidade_pendentes(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_cidade_pendentes(integer) TO service_role;

-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- 5. O que o faturamento recebe com a chave em api (D6 + D7): nome da planilha -> vínculo -> pessoa; sem vínculo, pelo
--    nome exato com a regra de homônimo. Devolvido SOB O NOME CONSULTADO e no formato do upload (as 17 colunas).
-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION monde.pessoa_resolver(p_nomes text[])
 RETURNS TABLE (nome text, pessoa_id uuid, via text, candidatos integer)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- via: vinculo_manual | vinculo_auto | nome | homonimo | NULL (não achou). candidatos = pessoas com o nome EXATO.
  -- Regra de homônimo (D6): cadastro com documento, endereço e CEP primeiro; no empate, o criado mais recentemente.
  WITH n AS (
    SELECT DISTINCT btrim(x) AS nome
      FROM unnest(COALESCE(p_nomes, '{}'::text[])) AS x
     WHERE NULLIF(btrim(x), '') IS NOT NULL
  )
  SELECT n.nome,
         COALESCE(v.pessoa_id, h.id),
         CASE WHEN v.pessoa_id IS NOT NULL THEN 'vinculo_' || v.origem
              WHEN h.id IS NULL THEN NULL
              WHEN h.n > 1 THEN 'homonimo'
              ELSE 'nome' END,
         COALESCE(h.n, 0)::integer
    FROM n
    LEFT JOIN LATERAL (
      SELECT k.pessoa_id, k.origem
        FROM app.cliente_pessoa_vinculo k
       WHERE k.chave = app.norm_nome(n.nome)
         AND EXISTS (SELECT 1 FROM monde.pessoa_api p WHERE p.id = k.pessoa_id)
         -- M2 do revisor-db: vínculo de cliente que saiu do Cadastro fica INERTE (ninguém o vê nem o desfaz na aba);
         -- volta a valer se o cliente voltar (sobrevive à reimportação, que apaga e recria as linhas).
         AND EXISTS (SELECT 1 FROM app.cliente_corporativo cc WHERE app.norm_nome(cc.empresa) = k.chave)
    ) v ON true
    LEFT JOIN LATERAL (
      SELECT p.id, count(*) OVER () AS n
        FROM monde.pessoa_api p
       WHERE p.nome = n.nome
       ORDER BY (p.documento IS NOT NULL AND p.endereco IS NOT NULL AND p.cep IS NOT NULL) DESC,
                p.criado_em DESC NULLS LAST, p.codigo DESC NULLS LAST, p.id
       LIMIT 1
    ) h ON true;
$function$
;
REVOKE ALL ON FUNCTION monde.pessoa_resolver(text[]) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION monde.pessoa_como_upload(p_pessoa_id uuid, p_nome text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- As MESMAS 17 chaves de to_jsonb(raw.pessoas) - 'carregado_em', no formato do upload: nome = o consultado (D7: o nome
  -- dos documentos é o da planilha); razão social vazia quando igual ao nome da pessoa (regra do export, M2); documento
  -- em cpf (PF) ou cnpj (PJ); cidade/UF/país do cache (vazio enquanto a cidade não foi lida).
  SELECT jsonb_build_object(
           'nome',                p_nome,
           'razao_social',        CASE WHEN app.norm_nome(p.razao_social) = app.norm_nome(p.nome) THEN NULL
                                       ELSE p.razao_social END,
           'cnpj',                CASE WHEN p.tipo = 'company'
                                         OR (p.tipo IS DISTINCT FROM 'individual' AND length(p.documento) = 14)
                                       THEN p.documento END,
           'cpf',                 CASE WHEN p.tipo = 'individual'
                                         OR (p.tipo IS DISTINCT FROM 'company' AND length(p.documento) = 11)
                                       THEN p.documento END,
           'cep',                 p.cep,
           'inscricao_estadual',  p.inscricao_estadual,
           'inscricao_municipal', p.inscricao_municipal,
           'email',               p.email,
           'endereco',            p.endereco,
           'numero',              p.numero,
           'complemento',         p.complemento,
           'bairro',              p.bairro,
           'cidade',              c.nome,
           'uf',                  c.uf,
           'pais',                c.pais,
           'telefone',            p.telefone,
           'celular',             p.celular)
    FROM monde.pessoa_api p
    LEFT JOIN monde.cidade c ON c.id = p.cidade_id
   WHERE p.id = p_pessoa_id;
$function$
;
REVOKE ALL ON FUNCTION monde.pessoa_como_upload(uuid, text) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION monde.pessoa_fiscal(p jsonb)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- Campos que o faturamento usa (boleto/Asaas e prontidão de NF), normalizados para comparar upload × API: documento e
  -- CEP só dígitos; e-mail minúsculo; texto sem acento, minúsculo e com espaço único; UF maiúscula.
  SELECT jsonb_build_object(
    'documento',   NULLIF(regexp_replace(COALESCE(p ->> 'cnpj', '') || COALESCE(p ->> 'cpf', ''), '[^0-9]', '', 'g'), ''),
    'email',       NULLIF(lower(btrim(COALESCE(p ->> 'email', ''))), ''),
    'endereco',    NULLIF(app.norm_nome(pg_catalog.unaccent('pg_catalog.unaccent'::regdictionary, COALESCE(p ->> 'endereco', ''))), ''),
    'numero',      NULLIF(app.norm_nome(pg_catalog.unaccent('pg_catalog.unaccent'::regdictionary, COALESCE(p ->> 'numero', ''))), ''),
    'complemento', NULLIF(app.norm_nome(pg_catalog.unaccent('pg_catalog.unaccent'::regdictionary, COALESCE(p ->> 'complemento', ''))), ''),
    'bairro',      NULLIF(app.norm_nome(pg_catalog.unaccent('pg_catalog.unaccent'::regdictionary, COALESCE(p ->> 'bairro', ''))), ''),
    'cep',         NULLIF(regexp_replace(COALESCE(p ->> 'cep', ''), '[^0-9]', '', 'g'), ''),
    'cidade',      NULLIF(app.norm_nome(pg_catalog.unaccent('pg_catalog.unaccent'::regdictionary, COALESCE(p ->> 'cidade', ''))), ''),
    'uf',          NULLIF(upper(btrim(COALESCE(p ->> 'uf', ''))), ''));
$function$
;
REVOKE ALL ON FUNCTION monde.pessoa_fiscal(jsonb) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION monde.mascarar_documento(p_doc text)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO ''
AS $function$
  -- D7: documento PARCIAL na escolha do vínculo. CNPJ 12.345.***/0001-** · CPF ***.456.789-** · outro formato: ***.
  SELECT CASE
           WHEN p_doc IS NULL OR p_doc = '' THEN NULL
           WHEN p_doc ~ '^[0-9]{14}$' THEN substr(p_doc, 1, 2) || '.' || substr(p_doc, 3, 3) || '.***/' || substr(p_doc, 9, 4) || '-**'
           WHEN p_doc ~ '^[0-9]{11}$' THEN '***.' || substr(p_doc, 4, 3) || '.' || substr(p_doc, 7, 3) || '-**'
           ELSE '***'
         END;
$function$
;
REVOKE ALL ON FUNCTION monde.mascarar_documento(text) FROM PUBLIC, anon, authenticated, service_role;

-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- 6. Aba Cadastro (D7): candidatos, vínculo manual e a lista de vínculos. Gate financeiro/faturamento-corp.
-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.faturamento_pessoa_candidatos(p_busca text, p_limite integer DEFAULT 20)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0332 (D7): pessoas do Monde para a escolha manual do vínculo. Busca por parte do nome (sem acento/maiúscula) ou pelo
-- código exato. Devolve só id, código, nome, documento PARCIAL e cidade/UF (no máximo 20) — nada de endereço, e-mail ou
-- documento completo.
DECLARE
  v_b    text := btrim(COALESCE(p_busca, ''));
  v_norm text;
  v_like text;
  v_cod  bigint;
BEGIN
  PERFORM app.exigir_acesso(ARRAY['financeiro/faturamento-corp']);
  IF length(v_b) < 3 OR length(v_b) > 120 THEN
    RAISE EXCEPTION 'BUSCA_INVALIDA: a busca deve ter de 3 a 120 caracteres' USING ERRCODE = '22023';
  END IF;
  IF p_limite IS NULL OR p_limite < 1 OR p_limite > 20 THEN
    RAISE EXCEPTION 'LIMITE_INVALIDO: p_limite deve estar entre 1 e 20' USING ERRCODE = '22023';
  END IF;
  v_norm := app.norm_nome(pg_catalog.unaccent('pg_catalog.unaccent'::regdictionary, v_b));
  v_like := replace(replace(replace(v_norm, '\', '\\'), '%', '\%'), '_', '\_');
  IF v_b ~ '^[0-9]{1,15}$' THEN v_cod := v_b::bigint; END IF;

  RETURN COALESCE((
    SELECT jsonb_agg(jsonb_build_object('id', z.id, 'codigo', z.codigo, 'nome', z.nome,
                                        'documento', monde.mascarar_documento(z.documento),
                                        'cidade', z.cidade, 'uf', z.uf)
                     ORDER BY z.ordem, z.nome, z.id)
      FROM (
        SELECT p.id, p.codigo, p.nome, p.documento, c.nome AS cidade, c.uf,
               CASE WHEN p.codigo = v_cod THEN 0
                    WHEN app.norm_nome(pg_catalog.unaccent('pg_catalog.unaccent'::regdictionary, p.nome)) = v_norm THEN 1
                    WHEN app.norm_nome(pg_catalog.unaccent('pg_catalog.unaccent'::regdictionary, p.nome)) LIKE v_like || '%' ESCAPE '\' THEN 2
                    ELSE 3 END AS ordem
          FROM monde.pessoa_api p
          LEFT JOIN monde.cidade c ON c.id = p.cidade_id
         WHERE (v_cod IS NOT NULL AND p.codigo = v_cod)
            OR app.norm_nome(pg_catalog.unaccent('pg_catalog.unaccent'::regdictionary, p.nome)) LIKE '%' || v_like || '%' ESCAPE '\'
         ORDER BY ordem, p.nome, p.id
         LIMIT p_limite
      ) z
  ), '[]'::jsonb);
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.faturamento_pessoa_candidatos(text, integer) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.faturamento_pessoa_candidatos(text, integer) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION monde.pessoa_vinculo_item(p_empresa text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  -- Situação do vínculo de UM cliente do Cadastro (aba Cadastro, D7). situacao: manual | auto | homonimo (mais de 1
  -- pessoa com o nome, sem vínculo) | sem_par (nenhuma) | pessoa_ausente (o vínculo aponta para pessoa que saiu do
  -- espelho) | aguardando_passada (espelho ainda sem passada completa). Documento sempre PARCIAL.
  WITH k AS (SELECT app.norm_nome(p_empresa) AS chave),
       v AS (SELECT l.pessoa_id, l.origem, l.definido_em FROM app.cliente_pessoa_vinculo l, k WHERE l.chave = k.chave),
       p AS (SELECT x.id, x.codigo, x.nome, x.documento, c.nome AS cidade, c.uf
               FROM v JOIN monde.pessoa_api x ON x.id = v.pessoa_id LEFT JOIN monde.cidade c ON c.id = x.cidade_id),
       n AS (SELECT count(*)::integer AS candidatos FROM monde.pessoa_api x, k WHERE app.norm_nome(x.nome) = k.chave),
       f AS (SELECT EXISTS (SELECT 1 FROM monde.ingest_control c
                             WHERE c.chave = 'pessoa_primeira_passada_em' AND NULLIF(btrim(c.valor), '') IS NOT NULL) AS ok)
  SELECT jsonb_build_object(
           'empresa', p_empresa,
           'situacao', CASE WHEN (SELECT origem FROM v) IS NOT NULL AND NOT EXISTS (SELECT 1 FROM p) THEN 'pessoa_ausente'
                            WHEN (SELECT origem FROM v) IS NOT NULL THEN (SELECT origem FROM v)
                            WHEN NOT (SELECT ok FROM f) THEN 'aguardando_passada'
                            WHEN (SELECT candidatos FROM n) > 1 THEN 'homonimo'
                            ELSE 'sem_par' END,
           'origem', (SELECT origem FROM v),
           'definido_em', (SELECT definido_em FROM v),
           'candidatos', (SELECT candidatos FROM n),
           'pessoa', (SELECT jsonb_build_object('id', p.id, 'codigo', p.codigo, 'nome', p.nome,
                                                'documento', monde.mascarar_documento(p.documento),
                                                'cidade', p.cidade, 'uf', p.uf) FROM p));
$function$
;
REVOKE ALL ON FUNCTION monde.pessoa_vinculo_item(text) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.faturamento_vinculos()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0332 (D7): vínculo de cada cliente do Cadastro com a pessoa do Monde (aba Cadastro). Só leitura.
BEGIN
  PERFORM app.exigir_acesso(ARRAY['financeiro/faturamento-corp']);
  RETURN jsonb_build_object(
    'fonte', monde.sb_fonte_de('pessoas'),
    'passada_completa_em', (SELECT NULLIF(btrim(c.valor), '') FROM monde.ingest_control c
                             WHERE c.chave = 'pessoa_passada_completa_em'),
    'clientes', COALESCE((SELECT jsonb_agg(monde.pessoa_vinculo_item(c.empresa) ORDER BY c.empresa)
                            FROM app.cliente_corporativo c), '[]'::jsonb));
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.faturamento_vinculos() FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.faturamento_vinculos() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.faturamento_vinculo_definir(p_empresa text, p_pessoa_id uuid DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0332 (D7): escolha MANUAL da pessoa do Monde de um cliente do Cadastro. p_pessoa_id NULL (ou omitido) = desfaz o manual (o automático
-- volta, se houver par único). Só tem efeito no faturamento com a chave pessoas em api (D7 x chave).
DECLARE
  v_chave text := app.norm_nome(p_empresa);
  v_emp   text;
BEGIN
  PERFORM app.exigir_acesso(ARRAY['financeiro/faturamento-corp']);
  IF v_chave = '' THEN
    RAISE EXCEPTION 'EMPRESA_INVALIDA: informe o nome do cliente' USING ERRCODE = '22023';
  END IF;
  SELECT c.empresa INTO v_emp FROM app.cliente_corporativo c WHERE app.norm_nome(c.empresa) = v_chave LIMIT 1;
  IF v_emp IS NULL THEN
    RAISE EXCEPTION 'CLIENTE_INEXISTENTE: o cliente nao esta no Cadastro' USING ERRCODE = '22023';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('app.cliente_pessoa_vinculo', 0));

  IF p_pessoa_id IS NULL THEN
    DELETE FROM app.cliente_pessoa_vinculo v WHERE v.chave = v_chave AND v.origem = 'manual';
    PERFORM monde.pessoa_vincular_auto();
  ELSE
    IF NOT EXISTS (SELECT 1 FROM monde.pessoa_api p WHERE p.id = p_pessoa_id) THEN
      RAISE EXCEPTION 'PESSOA_INEXISTENTE: a pessoa nao esta no espelho do Monde' USING ERRCODE = '22023';
    END IF;
    INSERT INTO app.cliente_pessoa_vinculo AS v (chave, pessoa_id, origem, definido_por, definido_em)
    VALUES (v_chave, p_pessoa_id, 'manual', auth.uid(), now())
    ON CONFLICT (chave) DO UPDATE SET pessoa_id = EXCLUDED.pessoa_id, origem = 'manual',
                                      definido_por = EXCLUDED.definido_por, definido_em = EXCLUDED.definido_em;
  END IF;

  RETURN monde.pessoa_vinculo_item(v_emp);
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.faturamento_vinculo_definir(text, uuid) FROM PUBLIC, anon;
GRANT  EXECUTE ON FUNCTION public.faturamento_vinculo_definir(text, uuid) TO authenticated, service_role;

-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- 7. Conferência de Pessoas (D5): o que o faturamento receberia com a chave em api × o que recebe hoje (upload).
-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.monde_sb_conferir_pessoas()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0332 (D5). População: nomes faturados (app.fatura_emissao, produção) + clientes do Cadastro com par (vínculo ou nome
-- nos dois lados). Para cada nome: upload = buscar_pessoas no ramo upload (pode ter homônimos); api = monde.pessoa_resolver
-- (1 pessoa). Compara os campos de monde.pessoa_fiscal. Classes:
--   igual (fora da lista) · vinculo_manual / vinculo_auto (o VÍNCULO faz a API achar pessoa diferente da do upload, ou
--   achar onde o upload não acha; D5: não trava) · em_transito (a pessoa mudou/nasceu no Monde depois do upload) · real.
-- Cidade ainda fora do cache: cidade/UF saem da comparação (contadas à parte). Chave SEM nome nem documento:
-- 'p:' || 16 hex do md5 do nome normalizado; numero = código da pessoa no Monde.
DECLARE
  v_passada timestamptz;
  v_carga   timestamptz;
  v_divs    jsonb;
  v_cont    jsonb;
BEGIN
  SELECT NULLIF(btrim(c.valor), '')::timestamptz INTO v_passada
    FROM monde.ingest_control c WHERE c.chave = 'pessoa_passada_completa_em';
  IF v_passada IS NULL THEN
    RETURN jsonb_build_object('situacao', 'sem_sombra', 'divergentes', '[]'::jsonb,
                              'contagens', jsonb_build_object('motivo', 'sem_passada_completa'));
  END IF;
  -- M3 do revisor-db: espelho sem releitura completa há mais de 28 h não prova que acompanha o upload — o dia não conta
  -- para o critério de ligar (sem_sombra não é gravada). A saúde `parada:pessoas` avisa à parte.
  IF v_passada < now() - interval '28 hours' THEN
    RETURN jsonb_build_object('situacao', 'sem_sombra', 'divergentes', '[]'::jsonb,
                              'contagens', jsonb_build_object('motivo', 'passada_defasada', 'passada_completa_em', v_passada));
  END IF;
  SELECT max(r.carregado_em) INTO v_carga FROM raw.pessoas r;
  IF v_carga IS NULL THEN
    RETURN jsonb_build_object('situacao', 'sem_upload', 'divergentes', '[]'::jsonb,
                              'contagens', jsonb_build_object('passada_completa_em', v_passada));
  END IF;

  WITH pop AS (
    SELECT btrim(e.pessoa_nome) AS nome, true AS faturado
      FROM app.fatura_emissao e
     WHERE e.ambiente = 'producao' AND NULLIF(btrim(e.pessoa_nome), '') IS NOT NULL
    UNION ALL
    SELECT btrim(c.empresa), false
      FROM app.cliente_corporativo c
     WHERE NULLIF(btrim(c.empresa), '') IS NOT NULL
       AND (EXISTS (SELECT 1 FROM app.cliente_pessoa_vinculo k WHERE k.chave = app.norm_nome(c.empresa))
            OR EXISTS (SELECT 1 FROM raw.pessoas r WHERE r.nome = btrim(c.empresa))
            OR EXISTS (SELECT 1 FROM monde.pessoa_api p WHERE p.nome = btrim(c.empresa)))
  ), n AS (
    SELECT pop.nome, bool_or(pop.faturado) AS faturado FROM pop GROUP BY pop.nome
  ), a AS (
    SELECT r.nome, r.pessoa_id, r.via, p.codigo, p.mudou_em, p.criado_em,
           (p.cidade_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM monde.cidade c WHERE c.id = p.cidade_id)) AS cidade_pendente,
           monde.pessoa_fiscal(monde.pessoa_como_upload(r.pessoa_id, r.nome)) AS f
      FROM monde.pessoa_resolver(ARRAY(SELECT n.nome FROM n)) r
      LEFT JOIN monde.pessoa_api p ON p.id = r.pessoa_id
  ), u AS (
    SELECT n.nome, monde.pessoa_fiscal(to_jsonb(r) - 'carregado_em') AS f
      FROM n JOIN raw.pessoas r ON r.nome = n.nome
  ), cmp AS (
    -- Para cada nome, a linha do upload mais parecida com a da API (menos campos diferentes).
    SELECT n.nome, n.faturado, a.pessoa_id, a.via, a.codigo, a.mudou_em, a.criado_em, a.cidade_pendente,
           (SELECT count(*) FROM u WHERE u.nome = n.nome)::integer AS n_upload,
           (SELECT d.campos
              FROM (SELECT ARRAY(SELECT k FROM jsonb_object_keys(a.f) AS k
                                  WHERE (a.f -> k) IS DISTINCT FROM (u.f -> k)
                                    AND NOT (a.cidade_pendente AND k IN ('cidade', 'uf'))
                                  ORDER BY k) AS campos
                      FROM u WHERE u.nome = n.nome) d
             ORDER BY cardinality(d.campos), array_to_string(d.campos, ',')
             LIMIT 1) AS campos,
           EXISTS (SELECT 1 FROM u JOIN monde.pessoa_api x ON x.documento = (u.f ->> 'documento')
                    WHERE u.nome = n.nome AND x.mudou_em > v_carga) AS doc_mudou
      FROM n LEFT JOIN a ON a.nome = n.nome
  ), cls AS (
    SELECT c.*,
           CASE
             WHEN c.pessoa_id IS NULL AND c.n_upload = 0 THEN NULL
             WHEN c.pessoa_id IS NOT NULL AND c.n_upload > 0 AND cardinality(c.campos) = 0 THEN NULL
             WHEN c.via = 'vinculo_manual' THEN 'vinculo_manual'
             WHEN c.via = 'vinculo_auto' AND c.n_upload = 0 THEN 'vinculo_auto'
             WHEN c.pessoa_id IS NULL THEN CASE WHEN c.doc_mudou THEN 'em_transito' ELSE 'real' END
             WHEN c.n_upload = 0 THEN CASE WHEN c.criado_em > v_carga OR c.mudou_em > v_carga THEN 'em_transito' ELSE 'real' END
             WHEN c.mudou_em > v_carga THEN 'em_transito'
             ELSE 'real'
           END AS classe,
           CASE WHEN c.pessoa_id IS NULL THEN 'sem_api'
                WHEN c.n_upload = 0 THEN 'sem_upload'
                ELSE COALESCE(c.via, 'nome') || ':' || array_to_string(c.campos, ',') END AS grao
      FROM cmp c
  )
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'chave', 'p:' || left(md5(app.norm_nome(x.nome)), 16),
           'grao', x.grao,
           'numero', x.codigo::text,
           'mes', NULL,
           'classe', x.classe,
           'valor_upload', NULL, 'valor_sombra', NULL, 'diferenca', NULL,
           'lista_nominal', false) ORDER BY x.classe, x.grao, md5(app.norm_nome(x.nome))) FILTER (WHERE x.classe IS NOT NULL),
           '[]'::jsonb),
         jsonb_build_object(
           'populacao', count(*),
           'faturados', count(*) FILTER (WHERE x.faturado),
           'comparados', count(*) FILTER (WHERE x.pessoa_id IS NOT NULL AND x.n_upload > 0),
           'iguais', count(*) FILTER (WHERE x.pessoa_id IS NOT NULL AND x.n_upload > 0 AND x.classe IS NULL),
           'so_api', count(*) FILTER (WHERE x.pessoa_id IS NOT NULL AND x.n_upload = 0),
           'so_upload', count(*) FILTER (WHERE x.pessoa_id IS NULL AND x.n_upload > 0),
           'nenhum_lado', count(*) FILTER (WHERE x.pessoa_id IS NULL AND x.n_upload = 0),
           'homonimos_upload', count(*) FILTER (WHERE x.n_upload > 1),
           'cidades_pendentes', count(*) FILTER (WHERE x.cidade_pendente),
           'upload_carregado_em', v_carga,
           'passada_completa_em', v_passada)
    INTO v_divs, v_cont
    FROM cls x;

  RETURN jsonb_build_object('situacao', 'ok', 'truncado', false, 'contagens', v_cont, 'divergentes', v_divs);
END;
$function$
;
REVOKE EXECUTE ON FUNCTION public.monde_sb_conferir_pessoas() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_sb_conferir_pessoas() TO service_role;

-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- 8. Troca de fonte de Pessoas (despachada por monde_sb_fonte_definir). Sem cópia: buscar_pessoas lê a chave na hora.
-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION monde.sb_fonte_definir_pessoas(p_fonte text, p_motivo text, p_forcar boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  c_base    constant text := 'pessoas';
  v_motivo  text := NULLIF(btrim(COALESCE(p_motivo, '')), '');
  v_atual   text;
  v_pode    jsonb;
  v_forcado boolean := false;
  v_passada timestamptz;
BEGIN
  IF p_fonte IS NULL OR NOT (p_fonte = ANY (ARRAY['upload', 'api']::text[])) THEN
    RAISE EXCEPTION 'FONTE_INVALIDA: % nao e uma fonte (upload, api)', p_fonte USING ERRCODE = '22023';
  END IF;
  -- Serializa trocas da mesma base (nunca espera).
  IF NOT pg_try_advisory_xact_lock(hashtextextended('monde.sb_fonte:pessoas', 0)) THEN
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
    -- Mesmo forçando: o espelho tem de ter passada completa nas últimas 28 h.
    SELECT NULLIF(btrim(c.valor), '')::timestamptz INTO v_passada
      FROM monde.ingest_control c WHERE c.chave = 'pessoa_passada_completa_em';
    IF v_passada IS NULL OR v_passada < now() - interval '28 hours' THEN
      RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'sem_passada_recente', 'criterio', v_pode);
    END IF;
  ELSE
    IF NOT EXISTS (SELECT 1 FROM raw.pessoas) THEN
      RETURN jsonb_build_object('situacao', 'recusado', 'motivo', 'upload_vazio');
    END IF;
  END IF;

  INSERT INTO monde.sb_fonte (base, fonte, alterada_em, alterada_por)
  VALUES (c_base, p_fonte, now(), 'monde_sb_fonte_definir')
  ON CONFLICT (base) DO UPDATE SET fonte = EXCLUDED.fonte, alterada_em = now(), alterada_por = 'monde_sb_fonte_definir';

  INSERT INTO monde.sb_fonte_troca (base, de, para, motivo, forcado, criterio, resultado)
  VALUES (c_base, v_atual, p_fonte, v_motivo, v_forcado, v_pode,
          jsonb_build_object('derivacao', 'nenhuma', 'passada_completa_em', v_passada));
  RETURN jsonb_build_object('situacao', 'ok', 'base', c_base, 'de', v_atual, 'para', p_fonte, 'forcado', v_forcado);
END;
$function$
;
REVOKE ALL ON FUNCTION monde.sb_fonte_definir_pessoas(text, text, boolean) FROM PUBLIC, anon, authenticated, service_role;

-- ═══ 9. Funções vivas reescritas (corpo do catálogo + as marcas 0332). CREATE OR REPLACE preserva os grants. ═══

CREATE OR REPLACE FUNCTION public.monde_webhook_registrar(p_entrega_id text, p_evento text, p_ocorrida_em timestamp with time zone, p_ids uuid[])
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
-- 0331 (D8): entregas de webhook FORA do espelho de contas (que segue em monde_ct_webhook_registrar): refunds.* (0331) e
-- people.* (0332, D4). Só sinal: o corpo nunca é guardado, só os ids viram pendência da família do evento.
DECLARE
  v_ids  uuid[];
  v_novo boolean;
  v_enf  integer := 0;
BEGIN
  IF p_entrega_id IS NULL OR btrim(p_entrega_id) = '' OR length(p_entrega_id) > 200 THEN
    RAISE EXCEPTION 'ENTREGA_INVALIDA: p_entrega_id deve ser texto nao vazio de ate 200 caracteres' USING ERRCODE = '22023';
  END IF;
  IF p_evento IS NULL OR p_evento NOT IN ('refunds.changed', 'refunds.deleted', 'people.changed', 'people.deleted') THEN
    RAISE EXCEPTION 'EVENTO_NAO_SUPORTADO: monde_webhook_registrar trata refunds.changed, refunds.deleted, people.changed e people.deleted' USING ERRCODE = '22023';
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

  IF v_novo AND p_evento LIKE 'refunds.%' THEN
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
  ELSIF v_novo AND p_evento LIKE 'people.%' THEN
    -- 0332 (D4): 1ª entrega de pessoas vista (registro; a passada diária segue — D3).
    INSERT INTO monde.ingest_control (chave, valor, atualizado_em)
    VALUES ('pessoa_webhook_desde', now()::text, now())
    ON CONFLICT (chave) DO NOTHING;

    IF cardinality(v_ids) > 0 THEN
      INSERT INTO monde.pessoa_pendencia AS p (id, evento, marcado_em)
      SELECT i, p_evento, now() FROM unnest(v_ids) AS i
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
  -- 0327: + 'demonstrativo'; 0332: + 'pessoas' (lista e mensagem)
  IF p_base IS NULL OR NOT (p_base = ANY (ARRAY['fluxo', 'centro', 'contas-receber', 'operacao', 'demonstrativo', 'pessoas']::text[])) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base conferivel (fluxo, centro, contas-receber, operacao, demonstrativo, pessoas)', p_base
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
                                              'agregado', 'sem_operacao', 'vinculo_manual', 'vinculo_auto']::text[]))   -- 0332: Pessoas (D5)
   ORDER BY t.pos LIMIT 1;
  IF v_pos IS NOT NULL THEN
    RAISE EXCEPTION 'CLASSE_INVALIDA: item na posicao %, "classe" deve ser em_transito, real, provisoria, lista_nominal, nao_classificada, agregado, sem_operacao, vinculo_manual ou vinculo_auto', v_pos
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
                                    'demonstrativo-competencia', 'pessoas'];   -- 0327: 6ª base; 0332: 7ª (Pessoas)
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
  v_carga  timestamptz;   -- 0332 (Pessoas)
  v_prim   timestamptz;
  v_pass   timestamptz;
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
                       WHEN 'demonstrativo-competencia' THEN 'demonstrativo'   -- 0327: base da conferência do Demonstrativo
                       WHEN 'pessoas'                  THEN 'pessoas' END;     -- 0332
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
       WHERE d.base = v_sb AND d.ultima_em = v_ult.executada_em
         AND d.classe NOT IN ('em_transito', 'lista_nominal', 'vinculo_manual', 'vinculo_auto');   -- 0332: vínculo não trava (D5)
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

  -- 0332 (D5): Pessoas — (a) export do upload feito DEPOIS da 1ª passada completa do espelho; (b) 14 dias SP com
  -- conferência ok DEPOIS desse export (um export novo recomeça a contagem: falha fechada); (c) passada completa nas
  -- últimas 28 h. Os critérios genéricos da sombra (acima) também valem.
  IF p_base = 'pessoas' THEN
    SELECT max(r.carregado_em) INTO v_carga FROM raw.pessoas r;
    SELECT NULLIF(btrim(c.valor), '')::timestamptz INTO v_prim FROM monde.ingest_control c WHERE c.chave = 'pessoa_primeira_passada_em';
    SELECT NULLIF(btrim(c.valor), '')::timestamptz INTO v_pass FROM monde.ingest_control c WHERE c.chave = 'pessoa_passada_completa_em';
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'pessoas_export_apos_primeira_passada',
      'ok', COALESCE(v_carga >= v_prim, false),
      'evidencia', jsonb_build_object('upload_carregado_em', v_carga, 'primeira_passada_em', v_prim)));
    SELECT count(DISTINCT (k.executada_em AT TIME ZONE 'America/Sao_Paulo')::date) INTO v_n
      FROM monde.sb_conferencia k
     WHERE k.base = 'pessoas' AND k.situacao = 'ok' AND k.executada_em > v_carga;
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'pessoas_conferencias_apos_export', 'ok', COALESCE(v_n >= 14, false),
      'evidencia', jsonb_build_object('dias_com_conferencia_ok_apos_o_export', v_n, 'dias_exigidos', 14)));
    v_crit := v_crit || jsonb_build_array(jsonb_build_object(
      'nome', 'pessoas_passada_recente', 'ok', COALESCE(v_pass >= now() - interval '28 hours', false),
      'evidencia', jsonb_build_object('passada_completa_em', v_pass, 'horas_maximas', 28)));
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
  -- 0332: Pessoas também tem troca própria (sem cópia: buscar_pessoas lê a chave na hora).
  IF p_base = 'pessoas' THEN
    RETURN monde.sb_fonte_definir_pessoas(p_fonte, p_motivo, p_forcar);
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
             -- 0332: Pessoas não tem promoção (cópia): o espelho é o da última passada completa; a troca, o promovida_em.
             'espelho_ate', CASE WHEN f.fonte = 'api' AND b.base = 'pessoas' THEN pp.passada_em
                                 WHEN f.fonte = 'api' THEN p.espelho_ate END,
             'promovida_em', CASE WHEN f.fonte = 'api' AND b.base = 'pessoas' THEN f.alterada_em
                                  WHEN f.fonte = 'api' THEN p.promovida_em END
           ) ORDER BY b.ord)
      FROM (VALUES ('lancamentos-movimentacao', 1), ('lancamentos-aberto', 2), ('contas-receber', 3),
                   ('lancamentos-centro-custo', 4), ('lancamentos-operacao', 5),
                   ('demonstrativo-competencia', 6), ('pessoas', 7)) AS b(base, ord)   -- 0327: 6ª linha; 0332: 7ª
      LEFT JOIN monde.sb_fonte f ON f.base = b.base
      LEFT JOIN LATERAL (
        SELECT g.espelho_ate, g.promovida_em
          FROM monde.sb_promocao g
         WHERE g.base = b.base AND g.situacao IN ('ok', 'sem_mudanca')
         ORDER BY g.id DESC LIMIT 1
      ) p ON true
      LEFT JOIN LATERAL (
        SELECT NULLIF(btrim(c.valor), '')::timestamptz AS passada_em
          FROM monde.ingest_control c WHERE c.chave = 'pessoa_passada_completa_em'
      ) pp ON true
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

  -- 0332 (D6 + D7): com a chave `pessoas` em api, nome da planilha -> vínculo do Cadastro -> pessoa do espelho; sem
  -- vínculo, nome exato + regra de homônimo. UMA pessoa por nome, SOB O NOME CONSULTADO, nas mesmas 17 chaves do upload.
  IF monde.sb_fonte_de('pessoas') = 'api' THEN
    SELECT COALESCE(jsonb_agg(monde.pessoa_como_upload(r.pessoa_id, r.nome) ORDER BY r.nome), '[]'::jsonb)
      INTO v
      FROM monde.pessoa_resolver(p_nomes) r
     WHERE r.pessoa_id IS NOT NULL;
    RETURN v;
  END IF;

  -- Ramo upload: IDÊNTICO ao de antes da 0332.
  SELECT COALESCE(jsonb_agg(to_jsonb(p) - 'carregado_em'), '[]'::jsonb)
  INTO v
  FROM raw.pessoas p
  WHERE p.nome = ANY (SELECT TRIM(unnest(p_nomes)));

  RETURN v;
END;
$function$
;

-- ═══ 10. Comentários ═══
COMMENT ON FUNCTION public.monde_pessoa_gravar(jsonb, bigint) IS
  'v6.6.5 (0332): pagina(s) da passada de /people. Lista fechada de chaves (D2); grava so novo/mudado (monde.pessoa_upsert) e marca visto na passada. Retorno {gravados, novos, mudados, inalterados}. service_role. SEM exigir_acesso POR DESENHO: chamada de maquina (rota/cron) via service_role; protegida so por GRANT.';
COMMENT ON FUNCTION public.monde_pessoa_fechar_passada(bigint, integer) IS
  'v6.6.5 (0332): fecha a passada completa de /people. Guarda encolheu (< 90% vistos: nada apagado); falta +1 a quem nao veio, 2 faltas = apagada; grava pessoa_passada_completa_em/pessoa_passada (+1)/pessoa_primeira_passada_em; refaz o vinculo automatico (D7). service_role. SEM exigir_acesso POR DESENHO: chamada de maquina (rota/cron) via service_role; protegida so por GRANT.';
COMMENT ON FUNCTION public.monde_pessoa_aplicar(jsonb, uuid[], timestamptz) IS
  'v6.6.5 (0332, D4): resultado da releitura por id das pessoas avisadas pelo webhook (itens que voltaram; excluidos = 404). Limpa a pendencia marcada ate p_inicio_leitura; refaz o vinculo automatico se algo mudou. service_role. SEM exigir_acesso POR DESENHO: chamada de maquina (rota/cron) via service_role; protegida so por GRANT.';
COMMENT ON FUNCTION public.monde_pessoa_pendencias(integer) IS
  'v6.6.5 (0332, D4): ids de pessoa avisados pelo webhook e nao relidos, mais antigo primeiro. {ids, total}. service_role. SEM exigir_acesso POR DESENHO: chamada de maquina (rota/cron) via service_role; protegida so por GRANT.';
COMMENT ON FUNCTION public.monde_cidade_gravar(jsonb) IS
  'v6.6.5 (0332): cache de /cities/{id} (id, nome, ibge, uf, pais). Grava so nova/mudada; {id, ausente: true} = 404 no Monde (grava sem nome; relida apos 7 dias; nunca apaga nome conhecido). {gravadas, ausentes}. service_role. SEM exigir_acesso POR DESENHO: chamada de maquina (rota/cron) via service_role; protegida so por GRANT.';
COMMENT ON FUNCTION public.monde_cidade_pendentes(integer) IS
  'v6.6.5 (0332): ids de cidade citados por pessoas e fora do cache; primeiro as das pessoas que o faturamento consulta. {ids, total}. service_role. SEM exigir_acesso POR DESENHO: chamada de maquina (rota/cron) via service_role; protegida so por GRANT.';
COMMENT ON FUNCTION public.monde_sb_conferir_pessoas() IS
  'v6.6.5 (0332, D5): conferencia upload x API do que o faturamento recebe (nomes faturados + Cadastro com par), nos campos de monde.pessoa_fiscal. Classes vinculo_manual, vinculo_auto, em_transito, real (iguais ficam fora). Chave sem nome/documento. {situacao, truncado, contagens, divergentes}. Gravacao: monde_sb_conferencia_gravar(pessoas, ...). service_role. SEM exigir_acesso POR DESENHO: chamada de maquina (rota/cron) via service_role; protegida so por GRANT.';
COMMENT ON FUNCTION public.faturamento_pessoa_candidatos(text, integer) IS
  'v6.6.5 (0332, D7): candidatos para o vinculo manual (aba Cadastro): busca por parte do nome ou codigo exato; devolve id, codigo, nome, documento PARCIAL, cidade, uf; max. 20. Gate financeiro/faturamento-corp.';
COMMENT ON FUNCTION public.faturamento_vinculos() IS
  'v6.6.5 (0332, D7): situacao do vinculo de cada cliente do Cadastro com a pessoa do Monde (manual | auto | homonimo | sem_par | pessoa_ausente | aguardando_passada), documento parcial. Gate financeiro/faturamento-corp.';
COMMENT ON FUNCTION public.faturamento_vinculo_definir(text, uuid) IS
  'v6.6.5 (0332, D7): vinculo MANUAL cliente do Cadastro -> pessoa do Monde (NULL desfaz; o automatico volta). Grava autor e data. So vale para o faturamento com a chave pessoas em api. Gate financeiro/faturamento-corp.';
COMMENT ON FUNCTION public.buscar_pessoas(text[]) IS
  'v4.29.0; v6.6.5 (0332): com a chave pessoas em upload (padrao) devolve as linhas de raw.pessoas pelo nome exato (homonimos inclusos), como antes. Com a chave em api: 1 pessoa por nome via vinculo do Cadastro (D7) ou nome exato + regra de homonimo (D6), sob o nome consultado e nas mesmas 17 chaves. Gate admin/uploads ou financeiro/faturamento-corp.';
COMMENT ON FUNCTION public.monde_webhook_registrar(text, text, timestamptz, uuid[]) IS
  'v6.6.5 (0331/0332): registra uma entrega de webhook fora do espelho de contas: refunds.changed/deleted (pendencia em monde.dem_reembolso_pendencia; marca dem_reemb_webhook_desde) e people.changed/deleted (monde.pessoa_pendencia; marca pessoa_webhook_desde). Dedup por p_entrega_id em monde.webhook_entrega (repeticao = duplicada, nada enfileirado). So sinal: o corpo nunca e guardado. service_role.';
COMMENT ON TABLE monde.pessoa_api IS
  'v6.6.5 (0332): espelho de /people da API do Monde (lista fechada de colunas, D2). Apagada apos 2 releituras completas sem aparecer. NAO confundir com monde.pessoa (0290), o cache de NOME das vendas, que guarda pessoa mesmo depois de sair da lista.';
COMMENT ON TABLE monde.pessoa IS
  'v6.2.0 (0290): cache de NOME (e cpf_cnpj) das pessoas citadas nas vendas da API v3 (pagante, vendedor, fornecedor); nunca apaga. O espelho completo de /people e monde.pessoa_api (v6.6.5, 0332).';
COMMENT ON TABLE monde.cidade IS
  'v6.6.5 (0332): cache de /cities/{id} (nome, ibge, uf = state.acronym, pais = country.name). nome NULL = 404 no Monde (relida apos 7 dias).';

-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
-- 11. Cron do tick de Pessoas (D3) — molde 0313 (Vault monde_app_url / monde_cron_secret, REUSADOS). NASCE INATIVO.
--     Minutos 1/16/31/46 (medido em 21/12 sobre 3 dias de ingestao.execucao: o incremental de :00 acaba em 13 s no p50 e
--     224 s no p95; conferência de contas às :05, vendas-produto :07–:08:51, contas :10–:13:37). O TS lê até 160 s a partir
--     do início e espera a trava até 45 s: termina antes da conferência de :05. Ativação pós-deploy: SELECT public.monde_pessoa_cron_definir(true);
-- ═════════════════════════════════════════════════════════════════════════════════════════════════════════════════════
CREATE OR REPLACE FUNCTION public.monde_pessoa_cron_definir(p_ativo boolean)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_jobid  bigint;
  v_ativo  boolean;
BEGIN
  IF p_ativo IS NULL THEN
    RAISE EXCEPTION 'ATIVO_OBRIGATORIO: monde_pessoa_cron_definir exige ativo (true|false)' USING ERRCODE = '22023';
  END IF;
  SELECT j.jobid INTO v_jobid FROM cron.job j WHERE j.jobname = 'monde-pessoas';
  IF v_jobid IS NULL THEN
    RAISE EXCEPTION 'CRON_NAO_ENCONTRADO: o job monde-pessoas nao existe em cron.job (esperado desde a migration 0332)'
      USING ERRCODE = '22023';
  END IF;
  PERFORM cron.alter_job(v_jobid, active := p_ativo);
  SELECT j.active INTO v_ativo FROM cron.job j WHERE j.jobid = v_jobid;
  IF v_ativo IS DISTINCT FROM p_ativo THEN
    RAISE EXCEPTION 'CRON_ALTERACAO_NAO_APLICADA: cron.alter_job nao gravou o estado pedido em monde-pessoas (pedido=%, lido=%)',
      p_ativo, v_ativo USING ERRCODE = '55000';
  END IF;
  RETURN jsonb_build_object('ativo', p_ativo, 'crons', jsonb_build_object('monde-pessoas', v_ativo));
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_pessoa_cron_definir(boolean) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_pessoa_cron_definir(boolean) TO service_role;
COMMENT ON FUNCTION public.monde_pessoa_cron_definir(boolean) IS
  'v6.6.5 (0332): liga/desliga o cron monde-pessoas (tick de Pessoas, 1/16/31/46) via cron.alter_job, relendo cron.job.active. Nasce inativo: ligar so DEPOIS do deploy da v6.6.5. Mudou cron.job: regenerar o baseline. SEM exigir_acesso POR DESENHO (operador via service_role; protegida por GRANT).';

SELECT cron.unschedule('monde-pessoas')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'monde-pessoas');

SELECT cron.alter_job(
  cron.schedule(
    'monde-pessoas',
    '1,16,31,46 * * * *',
    $cron$
      SELECT net.http_post(
        url := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'monde_app_url')
               || '/api/monde/ingest?mode=pessoas',
        headers := jsonb_build_object(
          'Authorization', 'Bearer ' || (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'monde_cron_secret'),
          'Content-Type', 'application/json'
        ),
        body := '{}'::jsonb,
        timeout_milliseconds := 320000
      );
    $cron$
  ),
  active := false
);
