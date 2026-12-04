-- ---------------------------------------------------------------------------
-- 0313 — feat(v6.6.2/M3): Fonte API, etapa 2 — ESPELHO DE CONTAS do Monde (contas a pagar/receber, categorias,
--        movimentação de conta bancária) em PARALELO às bases de upload "Lançamentos em aberto", "Lançamentos por
--        movimentação" e "Contas a receber" (schema `monde`) + a conferência dele contra o upload
--
-- DECLARAÇÃO PRÉVIA (regime aditivo / autônomo):
--   • O QUE FAZ — só objetos NOVOS, todos no schema `monde` ou `public.monde_ct_*`:
--       1. QUINZE tabelas: `monde.conta` (+ filhos `conta_categoria`, `conta_rateio`, `conta_item`, `conta_cartao_item`,
--          `conta_movimento`), `monde.movimentacao` (+ `movimentacao_dia`), `monde.conta_fila`, `monde.conta_alteracao`,
--          `monde.conta_webhook_entrega`, `monde.categoria`, `monde.conta_varredura`, `monde.contas_conferencia` e
--          `monde.contas_divergencia`. RLS ligada e REVOKE ALL de PUBLIC/anon/authenticated em todas.
--       2. TRÊS funções AUXILIARES no schema `monde` (`ct_validar_itens`, `ct_validar_filhos`, `ct_prova`), com REVOKE
--          explícito de PUBLIC, anon, authenticated e service_role (só o dono executa): só as chamam as RPCs abaixo
--          (SECURITY DEFINER, rodam como o dono).
--       3. DEZENOVE RPCs `SECURITY DEFINER` service_role-only `public.monde_ct_*` (§3 e §4; cada uma tem COMMENT): categorias, upsert de lista e de detalhe de conta, upsert de movimentação, fila (3), varredura (3),
--          alterações, webhook, conferência (fase 1 só leitura + fase 2 grava), dias de movimentação, controle, status,
--          poda e liga/desliga dos crons.
--       4. DOIS crons criados INATIVOS: `monde-contas` (10,25,40,55 * * * *) e `monde-contas-conferencia` (5 * * * *).
--   • POR QUE É ADITIVA / RETROCOMPATÍVEL com a `main` viva: nenhuma tabela, coluna, view, função ou dado pré-existente é
--     alterado. Nenhum DROP/TRUNCATE/UPDATE/DELETE no nível de topo (os DELETE/UPDATE que existem são de corpo de RPC —
--     runtime, sobre tabelas NOVAS). O único contato com objetos antigos é de LEITURA: `ingestao.carga` (hora e id da
--     carga), `raw.titulos_em_aberto`, `raw.lancamentos_movimentacao` e `raw.contas_receber` (só SELECT, só em
--     `monde_ct_conferir`) e `monde.ingest_control` (chaves `ct_*`, gravadas só por `monde_ct_controle_gravar`).
--   • BASE PARALELA, SEM FK: nenhuma tabela nova tem chave estrangeira para tabela do upload (a promoção do upload faz
--     `TRUNCATE … CASCADE` — 0278; uma FK seria varrida junto). Também NÃO há FK entre as tabelas novas: a integridade
--     dos filhos de `monde.conta` é a da RPC atômica `monde_ct_contas_detalhe_upsert` (apaga e reinsere tudo da conta
--     numa transação) e a conferência lê por junção, não por constraint.
--   • RPCs DE MÁQUINA: nenhuma chama `app.exigir_acesso` — não há sessão de usuário (quem chama é a rota
--     `/api/monde/ingest`, com service_role); a proteção é o GRANT (REVOKE de PUBLIC/anon/authenticated, EXECUTE só a
--     service_role), a mesma classe de `monde_vp_*` (0310) e `monde_ingest_*` (0178). Todas `SET search_path = ''` com
--     nomes qualificados. Parâmetro jsonb é VALIDADO e recusado com erro nomeado citando POSIÇÃO e CHAVE (nunca o conteúdo
--     da linha: um 23502/23514 cru vazaria a linha inteira no DETAIL — skill banco-e-rpc).
--   • PRIVACIDADE: `monde.conta.raw` guarda o detalhe da conta por ALLOWLIST montada no TS; o banco recusa, como defesa em
--     profundidade, `raw` com as chaves `document`, `observations`, `billet`, `check`, `card`, `attachments` (RAW_CAMPO_PROIBIDO).
--     `monde.conta.descricao` (texto livre do Monde) é guardada, mas NUNCA devolvida por `monde_ct_conferir`,
--     `monde_ct_status` nem gravada em `contas_conferencia.amostra`/`contas_divergencia` (só número, data, valores, ids).
--   • CONTROLE em `monde.ingest_control` (0178), só chaves `ct_*`, via `monde_ct_controle_gravar` (recusa nomeada para outra
--     chave); leitura pelo `monde_ingest_control_get` existente e por `monde_ct_status`.
--   • TRAVA: as RPCs de escrita NÃO tomam advisory lock próprio — a serialização é o `monde_ingest_claim` (lock da rota
--     `/api/monde/ingest`), que cobre também o ritmo de 1 chamada/1,3 s da API. Dentro de cada RPC a atomicidade é da
--     própria função (uma transação).
--   • CRONS NASCEM INATIVOS (molde 0280/0310): esta migration é aplicada ANTES do deploy da v6.6.2, e a rota da versão
--     anterior trata modo desconhecido como `incremental` — um cron ativo agora faria o incremental do espelho rodar a
--     mais. Ativação pós-deploy por RPC: `SELECT public.monde_ct_cron_definir(true)` (relê `cron.job.active` e falha alto
--     se o estado não bateu). Mudou `cron.job`: regenerar o baseline (`npm run db:baseline`) no mesmo commit.
--     `timeout_milliseconds := 320000` (> maxDuration 300 s da rota — lição da 0236).
--   • MAPA DE MINUTOS do lock compartilhado (`monde_ingest_claim`) — cada processo num minuto próprio:
--       incremental do espelho ........ 0/15/30/45 (leva até ~231 s: PRAZO_API_MS = 230 s)
--       monde-vendas-produto .......... 7/22/37/52  (0310)
--       monde-contas (esta) ........... 10/25/40/55 (orçamento ≤ 230 s: termina antes do próximo incremental)
--       monde-contas-conferencia (esta) :05 de toda hora (só age se há carga aplicada nova desde a última conferência)
--       monde-vendas-conferencia ...... 16:20 UTC (0312)
--       reconciliação do espelho ...... 06:05 / 06:20 / 06:35 UTC (0236)
--   • DEPENDÊNCIA DE UM PATCH DESTRUTIVO (aplicação HUMANA, TTY): `supabase/patches/0314_ingestao_processos_contas.sql`
--     alarga os dois CHECKs fechados do vigia e a RPC `ingestao_execucao_abrir` para os processos `monde-contas` e
--     `monde-contas-conferencia`, e corrige a descrição da expectativa `monde-vendas-conferencia`. Esta migration NÃO
--     depende dele: sem o patch o código roda inteiro e só não registra execução no vigia (`abrirExecucao` nunca lança).
--   • ENUMS FECHADOS: onde o contrato fecha a lista (`natureza`, `motivo`, `fonte`, `situacao`, `classe`, `base`) há CHECK
--     na tabela. O `tipo` de `monde.conta_varredura` (hoje só `abertas`) é validado DENTRO de `monde_ct_varredura_abrir`,
--     não por CHECK: ampliar CHECK é DESTRUTIVO (skill banco-e-rpc §5), ampliar o array da função não.
--   • DOWN (manual, destrutivo — comentário `--`, não bloco; só tabelas/RPCs NOVAS, sem dado a restaurar além do que a API
--     devolve de novo; as 15 tabelas na ordem inversa de dependência não importa — não há FK):
--       SELECT cron.unschedule('monde-contas');
--       SELECT cron.unschedule('monde-contas-conferencia');
--       DROP FUNCTION public.monde_ct_cron_definir(boolean);
--       DROP FUNCTION public.monde_ct_podar();
--       DROP FUNCTION public.monde_ct_status();
--       DROP FUNCTION public.monde_ct_controle_gravar(jsonb);
--       DROP FUNCTION public.monde_ct_movimento_dias(date, date);
--       DROP FUNCTION public.monde_ct_movimentos_sem_detalhe(integer);
--       DROP FUNCTION public.monde_ct_conferencia_gravar(text, uuid, jsonb);
--       DROP FUNCTION public.monde_ct_conferir(text, integer);
--       DROP FUNCTION public.monde_ct_webhook_registrar(text, text, timestamptz, uuid[]);
--       DROP FUNCTION public.monde_ct_alteracoes_registrar(jsonb);
--       DROP FUNCTION public.monde_ct_varredura_concluir(bigint);
--       DROP FUNCTION public.monde_ct_varredura_avancar(bigint, text, integer, integer);
--       DROP FUNCTION public.monde_ct_varredura_abrir(text, jsonb);
--       DROP FUNCTION public.monde_ct_fila_falha(uuid, text);
--       DROP FUNCTION public.monde_ct_fila_proximos(integer);
--       DROP FUNCTION public.monde_ct_fila_enfileirar(uuid[], text, smallint);
--       DROP FUNCTION public.monde_ct_movimentacoes_upsert(jsonb, date[]);
--       DROP FUNCTION public.monde_ct_contas_detalhe_upsert(jsonb, uuid[], timestamptz);
--       DROP FUNCTION public.monde_ct_contas_lista_upsert(jsonb, bigint, text, smallint);
--       DROP FUNCTION public.monde_ct_categorias_upsert(jsonb);
--       DROP FUNCTION monde.ct_prova(text, boolean);
--       DROP FUNCTION monde.ct_validar_filhos(jsonb, text, text[], text[], text[]);
--       DROP FUNCTION monde.ct_validar_itens(jsonb, text, text[], text[], text[]);
--       DROP TABLE monde.contas_divergencia, monde.contas_conferencia, monde.conta_varredura, monde.categoria,
--                  monde.conta_webhook_entrega, monde.conta_alteracao, monde.conta_fila, monde.movimentacao_dia,
--                  monde.movimentacao, monde.conta_movimento, monde.conta_cartao_item, monde.conta_item,
--                  monde.conta_rateio, monde.conta_categoria, monde.conta;
--       DELETE FROM monde.ingest_control WHERE chave LIKE 'ct\_%';
-- ---------------------------------------------------------------------------

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 1. Tabelas
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 1.1 A conta (bill) do Monde. Campos de LISTA preenchidos pela lista; de DETALHE anuláveis até o 1º detalhe.
--     `numero` é guardado com btrim (o arquivo do upload casa com `number` da API depois do btrim).
CREATE TABLE IF NOT EXISTS monde.conta (
  id                  uuid          PRIMARY KEY,
  -- LISTA
  numero              text,
  natureza            text          NOT NULL,
  tipo                text          NOT NULL,
  moeda               text,
  valor               numeric(16,2),
  valor_final         numeric(16,2),
  emissao             date,
  vencimento          date,
  liquidacao          date,
  criada_monde_em     timestamptz,
  cancelada           boolean       NOT NULL DEFAULT false,
  conferida_monde     boolean,
  fatura_fechada      boolean,
  gerada_sistema      boolean,
  descricao           text,
  -- DETALHE (anuláveis até o 1º detalhe)
  venda_id            uuid,
  pessoa_id           uuid,
  empresa_id          uuid,
  conta_bancaria_id   uuid,
  forma_pagamento_id  uuid,
  operacao_id         uuid,
  regra_fatura_id     uuid,
  conferido           text,
  -- CONTROLE
  hash_lista          text,
  lista_vista_em      timestamptz,
  varredura_vista_id  bigint,
  detalhe_lido_em     timestamptz,
  excluida_em         timestamptz,
  raw                 jsonb,
  atualizado_em       timestamptz   NOT NULL DEFAULT now(),

  CONSTRAINT conta_natureza_check CHECK (natureza IN ('credit', 'debit')),
  CONSTRAINT conta_raw_objeto_check CHECK (raw IS NULL OR jsonb_typeof(raw) = 'object')
);
CREATE INDEX IF NOT EXISTS idx_monde_conta_numero            ON monde.conta (numero);
-- Universo do "Em aberto" (conferência e varredura): ~12 mil linhas num universo de dezenas de milhares.
CREATE INDEX IF NOT EXISTS idx_monde_conta_abertas           ON monde.conta (numero)
  WHERE liquidacao IS NULL AND NOT cancelada AND excluida_em IS NULL;
CREATE INDEX IF NOT EXISTS idx_monde_conta_liquidacao        ON monde.conta (liquidacao) WHERE liquidacao IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_monde_conta_vencimento_credit ON monde.conta (vencimento) WHERE natureza = 'credit';
CREATE INDEX IF NOT EXISTS idx_monde_conta_varredura_vista   ON monde.conta (varredura_vista_id) WHERE varredura_vista_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_monde_conta_sem_detalhe       ON monde.conta (id) WHERE detalhe_lido_em IS NULL AND excluida_em IS NULL;
ALTER TABLE monde.conta ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta IS
  'v6.6.2: espelho das contas (bills) da API Monde, PARALELO as bases de upload (sem FK para elas). Campos de lista vem de /bills, de detalhe de /bills/{id} (anulaveis ate o 1o detalhe). numero com btrim. excluida_em = o detalhe devolveu 404. raw = detalhe por ALLOWLIST (sem document, observations, billet, check, card, attachments). descricao e texto livre: nunca devolvida por RPC de conferencia/status. Escrita so por monde_ct_* (service_role).';

-- 1.2 Filhos do detalhe. Substituídos por inteiro, por conta, a cada detalhe lido.
CREATE TABLE IF NOT EXISTS monde.conta_categoria (
  conta_id      uuid          NOT NULL,
  posicao       integer       NOT NULL,
  categoria_id  uuid          NOT NULL,
  valor         numeric(16,2) NOT NULL,
  PRIMARY KEY (conta_id, posicao)
);
ALTER TABLE monde.conta_categoria ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta_categoria FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta_categoria IS
  'v6.6.2: categorias da conta (categories[] do detalhe). valor SEMPRE positivo na API; a natureza (sinal) vem de monde.categoria.natureza. Substituida por inteiro a cada detalhe (monde_ct_contas_detalhe_upsert).';

CREATE TABLE IF NOT EXISTS monde.conta_rateio (
  conta_id    uuid          NOT NULL,
  tipo        text          NOT NULL,
  posicao     integer       NOT NULL,
  alvo_id     uuid          NOT NULL,
  percentual  numeric(12,6),
  valor       numeric(16,2),
  PRIMARY KEY (conta_id, tipo, posicao),
  CONSTRAINT conta_rateio_tipo_check CHECK (tipo IN ('empresa', 'centro_custo'))
);
ALTER TABLE monde.conta_rateio ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta_rateio FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta_rateio IS
  'v6.6.2: rateio da conta (apportionments.per_company / per_cost_center do detalhe). alvo_id = empresa ou centro de custo conforme tipo. Substituida por inteiro a cada detalhe.';

CREATE TABLE IF NOT EXISTS monde.conta_item (
  conta_id          uuid          NOT NULL,
  posicao           integer       NOT NULL,
  item_id           uuid          NOT NULL,
  lado              text,
  tipo              text,
  valor             numeric(16,2),
  venda_id          uuid,
  venda_produto_id  uuid,
  PRIMARY KEY (conta_id, posicao)
);
ALTER TABLE monde.conta_item ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta_item FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta_item IS
  'v6.6.2: itens da conta (items[] do detalhe): lado, tipo, valor e a venda/produto de venda a que o item se liga. Substituida por inteiro a cada detalhe.';

-- Linhas de cartão: FATURA (conta kind = credit_card_invoice) -> compras. conta_id = a conta/compra que a linha liquida.
CREATE TABLE IF NOT EXISTS monde.conta_cartao_item (
  fatura_id     uuid          NOT NULL,
  posicao       integer       NOT NULL,
  data          date          NOT NULL,
  valor         numeric(16,2) NOT NULL,
  movimento_id  uuid,
  conta_id      uuid,
  PRIMARY KEY (fatura_id, posicao)
);
CREATE INDEX IF NOT EXISTS idx_monde_conta_cartao_item_conta     ON monde.conta_cartao_item (conta_id) WHERE conta_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_monde_conta_cartao_item_movimento ON monde.conta_cartao_item (movimento_id) WHERE movimento_id IS NOT NULL;
ALTER TABLE monde.conta_cartao_item ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta_cartao_item FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta_cartao_item IS
  'v6.6.2: credit_card_items[] do detalhe de uma FATURA de cartao: data, valor (sinal cru), movement.id (movimento em conta de cartao: fora da Movimentacao do upload) e bill.id (a compra que a linha liquida). Chave de expansao da fatura nas compras na conferencia da Movimentacao.';

CREATE TABLE IF NOT EXISTS monde.conta_movimento (
  conta_id      uuid NOT NULL,
  movimento_id  uuid NOT NULL,
  PRIMARY KEY (conta_id, movimento_id)
);
CREATE INDEX IF NOT EXISTS idx_monde_conta_movimento_movimento ON monde.conta_movimento (movimento_id);
ALTER TABLE monde.conta_movimento ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta_movimento FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta_movimento IS
  'v6.6.2: movements[] do detalhe da conta (so o id do movimento). Liga a conta aos seus movimentos de conta bancaria na conferencia da Movimentacao.';

