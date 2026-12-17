# v6.6.4 — M4–M6: desenho técnico (Demonstrativo pela API, chave desligada)

Spec da rota A (plano aprovado 17/12; briefing `docs/briefings/briefing-v6-6-4-fonte-api-demonstrativo.md`; sondagem
`docs/investigacoes/2026-12-17-v6-6-4-m2-sondagem-demonstrativo.md`). Contrato comum de três frentes: **SQL 0327** (M4),
**leituras TS** (M5) e **conferência/chave TS** (M6), mais a **0328** (visão de fonte e leitores, M6).

## 0. Constantes e vocabulário

| Item | Valor |
|---|---|
| Base da chave (ingestão) | `demonstrativo-competencia` |
| Base da conferência (`sb_conferencia.base`) | `demonstrativo` |
| Janela da sombra | `2024-01-01` → 1º de dezembro do ano corrente (SP) |
| Grão | (competência, grupo, descrição) — a mesma chave única do upload (3.618 = 3.618 chaves) |
| `mes` | nome pt-BR minúsculo (`janeiro` … `dezembro`), `mes_num` 1–12, `ano` inteiro, `competencia` = dia 1 |
| `tipo` | `Receitas` / `Despesas`, função do grupo (tabela `monde.dem_grupo_tipo`) |
| Locks | 4017090 (sombra/ciclo, try), 4017010 (promoção do Demonstrativo — o mesmo do upload; try do lado API) |

Nada de nome de pessoa em tabela nova, log ou amostra: as tabelas novas guardam ids, datas, valores e nomes de
**categoria/produto/linha** do Demonstrativo — nunca pagante, passageiro, descrição livre de reembolso.

## 1. Espelhos novos (M4 banco + M5 TS)

### 1.1 Vendas com cancelados — `monde.dem_venda_produto` (LOGGED)
Relatório `/reports/sales_by_products` com `date_field=sale_date`, `status=closed`, `product_status=active,canceled`.
Uma linha por item do relatório (`data[].id`):

`produto_venda_id uuid PK, venda_id uuid NOT NULL, venda_numero integer, data_venda date NOT NULL, produto_id uuid,
produto_situacao text NOT NULL CHECK IN ('active','canceled'), comissao, over_valor, taxa_du, taxa_rav, taxa_cc_du,
taxa_cc_rav, desconto, valor_total, taxa_servico numeric(14,2) NOT NULL DEFAULT 0, lido_em timestamptz NOT NULL DEFAULT now()`
+ índice `(data_venda)`.

Mapeamento (TS, transform): `comissao = commission.commission_amount`, `over_valor = commission.over_amount`,
`taxa_du = amounts.du_fee`, `taxa_rav = amounts.rav_fee`, `taxa_cc_du = amounts.cc_du_fee`, `taxa_cc_rav =
amounts.cc_rav_fee`, `desconto = amounts.discount`, `valor_total = amounts.total_amount`, `taxa_servico =
amounts.agency_fee + amounts.agency_service_fee`. Guardas: `ID_REPETIDO`, `LINHA_INVALIDA`, `DATA_FORA_DO_INTERVALO`,
`SITUACAO_INESPERADA` (`sale.status` ≠ `closed`), `PRODUTO_SITUACAO_INESPERADA` (`status` ∉ active/canceled).
*(Revisor, M5:)* campo monetário ausente ou `null` = 0; **presente e não numérico = `LINHA_INVALIDA`**; em produto
`active`, `commission` ou `commission.commission_amount` ausente/nulo = `LINHA_INVALIDA` (permissão de comissão perdida
não vira 0 em silêncio). Reembolsos: id repetido (na página ou entre páginas) **vale o último**, contado em
`reembolsos.duplicados` — sem erro (a lista pagina por cursor e pode repetir item). *(M7, carga real:)* reembolso
**sem `issue_date`** (`null` ou ausente) fica **fora** — não é gravado nem conta como visto (se já estava no espelho, sai
pela regra das duas passadas), contado em `reembolsos.sem_emissao`. Medido: 89 de 10.388 (88 de cliente); excluí-los dá
107/108 mês × linha contra o upload, pelo vencimento 92/108. Antes disso o item travava a passada na mesma página a cada
tick. Vazia ou só espaços = ausente; a emissão é olhada **antes** de tipo e valor (o item que nunca conta não trava a
passada); com emissão, `refund_type`/`amount` inválidos ou `issue_date` com conteúdo malformado seguem `LINHA_INVALIDA`.
Id repetido na página cuja última ocorrência vem sem emissão: a anterior sai (vale o último); entre páginas, a versão já
enviada sai pela regra das duas passadas.

