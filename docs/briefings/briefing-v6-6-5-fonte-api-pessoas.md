# JANUS · Briefing v6.6.5 — Fonte API, etapa 5: Pessoas pela API — **APROVADA**

> **Status: APROVADA em 21/12/2026.** O Yan respondeu D1–D11 por seleção. O §4-bis **vale sobre o §4**; o §4 fica como
> registro da proposta escrita pelo agente em 18/12.
> - **Divergem da recomendação:** D6 (homônimo só atrás da chave), D7 (Cadastro por id **nesta versão**, com tela),
>   D8 (mais os webhooks de reembolsos), D10 (sem causa não aceita; as 5 linhas de 2024–25 serão apagadas, pelo Yan em
>   TTY) e D11 (não mexer no upload).
> - **As 3 leituras do agente foram confirmadas pelo Yan em 21/12:** a classe "vínculo manual" (D5), os campos da
>   escolha da pessoa e o nome nos documentos (D7).

**PATCH** da série "Fonte API" (v6.6.0 Vendas → v6.6.2 espelho de contas → v6.6.3 bases financeiras → v6.6.4
Demonstrativo → **v6.6.5 Pessoas** → v7.0.0 desliga uploads).
- **Base:** `main` (v6.6.4 mergeada em 18/12, PR #328; pós-merge #329).
- **Branch:** `feat/v6-6-5-fonte-api-pessoas`.
- **Migrations:** a partir de `0331` (banco na 0330, conferido em 18/12).
- **ADR:** `0190` (conferido em 18/12).
- **Rota A.**

*Quinta etapa da série, antes da v7.0.0 desligar os uploads. A base de Pessoas passa a poder vir da API do Monde, em vez
do upload manual. Ela é o cadastro com CPF/CNPJ, endereço e e-mail que o Faturamento Corporativo usa para emitir boleto,
NF e cliente no Asaas. Como nas outras etapas: primeiro em sombra, conferida contra o upload; depois troca de fonte por
chave reversível. Diferente das outras etapas, uma tela muda já nesta versão: o Cadastro de Clientes ganha o vínculo
com a pessoa do Monde (D7). Inclui as duas regras do Demonstrativo achadas no pós-merge da v6.6.4 (decisão de 18/12).*

Referências obrigatórias:
- `docs/investigacoes/2026-11-19-api-monde-v3-evolucao-e-bases-manuais.md`:
  - §4.6: `/people` tem campo para as 17 colunas, e a tabela de custo da leitura completa;
  - §7 (rodada de 23/11): o catálogo de webhooks, com `people.changed` e `people.deleted` assináveis (reconferido
    em 18/12 por `GET /webhook_events`).
- `docs/investigacoes/2026-08-04-scope-b-item-level-e-pessoas.md` §6: preenchimento por coluna, homônimos e a
  recomendação de ligar por id.
- Migration `0160_base_pessoas.sql` (base e RPCs de hoje) e `0161` (gate do faturamento).
- v6.6.4: out-briefing, ADR-0189 e spec `docs/specs/v6-6-4-m4-m6-desenho.md`. Valem para as regras do Demonstrativo e o
  molde da passada com cursor.
- ADR-0187: webhook `bills.*`, rota `/api/monde/webhook` e trava compartilhada da API.
- ADR-0188: sombra, chave `monde.sb_fonte`, conferência diária, alarme `sombra_api`.
- Sondas desta proposta (fora do repo, SÓ LEITURA e só `GET`, sem dado pessoal em saída guardada):
  - `~/projects/relatorios-janus/sonda-v6-6-5/` (`s1`, `s2`);
  - `~/projects/relatorios-janus/sonda-v6-6-4/` (`p4`–`p13`, `r1`–`r12`), para as regras do Demonstrativo e o
    incidente de 17→18/12.

---

## 1. Já decidido pelo Yan (embutir, não rediscutir)

- **Roteiro (03/12):** etapa 5 = Pessoas.
- **As duas regras do Demonstrativo entram nesta versão, sem patch próprio (18/12).** Foram achadas e reinvestigadas no
  pós-merge da v6.6.4:
  1. **Desconto de produto operação** (`produto_catalogo.kind = 'operation'`) **fica fora da linha Desconto.**
     - Por quê: o valor total da operação já vem líquido do desconto e entra em "Operação própria". A sombra já faz o
       mesmo com a Taxa de Serviço.
     - Prova: a linha Desconto passa de **28/35 para 35/35** meses iguais ao upload. "Operação própria" já bate em
       34/35 (nov/26 era trânsito), e nenhuma outra linha muda.
     - Na função: uma linha do `VALUES` do CTE `ven` em `monde_sb_regenerar_demonstrativo` (0329:145), no molde da
       Taxa de Serviço (0329:143). A conferência do bloco da venda (0329:369–373) não depende desse cálculo (conferido
       em 21/12); só a D9 mexe nela.
  2. **Carta de Crédito × "pagamento de venda"**: linha nova em `monde.dem_regra_exclusao`
     (`'Reembolso / Carta de Crédito'`, `'sale_payment'`).
     - Por quê: são recebimentos de cliente pagos em parte com carta de crédito, isto é, o uso de um crédito cuja
       dedução já foi lançada na emissão. A mesma regra já vale para a categoria irmã "Carta de Crédito".
     - Prova: a linha passa de 16/18 para 18/18; só 2 contas em quase três anos (abr/24 R$ 3,18; mar/26 R$ 857).
       "Pagamento de venda" continua contando nas outras categorias.
- **Protocolo da série:** Fase A em sombra, sem tela mudar (exceção desta versão: a aba Cadastro, D7 no §4-bis). Ligar a chave é **ato do Yan, fora de versão**, depois do
  critério (o desta base é a D5).
- **Invariantes da série:**
  - só `GET` na API, e a chave nunca vai ao cliente;
  - cadastrar webhook é ato do Yan;
  - destrutiva só pelo Yan em TTY;
  - ensaio que escreve muito em produção vai **por base, curto, à noite, um de cada vez** (11/12);
  - nada de nome, CPF ou e-mail em medição commitada.

## 2. Evidência medida (SÓ LEITURA, 18/12)

### 2.1 Pessoas hoje (upload)
- **Tabela e RPCs:** `raw.pessoas` (0160) guarda as 17 colunas do arquivo como texto, **sem id do Monde e sem chave
  primária**. Hoje tem **66.330 linhas e 64.632 nomes**, com a última carga em **01/12/2026 às 11:15**.
  - Preenchimento: CPF 55%, CNPJ 4%, CEP 38%.
  - Parse no navegador (worker) → staging → `promover_carga_pessoas`, que faz `TRUNCATE` + `INSERT` **sem trava**.
- **Fora do contrato de ingestão:** Pessoas não está em `ingestao.carga`, nem em expectativa/alarme, nem na chave de
  fonte. Não há robô: o upload é manual e esporádico.
- **Validação fraca:** `validar_carga_pessoas` só confere "tem linha". Um arquivo com 10 pessoas apaga as 66 mil sem
  aviso.

### 2.2 Um único consumidor: o Faturamento Corporativo
- `buscar_pessoas(p_nomes)` (0160:169; gate `admin/uploads` ou `financeiro/faturamento-corp`, 0161) cruza **pelo nome**
  e devolve as 17 colunas. Quem usa:
  - o cruzamento da tela de revisão;
  - a emissão de boleto (CPF/CNPJ, e-mail e endereço);
  - a emissão de NF (CPF/CNPJ, endereço e CEP obrigatórios; falha fechada se a RPC erra);
  - o cliente no Asaas;
  - a classificação "pronta para NF".
- **Cadastro de Clientes** (`app.cliente_corporativo.empresa`, a chave de ligação por nome com Pessoas, 0164:33):
  251 clientes. **199 acham pessoa pelo nome**, 52 não, e **2 caem em homônimo**.
  - Homônimo hoje = "o primeiro que aparece", sem ordem garantida.
  - A base toda tem 1.698 linhas a mais que nomes distintos.
- **Quem é consultado de fato:** os nomes vêm da coluna Pessoa da planilha de faturamento importada, não do Cadastro.
  Nos boletos já emitidos em produção (`app.fatura_emissao`, jul–dez/26): **67 nomes, todos com par em Pessoas, 1 em
  homônimo**. Essa é a população que importa para o critério (D5) e para a regra de homônimo (D6).

### 2.3 A API `/people`
- **Lista:** até **50 por página**, em **ordem alfabética** (o cursor carrega o nome).
- **Sem data de alteração:** o item só traz `created_at`, e o filtro `updated_since` **é ignorado** (devolve a mesma
  página).
  - Não há leitura incremental: só leitura completa ou o webhook `people.changed`.
  - Leitura completa: **~1.330 páginas, ~30 min de trava da API** a 1,3 s por chamada.
- **Webhook:** `people.changed` ("registro criado ou alterado") e `people.deleted` existem e são assináveis com a
  chave atual, como os `bills.*` da v6.6.2. O catálogo também tem `refunds.changed`/`refunds.deleted` (ver D8).
- **Cursor:** o cursor da paginação é o nome da pessoa codificado em base64, então nunca pode ir para log.
- **Cidade:** vem só como id (`address.city.id`). Cidade, UF e país exigem `/cities/{id}`, que dá para guardar em cache.
- **Dado sensível que a lista e o detalhe trazem e o upload não tem:** passaporte, nascimento, gênero, nome da mãe; e,
  só no detalhe, **cartões de crédito**, anexos, foto, contatos, vendedor e etiquetas.
- **Paridade de conteúdo com o upload: nunca medida.**

**Mapeamento proposto (a provar na M2):**

| Coluna do arquivo | Campo da API |
|---|---|
| Nome | `name` |
| Razão Social | `legal_name` |
| CPF / CNPJ | `cpf_cnpj`, separado por `person_kind` (`individual` → CPF; `company` → CNPJ) |
| E-mail | `email` |
| Telefone | `phone_number` |
| Celular | `mobile_number` |
| Endereço | `address.street` |
| Número | `address.street_number` |
| Complemento | `address.additional_info` |
| Bairro | `address.neighborhood` |
| CEP | `address.postal_code` |
| Cidade / UF / País | `/cities/{address.city.id}` |
| Inscrição Estadual | `rg_ie`, **só para empresa** (em pessoa física é o RG) |
| Inscrição Municipal | `city_inscription` |

### 2.4 Demonstrativo (pós-merge da v6.6.4)
- **Conferência de 18/12:** 5 diferenças reais.
  - **Duas têm causa com regra** (§1): Desconto de jul/26 −21.846,44 e Carta de Crédito de mar/26 −857. Desconto de
    mai/26 e jun/26 aparecem como trânsito, mas são a mesma regra.
  - **Três seguem sem causa pelos dados:**
    - Acréscimos Cobrados set/26 +1.112,23 (faturas 221867 e 223625) e abr/26 +26,32 (fatura 207897). São de natureza
      débito, mas débito de fatura de cliente conta em 15 outros meses;
    - Prejuízos set/26 +2,00, que nenhuma conta da API tem;
    - Apuração de Baixas C mar/26 +0,01 (conta 201300).
  - O alarme `divergencia:demonstrativo` está aberto desde 18/12 às 13:05 e fica até esta versão entrar.
- **O "em trânsito" do bloco da venda mascarou uma diferença estável:** o Desconto de jul/mai passou um dia como
  trânsito porque havia item do mês relido depois do corte, mesmo sem mudança de valor.
- **Escrita da passada de reembolsos:** cada item visto recebe `UPDATE` de `passada`/`lido_em`, mudando ou não
  (`monde_dem_reembolso_gravar`, 0327:483–495). Medido: 47.793 updates em 10.307 linhas, ~200 mil por dia.

### 2.5 Banco
- **Incidente de 17/12 22:00 a 18/12 10:00 UTC:** o `pg_cron` deu "job startup timeout" na maioria dos jobs (05h UTC:
  0 de 19). A reconciliação de 18/12 não rodou e faltaram regenerações da sombra.
  - O código da v6.6.4 está descartado: o incidente começou e terminou antes do deploy, e as horas seguintes foram
    limpas.
  - A causa não foi determinada. A assinatura é a do I/O esgotado de 11/12.
- **Consequência para esta versão:** disciplina de escrita desde o desenho. Um espelho de 66 mil linhas não pode
  reescrever a base a cada passada.

## 3. Proposta de escopo — duas fases (molde da série)

**Fase A — sombra (nenhuma tela muda, exceto a aba Cadastro pela D7 do §4-bis).**
1. **Regras do Demonstrativo (decididas)**, mais o que as D8–D10 aprovarem. Independente do resto: pode ser a primeira
   entrega.
2. **Espelho de Pessoas** no schema `monde`:
   - **Campos:** só os da D2, mais id do Monde, tipo (PF/PJ), data de criação e um hash do conteúdo. **Sem guardar o
    payload cru**, ao contrário do costume da série (o cru traria tudo o que a D2 exclui).
   - **Leitura completa:** dividida em fatias com cursor (molde da passada de reembolsos), **gravando só o que mudou**.
   - **Remoção:** pessoa que falta em duas passadas seguidas, com guarda "encolheu" (< 90%: não apaga). A marcação de
     "vista" não pode reescrever a linha.
   - **Cidades:** em cache.
3. **Webhooks `people.changed` e `people.deleted`** na rota que já existe (`/api/monde/webhook`). Eles só marcam a
   pessoa como pendente, e o tick relê o detalhe (1 chamada por pessoa). Cadastrar no Monde é ato do Yan (D4).
4. **Sombra no formato de `raw.pessoas`**, conferência contra o upload (D5) e alarme de estado `sombra_api`
   (`divergencia:pessoas` / `parada:pessoas`).
5. **Chave `pessoas` (desligada)** sob `buscar_pessoas`, por uma visão de fonte, **sem mudar o contrato da RPC** (os 17
   campos que o faturamento e o Zod esperam).

**Exceção a "nenhuma tela muda":** se a D6 aplicar a regra de homônimo também ao upload, o faturamento passa a escolher
o cadastro de um homônimo de outro jeito já nesta versão, com a chave desligada. A D11 (guarda do upload) também muda o
comportamento de hoje. *(Proposta de 18/12. Com as respostas de 21/12, a única exceção é a tela do Cadastro de
Clientes, D7 no §4-bis.)*

**Fase B — troca de fonte, por chave reversível** (ato do Yan, fora de versão, quando o critério da D5 bater). Com a chave
em `api`, o faturamento passa a ler o cadastro do Monde de até um dia atrás, em vez do último upload. Voltar é a mesma
chave.

## 4. Decisões de produto — proposta (recomendação entre parênteses)

- **D1 — Escopo desta versão.** (Recomendo: **Fase A inteira + chave desligada + regras do Demonstrativo**, como nas
  etapas 3 e 4.)
- **D2 — Quais campos espelhar (dado pessoal).**
  - A API traz muito mais que o upload: passaporte, nascimento, nome da mãe e, no detalhe, cartões de crédito.
  - (Recomendo: **só o que alimenta as 17 colunas de hoje**, mais id, tipo e data de criação. **Nunca** passaporte,
    nascimento, gênero, nome da mãe, cartões, anexos, foto ou contatos. Para PF, o `rg_ie` não é gravado. **O payload
    cru não é guardado**, nem no espelho nem em log: a série costuma guardar o cru como oráculo, mas aqui ele traria
    tudo o que esta decisão exclui.)
- **D3 — Frequência da leitura completa.**
  - Cada passada custa ~30 min de trava da API, dividida em fatias.
  - O tick de contas está no teto até a fila drenar (~22/12) e o de Vendas por produto já usa ~110 s.
  - (Recomendo: **1 passada completa por dia**, em fatias de até ~100 s nos ticks com folga. O que muda no dia chega pelo
    webhook (D4). O número real de páginas e o encaixe voltam ao Yan antes da carga, como checkpoint, se não couber.)
- **D4 — Webhooks `people.changed` e `people.deleted`.** São o único sinal de que uma pessoa mudou; confirmados
  assináveis em 18/12. (Recomendo: **ligar**, no molde do `bills.*` da v6.6.2: o webhook só marca pendência e nunca
  grava o corpo. O cadastro no Monde é ato do Yan, depois do deploy. Sem ele, a D3 sozinha deixa o cadastro até um
  dia atrasado.)
- **D5 — Gabarito e critério para ligar a chave.**
  - **Por que o protocolo da série não serve aqui:**
    - o upload de Pessoas é esporádico (o último foi em 01/12);
    - a API não diz quando a pessoa mudou;
    - então uma diferença pode ser só uma alteração feita depois do upload.
  - **Gabarito:** o Yan sobe um export **completo** de Pessoas no dia em que a 1ª passada completa terminar.
  - **Critério:**
    - por 2 semanas, **os nomes que o faturamento consulta** têm os campos fiscais iguais ao upload ao caractere,
      depois de normalizar espaço e máscara. A população são os nomes já faturados em produção (hoje 67, todos com
      par) mais os clientes do Cadastro com par (hoje 199 de 251);
    - campos fiscais: CPF/CNPJ, endereço, número, complemento, bairro, CEP, cidade, UF e e-mail;
    - diferença explicada por alteração vista depois do upload (webhook ou passada) é trânsito;
    - para as outras ~66 mil pessoas, só estatística por campo, que não trava a chave.
  - (Recomendo **este critério**.)
- **D6 — Homônimos.**
  - Hoje o faturamento pega "o primeiro que aparece", sem ordem garantida. Com a API a ordem muda, e um cliente pode
    trocar de cadastro sem aviso.
  - (Recomendo: **regra fixa e igual nas duas fontes**: preferir o cadastro com CPF/CNPJ e endereço completos; no empate,
    o criado mais recentemente.)
  - **Vale também para o upload de hoje?** Se sim, o boleto e a NF de um cliente homônimo podem sair com outro CPF/CNPJ
    já nesta versão, com a chave desligada. É uma mudança em produção, não só sombra. Hoje são 1 nome faturado e 2
    clientes do Cadastro; vão listados ao Yan antes de valer. A alternativa é aplicar a regra só atrás da chave.
- **D7 — Ligar o Cadastro por id do Monde (a dívida da ligação por nome).**
  - O espelho terá o id de cada pessoa, e os 52 clientes sem par pelo nome talvez achem par por id.
  - (Recomendo: **fora desta versão**. Só guardar o id no espelho; ligar o Cadastro por id é decisão de produto à parte.)
- **D8 — Escrita da passada de reembolsos (Demonstrativo).** Hoje são ~200 mil atualizações por dia sem mudança.
  (Recomendo: **incluir**: gravar só o item que mudou e marcar a passada sem reescrever a linha.)
  - **Opção a mais:** existem os webhooks `refunds.changed`/`refunds.deleted`. Com eles, a passada completa poderia cair
    para 1 por dia, o que poupa também ~45 min/dia de trava da API. Isso muda a D7 da v6.6.4 (passada de hora em hora)
    e o cadastro do webhook é ato do Yan. (Recomendo: **deixar para depois**: só a gravação desta versão.)
- **D9 — "Em trânsito" que mascara diferença estável (Demonstrativo).** (Recomendo: **incluir**: item da venda relido
  **sem mudança de valor** deixa de marcar o mês como trânsito, no molde do `mudou_em` dos reembolsos.)
- **D10 — Lista nominal do Demonstrativo: os 3 resíduos de 2026 sem causa e as 5 linhas que ficam sem par.**
  - **Os 3 resíduos:** Acréscimos Cobrados set/abr, Prejuízos set +2,00 e Apuração mar +0,01. (Recomendo: o Yan ou a
    controladoria abre as 3 faturas dos Acréscimos no Monde até a M2. O que não tiver causa entra na **lista nominal
    por decisão**.) É exceção à regra da D3 da v6.6.4, que pede causa para 2026.
  - **Como registrar:** a tabela só aceita duas origens (`d3_2024_2025` e `causa`; CHECK da 0327:895). Uma terceira
    origem (`decisao`) exige ampliar o CHECK, o que é destrutivo e fica com o Yan em TTY. (Recomendo: **origem `causa`
    com o motivo escrito "sem causa nos dados; aceita por decisão do Yan (D10)"**, aditiva, na mesma migration das
    regras. A conferência trata as duas origens igual; o motivo guarda a distinção.)
  - **As 5 linhas de 2024–25** que as regras novas deixam sem diferença para casar (0330). (Recomendo: **deixar como
    estão**: apagar é destrutivo e uma linha sem par não faz nada.)
- **D11 — Guarda no upload de Pessoas.** O upload segue vivo até a v7.0.0 e hoje aceita um arquivo que apagaria a base.
  (Recomendo: **recusar a promoção se o arquivo tiver menos de 90% das linhas atuais**, como a guarda "encolheu" das
  outras bases, e tomar uma trava na promoção.)

## 4-bis. Decisões do Yan (21/12, por seleção) — valem sobre o §4

- **D1 — Fase A inteira, chave desligada e as regras do Demonstrativo.** Como recomendado.
- **D2 — Só as 17 colunas de hoje**, mais id do Monde, tipo e data de criação. Nunca passaporte, nascimento, gênero,
  nome da mãe, cartões, anexos, foto ou contatos; `rg_ie` só de empresa; sem payload cru.
  - Obriga: lista fechada de colunas no espelho, com sonda estática (molde de `lista-fechada-centro-custo.test.ts`).
    A carga descarta o resto antes de gravar.
- **D3 — Uma passada completa por dia, em fatias.** Obriga: checkpoint ao Yan se a M2 mostrar que não cabe no mapa de
  minutos.
- **D4 — Ligar `people.changed` e `people.deleted`.** Obriga: a rota `/api/monde/webhook` aceita os eventos de Pessoas
  e só marca pendência. O cadastro no Monde é ato do Yan, depois do deploy.
- **D5 — Export completo no dia da 1ª passada, depois 2 semanas nos nomes que o faturamento consulta.**
  - **População medida em 21/12:** 68 nomes faturados em produção (62 estão no Cadastro, 6 fora), mais os clientes
    do Cadastro com par.
  - **Obriga, por causa da D7** *(confirmado pelo Yan em 21/12)*: a conferência compara **o que o faturamento
    receberia com a chave ligada**, ou seja, pelo id para quem tem vínculo e pelo nome para os demais.
  - **Classe própria para vínculo manual** *(confirmado em 21/12)*: se o vínculo manual escolhe uma pessoa diferente da
    que o upload devolve pelo nome (homônimo ou sem par pelo nome), a diferença é "vínculo manual", não divergência
    real e não trava a chave.
- **D6 — Regra fixa de homônimo só atrás da chave** *(diverge da recomendação)*.
  - Com a chave em `upload`, o faturamento segue com "o primeiro que aparece", e boleto e NF não mudam.
  - Obriga: a regra (cadastro completo primeiro; no empate, o mais recente) só vale no ramo `api`. Com a D7, ela só
    decide para quem não tem vínculo por id.
- **D7 — Ligar o Cadastro de Clientes por id do Monde nesta versão** *(diverge)*: vínculo automático com escolha
  manual. O faturamento só cruza pelo id **quando a chave for ligada** (pergunta extra de 21/12). O que obriga:
  - **Vínculo automático:** quando o nome do Cadastro (`empresa`) acha **exatamente 1** pessoa no espelho.
    - Roda depois que a 1ª passada completa terminar, porque os ids só existem a partir dela; por isso não é `UPDATE`
      em migration.
    - Pode rodar de novo e **nunca sobrescreve uma escolha manual**.
  - **Escolha manual:** na aba Cadastro de `/financeiro/faturamento-corp`, para homônimos e sem par pelo nome (hoje 2
    e 52).
    - O gate é o mesmo da tela (`financeiro/faturamento-corp`), que hoje já recebe as 17 colunas por
      `buscar_pessoas`, então não abre dado novo.
    - Campos mostrados na escolha *(confirmado em 21/12)*: nome, código do Monde, CPF/CNPJ com máscara parcial e
      cidade/UF.
    - **É a exceção a "nenhuma tela muda"** e pede `verificador-visual` no fechamento.
  - **A ligação planilha → Cadastro continua pelo nome.** O id vale só para quem está no Cadastro (62 dos 68
    faturados); os 6 de fora seguem pelo nome.
  - **Nome nos documentos: o da planilha, como hoje** *(confirmado em 21/12)*. Boleto, NF e cliente do Asaas já usam o
    nome da planilha (`pessoa || cadastro.nome`, actions.ts:178/406); Pessoas só fornece CPF/CNPJ, endereço e e-mail.
    - Obriga: o app casa a resposta pelo nome devolvido (`mapaPorNome`, classificar.ts:70). No ramo `api`,
      `buscar_pessoas` devolve a pessoa vinculada **sob o nome consultado**, senão o cliente cujo nome no Monde difere
      ficaria "não identificado" em silêncio. Os 17 campos e o formato não mudam.
  - **Pessoa vinculada que some do Monde:** a emissão **falha fechada**, como hoje quando a RPC erra. Nunca cai calada
    para o nome.
  - **Com a chave em `upload`, nada muda no faturamento.**
- **D8 — Gravar só o que mudou, mais os webhooks `refunds.changed` e `refunds.deleted`** *(diverge)*.
  - A leitura de um reembolso só (`GET /refunds/{id}`) existe na API.
  - Obriga: o webhook marca o reembolso como pendente e o tick relê só ele.
  - A passada completa **segue de hora em hora até a 1ª entrega de `refunds.*` ser vista**, porque o cadastro é ato do
    Yan depois do deploy. Só então cai para uma por dia.
  - Isso substitui a D7 da v6.6.4; a ADR-0190 registra.
- **D9 — Incluir a correção do trânsito.** Como recomendado.
- **D10 — "Investigar; sem causa não aceitar"** (resposta escrita do Yan, confirmada em 21/12 "como está").
  - **Os 3 resíduos de 2026 seguem como divergência real** e nada entra na lista nominal.
  - O alarme `divergencia:demonstrativo` fica aberto e **mudo** para divergência nova, que só aparece na tela de
    alarmes. A chave do Demonstrativo não liga até haver causa.
  - **Quem investiga:** o Yan ou a controladoria abre as 3 faturas no Monde; os +2,00 de Prejuízos e o +0,01 da
    Apuração o agente investiga pelos dados na M2.
  - **Consequência para a v7.0.0:** desligar o upload do Demonstrativo pede a chave dele ligada antes, então a v7.0.0
    também espera a causa dos 3 resíduos.
- **D10, as 5 linhas de 2024–25 — Apagar** (Yan em TTY, 21/12).
  - Obriga: migration **destrutiva** própria, escrita na pasta só na hora de aplicar. Isso só acontece **depois** de as
    regras estarem aplicadas e de uma regeneração mostrar diferença zero nas 5 linhas.
  - O agente prepara o pré-voo e o comando; o Yan roda `npm run db:migrate -- --destrutiva`.
- **D11 — Não mexer no upload** *(diverge)*. Nem limite de tamanho nem trava.
  - Obriga: a sombra e a conferência convivem com a promoção sem trava. O `TRUNCATE` bloqueia a leitura até o commit,
    e a conferência registra o `carregado_em` que leu.
  - A validação fraca do upload fica como risco aceito até a v7.0.0.

## 5. Riscos que quebram em silêncio (viram teste ou conferência)

1. **Ordem alfabética com cursor:** pessoa renomeada no meio da passada muda de lugar e pode ser lida duas vezes ou
   nenhuma. A passada seguinte corrige. A remoção exige **duas** passadas, nunca uma.
2. **Passada que vem curta** (API devolve menos) não pode apagar ninguém: guarda < 90%, como nos reembolsos.
3. **CPF × CNPJ:** a API tem um campo só e mais o tipo; o upload tem duas colunas. Documento é sempre texto, com zero à
   esquerda.
4. **RG não é Inscrição Estadual:** em PF, o `rg_ie` da API é o RG.
5. **Cidade por id:** cidade fora do cache fica vazia e pendente, nunca "erro" e nunca a cidade errada.
6. **Homônimos (D6):** a troca de fonte não pode trocar o cadastro de um cliente em silêncio.
7. **Contrato do faturamento:** NF e boleto falham fechado se `buscar_pessoas` erra ou muda de forma. A chave troca só a
   origem; os 17 campos e o formato ficam iguais (teste de contrato nas duas fontes).
8. **Volume de escrita:** 66 mil linhas nunca são reescritas por passada (§2.4–2.5). A carga inicial é por fatias, e o
   ensaio é curto e à noite.
9. **Dado pessoal:** nada de nome, CPF, e-mail ou telefone em medição commitada, log, mensagem de erro ou amostra de
   alarme. A amostra usa o código da pessoa no Monde. O **cursor** da paginação também é dado pessoal (é o nome em
   base64): não vai para log nem para `ingest_control` em texto aberto sem necessidade. A sonda da M2 tem de omiti-lo.
10. **Promoção sem trava (D11: fica assim):** `promover_carga_pessoas` faz `TRUNCATE` sem trava. A conferência não
    pode concluir nada de uma leitura feita durante a troca: ela registra o `carregado_em` que leu e refaz se ele
    mudou no meio.
11. **Demonstrativo:** as duas regras zeram a diferença de 5 linhas da lista nominal (4 pela regra 1, 1 pela regra 2).
    Uma linha da lista sem diferença não pode gerar alarme nem "real".
    A conferência continua casando a lista nominal só por diferença igual ao centavo. A remoção (D10) só vem depois
    de uma regeneração com as regras aplicadas mostrar diferença zero nas 5 linhas.
12. **Vínculo manual sobrescrito (D7):** o vínculo automático roda de novo a cada passada e nunca toca num vínculo
    escolhido à mão. A origem do vínculo (automático × manual) fica registrada.
13. **Pessoa vinculada excluída no Monde (D7):** `people.deleted` ou a regra das duas passadas tira a pessoa do
    espelho. O cliente fica sinalizado na tela do Cadastro, e a emissão com a chave ligada falha fechada.
14. **Alarme mudo (D10):** com os 3 resíduos sem causa, `divergencia:demonstrativo` fica aberto, e divergência nova do
    Demonstrativo não manda e-mail. Quem acompanha é a tela de alarmes e a conferência diária.
15. **Webhooks como sinal, não como verdade (D4, D8):** entrega perdida não pode deixar dado velho para sempre. A
    passada completa diária continua sendo a rede.

## 6. Missões (proposta — validar em plan mode)

| # | Missão | Saída |
|---|---|---|
| M1 | Briefing aprovado (D1–D11 respondidas, §4-bis) | ✅ 21/12 |
| M2 | Sondagem só leitura e `GET`: (a) páginas e tempo de uma passada completa de `/people`, medida em janela livre; (b) mapeamento das 17 colunas × API, com paridade nos nomes faturados e no Cadastro (só contagens); (c) volume de `/cities` para o cache; (d) formato dos eventos `people.*` e `refunds.*` e a leitura `GET /refunds/{id}`; (e) encaixe da D3 no mapa de minutos; (f) investigação pelos dados dos +2,00 de Prejuízos e do +0,01 da Apuração (D10) | checkpoint ao Yan **só se a D3 não couber** |
| M3 | Demonstrativo: as 2 regras (`CREATE OR REPLACE` a partir do **catálogo vivo** + `INSERT` na regra), gravação só do que mudou nos reembolsos e webhook `refunds.*` com a passada caindo para 1/dia só após a 1ª entrega (D8), correção do trânsito (D9); ensaio curto à noite; prova 35/35 e 18/18. Depois de aplicadas e regeneradas: destrutiva das 5 linhas, pelo Yan em TTY (D10) | migration aditiva + destrutiva (Yan) |
| M4 | Migration aditiva: espelho de Pessoas com lista fechada de colunas (D2) e gravação só do que mudou, passada/cursor, cache de cidades, vínculo Cadastro × pessoa com origem automático/manual (D7), sombra/visão de fonte, conferência com a classe "vínculo manual" (D5) e alarme, chave desligada | banco |
| M5 | Carga: passada diária em fatias (D3), webhooks `people.*` na rota existente (D4) e vínculo automático depois de cada passada completa (D7) | código |
| M6 | `buscar_pessoas` atrás da chave sem mudar o contrato; no ramo `api`, cruza por id para quem tem vínculo e aplica a regra de homônimo aos demais (D6, D7); escolha manual da pessoa na aba Cadastro (D7) | código + UI |
| M7 | Upload de gabarito pelo Yan (D5), medição real, revisores (incl. `verificador-visual` pela aba Cadastro), gates, fechamento | PR |

## 7. Fora desta versão

- Ligar a chave (Fase B): ato do Yan, depois do critério da D5. É ela que faz o faturamento cruzar pelo id (D7).
- Guarda de tamanho e trava no upload de Pessoas (D11: não mexer); a validação fraca fica como risco aceito até a v7.0.0.
- Desligar os uploads (v7.0.0); escrita ou conciliação pela API.
- Ligar a chave do Demonstrativo: só depois de haver causa para os 3 resíduos de 2026 (D10) e das 2 semanas do critério.

## 8. Ações do Yan

1. ✅ D1–D11 respondidas e as 3 leituras do agente confirmadas (21/12).
2. Até a M2: abrir no Monde as 3 faturas dos Acréscimos Cobrados (221867, 223625, 207897) e dizer se há causa (D10).
3. Fora da versão, mas antes da carga inicial: ver no painel da Supabase o Disk IO e a CPU do incidente de 17→18/12
   (19:00–07:00 em SP); e conferir a máquina do robô, que não subiu nenhuma base em 18/12.
4. Mergear o PR deste briefing e abrir a versão com `/nova-versao v6-6-5-fonte-api-pessoas`.
5. Durante a versão: rodar no terminal a migration destrutiva das 5 linhas, quando o agente entregar o comando (D10).
6. Depois do deploy:
   - acrescentar os eventos `people.changed`, `people.deleted`, `refunds.changed` e `refunds.deleted` ao webhook já
     cadastrado no Monde (`1b18e1f6`, hoje só `bills.*`), mantendo o mesmo segredo (D4, D8). A M2 confirma se o Monde
     deixa editar; se exigir webhook novo, o segredo novo vai para a Vercel;
   - subir o export completo de Pessoas no dia em que a 1ª passada terminar (D5);
   - escolher na aba Cadastro a pessoa dos clientes sem vínculo automático (D7).
