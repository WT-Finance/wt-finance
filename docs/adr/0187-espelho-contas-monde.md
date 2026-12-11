# ADR-0187 — Espelho de contas do Monde pela API: base paralela ao upload, cadência A, conferência por carga com portão e classificação "atrasada / em trânsito / real"

**Status:** aceito (v6.6.2) · **Data:** 2026-12-04 ·
**Contexto:** v6.6.2, "Fonte API, etapa 2: espelho de contas do Monde" (segunda da série v6.6.0 → v6.6.4 → v7.0.0, decidida pelo Yan em 03/12/2026; Rota A) ·
**Briefing:** `docs/briefings/briefing-v6-6-2-fonte-api-contas.md` ·
**Migrations:** `0313` (aditiva: 15 tabelas, 3 auxiliares, 20 RPCs `monde_ct_*`, 2 crons inativos; aplicada em 04/12) e `0314` (destrutiva por classificação — alarga os CHECKs do vigia e corrige a descrição da expectativa da conferência de Vendas; nasceu como patch em `supabase/patches/`, **aplicada pelo Yan em TTY em 04/12**), `0315`, `0316`, `0317` e `0318` (aditivas, aplicadas em 11/12 — achados da conferência real; ver o adendo no fim) ·
**Código:** `src/lib/monde/` (cliente, transform, carga, conferência), `src/app/api/monde/ingest/route.ts` (modos `contas` e `contas-conferencia`), `src/app/api/monde/webhook/route.ts`

## O problema

As bases financeiras do Janus (Lançamentos em aberto, Lançamentos por movimentação, Contas a receber) nascem de planilhas exportadas do Monde. A série
"Fonte API" as aposenta uma a uma; a v6.6.0 fez isso para Vendas. Para as contas, a API oficial v3 entrega a informação em dois níveis: uma **lista**
(`/bills`) barata mas pobre (sem categoria, sem pessoa) e um **detalhe** (`/bills/{id}`) completo, uma chamada por conta. Restrições provadas na sondagem de
03–04/12/2026 que mandam no desenho:

1. **Custo no Histórico do Monde.** Cada PÁGINA de lista gera uma linha no Histórico; detalhe, `/categories` e `/logs` não geram.
2. **Não há "alterado desde" nas contas** (nem `updated_since`): só webhook (dormente até o cadastro) e `/logs`.
3. **Upload e API são fotos de instantes diferentes.** Comparar a API de agora com um arquivo exportado antes produz "divergência" que é edição posterior.
4. **Convenções do Monde que o arquivo esconde.** O `amount` das categorias é sempre positivo (o sinal vem da natureza da categoria); a fatura de cartão
   nunca aparece nos arquivos (aparecem as compras); transferência não aparece na Movimentação.
5. **Limite de 1 chamada a cada 1,3 s** sob o mesmo lock do espelho (`monde_ingest_claim`): toda rota trabalha sob orçamento e deixa o resto na fila.

## A decisão

1. **Espelho PARALELO (opção C), sem trocar nenhuma tela.** Tabelas novas no schema `monde` (`conta` e filhos, `movimentacao`, `categoria`, fila, alterações, varreduras,
   conferência), **sem FK** para tabelas do upload (a promoção do upload faz `TRUNCATE … CASCADE`) e sem FK entre si (a integridade dos filhos é a da RPC atômica
   `monde_ct_contas_detalhe_upsert`, que apaga e reinsere tudo da conta numa transação). Nada escreve em `raw.*`, `analytics.*` ou `financeiro.*`. O único contato com o upload é de
   LEITURA, em `monde_ct_conferir`.