**Pendências:** `monde.dem_venda_pendencia (data date PK, motivo text NOT NULL, marcado_em timestamptz NOT NULL DEFAULT now())`.
- Semente na migration: todos os dias de `2024-01-01` a hoje (SP), motivo `inicial`.
- **Gatilho** `AFTER INSERT OR UPDATE ON monde.vendas_produto_pendencia FOR EACH ROW` (v6.6.0 intacta): espelha
  `(data, motivo, marcado_em)` para `dem_venda_pendencia` quando `data >= 2024-01-01`, com `ON CONFLICT (data) DO UPDATE
  SET motivo = EXCLUDED.motivo, marcado_em = GREATEST(atual, EXCLUDED)`. A v6.6.0 marca com `ON CONFLICT … DO UPDATE SET
  marcado_em = now()` (0310:268, :309), então toda marcação (inicial, incremental, mensal, manual) chega aqui.
- Caso-limite aceito e documentado: venda cuja `sale_date` muda **e** que só tem produtos cancelados (a v6.6.0 não tem
  linha dela, então não marca o dia antigo) — a releitura mensal corrige.

**RPCs (service_role, molde `monde_vp_pendencias` 0310:321 e `monde_vp_substituir_intervalo` 0310:349):**
- `public.monde_dem_venda_pendencias(p_limite integer DEFAULT 30) → jsonb` — `[{de, ate, dias}]`, faixas contíguas
  dentro de um mês civil, da mais recente para a mais antiga.
- `public.monde_dem_venda_substituir(p_de date, p_ate date, p_linhas jsonb, p_inicio_leitura timestamptz) → jsonb` —
  intervalo ≤ 32 dias; lock `hashtextextended('monde.dem_venda_produto',0)`; valida chaves (lista fechada), obrigatórios,
  `data_venda` no intervalo, `produto_situacao`, id repetido; apaga o intervalo **e** os ids do payload; insere; limpa as
  pendências do intervalo com `marcado_em <= p_inicio_leitura`; devolve `{removidas, inseridas, centavos_comissao,
  centavos_valor_total}`. `[]` é legítimo, `NULL` não.

### 1.2 Reembolsos — `monde.dem_reembolso` (LOGGED)
`GET /refunds` não tem filtro incremental (M2): manter em dia = reler a lista inteira (208 páginas), **dividida pelos
ticks** com cursor guardado (decisão D7 do Yan, 17/12).

`id text PK, tipo text NOT NULL, valor numeric(14,2) NOT NULL, emissao date NOT NULL, vencimento date, passada bigint
NOT NULL, lido_em timestamptz NOT NULL DEFAULT now(), mudou_em timestamptz NOT NULL DEFAULT now()` + índice `(emissao)`.
Sem `description` (pode trazer nome).

- `public.monde_dem_reembolso_gravar(p_itens jsonb, p_passada bigint) → jsonb` — upsert; `mudou_em` só muda se
  `(tipo, valor, emissao, vencimento)` mudou ou se o item é novo; valida chaves/obrigatórios; devolve `{gravados, novos, mudados}`.
- `public.monde_dem_reembolso_fechar_passada(p_passada bigint, p_paginas integer) → jsonb` — guarda **encolheu**: se os
  itens vistos nesta passada (`passada = p_passada`) forem < 90% do total da tabela, NÃO apaga e devolve
  `{situacao:'encolheu', vistos, total}`; senão apaga os que **faltaram em duas passadas** (`passada < p_passada - 1`) e
  grava em `monde.ingest_control`: `dem_reemb_passada_completa_em` = now(), `dem_reemb_passada_completa` = p_passada,
  `dem_reemb_paginas_ultima` = p_paginas. Devolve `{situacao:'ok', removidos, vistos, total}`.
- Controle (TS, `monde_ingest_control_get/set`): `dem_reemb_passada` (número da passada em curso, default 1),
  `dem_reemb_cursor` (vazio = início), `dem_reemb_paginas` (páginas da passada em curso).