-- 1.3 Movimentação de conta bancária (account_movements).
CREATE TABLE IF NOT EXISTS monde.movimentacao (
  id                 uuid          PRIMARY KEY,
  data               date          NOT NULL,
  valor              numeric(16,2) NOT NULL,
  natureza           text          NOT NULL,
  descricao          text,
  -- DETALHE (anuláveis até o 1º detalhe)
  conta_bancaria_id  uuid,
  conta_id           uuid,
  fatura_id          uuid,
  contrapartida_id   uuid,
  detalhe_lido_em    timestamptz,
  -- CONTROLE
  lista_vista_em     timestamptz,
  excluida_em        timestamptz,
  atualizado_em      timestamptz   NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_monde_movimentacao_data     ON monde.movimentacao (data);
CREATE INDEX IF NOT EXISTS idx_monde_movimentacao_conta    ON monde.movimentacao (conta_id) WHERE conta_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_monde_movimentacao_fatura   ON monde.movimentacao (fatura_id) WHERE fatura_id IS NOT NULL;
ALTER TABLE monde.movimentacao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.movimentacao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.movimentacao IS
  'v6.6.2: movimentos de conta bancaria (account_movements) da API Monde. valor COM sinal. Do detalhe: conta bancaria, conta (bill), fatura de cartao e contrapartida (transferencia: fora da Movimentacao do upload). excluida_em: sumiu da lista de um dia lido por inteiro. descricao e texto livre: nunca devolvida por RPC de conferencia/status.';

CREATE TABLE IF NOT EXISTS monde.movimentacao_dia (
  data       date        PRIMARY KEY,
  lida_em    timestamptz NOT NULL,
  movimentos integer     NOT NULL,
  paginas    integer
);
ALTER TABLE monde.movimentacao_dia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.movimentacao_dia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.movimentacao_dia IS
  'v6.6.2: ultimo instante em que cada dia de movimentacao foi lido POR INTEIRO (monde_ct_movimentacoes_upsert com o dia em p_dias_completos). movimentos = quantos nao excluidos o dia tinha ao fim da leitura. paginas fica NULL (a RPC nao recebe a contagem de paginas).';

-- 1.4 Fila, alterações, entregas de webhook, categorias, varreduras.
CREATE TABLE IF NOT EXISTS monde.conta_fila (
  conta_id       uuid        PRIMARY KEY,
  motivo         text        NOT NULL,
  prioridade     smallint    NOT NULL DEFAULT 0,
  enfileirada_em timestamptz NOT NULL DEFAULT now(),
  tentativas     integer     NOT NULL DEFAULT 0,
  ultimo_erro    text,
  -- Último SINAL (enfileiramento de qualquer origem; o reenfileiramento atualiza). A leitura do detalhe só tira da fila
  -- quem não teve sinal DEPOIS dela (revisor-db M4: aviso de webhook entre o GET e o upsert não pode se perder).
  sinal_em       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT conta_fila_motivo_check CHECK (motivo IN ('descoberta', 'lista', 'sumida', 'webhook', 'historico', 'conferencia', 'movimento', 'manual')),
  CONSTRAINT conta_fila_prioridade_check CHECK (prioridade IN (0, 1))
);
CREATE INDEX IF NOT EXISTS idx_monde_conta_fila_ordem ON monde.conta_fila (prioridade, enfileirada_em, conta_id);
ALTER TABLE monde.conta_fila ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta_fila FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta_fila IS
  'v6.6.2: contas a (re)ler o DETALHE. prioridade 0 = vivo (lista/webhook/sumida/conferencia), 1 = historico. Sem FK (a conta pode nao existir ainda). Nao rebaixa prioridade de quem ja esta na fila.';

-- Alterações conhecidas da conta, MESCLADAS: inicio = maior limite inferior provado; fim = maior limite superior. Pontual => inicio = fim.
CREATE TABLE IF NOT EXISTS monde.conta_alteracao (
  conta_id       uuid        PRIMARY KEY,
  inicio         timestamptz NOT NULL,
  fim            timestamptz NOT NULL,
  fonte          text        NOT NULL,
  atualizado_em  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT conta_alteracao_fonte_check CHECK (fonte IN ('webhook', 'logs', 'lista')),
  CONSTRAINT conta_alteracao_intervalo_check CHECK (inicio <= fim)
);
ALTER TABLE monde.conta_alteracao ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta_alteracao FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta_alteracao IS
  'v6.6.2: alteracoes conhecidas de cada conta, MESCLADAS (inicio = maior limite inferior provado, fim = maior limite superior; fonte = a do maior inicio): webhook/logs (pontual: inicio = fim = instante) ou lista (INTERVALO [inicio da varredura completa anterior, leitura da pagina que mostrou a mudanca]; so para conta vista pela anterior). Base da classificacao "em transito" da conferencia: prova de lista so vale com inicio >= T_upload - folga.';

CREATE TABLE IF NOT EXISTS monde.conta_webhook_entrega (
  entrega_id   text        PRIMARY KEY,
  evento       text        NOT NULL,
  ocorrida_em  timestamptz NOT NULL,
  recebida_em  timestamptz NOT NULL DEFAULT now(),
  contas       integer     NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_monde_conta_webhook_entrega_recebida ON monde.conta_webhook_entrega (recebida_em);
ALTER TABLE monde.conta_webhook_entrega ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta_webhook_entrega FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta_webhook_entrega IS
  'v6.6.2: entregas de webhook ja vistas (dedup por X-Monde-Delivery). Retencao 30 dias (monde_ct_podar). So o id, o evento, a hora e quantas contas: o corpo NUNCA e guardado.';

CREATE TABLE IF NOT EXISTS monde.categoria (
  id             uuid        PRIMARY KEY,
  descricao      text,
  natureza       text        NOT NULL,
  repasse        boolean     NOT NULL DEFAULT false,
  atualizado_em  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT categoria_natureza_check CHECK (natureza IN ('revenue', 'expense'))
);
ALTER TABLE monde.categoria ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.categoria FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.categoria IS
  'v6.6.2: categorias do Monde (/categories). natureza revenue|expense define o SINAL do valor da conta: o amount de categories[] e sempre positivo; receita +, despesa -.';

CREATE TABLE IF NOT EXISTS monde.conta_varredura (
  id           bigserial   PRIMARY KEY,
  tipo         text        NOT NULL,
  filtro       jsonb       NOT NULL DEFAULT '{}'::jsonb,
  "cursor"     text,
  paginas      integer     NOT NULL DEFAULT 0,
  contas       integer     NOT NULL DEFAULT 0,
  iniciada_em  timestamptz NOT NULL DEFAULT now(),
  concluida_em timestamptz,
  CONSTRAINT conta_varredura_filtro_objeto_check CHECK (jsonb_typeof(filtro) = 'object')
);
-- No máximo UMA varredura aberta por tipo.
CREATE UNIQUE INDEX IF NOT EXISTS uq_monde_conta_varredura_aberta ON monde.conta_varredura (tipo) WHERE concluida_em IS NULL;
CREATE INDEX IF NOT EXISTS idx_monde_conta_varredura_completas ON monde.conta_varredura (tipo, iniciada_em DESC) WHERE concluida_em IS NOT NULL;
ALTER TABLE monde.conta_varredura ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.conta_varredura FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.conta_varredura IS
  'v6.6.2: varreduras RETOMAVEIS da lista de contas (tipo hoje: abertas). cursor/paginas/contas avancam por tick; so a varredura COMPLETA (concluida_em) autoriza marcar conta "sumida" e dar prova de alteracao por lista. No maximo uma aberta por tipo (indice unico parcial).';

-- 1.5 Conferência (uma linha por execução e base) e divergências que atravessam execuções.
CREATE TABLE IF NOT EXISTS monde.contas_conferencia (
  id                bigserial   PRIMARY KEY,
  executada_em      timestamptz NOT NULL DEFAULT now(),
  base              text        NOT NULL,
  carga_id          uuid        NOT NULL,
  t_upload          timestamptz NOT NULL,
  janela_inicio     date,
  janela_fim        date,
  situacao          text        NOT NULL,
  motivo            text,
  titulos_upload    integer     NOT NULL,
  titulos_api       integer     NOT NULL,
  iguais            integer     NOT NULL,
  atrasadas         integer     NOT NULL,
  em_transito       integer     NOT NULL,
  reais             integer     NOT NULL,
  nao_classificadas integer     NOT NULL,
  amostra           jsonb       NOT NULL DEFAULT '[]'::jsonb,
  CONSTRAINT contas_conferencia_base_check CHECK (base IN ('lancamentos-aberto', 'lancamentos-movimentacao', 'contas-receber')),
  CONSTRAINT contas_conferencia_situacao_check CHECK (situacao IN ('completa', 'parcial'))
);
CREATE INDEX IF NOT EXISTS idx_monde_contas_conferencia_base_exec  ON monde.contas_conferencia (base, executada_em DESC);
CREATE INDEX IF NOT EXISTS idx_monde_contas_conferencia_base_carga ON monde.contas_conferencia (base, carga_id);
ALTER TABLE monde.contas_conferencia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.contas_conferencia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.contas_conferencia IS
  'v6.6.2: uma linha por execucao da conferencia de cada base (monde_ct_conferencia_gravar). janela_* sao NULL no Em aberto (universo inteiro). amostra = divergencias (reais primeiro) so com chave/numero/data/valores/classe: NUNCA nome, descricao ou documento. Retencao 180 dias.';

CREATE TABLE IF NOT EXISTS monde.contas_divergencia (
  base                 text        NOT NULL,
  carga_id             uuid        NOT NULL,
  chave                text        NOT NULL,
  numero               text,
  data                 date,
  primeira_em          timestamptz NOT NULL DEFAULT now(),
  execucoes_sem_prova  integer     NOT NULL DEFAULT 0,
  classe               text        NOT NULL,
  atualizado_em        timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (base, carga_id, chave),
  CONSTRAINT contas_divergencia_base_check CHECK (base IN ('lancamentos-aberto', 'lancamentos-movimentacao', 'contas-receber')),
  CONSTRAINT contas_divergencia_classe_check CHECK (classe IN ('nao_classificada', 'atrasada', 'em_transito', 'real'))
);
ALTER TABLE monde.contas_divergencia ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON monde.contas_divergencia FROM PUBLIC, anon, authenticated;
COMMENT ON TABLE monde.contas_divergencia IS
  'v6.6.2: divergencias NAO CLASSIFICADAS carregadas entre execucoes da conferencia da mesma carga: execucoes_sem_prova + 1 a cada execucao sem prova; a 3a vira classe real. So numero/data/chave: nunca nome, descricao ou documento. Podada 30 dias depois de uma conferencia completa da carga.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 2. Auxiliares (schema monde — sem EXECUTE para ninguém além do dono; só as RPCs abaixo as chamam)
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 2.1 Valida um array jsonb de objetos: forma, chaves permitidas, chaves obrigatórias e chaves que são uuid.
--     Cita SEMPRE posição (1-based) e nome da chave — nunca o conteúdo.
CREATE OR REPLACE FUNCTION monde.ct_validar_itens(
  p_itens        jsonb,
  p_rotulo       text,
  p_permitidas   text[],
  p_obrigatorias text[],
  p_uuids        text[]
)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = ''
AS $$
DECLARE
  v_pos bigint;
  v_k   text;
  v_re  constant text := '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';
BEGIN
  IF p_itens IS NULL OR jsonb_typeof(p_itens) <> 'array' THEN
    RAISE EXCEPTION 'ITENS_INVALIDOS: % deve ser um array json', p_rotulo USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x) <> 'object'
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'ITEM_INVALIDO: % posicao % nao e um objeto json', p_rotulo, v_pos USING ERRCODE = '22023';
  END IF;

  -- Chave que não é permitida seria ignorada em silêncio por jsonb_populate_record: recusa citando posição e chave.
  SELECT t.pos, k.k INTO v_pos, v_k
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_object_keys(t.x) AS k(k)
   WHERE NOT (k.k = ANY (p_permitidas))
   ORDER BY t.pos, k.k LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'CHAVE_DESCONHECIDA: % posicao % traz a chave "%", que nao e permitida', p_rotulo, v_pos, v_k
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos, o.o INTO v_pos, v_k
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL unnest(p_obrigatorias) AS o(o)
   WHERE COALESCE(jsonb_typeof(t.x -> o.o), 'null') = 'null'
   ORDER BY t.pos, o.o LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'CAMPO_OBRIGATORIO: % posicao % sem a chave obrigatoria "%"', p_rotulo, v_pos, v_k USING ERRCODE = '22023';
  END IF;

  SELECT t.pos, u.u INTO v_pos, v_k
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL unnest(p_uuids) AS u(u)
   WHERE (t.x ->> u.u) IS NOT NULL AND (t.x ->> u.u) !~ v_re
   ORDER BY t.pos, u.u LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'UUID_INVALIDO: % posicao % traz a chave "%" que nao e um uuid', p_rotulo, v_pos, v_k USING ERRCODE = '22023';
  END IF;
END;
$$;
REVOKE EXECUTE ON FUNCTION monde.ct_validar_itens(jsonb, text, text[], text[], text[]) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.ct_validar_itens(jsonb, text, text[], text[], text[]) IS
  'v6.6.2: auxiliar das RPCs monde_ct_*. Valida array jsonb de objetos (forma, chaves permitidas, obrigatorias, uuids) citando so posicao e nome de chave. Sem EXECUTE para anon/authenticated/service_role: so as RPCs SECURITY DEFINER (dono) a chamam.';

-- 2.2 Idem para um ARRAY FILHO de cada item (p_chave): array de objetos com chaves permitidas/obrigatórias/uuid.
CREATE OR REPLACE FUNCTION monde.ct_validar_filhos(
  p_itens        jsonb,
  p_chave        text,
  p_permitidas   text[],
  p_obrigatorias text[],
  p_uuids        text[]
)
RETURNS void
LANGUAGE plpgsql
STABLE
SET search_path = ''
AS $$
DECLARE
  v_pos bigint;
  v_n   bigint;
  v_k   text;
  v_re  constant text := '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';
BEGIN
  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x -> p_chave) IS DISTINCT FROM 'array'
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'FILHO_INVALIDO: item % deve trazer "%" como array json', v_pos, p_chave USING ERRCODE = '22023';
  END IF;

  SELECT t.pos, c.n INTO v_pos, v_n
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_array_elements(t.x -> p_chave) WITH ORDINALITY AS c(y, n)
   WHERE jsonb_typeof(c.y) <> 'object'
   ORDER BY t.pos, c.n LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'FILHO_INVALIDO: item % "%" elemento % nao e um objeto json', v_pos, p_chave, v_n USING ERRCODE = '22023';
  END IF;

  SELECT t.pos, c.n, k.k INTO v_pos, v_n, v_k
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_array_elements(t.x -> p_chave) WITH ORDINALITY AS c(y, n),
         LATERAL jsonb_object_keys(c.y) AS k(k)
   WHERE NOT (k.k = ANY (p_permitidas))
   ORDER BY t.pos, c.n, k.k LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'FILHO_CHAVE_DESCONHECIDA: item % "%" elemento % traz a chave "%", que nao e permitida', v_pos, p_chave, v_n, v_k
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos, c.n, o.o INTO v_pos, v_n, v_k
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_array_elements(t.x -> p_chave) WITH ORDINALITY AS c(y, n),
         LATERAL unnest(p_obrigatorias) AS o(o)
   WHERE COALESCE(jsonb_typeof(c.y -> o.o), 'null') = 'null'
   ORDER BY t.pos, c.n, o.o LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'FILHO_CAMPO_OBRIGATORIO: item % "%" elemento % sem a chave obrigatoria "%"', v_pos, p_chave, v_n, v_k
      USING ERRCODE = '22023';
  END IF;

  SELECT t.pos, c.n, u.u INTO v_pos, v_n, v_k
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_array_elements(t.x -> p_chave) WITH ORDINALITY AS c(y, n),
         LATERAL unnest(p_uuids) AS u(u)
   WHERE (c.y ->> u.u) IS NOT NULL AND (c.y ->> u.u) !~ v_re
   ORDER BY t.pos, c.n, u.u LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'FILHO_UUID_INVALIDO: item % "%" elemento % traz a chave "%" que nao e um uuid', v_pos, p_chave, v_n, v_k
      USING ERRCODE = '22023';
  END IF;
END;
$$;
REVOKE EXECUTE ON FUNCTION monde.ct_validar_filhos(jsonb, text, text[], text[], text[]) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.ct_validar_filhos(jsonb, text, text[], text[], text[]) IS
  'v6.6.2: auxiliar das RPCs monde_ct_*. Valida o array filho p_chave de cada item (forma, chaves permitidas, obrigatorias, uuids) citando so posicao do item, do elemento e nome de chave. Sem EXECUTE para anon/authenticated/service_role.';

-- 2.3 Prova de uma divergência por NÚMERO: ids de TODAS as contas com aquele número (qualquer estado — a conta que o
--     upload ainda mostra aberta pode estar liquidada/cancelada/excluída no espelho), a alteração conhecida mais recente
--     e o menor detalhe_lido_em (NULL se alguma ainda não teve detalhe lido). Só ids, instantes e fonte.
--     p_com_faturas (só a Movimentação): a linha de uma fatura de cartão expandida leva o número da COMPRA, mas quem
--     define o valor/data da linha é o detalhe da FATURA (conta_cartao_item) — então as faturas que ligam a essas contas
--     (conta_cartao_item.conta_id → fatura_id) entram nos ids, na alteração e no detalhe_lido_em: reler só a compra não
--     corrigiria uma fatura defasada.
CREATE OR REPLACE FUNCTION monde.ct_prova(p_numero text, p_com_faturas boolean DEFAULT false)
RETURNS TABLE (contas_ids uuid[], alt_inicio timestamptz, alt_fim timestamptz, alt_fonte text, det_lido_em timestamptz)
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  WITH b AS (
    SELECT c.id, c.detalhe_lido_em FROM monde.conta c WHERE c.numero = p_numero
  ), e AS (
    SELECT b.id, b.detalhe_lido_em FROM b
    UNION
    SELECT f.id, f.detalhe_lido_em
      FROM b
      JOIN monde.conta_cartao_item ci ON ci.conta_id = b.id
      JOIN monde.conta f ON f.id = ci.fatura_id
     WHERE p_com_faturas
  )
  SELECT x.ids, a2.inicio, a2.fim, a2.fonte, x.det
    FROM (
      SELECT array_agg(e.id ORDER BY e.id) AS ids,
             CASE WHEN bool_or(e.detalhe_lido_em IS NULL) THEN NULL ELSE min(e.detalhe_lido_em) END AS det
        FROM e
    ) x
    LEFT JOIN LATERAL (
      SELECT a.inicio, a.fim, a.fonte
        FROM monde.conta_alteracao a
       WHERE a.conta_id IN (SELECT e.id FROM e)
       ORDER BY a.fim DESC, a.conta_id
       LIMIT 1
    ) a2 ON true