2. **Cadência A e custo no Histórico.** O Yan escolheu a cadência "A" em 04/12, entre três (A: 4 ticks/h; B: descoberta 1×/h; C: tudo 1×/dia à noite). Cron `monde-contas` a cada
   15 min (minutos 10/25/40/55), orçamento ≤ 230 s por tick. Em cada tick: descoberta das contas **liquidadas e emitidas do dia**; movimentos do dia **1×/h**; varredura de
   **abertas** 1×/dia e depois de cada carga do Em aberto (retomável, até 60 páginas por tick); releitura de dias da Movimentação quando a conferência pede; **histórico desde 01/2024
   uma vez**, com teto de 20 páginas de lista por tick. Estimativa ~880 linhas/dia no Histórico do Monde mais ~3,3 mil páginas uma única vez (a M7 mede o real). A lista é a parte
   cara; o DETALHE — que não gera linha — carrega o grosso, por uma fila com prioridade (0 = vivo, 1 = histórico; a lista do histórico entra em 1 e não segura os avisos vivos). A
   fila guarda o último **sinal** (`sinal_em`): a leitura do detalhe só tira da fila quem não recebeu aviso depois dela, e quem falhou 5 vezes vai para o fim da sua prioridade.
3. **Conferência por CARGA aplicada, com portão.** `monde-contas-conferencia` roda de hora em hora (minuto 5) mas só age quando existe carga `aplicada` mais nova que a
   última conferência `completa` da base. Duas fases: `monde_ct_conferir` (SÓ LEITURA, STABLE) compara a última carga com o espelho na MESMA janela e devolve os dados do
   portão e as divergentes; o TS classifica; `monde_ct_conferencia_gravar` grava. **Portão verde** (decidido no TS com os dados que a RPC devolve):
   - **nas três bases**, a fila de detalhe vazia nas DUAS prioridades (`fila_prioridade_0 + fila_prioridade_1`), descontados os itens com 5+ falhas (devolvidos à parte em
     `fila_com_falha`, informados, não seguram). Incluir o histórico (prioridade 1) é deliberado: conta aberta conhecida só pela lista do histórico entraria no Em aberto sem as
     categorias (o sinal vem delas) e a Movimentação precisa do detalhe das liquidadas — por isso nenhuma base fica verde durante a carga inicial do histórico;
   - **Em aberto e Contas a receber:** varredura `abertas` COMPLETA iniciada depois de T_upload; Contas a receber exige também as **listas do histórico concluídas**
     (`ct_historico_concluido_em`) — sem elas compararia liquidadas antigas que o espelho ainda não viu;
   - **Movimentação:** todos os dias da janela lidos **ao menos uma vez** (reler a janela inteira — ~1.078 dias — a cada upload custaria mais de mil linhas no Histórico; a recência
     vem da releitura do detalhe das divergentes, item 4), nenhum movimento SOLTO (sem ligação a conta ou fatura) sem detalhe e nenhuma conta liquidada na janela ainda na fila.
     `movimentos_sem_conta`, `movimentos_multi_conta` e `dias_lidos_antes_de_t_upload` são informados (não seguram: a comparação por título já pega o que importa).
   Sem portão a execução é registrada como `parcial` — **não alarma, não conta tentativa e não resolve nada** (contador e limpeza de `contas_divergencia` só andam com portão
   verde) — e o TS PEDE ao carregador o que falta: `ct_pedido_abertas` (varredura iniciada depois de T_upload) ou `ct_pedido_movimentos` (`{de, ate}` = primeiro e último dia sem
   leitura da amostra devolvida pela RPC, nunca os dias já lidos). **`completa` = portão verde E zero não classificadas**; só ela
   resolve o alarme. T_upload = `coalesce(extraido_em, concluido_em)` da última carga aplicada da base. A execução que **não tem o que fazer** (sem carga nova, já conferida,
   portão vermelho) conclui como `ok` no vigia; só colisão de lock sai `pulado` — e, para as conferências, `pulado` não é sinal de vida (0314).
