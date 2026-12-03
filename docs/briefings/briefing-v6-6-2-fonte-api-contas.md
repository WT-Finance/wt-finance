# JANUS · Briefing v6.6.2 — Fonte API, etapa 2: espelho de contas do Monde

**PATCH** da série "Fonte API" (v6.6.0 Vendas → **v6.6.2 contas** → v6.6.3 bases financeiras → v6.6.4 Demonstrativo →
v6.6.5 Pessoas → v7.0.0; o número v6.6.1 ficou com o patch do Log de Ingestão) · **Migrations:** aditiva a partir de
`0312` + destrutiva `0313` (processos novos no vigia, aplicada pelo Yan em TTY) · **ADR:** `0187` · **Base:** `main` em
`367b0735` (após o PR #321) · **Branch:** `feat/v6-6-2-fonte-api-contas` · **Rota A** (decisões do Yan em 03/12/2026)

*Segunda etapa para aposentar as planilhas: um espelho das contas do Monde — a pagar e a receber, com categorias,
rateio por centro de custo, operação, itens de fatura de cartão e movimentações — alimentado pela API oficial, em
paralelo às bases que hoje entram por upload, e conferido contra Em aberto, Movimentação e Contas a receber.
Nenhuma tela troca de fonte. A primeira missão de código é uma sondagem real que prova, antes de qualquer critério de
paridade, as regras que ainda não foram medidas.*

Referências obrigatórias:
- `docs/investigacoes/2026-11-19-api-monde-v3-evolucao-e-bases-manuais.md` — §3.1 (filtros), §4.2 (regras de
  categoria/sinal/cartão), §4.4–§4.6a (Contas a receber, Operação, Centro de custo), §5, §7, §7a (webhooks), §7b.
- `docs/investigacoes/2026-11-24-demonstrativo-via-api-monde.md` — eixo por data, canceladas, lição "mesma hora".
- Briefing e out-briefing da v6.6.0 (`docs/briefings/`), ADR-0186 e as migrations `0310`/`0311` — o padrão a seguir
  (base paralela no schema `monde`, modo na rota do espelho, conferência, alarme, crons inativos, patch do vigia).

---

## 1. Decisões do Yan (firmes — embutir, não rediscutir)

**Escopo (série, decidida em 03/12).** Espelho de contas (`/bills` + categorias + itens + rateio por centro de custo)
+ aviso por webhook (`bills.changed`) + conferência; **nenhuma tela troca de fonte**; os uploads (card e RPA) seguem
exatamente como estão.

**Conferência: três bases (opção "C", 03/12).**
- O espelho guarda **desde o 1º dia** tudo o que as cinco bases financeiras precisam (lista abaixo), mas a conferência
  desta versão cobre **três**: **Em aberto**, **Movimentação** e **Contas a receber**.
- **Centro de custo** e **Operação** ficam com o dado guardado; a conferência delas vem num patch seguinte **sem
  reler o histórico** — por isso a lista do que se guarda é compromisso, não sugestão.
- Motivo: o que pesa são as regras de cada base (sinal, fatura de cartão, granularidade do rateio, operação via
  vendas), e Centro de custo/Operação ainda têm prova incompleta.

**Webhook condicionado à sondagem (03/12).** O aviso do Monde nunca foi visto funcionando. Se a sondagem mostrar que
ele não serve — não identifica a conta, não traz a hora da alteração, ou não há como provar que veio do Monde — a
versão **segue sem webhook**: a mudança é detectada pelo registro de alterações do Monde (`/logs`) ou, no pior caso,
por releitura comparando; o webhook vira patch depois. **Cadastrar webhook no Monde é escrita → ato do Yan, nunca
do código.**

**Propostas apresentadas em 03/12, aceitas sem objeção ("pode seguir com o briefing"):**
- **Histórico desde 01/2024** — a mesma janela das planilhas e das telas: Movimentação com data de movimentação desde
  02/01/2024; Contas a receber com vencimento desde 01/2024; Em aberto = tudo o que está aberto hoje (qualquer data).
  Histórico mais antigo só interessa ao Demonstrativo (etapa 4), que estende lá.
- **O que se guarda desde o 1º dia:** cabeçalho da conta (tipo, número, situação, datas de emissão/vencimento/
  liquidação, valores, cancelada), **categorias com valor**, **rateio por centro de custo** (centro, %, valor),
  **operação**, pessoa (**só o id**), **itens da fatura de cartão** (`credit_card_items`), **campo personalizado nº 25
  "Conferido"** e as **movimentações** da conta (`/account_movements` — o Centro de custo do upload é por
  movimentação). **Fora:** documento/CPF/CNPJ, e-mail, telefone e observações livres; o `raw` guardado é por **lista
  permitida**, como na v6.6.0.
- **Contas a receber** sobe à mão (última carga em 26/11) → a conferência dela roda **quando entra carga nova**, não
  todo dia. Em aberto e Movimentação chegam pela RPA quase todo dia → conferência **diária**.
- **Meta: zero divergência real**, como em Vendas. Conta alterada no Monde depois da exportação da planilha =
  **"em trânsito"** (registrada, não alarmada); o resto é "real" → alarme pelo vigia.

## 2. Fatos medidos e premissas ABERTAS

**Medido** (estudos de 19/11 e 24/11; leituras do banco em 03/12):
- `/bills`: `date_field=settlement_date` e `issue_date` com `date_from/date_to` filtram (provados); `transaction_kind`
  e `?number=` funcionam. **`updated_since` NÃO existe em `/bills`** (com 2030-01-01 devolveu a lista inteira).
  Parâmetro desconhecido é **ignorado calado** → todo filtro novo precisa de prova discriminante.
- **Só no detalhe `/bills/{id}`:** categorias com valor, pessoa, operação, campo 25, conta, movimentos, rateio
  (`apportionments.per_cost_center`), itens, `credit_card_items`. A lista não traz categoria → **toda base exige o
  detalhe**.
- Paridade medida no estudo: Movimentação (15/10) 950/950 títulos ao centavo, `/account_movements` × `/bills` fecham
  entre si; Em aberto 12.438 de 12.456 iguais (18 de valor diferente — 2 provadas edição posterior à exportação; 186
  só na API = 166 faturas de cartão + 20 criadas depois; 27 só no banco); Contas a receber (set/2026) 1.297/1.297
  (as 213 extras na API são canceladas → regra "cancelada fora"); Centro de custo 5.157/5.157 centros e % iguais
  (81 valores diferem pela granularidade: upload por movimentação × API por total); Operação 10/10 em amostra.
- Volumes: **~1.000 contas liquidadas num dia cheio** (15/10: 982 contas, 992 movimentos); ~12,6 mil contas
  abertas; histórico 2024–2026 de **55 a 90 mil detalhes ≈ 18–20 h de API**.
- Planilhas em 03/12: Movimentação 106.874 linhas (movimentação de 02/01/2024 a 15/12/2026); Em aberto 30.272 linhas
  (vencimentos de 04/2025 a 2031); Contas a receber 37.110 linhas (vencimento 01/2024 a 12/2026). Cargas aplicadas em
  14 dias: Em aberto 8, Movimentação 8, Contas a receber 1 (26/11), Centro de custo 0 (única carga em 09/11),
  Operação 2 (última em 24/11).
- Ritmo: o cliente faz 1 chamada a cada 1,3 s (limite oficial: 10 a cada 3 s por IP; 0,7 s rodou 6,1 mil chamadas
  sem 429). O lock do espelho (`monde_ingest_claim`, TTL 900 s) é **único** e compartilhado com o incremental, a
  reconciliação e as duas rotinas de Vendas (v6.6.0).
- Webhooks: 60 eventos assináveis, incluindo `bills.changed`, `bills.deleted` e `account_movements.changed`; nenhum
  cadastrado; `GET /webhooks` e `GET /webhook_events` respondem 200.
- Não existe rota de entrada de webhook no app. `src/proxy.ts` (`API_AUTH_PROPRIA`) teria de isentar a rota nova —
  senão o Monde leva 401 do proxy.

**ABERTO — a sondagem (M2) prova antes de qualquer critério de "0 reais":**
1. **Hora da alteração, conta a conta (é o contrato da conferência).** Sem `updated_since`, a conferência precisa
   saber, por conta, se ela mudou **depois da exportação** da planilha — foi isso que separou "em trânsito" de "real"
   em Vendas (211 em trânsito, 0 reais). Fontes candidatas: o aviso do webhook e o `/logs` (`kind=edition`,
   `resource_id`; o feed global nunca foi medido). O mecanismo sai da sondagem, não deste briefing.
2. **Regra de sinal.** A API dá valor de categoria sempre positivo; o arquivo nega despesa (`/categories.kind=expense`).
   Amostra de 18; **estorno** (conta de débito com categoria de receita) nunca testado.
3. **Fatura de cartão.** O arquivo expande nas compras; a API tem a fatura com `credit_card_items`. Afeta **Em aberto**
   (166 faturas só na API) e **Movimentação**; resíduo de R$ 7.748,71 sem explicação no estudo.
4. **Exportações no Histórico do Monde.** Medido só para o relatório de vendas. Saber se abrir o detalhe de conta gera
   registro **antes** de fixar o volume diário e o ritmo do histórico.
5. **Webhook real.** Com o webhook cadastrado pelo Yan (§6), ver avisos reais: formato, se identifica a conta e a
   hora, como autenticar (segredo, assinatura) e quais eventos assinar (`bills.*`, `account_movements.changed`?).
   Se o `GET /webhook_events` guardar o corpo enviado, o formato se lê sem rota no ar. Decide se a rota entra (§1).
6. **Nível de comparação.** A linha das planilhas não é o título (Movimentação: 106.874 linhas para ~55 mil títulos;
   Em aberto: 30.272 linhas para ~12,5 mil). A sondagem confirma que o número da conta casa dos dois lados.

**Chamadas da sessão (decididas pelo orquestrador em 03/12, não pelo Yan — conferir ao ler):**
- **Unidade da conferência = o título** (número/id da conta), **valor total ao centavo**, nas três bases — é como o
  estudo mediu. O total por título × categoria é **registrado como informação, sem alarme**, até a M2 provar as regras
  de sinal e de cartão; virar critério de alarme é decisão do Yan depois da prova.
- **Carimbo da exportação** de cada base = `extraido_em` da última carga **aplicada** em `ingestao.carga` (se nulo,
  `concluido_em`), como a `monde_vp_conferir` da v6.6.0. A conferência roda **logo depois da carga aplicada** da base
  (para Em aberto e Movimentação, na prática diária), para estreitar a janela entre exportação e leitura.
- **Rede sem webhook e sem `/logs`** (se a M2 reprovar os dois): reler **a lista inteira de contas abertas** todo dia
  (~253 páginas, ~5,6 min) + as listas por data de liquidação e de emissão dos últimos dias; abrir o detalhe **só** de
  conta nova, que sumiu da lista de abertas, ou com valor/vencimento/situação diferentes. **Nunca** reler o histórico
  inteiro (18–20 h). Conta que some das abertas sem aparecer liquidada → detalhe; 404 = **excluída** (estado próprio
  no espelho). Ponto cego aceito: edição **só** de categoria ou de "Conferido" não muda o total do título — não afeta o
  critério de alarme e fica registrada no out-briefing. Hora da alteração, nesse caso, é o intervalo entre duas
  listagens (lição da v6.6.0: o início da listagem é limite **superior** da edição).

## 3. Missões (proposta — validar em plan mode)

| # | Missão |
|---|---|
| M1 | Este briefing (1º commit, via `/nova-versao`) |
| M2 | **Sondagem real, só GET** (fixture anonimizada, sem nome de pessoa): itens 1–6 do §2 + filtros e volumes da lista; o resultado vira seção do out-briefing e fixa o mecanismo de mudança, a regra de sinal e a de cartão antes da M3 |
| M3 | Migration `0312` (aditiva): espelho de contas (cabeçalho, categorias, rateio, itens de cartão, movimentações, sinal de mudança, conferência) + RPCs só para `service_role` + crons **inativos**; `0313` destrutiva **em `supabase/patches/`** (processos novos nos 2 CHECKs do vigia, como a 0311); ADR-0187; `revisor-db`; baseline e `database.ts` (só as entradas novas) |
| M4 | Cliente (métodos GET novos) + carga: lista por data + detalhe **só de conta nova ou alterada**; histórico desde 01/2024 em rodadas dentro do orçamento, no **mesmo lock**; modo na rota do espelho |
| M5 | Sinal de mudança: rota de webhook **se a M2 aprovar** (isenta no proxy, segredo validado fail-closed, aviso = **sinal** que marca a conta para releitura, nunca dado) e/ou leitura do `/logs` |
| M6 | Conferência: Em aberto e Movimentação diárias, Contas a receber por carga aplicada; "em trânsito" × "real" pela hora da alteração (§2 item 1); alarme pelo vigia; expectativas nascem inativas |
| M7 | Carga inicial real + conferência real (meta 0 reais; resíduo explicado conta a conta) + `revisor` + gates + `/fechamento-versao` |

## 4. Invariantes

- **Nenhuma tela, RPC de leitura ou view existente muda de fonte.** Nada desta versão escreve nas tabelas do upload
  (`raw.lancamentos_movimentacao`, `raw.titulos_em_aberto`, `raw.contas_receber`, `raw.lancamentos_*`, `financeiro.*`).
- **Só `GET` na API do Monde pelo código.** Cadastro de webhook é ato do Yan.
- Chave só no servidor (`MONDE_V3_API_KEY`, `import 'server-only'`).
- Mesmo cliente, ritmo de 1,3 s, **mesmo lock** do espelho; orçamento de tempo por invocação; 429 → parar e
  continuar no próximo tick. O histórico não pode deixar Vendas sem vez na fila.
- Carga atômica: execução que falha não apaga o que já estava.
- Crons e expectativas do vigia nascem **inativos** e ligam depois do deploy, por RPC.
- A destrutiva (`0313`) fica em `supabase/patches/` até a hora de aplicar; o Yan aplica em TTY.
- Todo filtro novo da API com **prova discriminante**.
- Comparação **na mesma janela** das duas fontes (lição de 02/12).
- Sem dado pessoal no `raw` nem em fixture ou relatório commitado.
- Webhook (se entrar): o aviso é **sinal, não dado**; rota fail-closed; a conferência continua sendo a rede.
- Retenção das tabelas de sinal e de conferência **decidida nesta versão** (o volume é 10–50× o de Vendas).

## 5. Fora desta versão (registrar no out-briefing)

- Conferência de **Centro de custo** e de **Operação** (o dado já fica guardado; patch seguinte).
- Trocar as telas para o espelho (etapa 3, v6.6.3), Demonstrativo (v6.6.4), Pessoas (v6.6.5), desligar os uploads
  (v7.0.0).
- Qualquer escrita no Monde (liquidação, conciliação, campo "Conferido") — é a trilha da skill de conciliação.

## 6. Ações do Yan

- **Antes do deploy:** criar a credencial do Monde **só de leitura** (inclusive Vendas por Produto, "de outros",
  comissão/receitas e Webhooks) e trocar a `MONDE_V3_API_KEY` da Vercel por ela; a chave que grava fica só na
  conciliação, fora da Vercel.
- **Durante a M2:** cadastrar um webhook de teste (`bills.changed`) apontando para o **próprio domínio do Janus**
  (a rota ainda não existe: o Monde registra a falha e o corpo é lido pelo `/webhook_events`) — **nunca** para serviço
  de terceiros, porque o aviso carrega dado financeiro.
- **Aplicar a `0313` em TTY** quando a sessão avisar.
- **Ligar crons e expectativas** depois do deploy (a sessão faz por RPC, com o OK do Yan).
- **Contas a receber:** se quiser conferência mais frequente durante as semanas de paralelo, subir a planilha com
  alguma regularidade (ex.: semanal).
- Ciência: o histórico leva 18–20 h de API repartidas em dias; se o detalhe gerar exportação no Histórico do Monde,
  a M2 traz o número antes de ligar.

## 7. Skills a ler

`banco-e-rpc`, `contrato-rpc-front`, `ingestao-planilhas`, `orquestracao`, `email` (alarme).