$$;
REVOKE EXECUTE ON FUNCTION monde.ct_prova(text, boolean) FROM PUBLIC, anon, authenticated, service_role;
COMMENT ON FUNCTION monde.ct_prova(text, boolean) IS
  'v6.6.2: auxiliar de monde_ct_conferir. Por numero: ids das contas (com p_com_faturas, tambem as faturas de cartao que ligam a elas), alteracao conhecida (mesclada: maior inicio, maior fim) e menor detalhe_lido_em (NULL se alguma sem detalhe). Sem EXECUTE para anon/authenticated/service_role.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 3. RPCs de ESCRITA (service_role-only; sem exigir_acesso — job de servidor, como monde_vp_* e monde_ingest_*)
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 3.1 Categorias (/categories). p_itens: [{id, natureza, descricao?, repasse?}].
CREATE OR REPLACE FUNCTION public.monde_ct_categorias_upsert(p_itens jsonb)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_pos bigint;
  v_ins integer;
  v_upd integer;
BEGIN
  PERFORM monde.ct_validar_itens(p_itens, 'p_itens',
    ARRAY['id', 'descricao', 'natureza', 'repasse'], ARRAY['id', 'natureza'], ARRAY['id']);

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE (t.x ->> 'natureza') NOT IN ('revenue', 'expense')
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'NATUREZA_INVALIDA: p_itens posicao % com natureza diferente de revenue/expense', v_pos USING ERRCODE = '22023';
  END IF;

  WITH e AS (
    SELECT DISTINCT ON (r.id) r.id, r.descricao, r.natureza, COALESCE(r.repasse, false) AS repasse
      FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
           LATERAL jsonb_populate_record(NULL::monde.categoria, t.x) AS r
     ORDER BY r.id, t.pos DESC
  ), ant AS (
    SELECT e.id, c.id IS NOT NULL AS existe
      FROM e LEFT JOIN monde.categoria c ON c.id = e.id
  ), up AS (
    INSERT INTO monde.categoria AS c (id, descricao, natureza, repasse, atualizado_em)
    SELECT e.id, e.descricao, e.natureza, e.repasse, now() FROM e
    ON CONFLICT (id) DO UPDATE SET
      descricao     = EXCLUDED.descricao,
      natureza      = EXCLUDED.natureza,
      repasse       = EXCLUDED.repasse,
      atualizado_em = now()
    RETURNING c.id
  )
  SELECT count(*) FILTER (WHERE NOT ant.existe), count(*) FILTER (WHERE ant.existe)
    INTO v_ins, v_upd
    FROM ant;

  RETURN jsonb_build_object('total', v_ins + v_upd, 'inseridas', v_ins, 'atualizadas', v_upd);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_categorias_upsert(jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_categorias_upsert(jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_ct_categorias_upsert(jsonb) IS
  'v6.6.2: upsert das categorias do Monde. p_itens = [{id, natureza (revenue|expense), descricao?, repasse?}]; chave desconhecida, campo obrigatorio ausente, uuid ou natureza invalidos sao recusados citando posicao e chave. Retorna {total, inseridas, atualizadas}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.2 Upsert dos campos de LISTA de contas (+ hash vindo do TS). Conta nova ou hash diferente => fila (prioridade 0,
--     'lista'). Com varredura, grava varredura_vista_id e, para conta já conhecida com hash diferente, registra
--     alteração fonte 'lista' com intervalo [início da última varredura COMPLETA do tipo, now()] — SÓ se essa varredura
--     anterior VIU a conta com hash conhecido (sem isso o limite inferior não tem lastro e nada se prova: cai em /logs).
--     Conta que reaparece (excluida_em preenchida) conta como alterada.
--     p_itens: [{id, natureza, tipo, hash_lista, numero?, moeda?, valor?, valor_final?, emissao?, vencimento?,
--     liquidacao?, criada_monde_em?, cancelada?, conferida_monde?, fatura_fechada?, gerada_sistema?, descricao?}].
--     Os campos de lista são SEMPRE sobrescritos pelo valor do payload (ausente = NULL; cancelada ausente = false).
--     p_motivo/p_prioridade: com que motivo e prioridade a conta nova/alterada entra na fila (padrão 'lista'/0). As
--     listas do HISTÓRICO passam ('historico', 1): senão dezenas de milhares de contas antigas entrariam na prioridade
--     viva e segurariam por dias os avisos de webhook e a descoberta do dia. A fila nunca rebaixa (LEAST).
CREATE OR REPLACE FUNCTION public.monde_ct_contas_lista_upsert(
  p_itens jsonb, p_varredura_id bigint DEFAULT NULL, p_motivo text DEFAULT 'lista', p_prioridade smallint DEFAULT 0
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_pos     bigint;
  v_dup_n   integer;
  v_tipo    text;
  v_ini     timestamptz;
  v_ant_ini timestamptz;
  v_ant_id  bigint;
  v_nov     integer;
  v_alt     integer;
  v_ig      integer;
  v_enf     integer;
BEGIN
  PERFORM monde.ct_validar_itens(p_itens, 'p_itens',
    ARRAY['id', 'numero', 'natureza', 'tipo', 'moeda', 'valor', 'valor_final', 'emissao', 'vencimento', 'liquidacao',
          'criada_monde_em', 'cancelada', 'conferida_monde', 'fatura_fechada', 'gerada_sistema', 'descricao', 'hash_lista'],
    ARRAY['id', 'natureza', 'tipo', 'hash_lista'], ARRAY['id']);

  IF p_motivo IS NULL OR NOT (p_motivo = ANY (ARRAY['descoberta', 'lista', 'sumida', 'historico', 'conferencia', 'movimento', 'manual']::text[])) THEN
    RAISE EXCEPTION 'MOTIVO_INVALIDO: % (aceitos: descoberta, lista, sumida, historico, conferencia, movimento, manual)', p_motivo
      USING ERRCODE = '22023';
  END IF;
  IF p_prioridade IS NULL OR p_prioridade NOT IN (0, 1) THEN
    RAISE EXCEPTION 'PRIORIDADE_INVALIDA: % (aceitas: 0 = vivo, 1 = historico)', p_prioridade USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE (t.x ->> 'natureza') NOT IN ('credit', 'debit')
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'NATUREZA_INVALIDA: p_itens posicao % com natureza diferente de credit/debit', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT count(*) INTO v_dup_n FROM (
    SELECT t.x ->> 'id' FROM jsonb_array_elements(p_itens) AS t(x) GROUP BY 1 HAVING count(*) > 1
  ) d;
  IF v_dup_n > 0 THEN
    RAISE EXCEPTION 'ID_REPETIDO: % id(s) de conta repetido(s) no payload', v_dup_n USING ERRCODE = '22023';
  END IF;

  IF p_varredura_id IS NOT NULL THEN
    SELECT v.tipo, v.iniciada_em INTO v_tipo, v_ini
      FROM monde.conta_varredura v WHERE v.id = p_varredura_id AND v.concluida_em IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'VARREDURA_NAO_ABERTA: a varredura % nao existe ou ja foi concluida', p_varredura_id USING ERRCODE = '22023';
    END IF;
    SELECT v.id, v.iniciada_em INTO v_ant_id, v_ant_ini
      FROM monde.conta_varredura v
     WHERE v.tipo = v_tipo AND v.concluida_em IS NOT NULL AND v.id <> p_varredura_id
     ORDER BY v.iniciada_em DESC, v.id DESC
     LIMIT 1;
  END IF;

  WITH e AS (
    SELECT r.id, NULLIF(btrim(r.numero), '') AS numero, r.natureza, r.tipo, r.moeda, r.valor, r.valor_final,
           r.emissao, r.vencimento, r.liquidacao, r.criada_monde_em, COALESCE(r.cancelada, false) AS cancelada,
           r.conferida_monde, r.fatura_fechada, r.gerada_sistema, r.descricao, r.hash_lista
      FROM jsonb_array_elements(p_itens) AS t(x),
           LATERAL jsonb_populate_record(NULL::monde.conta, t.x) AS r
  ), ant AS (
    SELECT e.id,
           c.id IS NOT NULL AS existe,
           (c.hash_lista IS DISTINCT FROM e.hash_lista OR c.excluida_em IS NOT NULL) AS mudou,
           -- Prova por lista só com lastro (revisor-db M3): a varredura completa ANTERIOR viu a conta (hash conhecido).
           -- Conta nascida do detalhe (hash nulo) ou vista só numa varredura mais antiga não prova nada aqui.
           (v_ant_id IS NOT NULL AND c.hash_lista IS NOT NULL AND c.varredura_vista_id = v_ant_id) AS vista_na_anterior
      FROM e LEFT JOIN monde.conta c ON c.id = e.id
  ), up AS (
    INSERT INTO monde.conta AS a (
      id, numero, natureza, tipo, moeda, valor, valor_final, emissao, vencimento, liquidacao, criada_monde_em,
      cancelada, conferida_monde, fatura_fechada, gerada_sistema, descricao,
      hash_lista, lista_vista_em, varredura_vista_id, atualizado_em
    )
    SELECT e.id, e.numero, e.natureza, e.tipo, e.moeda, e.valor, e.valor_final, e.emissao, e.vencimento, e.liquidacao,
           e.criada_monde_em, e.cancelada, e.conferida_monde, e.fatura_fechada, e.gerada_sistema, e.descricao,
           e.hash_lista, now(), p_varredura_id, now()
      FROM e
    ON CONFLICT (id) DO UPDATE SET
      numero             = EXCLUDED.numero,
      natureza           = EXCLUDED.natureza,
      tipo               = EXCLUDED.tipo,
      moeda              = EXCLUDED.moeda,
      valor              = EXCLUDED.valor,
      valor_final        = EXCLUDED.valor_final,
      emissao            = EXCLUDED.emissao,
      vencimento         = EXCLUDED.vencimento,
      liquidacao         = EXCLUDED.liquidacao,
      criada_monde_em    = EXCLUDED.criada_monde_em,
      cancelada          = EXCLUDED.cancelada,
      conferida_monde    = EXCLUDED.conferida_monde,
      fatura_fechada     = EXCLUDED.fatura_fechada,
      gerada_sistema     = EXCLUDED.gerada_sistema,
      descricao          = EXCLUDED.descricao,
      atualizado_em      = CASE WHEN a.hash_lista IS DISTINCT FROM EXCLUDED.hash_lista THEN now() ELSE a.atualizado_em END,
      hash_lista         = EXCLUDED.hash_lista,
      lista_vista_em     = now(),
      varredura_vista_id = COALESCE(p_varredura_id, a.varredura_vista_id),
      excluida_em        = NULL
    RETURNING a.id
  ), alt AS (
    INSERT INTO monde.conta_alteracao AS al (conta_id, inicio, fim, fonte, atualizado_em)
    -- fim = now(): a página com o valor novo foi lida AGORA (a mudança pode ter ocorrido durante a varredura, depois
    -- do início dela — o início desta varredura NÃO é limite superior).
    SELECT e.id, v_ant_ini, now(), 'lista', now()
      FROM e JOIN ant ON ant.id = e.id
     WHERE p_varredura_id IS NOT NULL AND v_ant_ini IS NOT NULL AND ant.existe AND ant.mudou AND ant.vista_na_anterior
    ON CONFLICT (conta_id) DO UPDATE SET
      -- MESCLA (revisor-db M2): "houve alteração depois de inicio; a mais recente foi até fim". Substituir pela de
      -- maior fim perderia uma prova pontual (webhook/logs) para um intervalo de lista mais largo.
      inicio = GREATEST(al.inicio, EXCLUDED.inicio), fim = GREATEST(al.fim, EXCLUDED.fim),
      fonte = CASE WHEN EXCLUDED.inicio > al.inicio THEN EXCLUDED.fonte ELSE al.fonte END, atualizado_em = now()
      WHERE EXCLUDED.inicio > al.inicio OR EXCLUDED.fim > al.fim
    RETURNING al.conta_id
  ), fi AS (
    INSERT INTO monde.conta_fila AS f (conta_id, motivo, prioridade, enfileirada_em)
    SELECT e.id, p_motivo, p_prioridade, now()
      FROM e JOIN ant ON ant.id = e.id
     WHERE NOT ant.existe OR ant.mudou
    ON CONFLICT (conta_id) DO UPDATE SET
      sinal_em   = now(),
      prioridade = LEAST(f.prioridade, EXCLUDED.prioridade),
      motivo     = CASE WHEN EXCLUDED.prioridade < f.prioridade THEN EXCLUDED.motivo ELSE f.motivo END
    RETURNING f.conta_id
  )
  SELECT count(*) FILTER (WHERE NOT ant.existe),
         count(*) FILTER (WHERE ant.existe AND ant.mudou),
         count(*) FILTER (WHERE ant.existe AND NOT ant.mudou),
         (SELECT count(*) FROM fi)
    INTO v_nov, v_alt, v_ig, v_enf
    FROM ant;

  RETURN jsonb_build_object('novas', v_nov, 'alteradas', v_alt, 'iguais', v_ig, 'enfileiradas', v_enf);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_contas_lista_upsert(jsonb, bigint, text, smallint) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_contas_lista_upsert(jsonb, bigint, text, smallint) TO service_role;
COMMENT ON FUNCTION public.monde_ct_contas_lista_upsert(jsonb, bigint, text, smallint) IS
  'v6.6.2: upsert dos campos de LISTA das contas (+ hash_lista calculado no TS). Conta nova ou com hash diferente (ou que reaparece apos excluida) entra na fila com p_motivo/p_prioridade (padrao lista/0; listas do historico passam historico/1; a fila nunca rebaixa). Com p_varredura_id (aberta) grava varredura_vista_id e, para conta ja conhecida alterada, a alteracao fonte lista com intervalo [inicio da ultima varredura completa do tipo, now()] (so se essa varredura anterior viu a conta, com hash conhecido). Valida chaves/uuid/natureza citando posicao e chave. Retorna {novas, alteradas, iguais, enfileiradas}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.3 Upsert do DETALHE de contas — ATÔMICO por conta: grava os campos de detalhe, SUBSTITUI os filhos, tira da fila.
--     p_itens: [{id, categorias[], rateios[], itens[], cartao_itens[], movimentos[]  (TODOS obrigatórios; [] é legítimo),
--     + campos de detalhe (venda_id, pessoa_id, empresa_id, conta_bancaria_id, forma_pagamento_id, operacao_id,
--     regra_fatura_id, conferido, raw) e, opcionalmente, os campos de LISTA e hash_lista — o detalhe é mais fresco que a
--     lista (webhook → fila → detalhe), então ele os atualiza QUANDO A CHAVE VEM (chave presente com null = NULL;
--     ausente = não mexe)}]. Conta que ainda não existe exige natureza e tipo no item.
--     Filhos: categorias [{categoria_id, valor}], rateios [{tipo (empresa|centro_custo), alvo_id, percentual?, valor?}],
--     itens [{item_id, lado?, tipo?, valor?, venda_id?, venda_produto_id?}], cartao_itens [{data, valor, movimento_id?,
--     conta_id?}], movimentos [uuid, ...]. p_excluidas: ids cujo detalhe devolveu 404 => excluida_em = now().
CREATE OR REPLACE FUNCTION public.monde_ct_contas_detalhe_upsert(
  p_itens jsonb, p_excluidas uuid[] DEFAULT '{}', p_lido_antes_de timestamptz DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_pos     bigint;
  v_n       bigint;
  v_campo   text;
  v_dup_n   integer;
  v_ids     uuid[];
  v_excl    uuid[] := COALESCE(p_excluidas, '{}'::uuid[]);
  v_atual   integer := 0;
  v_excluid integer := 0;
  v_re      constant text := '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$';
  -- Instante ANTES do 1º GET do lote (o TS passa). Sem ele: now() (comportamento antigo, para chamada avulsa).
  v_lido    timestamptz := COALESCE(p_lido_antes_de, now());
BEGIN
  IF v_lido > now() + interval '1 minute' THEN
    RAISE EXCEPTION 'LEITURA_NO_FUTURO: p_lido_antes_de (%) adiante do relogio do banco', v_lido USING ERRCODE = '22023';
  END IF;
  PERFORM monde.ct_validar_itens(p_itens, 'p_itens',
    ARRAY['id', 'numero', 'natureza', 'tipo', 'moeda', 'valor', 'valor_final', 'emissao', 'vencimento', 'liquidacao',
          'criada_monde_em', 'cancelada', 'conferida_monde', 'fatura_fechada', 'gerada_sistema', 'descricao', 'hash_lista',
          'venda_id', 'pessoa_id', 'empresa_id', 'conta_bancaria_id', 'forma_pagamento_id', 'operacao_id',
          'regra_fatura_id', 'conferido', 'raw',
          'categorias', 'rateios', 'itens', 'cartao_itens', 'movimentos'],
    ARRAY['id', 'categorias', 'rateios', 'itens', 'cartao_itens', 'movimentos'],
    ARRAY['id', 'venda_id', 'pessoa_id', 'empresa_id', 'conta_bancaria_id', 'forma_pagamento_id', 'operacao_id', 'regra_fatura_id']);

  PERFORM monde.ct_validar_filhos(p_itens, 'categorias',
    ARRAY['categoria_id', 'valor'], ARRAY['categoria_id', 'valor'], ARRAY['categoria_id']);
  PERFORM monde.ct_validar_filhos(p_itens, 'rateios',
    ARRAY['tipo', 'alvo_id', 'percentual', 'valor'], ARRAY['tipo', 'alvo_id'], ARRAY['alvo_id']);
  PERFORM monde.ct_validar_filhos(p_itens, 'itens',
    ARRAY['item_id', 'lado', 'tipo', 'valor', 'venda_id', 'venda_produto_id'], ARRAY['item_id'],
    ARRAY['item_id', 'venda_id', 'venda_produto_id']);
  PERFORM monde.ct_validar_filhos(p_itens, 'cartao_itens',
    ARRAY['data', 'valor', 'movimento_id', 'conta_id'], ARRAY['data', 'valor'], ARRAY['movimento_id', 'conta_id']);

  -- movimentos: array de uuid (strings).
  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE jsonb_typeof(t.x -> 'movimentos') IS DISTINCT FROM 'array'
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'FILHO_INVALIDO: item % deve trazer "movimentos" como array json', v_pos USING ERRCODE = '22023';
  END IF;
  SELECT t.pos, m.n INTO v_pos, v_n
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_array_elements(t.x -> 'movimentos') WITH ORDINALITY AS m(y, n)
   WHERE jsonb_typeof(m.y) <> 'string' OR (m.y #>> '{}') !~ v_re
   ORDER BY t.pos, m.n LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'FILHO_UUID_INVALIDO: item % "movimentos" elemento % nao e um uuid', v_pos, v_n USING ERRCODE = '22023';
  END IF;

  -- rateio.tipo: valor fechado.
  SELECT t.pos, c.n INTO v_pos, v_n
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_array_elements(t.x -> 'rateios') WITH ORDINALITY AS c(y, n)
   WHERE (c.y ->> 'tipo') NOT IN ('empresa', 'centro_custo')
   ORDER BY t.pos, c.n LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'RATEIO_TIPO_INVALIDO: item % "rateios" elemento % com tipo diferente de empresa/centro_custo', v_pos, v_n
      USING ERRCODE = '22023';
  END IF;

  -- natureza, quando vem, e fechada; raw, quando vem, e objeto SEM as chaves proibidas (defesa em profundidade).
  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE (t.x ->> 'natureza') IS NOT NULL AND (t.x ->> 'natureza') NOT IN ('credit', 'debit')
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'NATUREZA_INVALIDA: p_itens posicao % com natureza diferente de credit/debit', v_pos USING ERRCODE = '22023';
  END IF;
  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE t.x ? 'raw' AND jsonb_typeof(t.x -> 'raw') NOT IN ('object', 'null')
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'RAW_INVALIDO: p_itens posicao % traz "raw" que nao e um objeto json', v_pos USING ERRCODE = '22023';
  END IF;
  SELECT t.pos, k.k INTO v_pos, v_campo
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL jsonb_object_keys(CASE WHEN jsonb_typeof(t.x -> 'raw') = 'object' THEN t.x -> 'raw' ELSE '{}'::jsonb END) AS k(k)
   WHERE k.k IN ('document', 'observations', 'billet', 'check', 'card', 'attachments')
   ORDER BY t.pos, k.k LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'RAW_CAMPO_PROIBIDO: p_itens posicao % traz em raw a chave proibida "%" (dado pessoal/financeiro fora da allowlist)', v_pos, v_campo
      USING ERRCODE = '22023';
  END IF;

  SELECT count(*) INTO v_dup_n FROM (
    SELECT t.x ->> 'id' FROM jsonb_array_elements(p_itens) AS t(x) GROUP BY 1 HAVING count(*) > 1
  ) d;
  IF v_dup_n > 0 THEN
    RAISE EXCEPTION 'ID_REPETIDO: % id(s) de conta repetido(s) no payload', v_dup_n USING ERRCODE = '22023';
  END IF;

  v_ids := ARRAY(SELECT (t.x ->> 'id')::uuid FROM jsonb_array_elements(p_itens) AS t(x));
  IF v_ids && v_excl THEN
    RAISE EXCEPTION 'CONFLITO: o mesmo id esta em p_itens e em p_excluidas' USING ERRCODE = '22023';
  END IF;

  -- Conta que ainda não existe precisa de natureza e tipo (NOT NULL): recusa nomeada, sem o 23502 que vazaria a linha.
  SELECT t.pos, o.o INTO v_pos, v_campo
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL unnest(ARRAY['natureza', 'tipo']) AS o(o)
   WHERE NOT EXISTS (SELECT 1 FROM monde.conta c WHERE c.id = (t.x ->> 'id')::uuid)
     AND COALESCE(jsonb_typeof(t.x -> o.o), 'null') = 'null'
   ORDER BY t.pos, o.o LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'CONTA_NOVA_SEM_CAMPO: p_itens posicao % e uma conta ainda desconhecida e exige "%"', v_pos, v_campo
      USING ERRCODE = '22023';
  END IF;

  IF jsonb_array_length(p_itens) > 0 THEN
    -- (a) contas novas
    INSERT INTO monde.conta (id, natureza, tipo, atualizado_em)
    SELECT (t.x ->> 'id')::uuid, t.x ->> 'natureza', t.x ->> 'tipo', now()
      FROM jsonb_array_elements(p_itens) AS t(x)
     WHERE NOT EXISTS (SELECT 1 FROM monde.conta c WHERE c.id = (t.x ->> 'id')::uuid);

    -- (b) campos de lista (quando a chave vem) e de detalhe (sempre que o item chega: o detalhe foi lido)
    UPDATE monde.conta c SET
      numero             = CASE WHEN s.j ? 'numero'          THEN NULLIF(btrim(s.numero), '') ELSE c.numero END,
      natureza           = COALESCE(CASE WHEN s.j ? 'natureza' THEN s.natureza END, c.natureza),
      tipo               = COALESCE(CASE WHEN s.j ? 'tipo'     THEN s.tipo END, c.tipo),
      moeda              = CASE WHEN s.j ? 'moeda'           THEN s.moeda           ELSE c.moeda END,
      valor              = CASE WHEN s.j ? 'valor'           THEN s.valor           ELSE c.valor END,
      valor_final        = CASE WHEN s.j ? 'valor_final'     THEN s.valor_final     ELSE c.valor_final END,
      emissao            = CASE WHEN s.j ? 'emissao'         THEN s.emissao         ELSE c.emissao END,
      vencimento         = CASE WHEN s.j ? 'vencimento'      THEN s.vencimento      ELSE c.vencimento END,
      liquidacao         = CASE WHEN s.j ? 'liquidacao'      THEN s.liquidacao      ELSE c.liquidacao END,
      criada_monde_em    = CASE WHEN s.j ? 'criada_monde_em' THEN s.criada_monde_em ELSE c.criada_monde_em END,
      cancelada          = CASE WHEN s.j ? 'cancelada'       THEN COALESCE(s.cancelada, false) ELSE c.cancelada END,
      conferida_monde    = CASE WHEN s.j ? 'conferida_monde' THEN s.conferida_monde ELSE c.conferida_monde END,
      fatura_fechada     = CASE WHEN s.j ? 'fatura_fechada'  THEN s.fatura_fechada  ELSE c.fatura_fechada END,
      gerada_sistema     = CASE WHEN s.j ? 'gerada_sistema'  THEN s.gerada_sistema  ELSE c.gerada_sistema END,
      descricao          = CASE WHEN s.j ? 'descricao'       THEN s.descricao       ELSE c.descricao END,
      hash_lista         = CASE WHEN s.j ? 'hash_lista'      THEN s.hash_lista      ELSE c.hash_lista END,
      venda_id           = CASE WHEN s.j ? 'venda_id'            THEN s.venda_id            ELSE c.venda_id END,
      pessoa_id          = CASE WHEN s.j ? 'pessoa_id'           THEN s.pessoa_id           ELSE c.pessoa_id END,
      empresa_id         = CASE WHEN s.j ? 'empresa_id'          THEN s.empresa_id          ELSE c.empresa_id END,
      conta_bancaria_id  = CASE WHEN s.j ? 'conta_bancaria_id'   THEN s.conta_bancaria_id   ELSE c.conta_bancaria_id END,
      forma_pagamento_id = CASE WHEN s.j ? 'forma_pagamento_id'  THEN s.forma_pagamento_id  ELSE c.forma_pagamento_id END,
      operacao_id        = CASE WHEN s.j ? 'operacao_id'         THEN s.operacao_id         ELSE c.operacao_id END,
      regra_fatura_id    = CASE WHEN s.j ? 'regra_fatura_id'     THEN s.regra_fatura_id     ELSE c.regra_fatura_id END,
      conferido          = CASE WHEN s.j ? 'conferido'           THEN s.conferido           ELSE c.conferido END,
      raw                = CASE WHEN s.j ? 'raw'                 THEN s.raw                 ELSE c.raw END,
      detalhe_lido_em    = v_lido,
      excluida_em        = NULL,
      atualizado_em      = now()
    FROM (
      SELECT t.x AS j, r.*
        FROM jsonb_array_elements(p_itens) AS t(x),
             LATERAL jsonb_populate_record(NULL::monde.conta, t.x) AS r
    ) s
    WHERE c.id = s.id;
    GET DIAGNOSTICS v_atual = ROW_COUNT;

    -- (c) filhos: apaga o que a conta tinha e reinsere o do payload (mesma transação = atômico por conta)
    DELETE FROM monde.conta_categoria    WHERE conta_id = ANY (v_ids);
    DELETE FROM monde.conta_rateio       WHERE conta_id = ANY (v_ids);
    DELETE FROM monde.conta_item         WHERE conta_id = ANY (v_ids);
    DELETE FROM monde.conta_cartao_item  WHERE fatura_id = ANY (v_ids);
    DELETE FROM monde.conta_movimento    WHERE conta_id = ANY (v_ids);

    INSERT INTO monde.conta_categoria (conta_id, posicao, categoria_id, valor)
    SELECT (t.x ->> 'id')::uuid, c.n::integer, (c.y ->> 'categoria_id')::uuid, (c.y ->> 'valor')::numeric
      FROM jsonb_array_elements(p_itens) AS t(x),
           LATERAL jsonb_array_elements(t.x -> 'categorias') WITH ORDINALITY AS c(y, n);

    INSERT INTO monde.conta_rateio (conta_id, tipo, posicao, alvo_id, percentual, valor)
    SELECT (t.x ->> 'id')::uuid, c.y ->> 'tipo', c.n::integer, (c.y ->> 'alvo_id')::uuid,
           (c.y ->> 'percentual')::numeric, (c.y ->> 'valor')::numeric
      FROM jsonb_array_elements(p_itens) AS t(x),
           LATERAL jsonb_array_elements(t.x -> 'rateios') WITH ORDINALITY AS c(y, n);

    INSERT INTO monde.conta_item (conta_id, posicao, item_id, lado, tipo, valor, venda_id, venda_produto_id)
    SELECT (t.x ->> 'id')::uuid, c.n::integer, (c.y ->> 'item_id')::uuid, c.y ->> 'lado', c.y ->> 'tipo',
           (c.y ->> 'valor')::numeric, (c.y ->> 'venda_id')::uuid, (c.y ->> 'venda_produto_id')::uuid
      FROM jsonb_array_elements(p_itens) AS t(x),
           LATERAL jsonb_array_elements(t.x -> 'itens') WITH ORDINALITY AS c(y, n);

    INSERT INTO monde.conta_cartao_item (fatura_id, posicao, data, valor, movimento_id, conta_id)
    SELECT (t.x ->> 'id')::uuid, c.n::integer, (c.y ->> 'data')::date, (c.y ->> 'valor')::numeric,
           (c.y ->> 'movimento_id')::uuid, (c.y ->> 'conta_id')::uuid
      FROM jsonb_array_elements(p_itens) AS t(x),
           LATERAL jsonb_array_elements(t.x -> 'cartao_itens') WITH ORDINALITY AS c(y, n);

    INSERT INTO monde.conta_movimento (conta_id, movimento_id)
    SELECT DISTINCT (t.x ->> 'id')::uuid, (m.y #>> '{}')::uuid
      FROM jsonb_array_elements(p_itens) AS t(x),
           LATERAL jsonb_array_elements(t.x -> 'movimentos') AS m(y);
  END IF;

  -- (d) excluídas (detalhe 404)
  IF cardinality(v_excl) > 0 THEN
    UPDATE monde.conta c SET excluida_em = now(), atualizado_em = now()
     WHERE c.id = ANY (v_excl) AND c.excluida_em IS NULL;
    GET DIAGNOSTICS v_excluid = ROW_COUNT;
  END IF;

  -- (e) sai da fila quem foi lido (ou excluído) — salvo se chegou SINAL depois da leitura (M4): esse fica para reler.
  DELETE FROM monde.conta_fila f
   WHERE (f.conta_id = ANY (v_ids) OR f.conta_id = ANY (v_excl)) AND f.sinal_em <= v_lido;

  RETURN jsonb_build_object('atualizadas', v_atual, 'excluidas', v_excluid);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_contas_detalhe_upsert(jsonb, uuid[], timestamptz) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_contas_detalhe_upsert(jsonb, uuid[], timestamptz) TO service_role;
COMMENT ON FUNCTION public.monde_ct_contas_detalhe_upsert(jsonb, uuid[], timestamptz) IS
  'v6.6.2: upsert ATOMICO do detalhe de contas. Cada item traz id e os 5 filhos (categorias, rateios, itens, cartao_itens, movimentos; [] e legitimo), que SUBSTITUEM os da conta; campos de detalhe e de lista so mudam quando a chave vem no item (chave com null = NULL). Conta desconhecida exige natureza e tipo. raw e recusado se trouxer document/observations/billet/check/card/attachments. Seta detalhe_lido_em = p_lido_antes_de (instante ANTES do 1o GET do lote; padrao now()), limpa excluida_em e tira da fila quem nao teve sinal depois da leitura (fila.sinal_em <= p_lido_antes_de); p_excluidas (404) recebem excluida_em e saem da fila pela mesma regra. Valida citando so posicao e chave. Retorna {atualizadas, excluidas}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.4 Upsert de movimentações (/account_movements) + dias lidos por inteiro.
--     p_itens: [{id, data, valor, natureza, descricao?} + (quando o detalhe foi lido) conta_bancaria_id, conta_id,
--     fatura_id, contrapartida_id — null é valor legítimo (ex.: movimento sem contrapartida)]. Chaves de detalhe só
--     mudam a linha quando VÊM no item (e então detalhe_lido_em = now()).
--     p_dias_completos: dias lidos POR INTEIRO — p_itens tem de conter TODOS os movimentos desses dias (o TS junta as
--     páginas antes de chamar): movimento do espelho com aquela data e id fora de p_itens => excluida_em = now().
--     Máximo 366 dias por chamada (freio contra erro de chamada que excluiria a base inteira).
CREATE OR REPLACE FUNCTION public.monde_ct_movimentacoes_upsert(p_itens jsonb, p_dias_completos date[] DEFAULT '{}')
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_dup_n integer;
  v_ids   uuid[];
  v_dias  date[];
  v_ins   integer;
  v_upd   integer;
  v_exc   integer := 0;
  v_ndias integer := 0;
BEGIN
  PERFORM monde.ct_validar_itens(p_itens, 'p_itens',
    ARRAY['id', 'data', 'valor', 'natureza', 'descricao', 'conta_bancaria_id', 'conta_id', 'fatura_id', 'contrapartida_id'],
    ARRAY['id', 'data', 'valor', 'natureza'],
    ARRAY['id', 'conta_bancaria_id', 'conta_id', 'fatura_id', 'contrapartida_id']);

  SELECT count(*) INTO v_dup_n FROM (
    SELECT t.x ->> 'id' FROM jsonb_array_elements(p_itens) AS t(x) GROUP BY 1 HAVING count(*) > 1
  ) d;
  IF v_dup_n > 0 THEN
    RAISE EXCEPTION 'ID_REPETIDO: % id(s) de movimento repetido(s) no payload', v_dup_n USING ERRCODE = '22023';
  END IF;

  v_dias := ARRAY(SELECT DISTINCT d FROM unnest(COALESCE(p_dias_completos, '{}'::date[])) AS d WHERE d IS NOT NULL);
  IF cardinality(v_dias) > 366 THEN
    RAISE EXCEPTION 'DIAS_GRANDE_DEMAIS: % dias em p_dias_completos (maximo 366 por chamada)', cardinality(v_dias) USING ERRCODE = '22023';
  END IF;

  v_ids := ARRAY(SELECT (t.x ->> 'id')::uuid FROM jsonb_array_elements(p_itens) AS t(x));

  -- (a) upsert dos campos de lista (e de detalhe, para linha nova); contagem inseridas × atualizadas pelo "antes"
  WITH e AS (
    SELECT t.x AS j, r.id, r.data, r.valor, r.natureza, r.descricao,
           r.conta_bancaria_id, r.conta_id, r.fatura_id, r.contrapartida_id,
           (t.x ?| ARRAY['conta_bancaria_id', 'conta_id', 'fatura_id', 'contrapartida_id']) AS com_detalhe
      FROM jsonb_array_elements(p_itens) AS t(x),
           LATERAL jsonb_populate_record(NULL::monde.movimentacao, t.x) AS r
  ), ant AS (
    SELECT e.id, m.id IS NOT NULL AS existe FROM e LEFT JOIN monde.movimentacao m ON m.id = e.id
  ), up AS (
    INSERT INTO monde.movimentacao AS m (
      id, data, valor, natureza, descricao, conta_bancaria_id, conta_id, fatura_id, contrapartida_id,
      detalhe_lido_em, lista_vista_em, excluida_em, atualizado_em
    )
    SELECT e.id, e.data, e.valor, e.natureza, e.descricao, e.conta_bancaria_id, e.conta_id, e.fatura_id, e.contrapartida_id,
           CASE WHEN e.com_detalhe THEN now() END, now(), NULL, now()
      FROM e
    ON CONFLICT (id) DO UPDATE SET
      data           = EXCLUDED.data,
      valor          = EXCLUDED.valor,
      natureza       = EXCLUDED.natureza,
      descricao      = EXCLUDED.descricao,
      lista_vista_em = now(),
      excluida_em    = NULL,
      atualizado_em  = now()
    RETURNING m.id
  )
  SELECT count(*) FILTER (WHERE NOT ant.existe), count(*) FILTER (WHERE ant.existe)
    INTO v_ins, v_upd
    FROM ant;

  -- (b) detalhe das linhas que já existiam: só as chaves que vieram no item
  UPDATE monde.movimentacao m SET
    conta_bancaria_id = CASE WHEN s.j ? 'conta_bancaria_id' THEN s.conta_bancaria_id ELSE m.conta_bancaria_id END,
    conta_id          = CASE WHEN s.j ? 'conta_id'          THEN s.conta_id          ELSE m.conta_id END,
    fatura_id         = CASE WHEN s.j ? 'fatura_id'         THEN s.fatura_id         ELSE m.fatura_id END,
    contrapartida_id  = CASE WHEN s.j ? 'contrapartida_id'  THEN s.contrapartida_id  ELSE m.contrapartida_id END,
    detalhe_lido_em   = now()
  FROM (
    SELECT t.x AS j, r.*
      FROM jsonb_array_elements(p_itens) AS t(x),
           LATERAL jsonb_populate_record(NULL::monde.movimentacao, t.x) AS r
     WHERE t.x ?| ARRAY['conta_bancaria_id', 'conta_id', 'fatura_id', 'contrapartida_id']
  ) s
  WHERE m.id = s.id;

  -- (c) dias lidos por inteiro: some quem não veio; registra a leitura do dia
  IF cardinality(v_dias) > 0 THEN
    UPDATE monde.movimentacao m SET excluida_em = now(), atualizado_em = now()
     WHERE m.data = ANY (v_dias) AND m.excluida_em IS NULL AND NOT (m.id = ANY (v_ids));
    GET DIAGNOSTICS v_exc = ROW_COUNT;

    INSERT INTO monde.movimentacao_dia (data, lida_em, movimentos)
    SELECT d.d, now(), (SELECT count(*) FROM monde.movimentacao m WHERE m.data = d.d AND m.excluida_em IS NULL)
      FROM unnest(v_dias) AS d(d)
    ON CONFLICT (data) DO UPDATE SET lida_em = now(), movimentos = EXCLUDED.movimentos;
    v_ndias := cardinality(v_dias);
  END IF;

  RETURN jsonb_build_object('inseridas', v_ins, 'atualizadas', v_upd, 'excluidas', v_exc, 'dias', v_ndias);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_movimentacoes_upsert(jsonb, date[]) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_movimentacoes_upsert(jsonb, date[]) TO service_role;
COMMENT ON FUNCTION public.monde_ct_movimentacoes_upsert(jsonb, date[]) IS
  'v6.6.2: upsert por id dos movimentos de conta bancaria (campos de lista; os de detalhe so quando as chaves vem, e entao detalhe_lido_em = now()). Para cada dia de p_dias_completos (max 366): movimento do espelho daquela data com id fora de p_itens recebe excluida_em e o dia entra em movimentacao_dia (lida_em, movimentos) — p_itens tem de conter TODOS os movimentos desses dias. Retorna {inseridas, atualizadas, excluidas, dias}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.5 Fila de detalhes.
CREATE OR REPLACE FUNCTION public.monde_ct_fila_enfileirar(p_ids uuid[], p_motivo text, p_prioridade smallint)
RETURNS integer
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_n integer;
BEGIN
  IF p_ids IS NULL THEN
    RAISE EXCEPTION 'IDS_OBRIGATORIOS: monde_ct_fila_enfileirar exige p_ids' USING ERRCODE = '22023';
  END IF;
  IF p_motivo IS NULL OR NOT (p_motivo = ANY (ARRAY['descoberta', 'lista', 'sumida', 'webhook', 'historico', 'conferencia', 'movimento', 'manual']::text[])) THEN
    RAISE EXCEPTION 'MOTIVO_INVALIDO: % nao e um motivo conhecido', p_motivo USING ERRCODE = '22023';
  END IF;
  IF p_prioridade IS NULL OR p_prioridade NOT IN (0, 1) THEN
    RAISE EXCEPTION 'PRIORIDADE_INVALIDA: % (0 = vivo, 1 = historico)', p_prioridade USING ERRCODE = '22023';
  END IF;

  INSERT INTO monde.conta_fila AS f (conta_id, motivo, prioridade, enfileirada_em)
  SELECT DISTINCT i, p_motivo, p_prioridade, now()
    FROM unnest(p_ids) AS i
   WHERE i IS NOT NULL
  ON CONFLICT (conta_id) DO UPDATE SET
    sinal_em   = now(),
    prioridade = LEAST(f.prioridade, EXCLUDED.prioridade),
    motivo     = CASE WHEN EXCLUDED.prioridade < f.prioridade THEN EXCLUDED.motivo ELSE f.motivo END;
  GET DIAGNOSTICS v_n = ROW_COUNT;

  RETURN v_n;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_fila_enfileirar(uuid[], text, smallint) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_fila_enfileirar(uuid[], text, smallint) TO service_role;
COMMENT ON FUNCTION public.monde_ct_fila_enfileirar(uuid[], text, smallint) IS
  'v6.6.2: enfileira contas para ler o detalhe (motivo fechado; prioridade 0 = vivo, 1 = historico). NAO rebaixa: item ja na fila mantem a menor prioridade (e o motivo dela) e a enfileirada_em original. Retorna quantos ids distintos foram tocados. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

CREATE OR REPLACE FUNCTION public.monde_ct_fila_proximos(p_limite integer)
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'conta_id', f.conta_id, 'motivo', f.motivo, 'prioridade', f.prioridade, 'tentativas', f.tentativas
         ) ORDER BY f.prioridade, f.envenenado, f.enfileirada_em, f.conta_id), '[]'::jsonb)
    FROM (
      -- Quem já falhou 5 vezes vai para o FIM da sua prioridade (revisor-db M5): sem isso, um item que falha sempre
      -- fica na cabeça e consome o orçamento de todo tick.
      SELECT q.conta_id, q.motivo, q.prioridade, q.tentativas, q.enfileirada_em, (q.tentativas >= 5) AS envenenado
        FROM monde.conta_fila q
       ORDER BY q.prioridade, (q.tentativas >= 5), q.enfileirada_em, q.conta_id
       LIMIT LEAST(GREATEST(COALESCE(p_limite, 50), 1), 1000)
    ) f
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_fila_proximos(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_fila_proximos(integer) TO service_role;
COMMENT ON FUNCTION public.monde_ct_fila_proximos(integer) IS
  'v6.6.2: proximos p_limite (1..1000, padrao 50) da fila de detalhes, por prioridade, depois os com 5+ falhas no fim da prioridade, depois enfileirada_em: [{conta_id, motivo, prioridade, tentativas}]. Nao tira da fila (quem tira e monde_ct_contas_detalhe_upsert). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

CREATE OR REPLACE FUNCTION public.monde_ct_fila_falha(p_conta_id uuid, p_erro text)
RETURNS integer
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_t integer;
BEGIN
  IF p_conta_id IS NULL THEN
    RAISE EXCEPTION 'CONTA_OBRIGATORIA: monde_ct_fila_falha exige p_conta_id' USING ERRCODE = '22023';
  END IF;
  UPDATE monde.conta_fila f
     SET tentativas = f.tentativas + 1, ultimo_erro = left(COALESCE(p_erro, ''), 500)
   WHERE f.conta_id = p_conta_id
  RETURNING f.tentativas INTO v_t;
  RETURN COALESCE(v_t, 0);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_fila_falha(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_fila_falha(uuid, text) TO service_role;
COMMENT ON FUNCTION public.monde_ct_fila_falha(uuid, text) IS
  'v6.6.2: registra falha de leitura do detalhe: tentativas + 1 e ultimo_erro (truncado em 500). Devolve as tentativas (0 se a conta nao esta na fila). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.6 Varreduras retomáveis da lista.
CREATE OR REPLACE FUNCTION public.monde_ct_varredura_abrir(p_tipo text, p_filtro jsonb)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row  monde.conta_varredura%ROWTYPE;
  v_nova boolean := false;
BEGIN
  IF p_tipo IS NULL OR NOT (p_tipo = ANY (ARRAY['abertas']::text[])) THEN
    RAISE EXCEPTION 'TIPO_INVALIDO: % nao e um tipo de varredura conhecido (abertas)', p_tipo USING ERRCODE = '22023';
  END IF;
  IF p_filtro IS NULL OR jsonb_typeof(p_filtro) <> 'object' THEN
    RAISE EXCEPTION 'FILTRO_INVALIDO: p_filtro deve ser um objeto json' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_row FROM monde.conta_varredura v WHERE v.tipo = p_tipo AND v.concluida_em IS NULL;
  IF NOT FOUND THEN
    INSERT INTO monde.conta_varredura (tipo, filtro) VALUES (p_tipo, p_filtro)
    ON CONFLICT (tipo) WHERE concluida_em IS NULL DO NOTHING
    RETURNING * INTO v_row;
    IF FOUND THEN
      v_nova := true;
    ELSE
      -- outra chamada abriu no meio-tempo: devolve a dela
      SELECT * INTO v_row FROM monde.conta_varredura v WHERE v.tipo = p_tipo AND v.concluida_em IS NULL;
    END IF;
  END IF;

  RETURN jsonb_build_object('id', v_row.id, 'cursor', v_row."cursor", 'paginas', v_row.paginas,
                            'iniciada_em', v_row.iniciada_em, 'nova', v_nova);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_varredura_abrir(text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_varredura_abrir(text, jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_ct_varredura_abrir(text, jsonb) IS
  'v6.6.2: devolve a varredura ABERTA do tipo (abertas) ou cria uma com p_filtro. {id, cursor, paginas, iniciada_em, nova}. Se ja havia uma aberta, o filtro passado e IGNORADO (quem chama compara com o que reteve). No maximo uma aberta por tipo (indice unico parcial). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- p_paginas e p_contas são INCREMENTOS (a abertura devolve só `paginas`; o total de contas se acumula aqui).
CREATE OR REPLACE FUNCTION public.monde_ct_varredura_avancar(p_id bigint, p_cursor text, p_paginas integer, p_contas integer)
RETURNS void
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_id IS NULL OR p_paginas IS NULL OR p_contas IS NULL OR p_paginas < 0 OR p_contas < 0 THEN
    RAISE EXCEPTION 'PARAMETRO_INVALIDO: monde_ct_varredura_avancar exige p_id e incrementos p_paginas/p_contas >= 0' USING ERRCODE = '22023';
  END IF;
  UPDATE monde.conta_varredura v
     SET "cursor" = p_cursor, paginas = v.paginas + p_paginas, contas = v.contas + p_contas
   WHERE v.id = p_id AND v.concluida_em IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'VARREDURA_NAO_ABERTA: a varredura % nao existe ou ja foi concluida', p_id USING ERRCODE = '22023';
  END IF;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_varredura_avancar(bigint, text, integer, integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_varredura_avancar(bigint, text, integer, integer) TO service_role;
COMMENT ON FUNCTION public.monde_ct_varredura_avancar(bigint, text, integer, integer) IS
  'v6.6.2: avanca a varredura aberta: grava o cursor e SOMA p_paginas e p_contas (incrementos, nao totais) aos acumulados. VARREDURA_NAO_ABERTA se nao existe ou ja concluida. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

CREATE OR REPLACE FUNCTION public.monde_ct_varredura_concluir(p_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row    monde.conta_varredura%ROWTYPE;
  v_ant    timestamptz;
  v_ant_id bigint;
  v_n   integer;
BEGIN
  IF p_id IS NULL THEN
    RAISE EXCEPTION 'PARAMETRO_INVALIDO: monde_ct_varredura_concluir exige p_id' USING ERRCODE = '22023';
  END IF;
  SELECT * INTO v_row FROM monde.conta_varredura v WHERE v.id = p_id AND v.concluida_em IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'VARREDURA_NAO_ABERTA: a varredura % nao existe ou ja foi concluida', p_id USING ERRCODE = '22023';
  END IF;

  SELECT v.id, v.iniciada_em INTO v_ant_id, v_ant
    FROM monde.conta_varredura v
   WHERE v.tipo = v_row.tipo AND v.concluida_em IS NOT NULL AND v.id <> p_id
   ORDER BY v.iniciada_em DESC, v.id DESC
   LIMIT 1;

  -- "Sumida": aberta no espelho, existente ANTES desta varredura começar e NÃO vista por ela.
  WITH s AS (
    SELECT c.id, c.varredura_vista_id
      FROM monde.conta c
     WHERE c.liquidacao IS NULL AND NOT c.cancelada AND c.excluida_em IS NULL
       AND COALESCE(c.criada_monde_em, c.lista_vista_em) < v_row.iniciada_em
       AND c.varredura_vista_id IS DISTINCT FROM p_id
  ), fi AS (
    INSERT INTO monde.conta_fila AS f (conta_id, motivo, prioridade, enfileirada_em)
    SELECT s.id, 'sumida', 0, now() FROM s
    ON CONFLICT (conta_id) DO UPDATE SET
      sinal_em   = now(),
      prioridade = LEAST(f.prioridade, EXCLUDED.prioridade),
      motivo     = CASE WHEN EXCLUDED.prioridade < f.prioridade THEN EXCLUDED.motivo ELSE f.motivo END
    RETURNING f.conta_id
  ), alt AS (
    INSERT INTO monde.conta_alteracao AS al (conta_id, inicio, fim, fonte, atualizado_em)
    -- Prova só com lastro (M3): a sumida foi vista ABERTA pela varredura completa anterior; saiu da lista entre
    -- aquela visão (>= início dela) e agora.
    SELECT s.id, v_ant, now(), 'lista', now() FROM s WHERE v_ant IS NOT NULL AND s.varredura_vista_id = v_ant_id
    ON CONFLICT (conta_id) DO UPDATE SET
      -- MESCLA (revisor-db M2): "houve alteração depois de inicio; a mais recente foi até fim". Substituir pela de
      -- maior fim perderia uma prova pontual (webhook/logs) para um intervalo de lista mais largo.
      inicio = GREATEST(al.inicio, EXCLUDED.inicio), fim = GREATEST(al.fim, EXCLUDED.fim),
      fonte = CASE WHEN EXCLUDED.inicio > al.inicio THEN EXCLUDED.fonte ELSE al.fonte END, atualizado_em = now()
      WHERE EXCLUDED.inicio > al.inicio OR EXCLUDED.fim > al.fim
    RETURNING al.conta_id
  )
  SELECT count(*) INTO v_n FROM s;

  UPDATE monde.conta_varredura v SET concluida_em = now() WHERE v.id = p_id;

  RETURN jsonb_build_object('sumidas', v_n);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_varredura_concluir(bigint) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_varredura_concluir(bigint) TO service_role;
COMMENT ON FUNCTION public.monde_ct_varredura_concluir(bigint) IS
  'v6.6.2: conclui a varredura. Contas abertas no espelho (liquidacao nula, nao cancelada, nao excluida) com criada_monde_em/lista_vista_em ANTERIOR ao inicio da varredura e NAO vistas por ela vao para a fila (prioridade 0, motivo sumida) com alteracao fonte lista [inicio da ultima completa anterior, now()] (so as que essa anterior viu abertas). Marca concluida_em. Retorna {sumidas}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.7 Alterações conhecidas (hora/fonte). Mescla por conta: maior `inicio` (a melhor prova) e maior `fim`.
--     p_itens: [{conta_id, inicio, fim, fonte (webhook|logs|lista)}]. Retorna quantas linhas gravou (as que venceram).
CREATE OR REPLACE FUNCTION public.monde_ct_alteracoes_registrar(p_itens jsonb)
RETURNS integer
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_pos bigint;
  v_n   integer;
BEGIN
  PERFORM monde.ct_validar_itens(p_itens, 'p_itens',
    ARRAY['conta_id', 'inicio', 'fim', 'fonte'], ARRAY['conta_id', 'inicio', 'fim', 'fonte'], ARRAY['conta_id']);

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE (t.x ->> 'fonte') NOT IN ('webhook', 'logs', 'lista')
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'FONTE_INVALIDA: p_itens posicao % com fonte diferente de webhook/logs/lista', v_pos USING ERRCODE = '22023';
  END IF;

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos),
         LATERAL (SELECT (t.x ->> 'inicio')::timestamptz AS i, (t.x ->> 'fim')::timestamptz AS f) r
   WHERE r.i > r.f OR r.f > now() + interval '1 hour'
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'INTERVALO_INVALIDO: p_itens posicao % com inicio > fim ou fim adiante do relogio do banco', v_pos USING ERRCODE = '22023';
  END IF;

  WITH e AS (
    SELECT DISTINCT ON (r.conta_id) r.conta_id, r.inicio, r.fim, r.fonte
      FROM jsonb_array_elements(p_itens) AS t(x),
           LATERAL jsonb_to_record(t.x) AS r(conta_id uuid, inicio timestamptz, fim timestamptz, fonte text)
     ORDER BY r.conta_id, r.inicio DESC, r.fim DESC, r.fonte
  ), up AS (
    INSERT INTO monde.conta_alteracao AS al (conta_id, inicio, fim, fonte, atualizado_em)
    SELECT e.conta_id, e.inicio, e.fim, e.fonte, now() FROM e
    ON CONFLICT (conta_id) DO UPDATE SET
      -- MESCLA (revisor-db M2): "houve alteração depois de inicio; a mais recente foi até fim". Substituir pela de
      -- maior fim perderia uma prova pontual (webhook/logs) para um intervalo de lista mais largo.
      inicio = GREATEST(al.inicio, EXCLUDED.inicio), fim = GREATEST(al.fim, EXCLUDED.fim),
      fonte = CASE WHEN EXCLUDED.inicio > al.inicio THEN EXCLUDED.fonte ELSE al.fonte END, atualizado_em = now()
      WHERE EXCLUDED.inicio > al.inicio OR EXCLUDED.fim > al.fim
    RETURNING al.conta_id
  )
  SELECT count(*) INTO v_n FROM up;

  RETURN v_n;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_alteracoes_registrar(jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_alteracoes_registrar(jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_ct_alteracoes_registrar(jsonb) IS
  'v6.6.2: registra alteracoes conhecidas [{conta_id, inicio, fim, fonte webhook|logs|lista}]; por conta MESCLA com a existente (inicio = maior, fim = maior, fonte = a do maior inicio; no mesmo payload vale o maior inicio). Recusa inicio > fim e fim adiante do relogio do banco (+1 h). Retorna quantas linhas gravou. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 3.8 Webhook: dedup por entrega, fila (prioridade 0, 'webhook') + alteração pontual (fonte 'webhook').
CREATE OR REPLACE FUNCTION public.monde_ct_webhook_registrar(p_entrega_id text, p_evento text, p_ocorrida_em timestamptz, p_ids uuid[])
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_ids  uuid[];
  v_novo boolean;
  v_enf  integer := 0;
BEGIN
  IF p_entrega_id IS NULL OR btrim(p_entrega_id) = '' OR length(p_entrega_id) > 200 THEN
    RAISE EXCEPTION 'ENTREGA_INVALIDA: p_entrega_id deve ser texto nao vazio de ate 200 caracteres' USING ERRCODE = '22023';
  END IF;
  IF p_evento IS NULL OR btrim(p_evento) = '' OR length(p_evento) > 100 THEN
    RAISE EXCEPTION 'EVENTO_INVALIDO: p_evento deve ser texto nao vazio de ate 100 caracteres' USING ERRCODE = '22023';
  END IF;
  IF p_ocorrida_em IS NULL OR p_ocorrida_em > now() + interval '1 hour' THEN
    RAISE EXCEPTION 'OCORRIDA_INVALIDA: p_ocorrida_em ausente ou adiante do relogio do banco (+1 h)' USING ERRCODE = '22023';
  END IF;
  IF p_ids IS NULL OR cardinality(p_ids) > 1000 THEN
    RAISE EXCEPTION 'IDS_INVALIDOS: p_ids ausente ou com mais de 1000 ids' USING ERRCODE = '22023';
  END IF;

  v_ids := ARRAY(SELECT DISTINCT i FROM unnest(p_ids) AS i WHERE i IS NOT NULL);

  INSERT INTO monde.conta_webhook_entrega (entrega_id, evento, ocorrida_em, contas)
  VALUES (p_entrega_id, p_evento, p_ocorrida_em, cardinality(v_ids))
  ON CONFLICT (entrega_id) DO NOTHING;
  GET DIAGNOSTICS v_enf = ROW_COUNT;
  v_novo := v_enf > 0;
  v_enf  := 0;

  IF v_novo AND cardinality(v_ids) > 0 THEN
    INSERT INTO monde.conta_fila AS f (conta_id, motivo, prioridade, enfileirada_em)
    SELECT i, 'webhook', 0, now() FROM unnest(v_ids) AS i
    ON CONFLICT (conta_id) DO UPDATE SET
      sinal_em   = now(),
      prioridade = LEAST(f.prioridade, EXCLUDED.prioridade),
      motivo     = CASE WHEN EXCLUDED.prioridade < f.prioridade THEN EXCLUDED.motivo ELSE f.motivo END;
    GET DIAGNOSTICS v_enf = ROW_COUNT;

    INSERT INTO monde.conta_alteracao AS al (conta_id, inicio, fim, fonte, atualizado_em)
    SELECT i, p_ocorrida_em, p_ocorrida_em, 'webhook', now() FROM unnest(v_ids) AS i
    ON CONFLICT (conta_id) DO UPDATE SET
      -- MESCLA (revisor-db M2): "houve alteração depois de inicio; a mais recente foi até fim". Substituir pela de
      -- maior fim perderia uma prova pontual (webhook/logs) para um intervalo de lista mais largo.
      inicio = GREATEST(al.inicio, EXCLUDED.inicio), fim = GREATEST(al.fim, EXCLUDED.fim),
      fonte = CASE WHEN EXCLUDED.inicio > al.inicio THEN EXCLUDED.fonte ELSE al.fonte END, atualizado_em = now()
      WHERE EXCLUDED.inicio > al.inicio OR EXCLUDED.fim > al.fim;
  END IF;

  RETURN jsonb_build_object('duplicada', NOT v_novo, 'enfileiradas', v_enf);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_webhook_registrar(text, text, timestamptz, uuid[]) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_webhook_registrar(text, text, timestamptz, uuid[]) TO service_role;
COMMENT ON FUNCTION public.monde_ct_webhook_registrar(text, text, timestamptz, uuid[]) IS
  'v6.6.2: registra uma entrega de webhook. Dedup por p_entrega_id (repetida => {duplicada: true, enfileiradas: 0}, o TS responde 2xx). Nova: cada id vai para a fila (prioridade 0, motivo webhook) e ganha alteracao pontual (fonte webhook, inicio = fim = p_ocorrida_em). So sinal: o corpo do webhook nunca e guardado. Max 1000 ids; p_ocorrida_em no futuro (+1 h) e recusada. Retorna {duplicada, enfileiradas}. SEM exigir_acesso no corpo POR DESENHO: rota de webhook/ingestao (service_role); protegida so por GRANT, service_role-only.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 4. RPCs de CONFERÊNCIA, apoio e operação
-- ═════════════════════════════════════════════════════════════════════════════════════

-- 4.1 Conferência — FASE 1, SÓ LEITURA (STABLE): espelho × arquivo da última carga APLICADA da base, na MESMA janela.
--     Devolve os dados para o TS decidir (portão, classificação por /logs) — NÃO classifica e NÃO grava.
--     T_upload = coalesce(extraido_em, concluido_em) da última aplicada. `corte` = T_upload − folga (limite inferior
--     da prova de alteração por lista). Nada de nome/descrição/documento no retorno: só número, data, valores, ids.
--     Valor do espelho por conta: Σ categorias com sinal (revenue +, expense −); sem categoria => +valor_final (credit)
--     / −valor_final (debit); categoria de natureza desconhecida (não carregada) => NULL (diverge: fail-closed).
CREATE OR REPLACE FUNCTION public.monde_ct_conferir(p_base text, p_folga_min integer DEFAULT 5)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_folga   integer := COALESCE(p_folga_min, 5);
  v_carga   uuid;
  v_t       timestamptz;
  v_inicio  date;
  v_fim     date;
  v_tit_up  integer;
  v_tit_api integer;
  v_ig      integer;
  v_div     integer;
  v_lista   jsonb;
  v_varr    jsonb;
  v_fila0   integer;
  v_fila1   integer;
  v_falha   integer;
  v_portao  jsonb;
  v_sem_leit integer;
  v_antes    integer;
  v_dias_sem jsonb;
  v_sem_det  integer;
  v_sem_cta  integer;
  v_fila_jan integer;
  v_fila_jan_falha integer;
  v_multi    integer;
BEGIN
  IF p_base IS NULL OR NOT (p_base = ANY (ARRAY['lancamentos-aberto', 'lancamentos-movimentacao', 'contas-receber']::text[])) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base conferivel (lancamentos-aberto, lancamentos-movimentacao, contas-receber)', p_base
      USING ERRCODE = '22023';
  END IF;
  IF v_folga < 0 OR v_folga > 10080 THEN
    RAISE EXCEPTION 'FOLGA_INVALIDA: p_folga_min deve estar entre 0 e 10080 (recebido %)', v_folga USING ERRCODE = '22023';
  END IF;

  -- Última carga APLICADA da base. Desempate fechado: nunca deixar a escolha ao plano.
  SELECT c.carga_id, COALESCE(c.extraido_em, c.concluido_em) INTO v_carga, v_t
    FROM ingestao.carga c
   WHERE c.base = p_base AND c.status = 'aplicada'
   ORDER BY c.concluido_em DESC NULLS LAST, c.recebido_em DESC, c.carga_id DESC
   LIMIT 1;
  IF v_carga IS NULL THEN
    RETURN jsonb_build_object('situacao', 'sem_carga');
  END IF;

  IF EXISTS (SELECT 1 FROM monde.contas_conferencia k
              WHERE k.base = p_base AND k.carga_id = v_carga AND k.situacao = 'completa') THEN
    RETURN jsonb_build_object('situacao', 'ja_conferida',
                              'carga', jsonb_build_object('carga_id', v_carga, 't_upload', v_t));
  END IF;

  -- Portão (dados para o TS): última varredura `abertas` COMPLETA e tamanho da fila de prioridade 0.
  SELECT jsonb_build_object('id', v.id, 'iniciada_em', v.iniciada_em, 'concluida_em', v.concluida_em) INTO v_varr
    FROM monde.conta_varredura v
   WHERE v.tipo = 'abertas' AND v.concluida_em IS NOT NULL
   ORDER BY v.iniciada_em DESC, v.id DESC LIMIT 1;
  -- fila_prioridade_1 = histórico ainda pendente (M6: o TS não declara portão verde com o histórico incompleto);
  -- fila_com_falha = itens com 5+ falhas (M5: o TS decide se seguram o portão).
  SELECT count(*) FILTER (WHERE f.prioridade = 0), count(*) FILTER (WHERE f.prioridade = 1),
         count(*) FILTER (WHERE f.tentativas >= 5)
    INTO v_fila0, v_fila1, v_falha
    FROM monde.conta_fila f;
  v_portao := jsonb_build_object('varredura_abertas', v_varr, 'fila_prioridade_0', v_fila0,
                                 'fila_prioridade_1', v_fila1, 'fila_com_falha', v_falha);

  -- ── Em aberto: universo inteiro (sem janela), arquivo Σ valor por numero × espelho de contas abertas ──
  IF p_base = 'lancamentos-aberto' THEN
    WITH arq AS (
      SELECT btrim(u.numero) AS k, min(u.vencimento) AS data, sum(u.valor) AS valor
        FROM raw.titulos_em_aberto u
       WHERE u.numero IS NOT NULL AND btrim(u.numero) <> ''
       GROUP BY 1
    ), cv AS (
      SELECT c.id, c.numero, c.vencimento,
             CASE
               WHEN count(cc.conta_id) = 0
                 THEN CASE c.natureza WHEN 'credit' THEN c.valor_final ELSE -c.valor_final END
               WHEN count(cc.conta_id) FILTER (WHERE cat.id IS NULL) > 0 THEN NULL
               ELSE sum(CASE cat.natureza WHEN 'revenue' THEN cc.valor ELSE -cc.valor END)
             END AS v
        FROM monde.conta c
        LEFT JOIN monde.conta_categoria cc ON cc.conta_id = c.id
        LEFT JOIN monde.categoria cat ON cat.id = cc.categoria_id
       WHERE c.excluida_em IS NULL AND NOT c.cancelada AND c.liquidacao IS NULL
         AND c.tipo <> 'credit_card_invoice' AND c.numero IS NOT NULL
       GROUP BY c.id
    ), esp AS (
      SELECT cv.numero AS k, min(cv.vencimento) AS data,
             CASE WHEN bool_or(cv.v IS NULL) THEN NULL ELSE sum(cv.v) END AS valor
        FROM cv GROUP BY 1
    ), cmp AS (
      SELECT COALESCE(a.k, e.k) AS k, COALESCE(a.data, e.data) AS data,
             a.valor AS val_up, e.valor AS val_api, a.k IS NOT NULL AS no_up, e.k IS NOT NULL AS no_api
        FROM arq a FULL JOIN esp e ON e.k = a.k
    ), c2 AS (
      SELECT cmp.*, (cmp.no_up AND cmp.no_api AND COALESCE(cmp.val_up = cmp.val_api, false)) AS igual FROM cmp
    ), dv AS (
      SELECT c2.*, row_number() OVER (ORDER BY abs(COALESCE(c2.val_up, 0) - COALESCE(c2.val_api, 0)) DESC, c2.k) AS rn
        FROM c2 WHERE NOT c2.igual
    )
    SELECT (SELECT count(*) FROM arq), (SELECT count(*) FROM esp),
           (SELECT count(*) FROM c2 WHERE c2.igual), (SELECT count(*) FROM dv),
           (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                     'chave', d.k, 'numero', d.k, 'data', d.data,
                     'valor_upload', d.val_up, 'valor_api', d.val_api,
                     'contas', COALESCE(p.contas_ids, '{}'::uuid[]),
                     'alteracao', CASE WHEN p.alt_fim IS NULL THEN NULL
                                       ELSE jsonb_build_object('inicio', p.alt_inicio, 'fim', p.alt_fim, 'fonte', p.alt_fonte) END,
                     'detalhe_lido_em', p.det_lido_em) ORDER BY d.rn), '[]'::jsonb)
              FROM dv d LEFT JOIN LATERAL monde.ct_prova(d.k) p ON true
             WHERE d.rn <= 2000)
      INTO v_tit_up, v_tit_api, v_ig, v_div, v_lista;

  -- ── Contas a receber: título a título, janela = [min, max] de vencimento do arquivo ──
  ELSIF p_base = 'contas-receber' THEN
    SELECT min(u.vencimento), max(u.vencimento) INTO v_inicio, v_fim FROM raw.contas_receber u;

    WITH arq AS (
      SELECT btrim(u.numero) AS k, min(u.vencimento) AS data, sum(u.valor_final) AS valor
        FROM raw.contas_receber u
       WHERE u.numero IS NOT NULL AND btrim(u.numero) <> ''
       GROUP BY 1
    ), esp AS (
      SELECT c.numero AS k, min(c.vencimento) AS data,
             CASE WHEN bool_or(c.valor_final IS NULL) THEN NULL ELSE sum(c.valor_final) END AS valor
        FROM monde.conta c
       WHERE c.natureza = 'credit' AND NOT c.cancelada AND c.excluida_em IS NULL
         AND c.vencimento BETWEEN v_inicio AND v_fim AND c.numero IS NOT NULL
       GROUP BY 1
    ), cmp AS (
      SELECT COALESCE(a.k, e.k) AS k, COALESCE(a.data, e.data) AS data,
             a.valor AS val_up, e.valor AS val_api, a.k IS NOT NULL AS no_up, e.k IS NOT NULL AS no_api
        FROM arq a FULL JOIN esp e ON e.k = a.k
    ), c2 AS (
      SELECT cmp.*, (cmp.no_up AND cmp.no_api AND COALESCE(cmp.val_up = cmp.val_api, false)) AS igual FROM cmp
    ), dv AS (
      SELECT c2.*, row_number() OVER (ORDER BY abs(COALESCE(c2.val_up, 0) - COALESCE(c2.val_api, 0)) DESC, c2.k) AS rn
        FROM c2 WHERE NOT c2.igual
    )
    SELECT (SELECT count(*) FROM arq), (SELECT count(*) FROM esp),
           (SELECT count(*) FROM c2 WHERE c2.igual), (SELECT count(*) FROM dv),
           (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                     'chave', d.k, 'numero', d.k, 'data', d.data,
                     'valor_upload', d.val_up, 'valor_api', d.val_api,
                     'contas', COALESCE(p.contas_ids, '{}'::uuid[]),
                     'alteracao', CASE WHEN p.alt_fim IS NULL THEN NULL
                                       ELSE jsonb_build_object('inicio', p.alt_inicio, 'fim', p.alt_fim, 'fonte', p.alt_fonte) END,
                     'detalhe_lido_em', p.det_lido_em) ORDER BY d.rn), '[]'::jsonb)
              FROM dv d LEFT JOIN LATERAL monde.ct_prova(d.k) p ON true
             WHERE d.rn <= 2000)
      INTO v_tit_up, v_tit_api, v_ig, v_div, v_lista;

  -- ── Movimentação: janela = [min, max] de data_movimentacao do arquivo; Σ valor por (numero, data) ──
  ELSE
    SELECT min(u.data_movimentacao), max(u.data_movimentacao) INTO v_inicio, v_fim FROM raw.lancamentos_movimentacao u;

    WITH arq AS (
      SELECT btrim(u.numero) AS numero, u.data_movimentacao AS data, sum(u.valor) AS valor
        FROM raw.lancamentos_movimentacao u
       WHERE u.numero IS NOT NULL AND btrim(u.numero) <> '' AND u.data_movimentacao IS NOT NULL
       GROUP BY 1, 2
    ), mv AS (
      -- Fora: contrapartida (transferência) e movimento de conta de cartão (é movement.id de alguma fatura).
      SELECT m.id, m.data, m.valor
        FROM monde.movimentacao m
       WHERE m.excluida_em IS NULL AND m.data BETWEEN v_inicio AND v_fim AND m.contrapartida_id IS NULL
         AND NOT EXISTS (SELECT 1 FROM monde.conta_cartao_item ci WHERE ci.movimento_id = m.id)
    ), lig AS (
      SELECT mv.data, mv.valor, c.id AS conta_id, c.numero, c.tipo
        FROM mv
        JOIN monde.conta_movimento cm ON cm.movimento_id = mv.id
        JOIN monde.conta c ON c.id = cm.conta_id
    ), nmov AS (
      SELECT cm.conta_id, count(*) AS n
        FROM monde.conta_movimento cm
       WHERE cm.conta_id IN (SELECT l.conta_id FROM lig l WHERE l.tipo = 'credit_card_invoice')
       GROUP BY 1
    ), linhas AS (
      -- conta normal: (numero da conta, data, valor do movimento)
      SELECT l.numero, l.data, l.valor FROM lig l WHERE l.tipo <> 'credit_card_invoice'
      UNION ALL
      -- fatura com mais de um movimento: (numero da fatura, data, valor) — resíduo declarado, cai como divergência
      SELECT l.numero, l.data, l.valor FROM lig l JOIN nmov n ON n.conta_id = l.conta_id
       WHERE l.tipo = 'credit_card_invoice' AND n.n > 1
      UNION ALL
      -- fatura com UM movimento: expande nas compras (numero da compra, data do movimento, valor do item)
      SELECT COALESCE(cp.numero, l.numero), l.data, ci.valor
        FROM lig l
        JOIN nmov n ON n.conta_id = l.conta_id AND n.n = 1
        JOIN monde.conta_cartao_item ci ON ci.fatura_id = l.conta_id
        LEFT JOIN monde.conta cp ON cp.id = ci.conta_id
       WHERE l.tipo = 'credit_card_invoice'
    ), esp AS (
      SELECT x.numero, x.data, sum(x.valor) AS valor
        FROM linhas x WHERE x.numero IS NOT NULL GROUP BY 1, 2
    ), cmp AS (
      SELECT COALESCE(a.numero, e.numero) AS numero, COALESCE(a.data, e.data) AS data,
             a.valor AS val_up, e.valor AS val_api, a.numero IS NOT NULL AS no_up, e.numero IS NOT NULL AS no_api
        FROM arq a FULL JOIN esp e ON e.numero = a.numero AND e.data = a.data
    ), c2 AS (
      SELECT cmp.*, (cmp.no_up AND cmp.no_api AND COALESCE(cmp.val_up = cmp.val_api, false)) AS igual FROM cmp
    ), dv AS (
      SELECT c2.*, row_number() OVER (ORDER BY abs(COALESCE(c2.val_up, 0) - COALESCE(c2.val_api, 0)) DESC, c2.numero, c2.data) AS rn
        FROM c2 WHERE NOT c2.igual
    )
    SELECT (SELECT count(*) FROM arq), (SELECT count(*) FROM esp),
           (SELECT count(*) FROM c2 WHERE c2.igual), (SELECT count(*) FROM dv),
           (SELECT COALESCE(jsonb_agg(jsonb_build_object(
                     'chave', d.numero || '|' || to_char(d.data, 'YYYY-MM-DD'), 'numero', d.numero, 'data', d.data,
                     'valor_upload', d.val_up, 'valor_api', d.val_api,
                     'contas', COALESCE(p.contas_ids, '{}'::uuid[]),
                     'alteracao', CASE WHEN p.alt_fim IS NULL THEN NULL
                                       ELSE jsonb_build_object('inicio', p.alt_inicio, 'fim', p.alt_fim, 'fonte', p.alt_fonte) END,
                     'detalhe_lido_em', p.det_lido_em) ORDER BY d.rn), '[]'::jsonb)
              FROM dv d LEFT JOIN LATERAL monde.ct_prova(d.numero, true) p ON true
             WHERE d.rn <= 2000)
      INTO v_tit_up, v_tit_api, v_ig, v_div, v_lista;

    -- Portão da Movimentação: dias da janela sem leitura completa (ou lidos ANTES de T_upload), movimentos sem detalhe
    -- e movimentos sem conta ligada (nem contrapartida nem cartão), e a fila de contas liquidadas na janela.
    IF v_inicio IS NOT NULL THEN
      SELECT count(*) FILTER (WHERE d.data IS NULL), count(*) FILTER (WHERE d.lida_em < v_t)
        INTO v_sem_leit, v_antes
        FROM generate_series(v_inicio::timestamp, v_fim::timestamp, interval '1 day') AS g
        LEFT JOIN monde.movimentacao_dia d ON d.data = g::date;
      SELECT COALESCE(jsonb_agg(z.dia ORDER BY z.dia), '[]'::jsonb) INTO v_dias_sem
        FROM (
          SELECT g::date AS dia
            FROM generate_series(v_inicio::timestamp, v_fim::timestamp, interval '1 day') AS g
            LEFT JOIN monde.movimentacao_dia d ON d.data = g::date
           WHERE d.data IS NULL
           ORDER BY 1 LIMIT 40
        ) z;
      -- Sem detalhe E sem ligação: o movimento que o detalhe de uma conta (movements[]) ou de uma fatura
      -- (credit_card_items[].movement) já liga não precisa do próprio detalhe — só o solto precisa (transferência?).
      SELECT count(*) INTO v_sem_det
        FROM monde.movimentacao m
       WHERE m.excluida_em IS NULL AND m.data BETWEEN v_inicio AND v_fim AND m.detalhe_lido_em IS NULL
         AND NOT EXISTS (SELECT 1 FROM monde.conta_movimento cm WHERE cm.movimento_id = m.id)
         AND NOT EXISTS (SELECT 1 FROM monde.conta_cartao_item ci WHERE ci.movimento_id = m.id);
      SELECT count(*) INTO v_sem_cta
        FROM monde.movimentacao m
       WHERE m.excluida_em IS NULL AND m.data BETWEEN v_inicio AND v_fim AND m.detalhe_lido_em IS NOT NULL
         AND m.contrapartida_id IS NULL
         AND NOT EXISTS (SELECT 1 FROM monde.conta_cartao_item ci WHERE ci.movimento_id = m.id)
         AND NOT EXISTS (SELECT 1 FROM monde.conta_movimento cm WHERE cm.movimento_id = m.id);
      SELECT count(*), count(*) FILTER (WHERE f.tentativas >= 5) INTO v_fila_jan, v_fila_jan_falha
        FROM monde.conta_fila f JOIN monde.conta c ON c.id = f.conta_id
       WHERE c.liquidacao BETWEEN v_inicio AND v_fim;
      -- Movimento ligado a MAIS de uma conta (pagamento em lote): o valor se repete em cada conta na soma — diagnóstico
      -- (revisor-db M7), a regra não muda aqui.
      SELECT count(*) INTO v_multi
        FROM (SELECT cm.movimento_id
                FROM monde.conta_movimento cm JOIN monde.movimentacao m ON m.id = cm.movimento_id
               WHERE m.excluida_em IS NULL AND m.data BETWEEN v_inicio AND v_fim
               GROUP BY cm.movimento_id HAVING count(*) > 1) z;
    END IF;
    v_portao := v_portao || jsonb_build_object(
      'dias_sem_leitura', COALESCE(v_sem_leit, 0), 'dias_sem_leitura_amostra', COALESCE(v_dias_sem, '[]'::jsonb),
      'dias_lidos_antes_de_t_upload', COALESCE(v_antes, 0),
      'movimentos_sem_detalhe', COALESCE(v_sem_det, 0), 'movimentos_sem_conta', COALESCE(v_sem_cta, 0),
      'fila_contas_liquidadas_na_janela', COALESCE(v_fila_jan, 0),
      'fila_contas_liquidadas_na_janela_com_falha', COALESCE(v_fila_jan_falha, 0),
      'movimentos_multi_conta', COALESCE(v_multi, 0));
  END IF;

  RETURN jsonb_build_object(
    'situacao', 'pronta',
    'carga', jsonb_build_object('carga_id', v_carga, 't_upload', v_t),
    'folga_min', v_folga,
    'corte', v_t - make_interval(mins => v_folga),
    'janela', jsonb_build_object('inicio', v_inicio, 'fim', v_fim),
    'portao', v_portao,
    'contagens', jsonb_build_object('titulos_upload', v_tit_up, 'titulos_api', v_tit_api, 'iguais', v_ig, 'divergentes', v_div),
    'divergentes', v_lista,
    'truncado', v_div > 2000
  );
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_conferir(text, integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_conferir(text, integer) TO service_role;
COMMENT ON FUNCTION public.monde_ct_conferir(text, integer) IS
  'v6.6.2: conferencia FASE 1, SO LEITURA (STABLE). Base = lancamentos-aberto | lancamentos-movimentacao | contas-receber. Compara o arquivo da ultima carga aplicada com o espelho na MESMA janela e devolve {situacao sem_carga|ja_conferida|pronta, carga, corte (T_upload - folga), janela, portao, contagens, divergentes (teto 2000, truncado), ...} para o TS decidir portao e classificacao. Divergente = {chave, numero, data, valor_upload, valor_api, contas (ids de todas as contas com o numero), alteracao {inicio, fim, fonte} | null, detalhe_lido_em}. Regras de valor/cartao/janela no header da 0313 e no ADR-0187. NADA de nome/descricao/documento no retorno. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 4.2 Conferência — FASE 2: grava a execução e mantém as divergências que atravessam execuções.
--     p_resultado (montado pelo TS depois de classificar): {portao_verde boolean, t_upload, titulos_upload, titulos_api,
--     iguais, divergentes: [{chave, classe (atrasada|em_transito|real|nao_classificada), numero?, data?, valor_upload?,
--     valor_api?}], motivo?, janela?: {inicio, fim}, excedente?: int (divergentes além do teto, não classificadas)}.
--     `nao_classificada` soma execucoes_sem_prova (por chave); na 3ª sem prova vira REAL. `completa` só se o TS declarou
--     portao_verde E há 0 não classificadas (a conferência parcial não alarma nem resolve nada).
CREATE OR REPLACE FUNCTION public.monde_ct_conferencia_gravar(p_base text, p_carga_id uuid, p_resultado jsonb)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_verde    boolean;
  v_exced    integer := 0;
  v_dup      integer;
  v_pos      bigint;
  v_atras    integer;
  v_trans    integer;
  v_reais    integer;
  v_nclass   integer;
  v_amostra  jsonb;
  v_completa boolean;
  v_motivo   text;
  v_id       bigint;
  v_inicio   date;
  v_fim      date;
BEGIN
  IF p_base IS NULL OR NOT (p_base = ANY (ARRAY['lancamentos-aberto', 'lancamentos-movimentacao', 'contas-receber']::text[])) THEN
    RAISE EXCEPTION 'BASE_INVALIDA: % nao e uma base conferivel', p_base USING ERRCODE = '22023';
  END IF;
  IF p_carga_id IS NULL THEN
    RAISE EXCEPTION 'CARGA_OBRIGATORIA: monde_ct_conferencia_gravar exige p_carga_id' USING ERRCODE = '22023';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM ingestao.carga c WHERE c.carga_id = p_carga_id AND c.base = p_base) THEN
    RAISE EXCEPTION 'CARGA_DESCONHECIDA: a carga % nao existe para a base %', p_carga_id, p_base USING ERRCODE = '22023';
  END IF;

  -- p_resultado é um objeto: validado como array de 1 elemento para reaproveitar o validador (posição 1).
  PERFORM monde.ct_validar_itens(jsonb_build_array(p_resultado), 'p_resultado',
    ARRAY['portao_verde', 'motivo', 't_upload', 'janela', 'titulos_upload', 'titulos_api', 'iguais', 'excedente', 'divergentes'],
    ARRAY['portao_verde', 't_upload', 'titulos_upload', 'titulos_api', 'iguais', 'divergentes'], ARRAY[]::text[]);
  IF jsonb_typeof(p_resultado -> 'portao_verde') <> 'boolean' THEN
    RAISE EXCEPTION 'PORTAO_INVALIDO: p_resultado.portao_verde deve ser booleano' USING ERRCODE = '22023';
  END IF;
  PERFORM monde.ct_validar_filhos(jsonb_build_array(p_resultado), 'divergentes',
    ARRAY['chave', 'numero', 'data', 'classe', 'valor_upload', 'valor_api'], ARRAY['chave', 'classe'], ARRAY[]::text[]);

  SELECT 1 INTO v_pos
    FROM jsonb_array_elements(p_resultado -> 'divergentes') AS y
   WHERE (y ->> 'classe') NOT IN ('atrasada', 'em_transito', 'real', 'nao_classificada')
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'CLASSE_INVALIDA: p_resultado.divergentes traz classe diferente de atrasada/em_transito/real/nao_classificada' USING ERRCODE = '22023';
  END IF;

  SELECT count(*) INTO v_dup FROM (
    SELECT y ->> 'chave' FROM jsonb_array_elements(p_resultado -> 'divergentes') AS y GROUP BY 1 HAVING count(*) > 1
  ) d;
  IF v_dup > 0 THEN
    RAISE EXCEPTION 'CHAVE_REPETIDA: % chave(s) repetida(s) em p_resultado.divergentes', v_dup USING ERRCODE = '22023';
  END IF;

  v_verde := (p_resultado ->> 'portao_verde')::boolean;
  v_exced := COALESCE((p_resultado ->> 'excedente')::integer, 0);
  IF v_exced < 0 THEN
    RAISE EXCEPTION 'EXCEDENTE_INVALIDO: p_resultado.excedente deve ser >= 0' USING ERRCODE = '22023';
  END IF;
  v_inicio := NULLIF(p_resultado #>> '{janela,inicio}', '')::date;
  v_fim    := NULLIF(p_resultado #>> '{janela,fim}', '')::date;

  -- Divergência sem prova: +1 execução; na 3ª vira real (o contador vive em contas_divergencia, por carga e chave).
  -- SÓ com portão VERDE (revisor-db M1): execução parcial não conta tentativa nem resolve nada — senão 3 horas de
  -- portão vermelho (espelho ainda carregando) transformariam "não classificada" em "real" (alarme falso).
  IF v_verde THEN
    INSERT INTO monde.contas_divergencia AS cd (base, carga_id, chave, numero, data, primeira_em, execucoes_sem_prova, classe, atualizado_em)
    SELECT p_base, p_carga_id, r.chave, r.numero, r.data, now(), 1, 'nao_classificada', now()
      FROM jsonb_array_elements(p_resultado -> 'divergentes') AS y,
           LATERAL jsonb_to_record(y) AS r(chave text, numero text, data date, classe text)
     WHERE r.classe = 'nao_classificada'
    ON CONFLICT (base, carga_id, chave) DO UPDATE SET
      execucoes_sem_prova = cd.execucoes_sem_prova + 1,
      classe              = CASE WHEN cd.execucoes_sem_prova + 1 >= 3 THEN 'real' ELSE 'nao_classificada' END,
      atualizado_em       = now();
  END IF;

  -- O que o TS já classificou: atualiza a linha, se ela existe (não cria).
  UPDATE monde.contas_divergencia cd SET classe = r.classe, atualizado_em = now()
    FROM jsonb_array_elements(p_resultado -> 'divergentes') AS y,
         LATERAL jsonb_to_record(y) AS r(chave text, classe text)
   WHERE r.classe <> 'nao_classificada'
     AND cd.base = p_base AND cd.carga_id = p_carga_id AND cd.chave = r.chave;

  -- Resolvidas somem — salvo se houve excedente do teto (a lista está incompleta: não dá para dizer que sumiram) ou
  -- se o portão está vermelho (comparação parcial não prova que sumiram — M1).
  IF v_verde AND v_exced = 0 THEN
    DELETE FROM monde.contas_divergencia cd
     WHERE cd.base = p_base AND cd.carga_id = p_carga_id
       AND cd.chave NOT IN (SELECT y ->> 'chave' FROM jsonb_array_elements(p_resultado -> 'divergentes') AS y);
  END IF;

  WITH q AS (
    SELECT r.chave, r.numero, r.data, r.valor_upload AS vu, r.valor_api AS va,
           CASE WHEN r.classe = 'nao_classificada' AND cd.classe = 'real' THEN 'real' ELSE r.classe END AS eff
      FROM jsonb_array_elements(p_resultado -> 'divergentes') AS y,
           LATERAL jsonb_to_record(y) AS r(chave text, numero text, data date, classe text, valor_upload numeric, valor_api numeric)
      LEFT JOIN monde.contas_divergencia cd ON cd.base = p_base AND cd.carga_id = p_carga_id AND cd.chave = r.chave
  ), z AS (
    SELECT q.*,
           row_number() OVER (
             ORDER BY CASE q.eff WHEN 'real' THEN 0 WHEN 'nao_classificada' THEN 1 WHEN 'em_transito' THEN 2 ELSE 3 END,
                      abs(COALESCE(q.vu, 0) - COALESCE(q.va, 0)) DESC, q.chave
           ) AS n
      FROM q
  )
  SELECT count(*) FILTER (WHERE z.eff = 'atrasada'),
         count(*) FILTER (WHERE z.eff = 'em_transito'),
         count(*) FILTER (WHERE z.eff = 'real'),
         count(*) FILTER (WHERE z.eff = 'nao_classificada'),
         COALESCE(jsonb_agg(jsonb_build_object(
           'chave', z.chave, 'numero', z.numero, 'data', z.data, 'classe', z.eff,
           'valor_upload', z.vu, 'valor_api', z.va) ORDER BY z.n) FILTER (WHERE z.n <= 20), '[]'::jsonb)
    INTO v_atras, v_trans, v_reais, v_nclass, v_amostra
    FROM z;

  v_nclass   := v_nclass + v_exced;
  v_completa := v_verde AND v_nclass = 0;
  v_motivo   := left(COALESCE(p_resultado ->> 'motivo',
                  CASE WHEN NOT v_verde THEN 'portao' WHEN v_nclass > 0 THEN 'nao_classificadas' END), 300);

  INSERT INTO monde.contas_conferencia (
    base, carga_id, t_upload, janela_inicio, janela_fim, situacao, motivo,
    titulos_upload, titulos_api, iguais, atrasadas, em_transito, reais, nao_classificadas, amostra
  ) VALUES (
    p_base, p_carga_id, (p_resultado ->> 't_upload')::timestamptz, v_inicio, v_fim,
    CASE WHEN v_completa THEN 'completa' ELSE 'parcial' END, v_motivo,
    (p_resultado ->> 'titulos_upload')::integer, (p_resultado ->> 'titulos_api')::integer,
    (p_resultado ->> 'iguais')::integer, v_atras, v_trans, v_reais, v_nclass, v_amostra
  )
  RETURNING id INTO v_id;

  RETURN jsonb_build_object('id', v_id, 'completa', v_completa, 'reais', v_reais, 'nao_classificadas', v_nclass);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_conferencia_gravar(text, uuid, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_conferencia_gravar(text, uuid, jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_ct_conferencia_gravar(text, uuid, jsonb) IS
  'v6.6.2: conferencia FASE 2. Grava a linha de contas_conferencia (uma por execucao e base) e mantem contas_divergencia: nao_classificada soma execucoes_sem_prova por chave (na 3a vira real); resolvidas somem (exceto com excedente do teto). `completa` so se o TS declarou portao_verde E 0 nao classificadas (excedente conta como nao classificada). amostra = ate 20 divergencias (reais primeiro) so com chave/numero/data/valores/classe: nunca nome, descricao ou documento. Retorna {id, completa, reais, nao_classificadas}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 4.3 Dias de movimentação lidos por inteiro.
CREATE OR REPLACE FUNCTION public.monde_ct_movimento_dias(p_de date, p_ate date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_de IS NULL OR p_ate IS NULL THEN
    RAISE EXCEPTION 'INTERVALO_OBRIGATORIO: monde_ct_movimento_dias exige p_de e p_ate' USING ERRCODE = '22023';
  END IF;
  IF p_ate < p_de THEN
    RAISE EXCEPTION 'INTERVALO_INVALIDO: p_ate (%) anterior a p_de (%)', p_ate, p_de USING ERRCODE = '22023';
  END IF;
  IF p_ate - p_de > 3660 THEN
    RAISE EXCEPTION 'INTERVALO_GRANDE_DEMAIS: % dias (maximo 3660)', p_ate - p_de + 1 USING ERRCODE = '22023';
  END IF;
  RETURN (SELECT COALESCE(jsonb_agg(jsonb_build_object('data', d.data, 'lida_em', d.lida_em, 'movimentos', d.movimentos)
                                    ORDER BY d.data), '[]'::jsonb)
            FROM monde.movimentacao_dia d WHERE d.data BETWEEN p_de AND p_ate);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_movimento_dias(date, date) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_movimento_dias(date, date) TO service_role;
COMMENT ON FUNCTION public.monde_ct_movimento_dias(date, date) IS
  'v6.6.2: dias de movimentacao ja lidos por inteiro em [p_de, p_ate] (max 3660 dias): [{data, lida_em, movimentos}] (so os que existem em movimentacao_dia). SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 4.3b Movimentos SOLTOS: sem detalhe E sem ligação (nem conta_movimento nem conta_cartao_item). São os únicos cujo
--      detalhe (/account_movements/{id}, grátis no Histórico) a carga precisa ler — o mesmo critério do
--      `movimentos_sem_detalhe` do portão da Movimentação em monde_ct_conferir. Mais recentes primeiro.
CREATE OR REPLACE FUNCTION public.monde_ct_movimentos_sem_detalhe(p_limite integer DEFAULT 100)
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_limite IS NULL OR p_limite < 1 OR p_limite > 1000 THEN
    RAISE EXCEPTION 'LIMITE_INVALIDO: p_limite deve estar entre 1 e 1000 (recebido %)', p_limite USING ERRCODE = '22023';
  END IF;
  RETURN (SELECT COALESCE(jsonb_agg(jsonb_build_object('id', x.id, 'data', x.data) ORDER BY x.data DESC, x.id), '[]'::jsonb)
            FROM (SELECT m.id, m.data
                    FROM monde.movimentacao m
                   WHERE m.excluida_em IS NULL AND m.detalhe_lido_em IS NULL
                     AND NOT EXISTS (SELECT 1 FROM monde.conta_movimento cm WHERE cm.movimento_id = m.id)
                     AND NOT EXISTS (SELECT 1 FROM monde.conta_cartao_item ci WHERE ci.movimento_id = m.id)
                   ORDER BY m.data DESC, m.id
                   LIMIT p_limite) x);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_movimentos_sem_detalhe(integer) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_movimentos_sem_detalhe(integer) TO service_role;
COMMENT ON FUNCTION public.monde_ct_movimentos_sem_detalhe(integer) IS
  'v6.6.2: ate p_limite (1..1000, padrao 100) movimentos SOLTOS — nao excluidos, sem detalhe e sem ligacao por conta_movimento nem conta_cartao_item —, mais recentes primeiro: [{id, data}]. Sao os que a carga le pelo detalhe (gratis no Historico do Monde); mesmo criterio do movimentos_sem_detalhe do portao da Movimentacao. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 4.4 Controle (monde.ingest_control) só para chaves `ct_*`.
CREATE OR REPLACE FUNCTION public.monde_ct_controle_gravar(p_itens jsonb)
RETURNS integer
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_pos bigint;
  v_n   integer;
BEGIN
  PERFORM monde.ct_validar_itens(p_itens, 'p_itens', ARRAY['chave', 'valor'], ARRAY['chave'], ARRAY[]::text[]);

  SELECT t.pos INTO v_pos
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   WHERE left(t.x ->> 'chave', 3) <> 'ct_' OR length(t.x ->> 'chave') > 100
   ORDER BY t.pos LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION 'CHAVE_PROIBIDA: p_itens posicao % tem chave fora do prefixo ct_ (ou com mais de 100 caracteres)', v_pos
      USING ERRCODE = '22023';
  END IF;

  INSERT INTO monde.ingest_control (chave, valor, atualizado_em)
  SELECT DISTINCT ON (t.x ->> 'chave') t.x ->> 'chave', t.x ->> 'valor', now()
    FROM jsonb_array_elements(p_itens) WITH ORDINALITY AS t(x, pos)
   ORDER BY t.x ->> 'chave', t.pos DESC
  ON CONFLICT (chave) DO UPDATE SET valor = EXCLUDED.valor, atualizado_em = now();
  GET DIAGNOSTICS v_n = ROW_COUNT;

  RETURN v_n;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_controle_gravar(jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_controle_gravar(jsonb) TO service_role;
COMMENT ON FUNCTION public.monde_ct_controle_gravar(jsonb) IS
  'v6.6.2: upsert em monde.ingest_control SO de chaves com prefixo ct_ ([{chave, valor}]; a ultima do mesmo nome vence); outra chave e recusada (CHAVE_PROIBIDA, citando a posicao). Retorna quantas chaves gravou. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 4.5 Status (leitura).
CREATE OR REPLACE FUNCTION public.monde_ct_status()
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT jsonb_build_object(
    'agora', now(),
    'controle', COALESCE((
      SELECT jsonb_object_agg(k.chave, k.valor) FROM monde.ingest_control k WHERE left(k.chave, 3) = 'ct_'
    ), '{}'::jsonb),
    'contas', (
      SELECT jsonb_build_object(
               'total', count(*),
               'abertas',    count(*) FILTER (WHERE c.liquidacao IS NULL AND NOT c.cancelada AND c.excluida_em IS NULL),
               'liquidadas', count(*) FILTER (WHERE c.liquidacao IS NOT NULL AND NOT c.cancelada AND c.excluida_em IS NULL),
               'canceladas', count(*) FILTER (WHERE c.cancelada AND c.excluida_em IS NULL),
               'excluidas',  count(*) FILTER (WHERE c.excluida_em IS NOT NULL),
               'sem_detalhe', count(*) FILTER (WHERE c.detalhe_lido_em IS NULL AND c.excluida_em IS NULL))
        FROM monde.conta c
    ),
    'movimentos', (
      SELECT jsonb_build_object(
               'total', count(*),
               'excluidos', count(*) FILTER (WHERE m.excluida_em IS NOT NULL),
               'sem_detalhe', count(*) FILTER (WHERE m.detalhe_lido_em IS NULL AND m.excluida_em IS NULL))
        FROM monde.movimentacao m
    ),
    'movimentacao_dia', (
      SELECT jsonb_build_object('dias', count(*), 'primeiro', min(d.data), 'ultimo', max(d.data), 'ultima_leitura', max(d.lida_em))
        FROM monde.movimentacao_dia d
    ),
    'fila', jsonb_build_object(
      'total', (SELECT count(*) FROM monde.conta_fila),
      'por_prioridade', COALESCE((
        SELECT jsonb_object_agg(p.prioridade::text, p.n)
          FROM (SELECT f.prioridade, count(*) AS n FROM monde.conta_fila f GROUP BY f.prioridade) p
      ), '{}'::jsonb),
      'por_motivo', COALESCE((
        SELECT jsonb_object_agg(m.motivo, m.n)
          FROM (SELECT f.motivo, count(*) AS n FROM monde.conta_fila f GROUP BY f.motivo) m
      ), '{}'::jsonb),
      'mais_antiga', (SELECT min(f.enfileirada_em) FROM monde.conta_fila f),
      'com_falha', (SELECT count(*) FROM monde.conta_fila f WHERE f.tentativas > 0)
    ),
    'varredura_aberta', (
      SELECT to_jsonb(v) FROM (
        SELECT w.id, w.tipo, w."cursor", w.paginas, w.contas, w.iniciada_em FROM monde.conta_varredura w WHERE w.concluida_em IS NULL
         ORDER BY w.id DESC LIMIT 1
      ) v
    ),
    'ultima_varredura_completa', (
      SELECT to_jsonb(v) FROM (
        SELECT w.id, w.tipo, w.paginas, w.contas, w.iniciada_em, w.concluida_em FROM monde.conta_varredura w WHERE w.concluida_em IS NOT NULL
         ORDER BY w.iniciada_em DESC, w.id DESC LIMIT 1
      ) v
    ),
    'ultima_conferencia_por_base', COALESCE((
      SELECT jsonb_object_agg(x.base, to_jsonb(x) - 'amostra')
        FROM (
          SELECT DISTINCT ON (k.base) k.id, k.base, k.carga_id, k.executada_em, k.t_upload, k.janela_inicio, k.janela_fim,
                 k.situacao, k.motivo, k.titulos_upload, k.titulos_api, k.iguais, k.atrasadas, k.em_transito, k.reais,
                 k.nao_classificadas, k.amostra
            FROM monde.contas_conferencia k
           ORDER BY k.base, k.executada_em DESC, k.id DESC
        ) x
    ), '{}'::jsonb),
    'webhook', (
      SELECT jsonb_build_object('entregas', count(*), 'ultima_recebida_em', max(w.recebida_em)) FROM monde.conta_webhook_entrega w
    ),
    'crons', COALESCE((
      SELECT jsonb_object_agg(j.jobname, j.active)
        FROM cron.job j WHERE j.jobname IN ('monde-contas', 'monde-contas-conferencia')
    ), '{}'::jsonb)
  )
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_status() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_status() TO service_role;
COMMENT ON FUNCTION public.monde_ct_status() IS
  'v6.6.2: estado do espelho de contas — chaves ct_* do controle, contagens de contas (por situacao, excluidas, sem detalhe) e movimentos, dias de movimentacao lidos, fila (total, por prioridade e motivo, mais antiga, com falha), varredura aberta e ultima completa, ultima conferencia por base (sem amostra), entregas de webhook e estado dos 2 crons. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 4.6 Poda. DELETE no corpo de RPC é runtime, não DML de migration.
CREATE OR REPLACE FUNCTION public.monde_ct_podar()
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_ent integer;
  v_cnf integer;
  v_div integer;
BEGIN
  DELETE FROM monde.conta_webhook_entrega w WHERE w.recebida_em < now() - interval '30 days';
  GET DIAGNOSTICS v_ent = ROW_COUNT;

  -- + parada há 90 dias (revisor-db B1): carga que nunca teve conferência completa (substituída por outra) não fica
  -- para sempre.
  DELETE FROM monde.contas_divergencia d
   WHERE EXISTS (SELECT 1 FROM monde.contas_conferencia k
                  WHERE k.base = d.base AND k.carga_id = d.carga_id AND k.situacao = 'completa'
                    AND k.executada_em < now() - interval '30 days')
      OR d.atualizado_em < now() - interval '90 days';
  GET DIAGNOSTICS v_div = ROW_COUNT;

  DELETE FROM monde.contas_conferencia k WHERE k.executada_em < now() - interval '180 days';
  GET DIAGNOSTICS v_cnf = ROW_COUNT;

  RETURN jsonb_build_object('webhook_entregas', v_ent, 'conferencias', v_cnf, 'divergencias', v_div);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_podar() FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_podar() TO service_role;
COMMENT ON FUNCTION public.monde_ct_podar() IS
  'v6.6.2: poda — entregas de webhook com mais de 30 dias, contas_divergencia de cargas com conferencia COMPLETA ha mais de 30 dias (ou parada ha 90 dias) e contas_conferencia com mais de 180 dias. Retorna {webhook_entregas, conferencias, divergencias}. SEM exigir_acesso no corpo POR DESENHO: rota de ingestao (service_role); protegida so por GRANT, service_role-only.';

-- 4.7 Liga/desliga os DOIS crons (molde monde_vp_cron_definir, 0310 §3.7). Relê cron.job.active — nunca confia no
--     retorno void de cron.alter_job. Mesma análise de posse do pg_cron da 0280: o dono do job (postgres) é o dono desta
--     função SECURITY DEFINER.
CREATE OR REPLACE FUNCTION public.monde_ct_cron_definir(p_ativo boolean)
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_nomes  text[] := ARRAY['monde-contas', 'monde-contas-conferencia'];
  v_nome   text;
  v_jobid  bigint;
  v_ativo  boolean;
  v_result jsonb := '{}'::jsonb;
BEGIN
  IF p_ativo IS NULL THEN
    RAISE EXCEPTION 'ATIVO_OBRIGATORIO: monde_ct_cron_definir exige ativo (true|false)' USING ERRCODE = '22023';
  END IF;

  -- Antes de mexer em qualquer um: os dois precisam existir (ou nenhum e alterado).
  FOREACH v_nome IN ARRAY v_nomes LOOP
    IF NOT EXISTS (SELECT 1 FROM cron.job j WHERE j.jobname = v_nome) THEN
      RAISE EXCEPTION 'CRON_NAO_ENCONTRADO: o job % nao existe em cron.job (esperado desde a migration 0313)', v_nome
        USING ERRCODE = '22023';
    END IF;
  END LOOP;

  FOREACH v_nome IN ARRAY v_nomes LOOP
    SELECT j.jobid INTO v_jobid FROM cron.job j WHERE j.jobname = v_nome;
    PERFORM cron.alter_job(v_jobid, active := p_ativo);

    SELECT j.active INTO v_ativo FROM cron.job j WHERE j.jobid = v_jobid;
    IF v_ativo IS DISTINCT FROM p_ativo THEN
      RAISE EXCEPTION 'CRON_ALTERACAO_NAO_APLICADA: cron.alter_job nao gravou o estado pedido em % (pedido=%, lido=%)',
        v_nome, p_ativo, v_ativo USING ERRCODE = '55000';
    END IF;
    v_result := v_result || jsonb_build_object(v_nome, v_ativo);
  END LOOP;

  RETURN jsonb_build_object('ativo', p_ativo, 'crons', v_result);
END;
$$;
REVOKE EXECUTE ON FUNCTION public.monde_ct_cron_definir(boolean) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.monde_ct_cron_definir(boolean) TO service_role;
COMMENT ON FUNCTION public.monde_ct_cron_definir(boolean) IS
  'v6.6.2: liga/desliga os dois crons do espelho de contas (monde-contas e monde-contas-conferencia) via cron.alter_job, relendo cron.job.active (CRON_ALTERACAO_NAO_APLICADA se nao bateu; CRON_NAO_ENCONTRADO se faltar um). Nascem inativos (0313): ligar so DEPOIS do deploy da v6.6.2. Mudou cron.job: regenerar o baseline de schema. SEM exigir_acesso no corpo POR DESENHO: chamada de operador via service_role; protegida so por GRANT, service_role-only.';

-- ═════════════════════════════════════════════════════════════════════════════════════
-- 5. Crons — molde 0182/0280/0310 (Vault: monde_app_url / monde_cron_secret, REUSADOS). NASCEM INATIVOS.
--    Idempotente ao reaplicar (unschedule antes). Ativação: SELECT public.monde_ct_cron_definir(true); pós-deploy.
--    timeout_milliseconds 320000 > maxDuration 300 s da rota (lição da 0236).
-- ═════════════════════════════════════════════════════════════════════════════════════

SELECT cron.unschedule('monde-contas')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'monde-contas');

SELECT cron.alter_job(
  cron.schedule(
    'monde-contas',
    '10,25,40,55 * * * *',
    $cron$
      SELECT net.http_post(
        url := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'monde_app_url')
               || '/api/monde/ingest?mode=contas',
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

SELECT cron.unschedule('monde-contas-conferencia')
  WHERE EXISTS (SELECT 1 FROM cron.job WHERE jobname = 'monde-contas-conferencia');

SELECT cron.alter_job(
  cron.schedule(
    'monde-contas-conferencia',
    '5 * * * *',
    $cron$
      SELECT net.http_post(
        url := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'monde_app_url')
               || '/api/monde/ingest?mode=contas-conferencia',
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

-- DOWN dos crons (comentario de LINHA, nao de bloco — precedente 0236):
--   SELECT cron.unschedule('monde-contas');
--   SELECT cron.unschedule('monde-contas-conferencia');
-- ATIVACAO DE EMERGENCIA, se a RPC nao estiver disponivel:
--   SELECT cron.alter_job((SELECT jobid FROM cron.job WHERE jobname = 'monde-contas'), active := true);

NOTIFY pgrst, 'reload schema';