4. **Releitura do detalhe das divergentes ANTES de classificar.** O TS enfileira e relê o detalhe das contas divergentes (as ids vêm em `contas`, de TODAS as contas com o número,
   em qualquer estado) e só então classifica:
   - **atrasada** = o espelho estava atrasado (o detalhe relido explica a diferença): medida e registrada, **sem alarme**;
   - **em trânsito** = há alteração conhecida DEPOIS de T_upload − folga (5 min). A prova de alteração por **lista** é um intervalo `[início da varredura completa anterior, leitura
     da página que mostrou a mudança]` e só existe se essa varredura anterior VIU a conta (hash conhecido); vale com o **limite inferior** ≥ T_upload − folga (senão a alteração pode
     ser anterior à exportação e já estar nos dois lados); webhook e `/logs` são pontuais (início = fim). As provas de uma conta se **mesclam** (maior início, maior fim) — um
     intervalo largo de lista nunca apaga uma prova pontual posterior. Sem lastro de varredura não se registra intervalo: a conta cai em `/logs`;
   - **real** = o resto (sem prova de alteração posterior a T_upload). O que não coube no **orçamento de API** da execução — tetos por execução (releitura 120 contas, busca por
     número 20, `/logs` 60), mas quem manda é o PRAZO: 100 s de API desde o início da invocação, para não segurar o lock até o `monde-vendas-produto` do minuto 7 — e o que a API
     não respondeu (erro, `/logs` ilegível, detalhe relido antes de T_upload) fica **não classificada**, nunca real direto, e é reclassificado na próxima; **na 3ª execução sem prova
     vira real** (`contas_divergencia.execucoes_sem_prova`, por carga e chave), para a dúvida não segurar um alarme para sempre. O e-mail separa esses "sem prova" dos reais
     provados por `/logs`. `/logs` só conta como alteração os tipos `insertion`, `edition`, `deletion` e `custom` (consulta pela API e e-mail não mudam a conta; tipo desconhecido
     não conta — melhor um real a investigar do que esconder uma divergência); conta com mais de 3 páginas de log fica sem prova.
   Reais > 0 viram alarme de ESTADO `contas_api_divergencia` (chave por base), pelo canal do vigia. Como a gravação `completa` tira a carga da conferência (`ja_conferida`), uma
   ação de alarme que falha (abrir ou resolver) fica **pendente** em `ct_alarme_pendente:<base>` e é reaplicada no começo da execução seguinte — senão a divergência real ficaria
   sem alarme até o próximo upload. A gravação do pendente é tentada até 3 vezes (recuo de 1 s e 2 s). **Resíduo aceito:** uma queda do banco mais longa que isso, no mesmo
   instante em que a ação de alarme falhou, perde a decisão — a execução sai `erro` com o motivo ("decisão pendente NÃO pôde ser gravada"), visível no vigia e no log.
5. **Regras de valor.** *Sinal:* receita +, despesa −, **por categoria** (`monde.categoria.natureza`): Σ(revenue ? +amount : −amount) bate o arquivo (284/284 na sondagem); conta sem
   categoria usa `+valor_final` (credit) / `−valor_final` (debit); categoria cuja natureza não foi carregada dá valor NULL (diverge — fail-closed). *Cartão:* a fatura
   (`kind = credit_card_invoice`) nunca aparece nos arquivos, então fica fora do Em aberto; **na Movimentação**, a fatura paga no dia D com UM movimento se expande nas suas compras
   (`credit_card_items[].bill.id` → número da compra, data do movimento, valor do item); fatura com mais de um movimento fica como (número da fatura, data, valor) e cai como divergência
   (resíduo declarado — **superado pela `0318`**: liquidada na janela, expande nas compras na data de LIQUIDAÇÃO; ver o adendo); movimento cujo id é `credit_card_items[].movement.id` de alguma fatura é movimento em conta de cartão e sai da Movimentação; transferência
   (contrapartida) sai da Movimentação. Compra de cartão aberta é conta própria (`kind = normal`) e entra no Em aberto. *Contas a receber:* título a título, `valor_final` × `valor_final`
   (natureza credit, não cancelada, não excluída) na janela de vencimento do arquivo; liquidação e "Conferido" (campo 25) só informativos.