### 1.3 Onde rodam as leituras (M5)
Como **passo do tick `vendas-produto`** (7/22/37/52), depois de `executarCargaVendasProduto`, sob a mesma trava. Hoje
esse tick usa 5–35 s; o passo novo tem **cliente próprio com prazo em `PRAZO_API_MS − RESERVA_DEMONSTRATIVO_MS`** (= 230 −
120 s, isto é, para em ~110 s do início — dentro dos 120 s do `pg_net` do cron e longe do `contas` das :10), prazo que
vale também para as esperas de repetição (429/5xx/timeout), e **compartilha o ritmo da API** (`RitmoCompartilhado`,
1 chamada / 1,3 s) com o cliente da carga. *(Revisor, M1.)* Primeiro as faixas de vendas pendentes, depois páginas de
reembolso com o que sobrar. Erro de conteúdo numa faixa (`ErroDemonstrativo`, incl. `CURSOR_AUSENTE`; `ErroFormato`;
teto de páginas) pula a faixa e segue — inclusive para os reembolsos; falha de infra (API/banco) encerra o passo. Execução técnica da D7: a passada continua dividida
em ticks, sem cron novo nem processo novo no vigia; o tick de Vendas por produto (com ~75–100 s livres) dá uma passada
completa por hora já agora, em vez de esperar a fila do tick de contas drenar (~22/12). Erro do passo novo vai para
`resultado.demonstrativo.erros` e **não** muda o status da execução de Vendas por produto (a saúde das leituras é
vigiada pela conferência, §4).

## 2. Sombra (M4)

Tabelas de configuração (LOGGED, seed na 0327):
- `monde.dem_regra_exclusao (categoria, tipo_conta, origem CHECK IN ('estudo','ajuste'), nota, PK (categoria, tipo_conta))`
  — conta × categoria fora do Demonstrativo. `estudo` (§3.1 do estudo, congelada): `Comissão`, `Reembolso Fornecedor - C`,
  `Reembolso / Carta de Crédito` × `customer_invoice`, `vendor_invoice`, `vendor_standalone` (9). `ajuste` (M2, validadas
  fora da amostra — **não são metadado**, a conferência diária as mantém honestas): `Diferença Taxa de Câmbio Dia C` ×
  `vendor_standalone`, `sale_payment`; `Diferença Apuração de Baixas C` × `sale_payment`; `Reversão de Perdas Financeiras`
  × `vendor_standalone`, `vendor_invoice`; `Carta de Crédito` × `vendor_invoice`, `sale_payment`; `Reembolso` ×
  `customer_invoice`; `Ações Judiciais e Extrajudiciais - C` × `customer_invoice` (9).
- `monde.dem_categoria_grupo (categoria, natureza CHECK IN ('revenue','expense'), grupo, nota, PK (categoria, natureza))`
  — exceção ao `financeiro.dim_categoria` por natureza. Seed: (`Welcome Labs`, `expense`, `Custo dos Serviços Prestados`)
  — a API tem duas categorias homônimas; o `dim_categoria` tem uma linha só (Receitas Não Operacionais).
- `monde.dem_grupo_tipo (grupo PK, tipo CHECK IN ('Receitas','Despesas'))` — os 16 grupos do upload de 17/12.

`monde.sb_demonstrativo` (UNLOGGED): `tipo, grupo, descricao, ano, mes, mes_num, competencia, valor numeric(18,2),
bloco text ('categoria'|'venda'|'reembolso'|'misto'), PK (competencia, grupo, descricao)`.

`public.monde_sb_regenerar_demonstrativo() → jsonb` (service_role) — refaz a sombra:
1. **Categorias** (regra do estudo §3.1): `monde.sb_conta s ⋈ monde.conta_categoria cc ⋈ monde.categoria cat`, `NOT
   coalesce(s.cancelada,false) AND s.excluida_em IS NULL AND NOT cat.repasse`, emissão na janela, sem par em
   `dem_regra_exclusao (btrim(cat.descricao), s.tipo)`; mês = `date_trunc('month', s.emissao)`; valor = `+cc.valor` se
   `cat.natureza = 'revenue'`, senão `-cc.valor`; descrição = `btrim(cat.descricao)`; grupo = `dem_categoria_grupo`
   (descrição, natureza) → `dim_categoria` (por `btrim(categoria)`) → `'Sem grupo'`; tipo = `dem_grupo_tipo` → por natureza.