6. **Webhook dormente até o cadastro.** A rota `POST /api/monde/webhook` é construída pela documentação oficial (assinatura `sha256=` HMAC de `"<ts>.<corpo cru>"` em tempo constante, tolerância
   de timestamp larga e configurável, dedup por `X-Monde-Delivery`, repetida responde 2xx, 503 sem segredo — fail-closed) e grava só SINAL (`monde_ct_webhook_registrar`: fila + alteração
   pontual); **o corpo nunca é usado como dado nem guardado**. Sem o cadastro do Yan a carga funciona inteira (lista + `/logs` + varreduras); o webhook só melhora a prova de "em trânsito".
7. **Mapa de minutos do lock compartilhado** (um minuto para cada processo; todos sob `monde_ingest_claim`): incremental do espelho 0/15/30/45 (até ~231 s) · vendas-produto 7/22/37/52 ·
   **contas 10/25/40/55** (orçamento ≤ 230 s, termina antes do próximo incremental) · **contas-conferência :05** · vendas-conferência 16:20 UTC (0312) · reconciliação 06:05/06:20/06:35 UTC.
   O `timeout_milliseconds` dos dois crons novos é 320000 (> maxDuration 300 s da rota — lição da 0236). Crons nascem INATIVOS e são ligados pós-deploy por `monde_ct_cron_definir(true)`.
   As duas CONFERÊNCIAS (contas e Vendas) **esperam o lock** até 60 s (nova tentativa a cada 5 s) em vez de pular na 1ª tentativa — a de Vendas saiu `pulado` no 1º dia por colidir
   no mesmo segundo com o incremental. A espera consome o orçamento da invocação, não o estende.
8. **Retenções.** Entregas de webhook: 30 dias. `contas_conferencia`: 180 dias. `contas_divergencia`: 30 dias depois de uma conferência `completa` da carga, ou 90 dias parada (carga substituída sem nunca ficar completa). Poda por `monde_ct_podar()`
   (RPC; o `DELETE` é runtime). Sem retenção ainda: `conta_alteracao` (uma linha por conta), `conta_fila` (esvazia sozinha) e as tabelas de espelho (são o dado).
9. **Privacidade na origem e na saída.** `monde.conta.raw` é montado por allowlist no TS e o banco recusa as chaves `document`, `observations`, `billet`, `check`, `card`, `attachments`.
   `descricao` (texto livre) e o nome da pessoa nunca são devolvidos por `monde_ct_conferir`/`monde_ct_status` nem gravados em `amostra`/`contas_divergencia`: só número, data, valores, ids e classe.
   As RPCs recusam payload citando posição e chave, nunca o conteúdo.
10. **O que fica para o patch de Centro de custo / Operação.** O espelho já guarda o rateio por empresa e por centro de custo e a operação da conta, mas **nenhuma tela lê o espelho nesta
    versão**. Trocar a fonte das telas (e a base `lancamentos-centro-custo` / `lancamentos-operacao`, que a conferência não cobre) é versão própria, depois de ~4 semanas de paridade
    comprovada, como na v6.6.0.

## Alternativas descartadas

- **Trocar a fonte das telas já nesta versão.** O briefing fixa a ordem (paridade comprovada antes); a conferência existe para provar isso.
- **Fundir o espelho na base do upload (ou FK para o fato).** Acoplaria a `TRUNCATE … CASCADE` do upload e tornaria a conferência circular.
- **Ler o detalhe de toda conta a cada tick.** Sem "alterado desde" não há como saber o que mudou; o desenho é descoberta barata (listas por data e varredura de abertas) + fila priorizada + webhook/`/logs` como prova.
- **Reconstruir "aberta em T_upload" por `settlement_date`.** A data de liquidação é por dia; a hora da alteração é que classifica a divergência (item 4), contra o estado ATUAL do espelho.
- **Conferir sem portão.** Compararia o espelho incompleto (varredura em curso, dias não lidos) com a foto do upload e geraria "divergência" de atraso do próprio espelho — alarme falso.
- **`CHECK` fechado para o tipo de varredura.** Ampliar CHECK é destrutivo; o tipo é validado dentro de `monde_ct_varredura_abrir` (ampliar o array da função é aditivo).
- **Classificar dentro do banco (fase 1 + 2 numa RPC).** A classificação precisa de `/logs` (chamada de API) e a fase 1 precisa ser só leitura (STABLE) para ser eficiente e testável.

## Consequências

- Passa a existir um segundo conjunto de bases financeiras (custo de armazenamento e de API; a cadência A foi aceita pelo Yan, e cada página de lista é uma linha no Histórico).
- A conferência só é "completa" quando o espelho alcançou a carga; até a carga inicial histórica terminar, as execuções saem `parcial` (sem alarme).
- ~~Fatura de cartão com mais de um movimento é divergência declarada (resíduo), não erro.~~ A conferência real mostrou que o
  "resíduo declarado" só existia no texto: o retorno de `monde_ct_conferir` não o marcava e a classificação o trataria como
  real (alarme permanente). A `0318` o elimina na fonte (adendo, item 3).
- `monde_ct_conferir` compara por **número** (`btrim`) e, na Movimentação, por **(número, data)**; contas com o mesmo número (parcelas têm sufixo `-N`) somam. Movimento ligado a mais de uma conta
  (lote) repete o valor do movimento em cada uma — não foi observado na sondagem; o portão devolve `movimentos_multi_conta` para medir; se aparecer, é divergência explicável e a regra vira patch.
- Os dias de Movimentação futuros que o arquivo traz (a janela chega a 15/12/2026) só entram na conferência quando lidos; o portão devolve a contagem e uma amostra dos dias sem leitura.
- Sem a `0314` (destrutiva, humano em TTY) o vigia não registra execução nem expectativa dos dois processos — carga e conferência rodam igual; o alarme de divergência não depende dela.
- O baseline de schema precisa ser regenerado depois de aplicar a `0313` e a `0314` (`cron.job` e CHECKs fazem parte dele).

## Adendo (11/12/2026) — o que a conferência real ensinou

A primeira conferência com o portão verde nas três bases (11/12 01:54 UTC) achou duas causas no código, corrigidas na
própria versão:

1. **Referenciado e ausente (`0315`).** O espelho só buscava o que vinha de LISTA (descoberta, varredura, histórico,
   movimentos do dia). O que era apenas REFERENCIADO por outro registro do espelho ficava de fora: compras citadas por item
   de fatura de cartão de 2024 mas liquidadas antes de 01/2024 (janela do histórico), conta criada depois com data
   retroativa (citada por um movimento) e movimento citado por conta cujo dia foi listado antes de o pagamento ser
   lançado — 101 contas e 749 movimentos. Passo novo `referências` no tick, antes da fila: `monde_ct_referencias_pendentes`
   sincroniza uma memória (`monde.conta_referencia_ausente`) e escolhe; contas vão para a fila (prioridade 1),
   movimentos têm o detalhe lido (não gera linha no Histórico); `monde_ct_referencias_tentadas` marca só o que foi de
   fato consultado. Retentativa: 1 h entre tentativas, e depois da 3ª, 7 dias — um 404 persistente não gira a cada tick.
   O passo nunca consome a reserva da fila (`RESERVA_PARA_FILA_MS`); `conta_cartao_item.movimento_id` fica de fora
   (movimento em conta de cartão sai da Movimentação). **Janela (`0317`):** só se segue a referência citada por registro
   DENTRO da janela do histórico — fatura ou conta aberta ou liquidada desde 2024-01-01, movimento datado desde
   2024-01-01 (= `HISTORICO_INICIO_MES`, com teste de paridade). Sem isso, a drenagem logo depois da `0315` desceu em
   fecho transitivo pelo cartão antigo (movimento de 12/2023 → fatura de 2023 → compras de 2022–2023 → movimentos →
   outras faturas): a memória cresceu de 101/749 para ~950/~740 em 12 ticks e trouxe ~560 contas e ~340 movimentos de
   antes de 2024, que ficam no espelho (dado real, fora das janelas dos arquivos) sem puxar mais nada. O critério é a data
   de quem CITA, não a de quem é citado: a compra antiga citada por fatura de 2024 continua sendo buscada.