2. **Venda** (de `dem_venda_produto` ⋈ `monde.produto_catalogo` por `produto_id`; operação = `kind = 'operation'`):
   `Receitas da venda`: Comissão (`comissao`), Over (`over_valor`), Taxa DU, Taxa RAV, Taxa de Serviço (`taxa_servico`
   só de produto que NÃO é operação), Operação própria (`valor_total` só de produto operação); `Descontos da venda`:
   Desconto (`-desconto`), Taxa CC DU (`-taxa_cc_du`), Taxa CC RAV (`-taxa_cc_rav`). Mês pela `data_venda`. Linha só
   entra no mês se algum produto contribuiu valor ≠ 0.
3. **Reembolsos** (de `dem_reembolso`): descrição `Reembolso Cliente` se `tipo = 'customer'`, senão `Reembolso
   Fornecedor`; **por item**: valor ≥ 0 → `Receitas`/`Receitas da venda`, < 0 → `Despesas`/`Descontos da venda`; mês pela
   `emissao`.
4. Agrega por chave (soma dos blocos; `bloco = 'misto'` se mais de um) e grava. TRUNCATE com `lock_timeout` 5 s
   (`pulado/tabela_em_uso` se falhar).
5. Log em `monde.sb_regeneracao_demonstrativo (id bigserial, iniciada_em, concluida_em, ms, situacao, motivo, completa
   boolean, contagens jsonb, avisos jsonb, passos jsonb, promocao jsonb)`. **Avisos:** categorias sem grupo (n + até 10
   nomes de categoria), itens sem catálogo, pendências de venda (n, mais antiga, n `inicial`), tipos de reembolso
   desconhecidos, última passada completa de reembolso, chaves mistas. **`completa`** = 0 pendências `inicial` E
   nenhuma pendência de venda marcada há mais de 12 h (leitura parada) E `dem_venda_produto` não vazia E passada
   completa de reembolso nas últimas 6 h E projeção `sb_conta` (`monde.sb_regeneracao`, ciclo das :14) concluída nas
   últimas 3 h. O gatilho mantém `inicial` em dia da semente ainda não lido (a re-marcação da v6.6.0 não o rebaixa).
   *(Revisor-db da 0327, M-1/M-2/B-1.)*

`public.monde_sb_ciclo_demonstrativo() → jsonb` (service_role; **pg_cron `monde-sb-demonstrativo` `44 * * * *`**,
`SET statement_timeout = '5min'`, molde 0324:1291) — `pg_try_advisory_xact_lock(4017090)` (ocupado ⇒ log `pulado`); regenera;
se ok **e** completa **e** a chave está em `api` ⇒ `monde.sb_promover_demonstrativo(false, false)`; grava o retorno na
coluna `promocao` do log. Cron próprio: o `monde_sb_ciclo` da v6.6.3 não é tocado.

## 3. Chave e promoção (M4/M6)

- `monde.api_demonstrativo` (LOGGED): **mesmas colunas e tipos de `raw.demonstrativo_competencia`** (`id bigint PK,
  arquivo_origem text NOT NULL, carregado_em timestamptz NOT NULL, tipo, grupo, descricao, ano, mes, mes_num,
  competencia, valor numeric(18,2)`) + índices `(ano)`, `(competencia)`, `(grupo, descricao)`.
- `monde.sb_promover_demonstrativo(p_forcar boolean, p_ligar boolean) → jsonb` (interna, REVOKE de todos): try-lock
  4017010 (ocupado ⇒ `pulado/upload_em_curso`); exige a última regeneração ok e completa; decisão como a da v6.6.3
  (`sombra_vazia`/`sem_mudanca` por hash + ok hoje/`encolheu` < 90% da referência — última promoção ok/sem_mudanca desde
  `sb_fonte.alterada_em`, ou o upload); copiar = `DELETE … WHERE true` + `INSERT` (`id = row_number()`, `arquivo_origem =
  'api-monde'`, `carregado_em = iniciada_em da regeneração` → é o carimbo, D4) + `ANALYZE`; `p_ligar` ⇒ grava a chave
  `api`; com a chave em `api` ⇒ `provisionar_dre_comp_par__nucleo()` (bandeja, D5) e `pares_novos` vai para o detalhe;
  registra em `monde.sb_promocao` (base `demonstrativo-competencia`, `espelho_ate` = iniciada_em da regeneração).