2. **Título sem linha no arquivo (`0316`).** O arquivo do Em aberto sai em linhas título × categoria: título sem
   categoria não gera linha. A regra 5 ("conta sem categoria usa ±valor_final") continua valendo, **exceto** para o título
   aberto que é ao mesmo tempo sem categoria e de valor 0,00 — que sai do lado API (1 caso; virava divergência "real"
   permanente). Conta sem categoria com valor (ou valor nulo) continua comparada: não há prova de que o arquivo a omita.
3. **Fatura de cartão como o arquivo a mostra (`0318`).** O "resíduo declarado" da regra 5 eram 407 das 523 divergências
   da Movimentação, e só existia no texto: `monde_ct_conferir` não o marcava, então a classificação o trataria como REAL
   (conta existe, sem alteração depois do corte) e o alarme da Movimentação abriria no 1º dia sem nunca resolver. Medido
   só leitura: o arquivo mostra a fatura paga com mais de um movimento como as **compras na data de LIQUIDAÇÃO** da
   fatura — 379 de 380 linhas ao centavo nas 22 faturas da janela. A `0318` (só o ramo da Movimentação) passa a expandir
   assim a fatura multi-movimento liquidada na janela (uma vez por fatura); a aberta segue como número da fatura (sem
   prova de como o arquivo a mostra); para a fatura de UM movimento a data do movimento é sempre a da liquidação (873 de
   873), então a regra antiga equivale — se um dia divergirem, unificar em `COALESCE(liquidacao, data do movimento)`.
   Duas regras vizinhas, também medidas: **item de fatura que aponta para OUTRA fatura** (saldo transportado de uma fatura
   para a seguinte) sai das expansões — o arquivo nunca traz número de fatura (0 de 895 faturas da janela; 4 itens desse
   tipo, todos "só API"); se o upload passar a trazer número de fatura, rever; e **lado ausente contra soma 0,00 não é
   divergência** (o arquivo às vezes traz a linha zerada, às vezes não; soma NULL do lado presente não conta como zero).
   Limite declarado: a comparação é por soma LÍQUIDA de (número, dia) — um lançamento e o estorno dele no mesmo dia,
   ambos faltando de um lado, não aparecem. Efeito: Movimentação **523 → 106** divergências, nenhuma nova; Em aberto e
   Contas a receber idênticos (ensaio revertido e REST).

**Resíduos que a conferência confirmou:** (a) ~~fatura de cartão com mais de um movimento (regra 5) — 407 linhas~~ —
eliminado pela `0318` (item 3); (b) título do upload
excluído no Monde depois da exportação: o número não existe mais na API e o log de exclusão não traz o número, então não há
prova de hora — sai "real" até o próximo upload, que já não o traz; (c) **conta criada com data retroativa além da folga
da descoberta** só entra no espelho pela busca por número da conferência (ou pelo webhook, quando cadastrado) — por um
ciclo, a divergência pode sair "atrasada" ou "real" (6 casos em 11/12) — **decisão do Yan (11/12): fecha com o webhook**, sem
releitura diária extra; (d) **permanentes e explicados** (out-briefing §9, item 10): 9 diferenças de centavos em parcelas de cartão (Σ R$ 0,13 — o arquivo arredonda
cada linha de categoria; o cartão cobra o valor exato), 1 conta de um movimento cujo arquivo usa a data de liquidação e não a
do movimento (1 em 141) e 1 compra paga por fatura que foi paga dentro de outra fatura (2024). **Decisão do Yan (11/12):
deixar como está, ciente** — eles abrem o alarme da Movimentação na 1ª conferência completa e ele fica aberto; como o e-mail
só sai quando o incidente abre, divergência real nova na Movimentação passa a aparecer só no registro da conferência e no
painel. Não se adotou tolerância de centavos nem lista de resíduos aceitos. **Também decidido (11/12):** a regra "não
classificada vira real na 3ª execução sem prova" vale inclusive quando a causa é falha de API.