- `monde.sb_fonte`: seed (`demonstrativo-competencia`, `upload`).
- Costuras na v6.6.3 (`CREATE OR REPLACE` a partir do **corpo vivo**, nada além do descrito):
  - `monde_sb_fonte_definir`: primeira instrução do corpo → `IF p_base = 'demonstrativo-competencia' THEN RETURN
    monde.sb_fonte_definir_demonstrativo(p_fonte, p_motivo, p_forcar); END IF;`.
  - `monde.sb_fonte_definir_demonstrativo(p_fonte, p_motivo, p_forcar)` (interna): fonte válida; try 4017090; já na
    fonte ⇒ recusado; **api**: `pode_ligar` (+ regras de forçar/motivo da v6.6.3), regeneração ok **e completa** hoje SP,
    `sb_promover_demonstrativo(true, true)` tem de voltar `ok`, `sb_fonte_troca`; **upload**: crua não vazia, try 4017010,
    grava a chave, `provisionar_dre_comp_par__nucleo()`, `sb_fonte_troca`.
  - `monde_sb_pode_ligar`: `v_bases` += a base; `v_sb` += `'demonstrativo-competencia' → 'demonstrativo'` (os 3 critérios
    de sombra da v6.6.3 valem como estão); bloco próprio: `dem_meses_fechados_ao_centavo` (na última conferência ok, zero
    divergência fora de `lista_nominal` em mês anterior ao corrente SP) e `dem_leituras_completas` (regeneração ok e
    completa hoje SP); **falha fechada**: `pode = jsonb_array_length(v_crit) > 0 AND NOT EXISTS (critério reprovado)`.
  - `fonte_bases`: 6ª linha `('demonstrativo-competencia', 6)`.
  - `monde_sb_conferencia_gravar`: aceita a base `demonstrativo`.

## 4. Conferência diária (M4 SQL + M6 TS)

- `monde.sb_lista_nominal_dem (competencia, grupo, descricao, diferenca numeric(18,2) NOT NULL, motivo text NOT NULL,
  origem CHECK IN ('d3_2024_2025','causa'), incluida_em, PK (competencia, grupo, descricao))` — **vazia na 0327**; a semente
  (D3: diferenças de 2024–2025 com o valor medido, mesmo sem causa; de 2026 em diante só com causa) entra numa migration
  da M7, medida em produção.
- `public.monde_sb_conferir_demonstrativo() → jsonb` (service_role, só leitura): sombra (última regeneração ok) × upload
  (`raw.demonstrativo_competencia`), FULL JOIN na chave, **ausente ≡ 0**, diferença = sombra − upload, |dif| ≥ 0,005.
  Corte = `LEAST(iniciada_em da regeneração, max(carregado_em) do upload) − 30 min`. Classe, nesta ordem:
  `lista_nominal` (chave na lista **com a mesma diferença ao centavo**); `em_transito` (insumo da linha mudou depois do
  corte: categoria → conta do mês × categoria com `atualizado_em` ou `excluida_em` > corte; venda → dia pendente no mês ou
  item do mês com `lido_em` > corte; reembolso → item do mês com `mudou_em` > corte); `real` (o resto — sem tolerância em
  R$, D2). Item: `{chave:'AAAA-MM|grupo|descricao', grao:'dem_linha_mes', mes:'AAAA-MM', classe, lista_nominal,
  valor_upload, valor_sombra, diferenca}`, por |dif| desc, até 500 (`truncado`). `contagens`: linhas de cada lado, por
  classe, divergências em mês fechado, `regeneracao_id`, `upload_carregado_em`, `corte`. Sem sombra/upload ⇒
  `situacao: 'sem_sombra'|'sem_upload'`.
- `public.monde_sb_dem_ano_fechado() → jsonb` (service_role) — D6, só com a chave em `api`: somas por ano (`linhas`,
  `centavos`) de `api_demonstrativo` para anos < ano corrente SP × foto em `monde.sb_dem_soma_ano (ano PK, linhas,
  centavos, medido_em)`; devolve `{situacao, alterados:[{ano, antes, depois}]}` e atualiza a foto (1ª vez só fotografa).
  Com a chave em `upload` ⇒ `{situacao:'upload'}` (o alarme do upload segue no caminho da carga).
- `public.monde_dem_promocoes_desde(p_id bigint) → jsonb` (service_role) — promoções da base com `pares_novos > 0` e
  id > p_id: `[{id, promovida_em, pares_novos}]` (para o e-mail da bandeja, D5).
- **TS** `executarConferenciaDemonstrativo({db, onLog, agora?})` em `src/lib/monde/demonstrativo/conferencia.ts`, chamada
  no modo `contas-conferencia` (horário, :05) depois da conferência da sombra, em try/catch próprio:
  1. **A cada hora — bandeja (D5):** promoções novas com par novo ⇒ alarme `par_novo_bandeja` (o mesmo do upload),
     chave de evento `demonstrativo-competencia:api:<id da promoção>`; cursor `dem_par_novo_ultimo_id`.
  2. **1×/dia (≥ 07h SP, controle `dem_conferencia_dia`):** conferir → `monde_sb_conferencia_gravar('demonstrativo', r)` →
     alarme `sombra_api` `divergencia:demonstrativo` pela regra da v6.6.3 (`reais > 0` abre; completa sem real resolve);
     saúde `parada:demonstrativo` (sem regeneração ok **e completa** há > 28 h); D6 com a chave em `api` ⇒ um alarme
     `ano_fechado_alterado` por ano alterado (chave `demonstrativo-competencia:<ano>:api:<dia SP>`).
  *(Revisor, M2/B1:)* `erros` não vazio no resumo ⇒ a execução `monde-contas-conferencia` sai `erro` (o vigia vê);
  `situacao: 'pulado'` do conferir (lock ocupado / upload em curso) é caso próprio — sem erro, sem gravar, sem marcar o
  dia, saúde avaliada pelo `regeneracao` do envelope.
- `BASES_COM_FONTE` (TS) e `BASES_FONTE` (conferência da sombra) ganham `demonstrativo-competencia`; rótulo da base de
  conferência `demonstrativo` = "Demonstrativo (competência)"; `scripts/monde/fonte-base.mjs` aceita a base.

## 5. Visão de fonte e leitores (0328, M6)

- `monde.vw_fonte_demonstrativo` (molde `vw_fonte_movimentacao` 0325:309): `raw.demonstrativo_competencia WHERE
  monde.sb_fonte_de('demonstrativo-competencia') = 'upload' UNION ALL monde.api_demonstrativo WHERE … = 'api'`, as 11
  colunas do raw.
- `financeiro.vw_dre_competencia` (`CREATE OR REPLACE VIEW`, mesmas colunas) lê a visão de fonte.
- `get_dre_competencia_mensal` (anos, cobertura, `carregado_em`), `get_marketing_proporcao_receita` (mês máximo),
  `dre_comp_estrutura` (ano máximo e totais) e `provisionar_dre_comp_par__nucleo` (pares) trocam **só** a referência
  `raw.demonstrativo_competencia` → `monde.vw_fonte_demonstrativo`, a partir do corpo vivo.
- `status_demonstrativo_competencia`, `ingestao_soma_por_ano` e `promover_carga_demonstrativo` seguem no raw (medem o arquivo).
- Prova com a chave em `upload`: saída byte a byte igual antes × depois (rpc-contrato + comparação direta).

## 6. O que NÃO muda
Nenhuma tela; nenhum cron da v6.6.0/6.6.2/6.6.3; o espelho de Vendas por produto (tabela, CHECK, transform, constantes);
a promoção das 5 bases; o upload (RPA) e a expectativa do vigia. Ligar a chave é ato do Yan, fora da versão.

## 7. Medição real e a 0329 (M7, 17/12)

Com as leituras completas (pendências de venda em 0; passada de reembolsos fechada, 10.298 itens), a conferência deu
79 `real`, dos quais 38 em dez/2026: o upload é exportado com **emissão até o dia da exportação** e a sombra levava as
contas de emissão futura do mês (nas 8 maiores linhas a diferença é exatamente esse valor). A **0329**:
- regeneração: `<= v_hoje` nos três blocos e no aviso de itens sem catálogo (meses fechados não mudam);
- conferência: `v_dia_up` (dia SP de `max(carregado_em) − 30 min`) e `v_dia_reg` (dia SP do início da regeneração);
  conta, venda ou reembolso com data em (LEAST, GREATEST] marca a chave do mês como `em_transito`.

A **0330** semeia a lista nominal (D3) com as 34 diferenças de 2024–2025 (Σ −18.174,99). Ensaio revertido das duas:
dez/2026 0 real; 2024–2025 34 `lista_nominal` e 0 real; 2026 fechado 6 `real` (Σ|dif| ≈ R$ 2 mil, sem causa) e 2
`em_transito` (Desconto de maio e julho, com dia de venda pendente).

