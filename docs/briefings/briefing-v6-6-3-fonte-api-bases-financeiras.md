# JANUS · Briefing v6.6.3 — Fonte API, etapa 3: bases financeiras pela API — **APROVADA**

> **Status: APROVADA em 11/12/2026** — o Yan respondeu D1–D10 (§4-bis, que **vale sobre o §4**; o §4 fica como registro
> da proposta). Escrita como PROPOSTA pelo agente na noite de 10/12/2026, com a autorização do Yan para seguir sozinho
> ("se terminar a 6.6.2, inicie a 6.6.3 em outro PR"). **Checkpoints pedidos:** depois da M2, o custo da Operação antes de
> 2024 (D9) — e o desempate da D10, se não houver regra clara — voltam ao Yan **antes** de implementar a parte que dependem
> deles (Rota A).

**PATCH** da série "Fonte API" (v6.6.0 Vendas → v6.6.2 espelho de contas → **v6.6.3 bases financeiras** → v6.6.4
Demonstrativo → v6.6.5 Pessoas → v7.0.0 desliga uploads) · **Base:** `main` (a v6.6.2 mergeou em 11/12, PR #322; o PR
#323 foi redirecionado para o `main` e o `origin/main` mesclado na branch em 11/12) · **Branch:**
`feat/v6-6-3-fonte-api-bases-financeiras` · **Migrations:** a partir de `0319` (conferida no remoto em 11/12; banco na
0318) · **ADR:** `0188` (conferido em 11/12) · **Rota A**.

*Terceira etapa para aposentar as planilhas: as cinco bases financeiras (Em aberto, Contas a receber, Movimentação,
Centro de custo e Operação) passam a poder vir do espelho de contas da v6.6.2 em vez do upload — primeiro em sombra,
conferidas todo dia contra o upload no nível que as telas usam, depois trocando a fonte base a base, por chave reversível.
Aposenta o robô de Operação.*

Referências obrigatórias:
- `docs/investigacoes/2026-11-19-api-monde-v3-evolucao-e-bases-manuais.md` — §4.2–§4.6a (regras por base), §7b (roteiro).
- Briefing, out-briefing (§5: carga inicial e conferência real) e ADR-0187 da v6.6.2; migration `0313` (espelho e a
  RPC `monde_ct_conferir`, que já remonta Em aberto, Movimentação e Contas a receber).
- Sonda desta proposta (fora do repo, SÓ LEITURA, sem nome de pessoa): `~/projects/relatorios-janus/sonda-v6-6-3/`.

---

## 1. Já decidido pelo Yan (embutir, não rediscutir)

- **Roteiro (03/12):** etapa 3 = "Em aberto e Contas a receber, depois Movimentação, Centro de custo e Operação
  (aposenta a RPA)".
- **Protocolo da série:** cada base roda **em paralelo com o upload do mesmo dia (~4 semanas de oráculo)** antes de a
  tela trocar de fonte. Os uploads (card e RPA) só desligam na v7.0.0. ⚠️ **Alterado pela D2 (11/12): 2 semanas** —
  ver §4-bis.
- **Conferência de Centro de custo e Operação** = "patch seguinte, **sem reler o histórico**" (decisão da v6.6.2: o
  espelho já guarda rateio e operação desde o 1º dia).
- **Meta: zero divergência real.** Alterado no Monde depois da exportação = "em trânsito" (registrado, não alarmado).
- **Invariantes da série:** só `GET` na API; chave nunca no cliente; webhook é ato do Yan; destrutiva só pelo Yan em TTY.

## 2. Evidência medida em 10/12 (espelho cheio, SÓ LEITURA)

**Espelho de contas (v6.6.2):** carga inicial concluída em 10/12 21:34 UTC — 76.379 contas, 76.265 com detalhe,
histórico desde 01/2024, 0×429 em 83.844 chamadas. Conferência real (out-briefing da v6.6.2 §5): **Contas a receber
57 divergentes = 57 em trânsito, 0 real**; Em aberto e Movimentação: ver o out-briefing (portão fechando na madrugada de
11/12; a leitura com o portão ainda vermelho já dava 11.133/11.202 e 59.538/60.158 iguais).

**Centro de custo** (upload único de 09/11, movimentações 01/01→23/11/2026, 21.273 linhas) × espelho — as mesmas linhas
da conferência da Movimentação (fatura de cartão expandida nas compras) × `monde.conta_rateio` (centro de custo):
- O de-para id do centro → nome sai inequívoco dos próprios dados para os 4 centros (Weddings, Trips, Corp, CSC) e
  **confere com o metadado** (`/cost_centers`, 12 centros): os 4 ids têm exatamente esses nomes — com um espaço no início
  na API (" WG - Corp"), então a junção por nome precisa de `btrim`. O 5º id usado no espelho (5 rateios) é "BLOQUEIO DE
  CASAMENTOS", fora da janela do upload.
- Grão do upload (número × dia × centro): **20.774 de 21.080 linhas iguais ao centavo (98,5%)**, 2 a 1 centavo, 19 de
  valor.
- Só na API 2.439: 1.346 com data depois de 09/11 (movimento posterior ao upload) e 1.065 até 09/11, das quais **1.046
  estão na Movimentação de HOJE no mesmo dia** — liquidações lançadas no Monde depois da exportação com data anterior.
- Só no upload 245: 109 têm o mesmo número e valor em outro dia (data de movimentação editada depois). **Remontável.**
- Efeito colateral: o upload de Centro de custo tem um mês. É a causa conhecida dos falsos "Sem centro" na DRE por
  centro, que o espelho elimina por construção.

**Operação** (robô, última carga em 24/11; 26.064 lançamentos com liquidação desde 01/2024 ou em aberto):
- 25.965 lançamentos existem no espelho (99,6%); valor igual em 24.250.
- **Operação igual em 8.941; o espelho não tem operação em 17.014**: 14.321 têm venda, mas a venda espelhada não traz
  `operation`; 2.693 não têm venda nem operação na própria conta (provável operação pelo item — `conta_item.venda_id`,
  a provar). Operação diferente em 10.
- Causa medida: as **22.882 vendas da carga inicial do espelho de vendas (07/2026) não têm a chave `operation`** — o
  campo passou a vir depois; toda venda relida desde 08/2026 o traz. ⇒ **pré-requisito: reler uma vez o detalhe das
  vendas antigas** (detalhe não gera linha no Histórico; ~23 mil chamadas ≈ 8 h a 1,3 s). ⚠️ **Superado em 11/12:** as
  vendas antigas têm a chave antiga `operation_id`, que casa com o robô em 3.347 de 3.347 — sem releitura (§8, item 4).
- **Projeção da regra** (operação da conta, senão a da venda da conta), medida só onde a venda espelhada já traz a chave:
  **8.792 de 8.802 iguais (99,9%)**, 10 diferentes, 0 venda sem operação.
- Dos 2.693 sem venda na conta: **2.419 têm venda no item** (`conta_item`), e onde essa venda já traz a chave a operação
  casa em 939 de 958; 69 contas têm itens de mais de uma operação (regra de desempate a decidir); **274 não têm venda nem
  no item** (comissões, faturas de fornecedor avulsas) — ver D7.
- O upload de Operação vai até 2022-10; o espelho começa em 01/2024 (decisão D9).

**Movimentação no grão que a DRE consome** (número × dia × categoria; upload de 10/12, 100.773 linhas): cada linha da
conferência da v6.6.2 repartida pelas categorias da conta (proporcional ao valor do movimento):
- **100.085 linhas iguais ao centavo (99,3%)**, 13 a até 2 centavos, 2 de valor, 673 só no upload, 71 só na API.
  Janeiro/2026 fecha ao centavo em todas as 99 categorias.
- Regra provada: conta de **soma zero** (troca de "Entrada de clientes" por "Reembolso / Carta de Crédito" no mesmo valor,
  movimento de R$ 0,00 — 1.138 contas) entra no upload com **cada categoria inteira**, não pelo movimento.
- O que sobra por categoria em fev–abr é **só** a fatura de cartão paga em mais de um movimento: o espelho a mostra
  inteira (sem categoria) e o upload, nas compras — mesmo valor dos dois lados (fev −105.154,76; mar −75.460,65; abr
  −188.748,53). É o resíduo declarado na v6.6.2; aqui ele precisa de regra, porque desloca dinheiro entre categorias.
  ⚠️ **Fato novo (11/12):** a migration 0318 da v6.6.2 já dá essa regra na conferência — ver §4-bis.
- De maio em diante soma-se o "em trânsito" e os movimentos ainda sem detalhe (a drenar pelo portão da v6.6.2).

**Nomes** (listas lidas em 10/12, 6 páginas no Histórico):
- **Categoria:** 135 de 136 do espelho casam pelo texto com `financeiro.dim_categoria`. O grupo não está no espelho, mas o
  detalhe da categoria traz `group` e os **15 grupos de `/category_groups` casam por nome com os 15 da dimensão**.
- **Conta bancária:** as **77 contas usadas na Movimentação de hoje casam por nome** com `/accounts` (81 das 95 da
  dimensão). ⚠️ São 90 contas na API com 89 nomes — **dois cadastros com o mesmo nome**: a junção por nome fica ambígua;
  com o espelho ela pode passar a ser por id. A API marca o tipo (`checking_account`, `cashier_account`, `card_account`),
  o que dispensa a lista fixa de nomes de cartão.
- **Operação:** não existe lista de operações na API; o nome vem só no detalhe da venda. `monde.pessoa` (do
espelho de vendas) tem nome e documento de 2.858 pessoas; as contas guardam só `pessoa_id` (decisão da v6.6.2).

**Mapa dos consumidores** (o que trocar de fonte significa de verdade):
- **Em aberto + Movimentação** alimentam JUNTAS o `financeiro.fato_fluxo` por `regenerar_fluxo_caixa()` (TRUNCATE +
  rebuild das duas tabelas cruas): Fluxo de Caixa, DRE de caixa, DRE por centro, Financeiro · Geral (prejuízos,
  antecipações), Despesas de Marketing, calendário de liquidez. As junções são por **nome** — categoria (nome + grupo),
  conta bancária (nome; cartão por lista fixa de nomes) — e o realizado × previsto é congelado na hora da carga.
- **Contas a receber** é lida direto (`get_geral_recebiveis`) e grava **fotos semanais só na promoção do upload**.
- **Centro de custo** vira `financeiro.centro_custo_rateio` (peso por número), juntado ao `fato_fluxo` por número.
- **Operação** vira `analytics.fato_lancamento_operacao` + `dim_operacao_weddings` (por **nome** de operação) →
  Performance · Weddings.
- Nenhuma das cinco filtra a Welcome (o filtro existe só em Vendas).
- Três carimbos de frescor diferentes para a mesma base (carga, `carregado_em` da crua, `gerado_em` do fato).

## 3. Proposta de escopo — duas fases

**Fase A — sombra (nenhuma tela muda).**
1. **Nomes no espelho:** grupos de categoria, contas bancárias, centros de custo e operações (uma página de lista por
   dia cada — custo desprezível no Histórico). O de-para é por id, e o nome só aparece na saída.
2. **Operação da venda:** releitura única do detalhe das vendas antigas (A2 do §2) e operação pelo item quando a conta não
   tem venda (a provar).
3. **Conferência de Centro de custo e Operação**, no modelo da v6.6.2 (portão, classificação em trânsito/real, alarme de
   estado). ⚠️ Ampliar o CHECK de `base` em `monde.contas_conferencia`/`contas_divergencia` é **destrutivo** pela regra do
   projeto ⇒ patch em `supabase/patches/` aplicado pelo Yan em TTY (ou tabelas próprias, se o desenho preferir).
4. **Fato-sombra:** as mesmas regras de `regenerar_fluxo_caixa()`, `centro_custo_rateio` e `fato_lancamento_operacao`,
   alimentadas pelo espelho, em tabelas-sombra; **conferência diária fato × fato-sombra** no grão que as telas leem (mês ×
   categoria × conta bancária; número × centro; operação × mês). É esse oráculo — e não só o de título — que diz se a
   DRE e o Fluxo de Caixa ficam iguais.

**Fase B — troca de fonte, base a base, por chave reversível** (ligar = ato do Yan quando o critério D2 for atingido):
uma chave por base (`upload` | `api`); com `api`, a regeneração lê o espelho e o carimbo mostra o frescor do espelho.
Ordem do roteiro: (B1) Em aberto + Contas a receber → (B2) Movimentação + Centro de custo → (B3) Operação (aposenta o robô
de Operação). Voltar a `upload` é a mesma chave, sem migration.

## 4. Decisões de produto — proposta original de 10/12 (RESPONDIDAS em 11/12: vale o §4-bis)

*Mantido como registro do que foi perguntado. Onde a resposta diverge da recomendação (D2, D7), vale o §4-bis.*


- **D1 — Escopo desta versão.** (Recomendo: **Fase A inteira + o mecanismo da chave, com todas as chaves desligadas**.
  A Fase B acontece fora de versão, pelo Yan, base a base, quando o critério D2 bater — sem esperar a v7.0.0.)
- **D2 — Critério para ligar uma base.** (Recomendo: **4 semanas** de conferência diária com 0 real **e** fato-sombra igual
  ao fato do upload ao centavo nos meses fechados; resíduo tolerado = só "em trânsito".)
- **D3 — O que a tela mostra como "atualizado em"** depois da troca. (Recomendo: "Atualizado às HH:MM · API Monde" com a
  hora do último tick do espelho; os três carimbos de hoje passam a uma fonte só.)
- **D4 — Realizado × previsto.** Hoje congela na hora da carga. Com fonte contínua, um lançamento muda de previsto para
  realizado ao longo do dia. (Recomendo: recalcular a cada tick — o número passa a andar durante o dia.)
- **D5 — Fotos semanais de Contas a receber.** Hoje só nascem com upload. (Recomendo: o espelho grava a foto 1×/dia; a
  série continua sem upload.)
- **D6 — Nome de pessoa nas contas.** Despesas de Marketing (fornecedor) e Recebíveis (devedor) mostram nome. A v6.6.2
  guardou só o id. (Recomendo: guardar **só o nome** — sem documento —, lido de `/people/{id}` para as pessoas que as
  contas citam, como o espelho de vendas já faz.)
- **D7 — Lançamento sem operação** depois da regra pelo item. (Recomendo: mostrar como "Sem operação", contado e
  alarmado acima de um teto, em vez de sumir.)
- **D8 — Welcome.** Nenhuma das cinco bases filtra a Welcome hoje. (Recomendo: manter igual — trocar de fonte não muda
  regra de negócio.)
- **D9 — Operação antes de 2024.** O upload tem desde 2022-10. (Recomendo: estender o histórico do espelho até 2022-10
  só para contas com operação — ou congelar as linhas antigas do upload; a escolher pelo custo medido na sondagem.)

## 4-bis. Decisões do Yan (11/12/2026) — valem sobre o §4

*Entre parênteses, o que cada decisão obriga na implementação.*

- **D1 — Escopo: Fase A (sombra) das cinco bases + o mecanismo da chave, com TODAS as chaves desligadas.** Nenhuma tela
  muda nesta versão. Ligar uma base é **ato do Yan, fora de versão**, quando o critério D2 bater. (A Fase B inteira fica
  fora — §7.)
- **D2 — Critério para ligar uma base: 2 semanas** de conferência diária **sem divergência real NOVA** **e** fato-sombra
  igual ao fato do upload **ao centavo nos meses fechados**. Só "em trânsito" é tolerado. Os **12 permanentes da
  Movimentação** da v6.6.2 (out-briefing da v6.6.2, §5: 135813 ×3, 149597, 149716, 160096, 162313, 176530-2 ×2,
  230034 ×2, 158111) ficam numa **lista nominal que não conta** para o critério. ⚠️ **Muda o protocolo da série** (§1:
  ~4 semanas de oráculo, 03/12) para 2 semanas — decisão do Yan. (A conferência tem de separar "real nova" da lista
  nominal. A lista vale só para o critério de ligar: o alarme de estado da Movimentação segue como o Yan decidiu na
  v6.6.2 — sem tolerância nem aceite.)
- **D3 — Carimbo: "Atualizado às HH:MM · API Monde"**, com a hora do último tick do espelho; os três carimbos de hoje
  (carga, `carregado_em` da crua, `gerado_em` do fato) viram **um**. (Construído atrás da chave: com a chave em `upload`,
  a tela segue com o carimbo de hoje.)
- **D4 — Realizado × previsto: recalcular a cada tick.** O número passa a andar durante o dia. (A regeneração com fonte
  API acompanha o tick do espelho; a sombra também, para a conferência medir o que a tela vai mostrar. O custo da
  regeneração por tick é medido antes de fixar a cadência.)
- **D5 — Fotos de Contas a receber: foto DIÁRIA pelo espelho.** A série continua sem upload. (Com a chave desligada —
  D1 —, a foto do espelho fica na sombra e a série oficial segue nascendo da promoção do upload.)
- **D6 — Nome de pessoa: só o NOME, sem documento**, lido **só para as pessoas citadas pelas contas**. (Medição commitada
  continua sem nome de pessoa — regra do projeto.)
- **D7 — Lançamento sem operação: linha "Sem operação", contada, SEM alarme.** (Diverge da recomendação do §4, que pedia
  alarme acima de um teto.)
- **D8 — Welcome: manter igual** — nenhuma das cinco bases ganha filtro.
- **D9 — Operação antes de 2024: decidir pelo CUSTO medido na M2.** Barato → estender o histórico do espelho até 10/2022
  só para contas com operação; caro → congelar as linhas antigas do último upload. **Checkpoint: o número vai ao Yan antes
  de implementar** essa parte. ✅ **Respondida em 11/12: ESTENDER** (custo medido no §8, item 7: ~375 linhas no Histórico,
  uma vez, + ~1.100 detalhes de conta filtrados pelos números que o robô cita antes de 2024).
- **D10 (nova) — Desempate das 69 contas com itens de operações diferentes: reproduzir o que o arquivo do ROBÔ faz**
  (medir na M2, conta a conta, contra a última carga do robô). Sem regra clara → **volta ao Yan** (checkpoint).
  *Medido em 11/12 (§8, itens 3 e 6): não há desempate — o robô reparte por venda; as comissões não têm regra pela API.*
- **D11 (nova, 11/12) — Comissões: pedir ao Monde** que a API traga a venda em cada comissão da conta (a mensagem é do
  Yan); **até lá, "Sem operação"** — contadas, sem alarme, como na D7. (Nenhuma repartição aproximada; quando a API
  trouxer o vínculo, a regra passa a ser a da tela — §8, item 8.)

**Fato novo (11/12):** a migration **0318** da v6.6.2 já expande a fatura paga em mais de um movimento nas compras, na
data de liquidação (379 de 380 na conferência real). O resíduo "fatura multi-movimento" do §2 e do §5 (item 8) deixa de
deslocar dinheiro entre categorias, e o fato-sombra **reusa a regra da 0318** em vez de criar outra. *Medido em 11/12
(§8, item 2): com a regra da 0318 no grão de categoria, jan–set/2026 fecham ao centavo.*

## 5. Riscos que quebram em silêncio (do mapa de consumidores — viram teste ou conferência)

1. Junção por **nome** vira NULL sem erro (categoria fora da DRE/Marketing/Geral; conta bancária nova; cartão fora da
   lista fixa; centro/operação por nome).
2. `dre_categoria_map`, categoria 38 (Taxa de Antecipação) e o grupo "Receita de Vendas" fixos no código.
3. Número com sufixo `-N` e `btrim` dos dois lados; fatura com mais de um movimento (resíduo declarado na v6.6.2).
4. Sinal: o arquivo traz o valor com sinal; a API dá categoria positiva + natureza.
5. `regenerar_fluxo_caixa()` lê as duas cruas juntas: trocar uma só deixa o fato misto — a chave tem de ser por base
   **dentro** da regeneração, não por tabela.
6. Fotos e alarmes ligados ao upload (`ingestao_soma_por_ano`, grafo de dependências, vigia) precisam de equivalente.
7. Operação depende do vencimento resolvido por número contra Aberto/Movimentação.
8. Cartão: sem a expansão da fatura nas compras o caixa dobra ou zera — inclusive a fatura paga em mais de um movimento,
   que a v6.6.2 deixou como resíduo e que aqui desloca dinheiro entre categorias. (A 0318 já dá a regra — §4-bis.)
9. Conta de soma zero (troca de categoria no mesmo valor): repartir pelo movimento (R$ 0,00) apaga as duas categorias.

## 6. Missões (D1 = Fase A + chave, decidido em 11/12)

| # | Missão | Saída |
|---|---|---|
| M1 | Briefing aprovado (D1–D10 respondidas — §4-bis) | ✅ 11/12 |
| M2 | Sondagem só `GET`: as duas contas de mesmo nome (qual o upload usa); nome da operação no detalhe da venda; **D10** — o que o arquivo do robô faz com as 69 contas de itens em mais de uma operação; a regra da 0318 aplicada ao grão número × dia × categoria do fato-sombra; custo da releitura das vendas antigas e **D9** — custo de 2022–2023 só com operação | ✅ 11/12 (§8); checkpoint respondido em 11/12: D9 = estender, D11 = comissões em "Sem operação" até o Monde |
| M3 | Migration aditiva: caches de nomes (grupo, conta bancária, centro, operação e nome de pessoa — D6), tabelas-sombra (inclusive a foto diária de Contas a receber — D5), lista nominal dos 12 permanentes (D2), RPCs de regeneração-sombra (sem escrever nas dimensões, lock próprio) e de conferência fato × sombra; conferências novas em **tabelas próprias** (§8: sem patch destrutivo) | banco |
| M4 | Carga: nomes (operação pelo relatório de vendas por produto), operação da venda pela chave nova ou antiga (sem releitura), Operação por lançamento × venda (§8 item 3), pagamentos direto ao fornecedor (§8 item 5), comissões e Operação antiga conforme o checkpoint | código |
| M5 | Conferência de Centro de custo e Operação + conferência fato × sombra (real nova separada da lista nominal — D2) + "Sem operação" contada, sem alarme (D7) + alarmes + vigia | código |
| M6 | Chave por base (desligada) na regeneração, recálculo a cada tick (D4) e carimbo único "Atualizado às HH:MM · API Monde" (D3), tudo atrás da chave | código |
| M7 | Medição real (sombra × upload em produção), revisores, gates, fechamento | PR |

## 7. Fora desta versão

- Ligar qualquer chave (Fase B) — ato do Yan, fora de versão, depois do critério D2 (2 semanas).
- Demonstrativo (etapa 4), Pessoas (etapa 5), desligar uploads (v7.0.0).
- Escrita/conciliação pela API.

## 8. Validação briefing × repo e M2 — sondagem (11/12/2026, SÓ LEITURA)

**Validação (explorador) — confere no essencial; correções:**
- A função é `public.regenerar_fluxo_caixa()` (`0187`:68–203), não `financeiro.`. Ela roda **dentro** de
  `promover_carga_movimentacao`/`promover_carga_aberto` (`0278`), sob `pg_advisory_xact_lock(4017050)`, e **escreve nas
  dimensões** (INSERT em `dim_conta_bancaria`, UPSERT do grupo em `dim_categoria`) antes do TRUNCATE do `fato_fluxo`. ⇒ a
  regeneração-sombra **não copia o corpo**: lê as dimensões sem escrever, grava só em tabela própria e usa lock próprio
  (roda a cada tick — D4).
- O espelho de contas é `0313`–`0318` (a `0312` é da v6.6.0).
- A conferência da `0318` compara a Movimentação por número × dia, **sem categoria**: o fato-sombra reusa a regra de
  expansão da fatura e reparte por `monde.conta_categoria` (item 2 abaixo).
- As fotos de Contas a receber só nascem em `promover_carga_contas_receber` (`0295`), com `carga_id` por promoção ⇒ a foto
  diária da sombra (D5) tem tabela própria.
- A lista das 3 bases conferidas está fixa em 2 CHECKs (`0313`), em 2 RPCs (`monde_ct_conferir`,
  `monde_ct_conferencia_gravar`) e em `BASES_CONFERIDAS` (TS). **Decisão técnica:** as conferências novas (Centro de custo,
  Operação, fato × sombra) ganham **tabelas próprias** — nenhum patch destrutivo nesta versão.
- Entram no desenho da M3/M5: a aresta Aberto → Operação do grafo de ingestão (`src/lib/ingestao/grafo.ts`),
  `ingestao_soma_por_ano`, a allowlist da credencial `verificador` e a regeneração de `database.ts` e do baseline.

**M2 — fatos** (scripts `m2a`–`m2r` em `~/projects/relatorios-janus/sonda-v6-6-3/`; 2 chamadas `GET` à API, o resto no
banco em modo só leitura; nenhum nome de pessoa impresso):
1. **Contas de mesmo nome:** são dois cartões (um inativo, usado só em 09/2024). O upload usa o mesmo nome para os dois e a
   dimensão tem uma linha ⇒ os dois ids mapeiam para o mesmo nome, sem ambiguidade. A conta bancária da sombra vem do
   **movimento/fatura**, não de `monde.conta.conta_bancaria_id` (8 linhas do upload apontam ali para outro cartão).
2. **Movimentação no grão da DRE com a regra da 0318:** 100.743 de 100.773 linhas iguais (99,97%); **jan–set/2026 fecham
   ao centavo em todas as categorias** (o resíduo de fev–abr sumiu); out–nov diferem pelo que mudou depois da exportação.
3. **Operação — o robô não desempata (D10):** o arquivo é uma linha por **lançamento × venda** (33.389 pares desde 2024,
   **nenhum** com mais de uma operação); a operação é a **da venda** (99,9% onde o espelho a tem). Valor da linha: conta com
   itens de uma venda → `valor_final` da conta (98,5%); itens de várias vendas → soma dos itens daquela venda (95–97%);
   conta sem item, com uma venda → `valor_final` (96,7%). Só no espelho: 251 de 11.080 pares (2,3%) — a conferência os
   classifica.
4. **Operação da venda sem releitura:** as 22.882 vendas sem a chave `operation` têm a chave antiga `operation_id`, que
   casa com o robô em **3.347 de 3.347**; as 17.533 restantes não têm operação ⇒ a releitura de ~23 mil vendas **não é
   necessária**. Nome: as 229 operações do robô desde 2024 têm nome no espelho (141 pela venda, 225 pelo relatório de
   vendas por produto); nome API × robô igual em 101 de 103.
5. **Linhas sem número do robô** (4.642 desde 2024, ≈ R$ 19 mi de cada lado): são **pagamentos do cliente direto ao
   fornecedor** — Entrada e Saída iguais no vencimento, somando zero por venda (1.444 de 1.488). Reconstruíveis por
   `payments.vendor` do espelho de vendas: **1.437 de 1.492 venda × dia iguais (96%), R$ 18,3 de 19,0 mi.**
6. **Comissões — sem regra pela API (D10 → Yan):** 244 contas `commission` que o robô reparte em 3.649 pares (Σ ≈ R$ 665
   mil, ~1% das saídas desde 2024). A conta de comissão não tem item nem venda na API, e nenhuma venda cita a conta; só as
   vendas do formato novo trazem a lista de comissões (o valor casa em 388 de 478).
7. **D9 — Operação antes de 2024:** o robô tem 3.078 linhas, 1.080 lançamentos, 560 vendas (527 já no espelho de vendas),
   55 operações (9 só antigas, 46 atravessam 2024), Σ ≈ R$ 9,9 mi, 10/2022–12/2023 (quase tudo em 2023). A lista `/bills`
   não traz venda nem operação. **Estender:** liquidadas por mês ≈ 25 páginas (2024: 23–37) ⇒ **~375 linhas no Histórico,
   uma vez** (a carga de 2024–2026 custou 4.062) + **~1.100 detalhes (~25 min, sem Histórico)** filtrando pelos números do
   robô (ou ~15–18 mil detalhes, ~6 h, para não depender dele) + 33 vendas. **Congelar:** nenhuma chamada — as 3.078
   linhas do último upload vão para uma tabela permanente.

**Checkpoint (11/12):** D9 (estender × congelar) e o tratamento das comissões vão ao Yan antes da M3. **D9 respondida:
estender.** Comissões: o Yan perguntou "como a RPA fazia?" — item 8.

8. **Como o robô tratava as comissões** (11/12, `GET /bills/{id}` de contas de comissão — detalhe não gera linha no
   Histórico): o robô não calculava nada; copiava a tela "Análise de Operações" do Monde. A conta de comissão traz no
   detalhe uma lista `commissions` (descrição, valor, retido, saldo, pessoa) — **uma comissão por venda**, às vezes mais de
   uma — e a tela mostra, em cada operação, a soma das comissões das vendas daquela operação. Vendas sem operação não
   aparecem (por isso Σ robô < valor da conta em parte das contas). O espelho da v6.6.2 **não guarda** essa lista (o raw é
   por lista de campos permitidos).
   Medido nas **274 contas de comissão** que o robô cita desde 2024 (10.014 comissões, 274 detalhes, 0 erro): a descrição
   é o texto da regra (regra, base de cálculo, percentual, valor) e **nunca traz o número da venda**; a comissão da venda
   também não cita a conta. Casar pela venda só é possível onde a venda traz a lista de comissões (formato novo: 496 de
   3.686 pares): por pessoa + descrição, a soma bate com o robô em **377 de 496 (76%)**; respeitando repetições, 345; e em
   **27 casos a mesma descrição aparece em vendas de operações diferentes** (ambíguo por construção). ⇒ **A API não expõe
   a ligação comissão → venda que a tela usa; a reprodução seria só aproximada.** Scripts `m2s`–`m2v`. ✅ Decidido em
   11/12 (D11): pedir ao Monde + "Sem operação" até lá.

## 9. Desenho técnico da M3 (11/12/2026)

### 9.1 Medições que fixam as regras (SÓ LEITURA; scripts `m3a`–`m3l` na sonda)

- **Em aberto, no grão que o `fato_fluxo` grava** (número × vencimento × categoria × conta bancária): conta aberta (não
  excluída, não cancelada, sem liquidação, tipo ≠ fatura de cartão) × `conta_categoria` com sinal pela natureza da
  categoria; sem categoria → `valor_final` com sinal pela natureza da conta; conta bancária = a da conta. **17.567 de
  17.864 linhas iguais ao centavo (98,3%)**; 79 de valor, 218 só no upload, 91 só na API. Das 25 contas bancárias do
  upload, 24 casam por nome com `/accounts`.
- **Movimentação — conta bancária:** o upload mostra a conta **do movimento** (de onde o dinheiro saiu), não a planejada
  na conta. A lista `/account_movements` não traz a conta — só o detalhe. Hoje só ~6% dos movimentos têm detalhe lido.
  Pares (número × data) das linhas normais: a conta da CONTA casa em 42.962; em 6.320 a conta não tem conta bancária;
  em 1.116 o pagamento saiu de outra conta. Nas **compras de fatura**, o upload usa **sempre uma conta de cartão**
  (9.685 de 9.685), e todo item de cartão tem movimento próprio na conta do cartão (12.357 de 12.357). ⇒ **Decisão
  técnica:** a conta bancária da linha é a do **movimento** (linha normal) ou a do **movimento do item de cartão**
  (compra de fatura). A M4 lê o detalhe dos ~61,7 mil movimentos desde 2024 numa fila dentro do tick de contas, do
  mais novo para o mais velho (~22 h de chamadas espalhadas em dias, **nenhuma linha no Histórico**), e depois ~79
  por dia. Até ler, a sombra usa a conta da conta (normal) ou a da compra, se for cartão, e **marca a linha como
  provisória** — a conferência não conta como divergência real o que for provisório.
- **Operação — protótipo da regra do §8 (lançamento × venda):** 27.156 de 33.592 pares do robô iguais (81%). Três
  causas, nenhuma de dado ausente no espelho:
  - 3.705 pares (R$ 665 mil) = **as comissões** (D11 → "Sem operação");
  - 864 pares (R$ 19,1 mi): itens sem `venda_id` (a venda sai pelo produto da venda, `venda_produto_id`); 666 com o
    **tipo** trocado (em fatura de cliente/fornecedor o tipo segue o saldo dos itens daquela venda, não a natureza da
    conta);
  - **recorte de operações:** o robô conhece 229 operações desde 2024; a sombra tem 227 delas **e mais ~190 que o robô
    não copia** (Weddings, Lazer, Corporativo misturados — não é filtro de setor). ⇒ **D12 (pergunta ao Yan).**
  ⇒ **Decisão técnica:** a sombra de Operação vai numa **migration própria**, depois de fixar a regra (M4). As outras
  quatro bases seguem na 0319. É a ordem do roteiro (§3: Operação é a última a trocar).
  - **Refinamento (11/12, `m3n`–`m3p`):** dos 33.592 pares do robô, **28.796 têm par na sombra por número × venda**. Nesses,
    o **tipo** fica fixado: conta com itens → **sinal da soma dos itens daquela venda** (≥ 0 = Entrada); sem itens →
    natureza da conta ⇒ **28.668 de 28.796 (99,6%)**. A hipótese "venda pelo produto da venda" caiu (0 casos). Os 4.796
    sem par: **3.674 comissões** (D11); **454 pares de 109 vendas que não estão no espelho de vendas** (nem no índice de
    cabeçalhos; R$ 1,7 mi) — a M4 lê o detalhe delas (109 chamadas, sem linha no Histórico); **53 faturas cujos itens
    não trazem a venda** (R$ 0,6 mi); o resto, número fora do recorte (conta excluída, cancelada ou fora do espelho).

### 9.2 D12 (nova, pergunta ao Yan — não bloqueia a M3)

**Quais operações a base de Operação deve conter?** O robô copia só um recorte (229 operações desde 2024) da tela
"Análise de Operações"; a API mostra todas. Opções: (a) as mesmas do robô, pela regra que o RPA usa (o Yan sabe qual é o
filtro?); (b) todas as operações com lançamento — a tela de Weddings passaria a listar também as de Lazer/Corporativo
que tenham conta. Até a resposta, a sombra calcula todas e a conferência compara só as que o robô conhece.

### 9.3 Migration `0319` (aditiva) — contrato

Tudo no schema `monde`, prefixo `sb_` (sombra). Nenhuma tabela/função viva é alterada; nada escreve em `raw.*`,
`financeiro.*`, `analytics.*` nem nas dimensões. Funções: `SECURITY DEFINER`, `SET search_path = ''`, `REVOKE` de
`PUBLIC, anon, authenticated`, `GRANT EXECUTE` só a `service_role` (chamadas pela rota do cron). Tabelas com RLS ligada,
sem policy, sem grant a `anon`/`authenticated`.

**Tabelas**
1. `monde.sb_nome` — cache de nomes (D6): `(tipo, id uuid, nome, extra jsonb, atualizado_em)`, PK `(tipo, id)`. Tipos
   `conta_bancaria` (extra = tipo da conta na API, ativa), `centro_custo`, `operacao`, `pessoa` (**só nome** — D6),
   `grupo_categoria` (id = categoria). O tipo é validado na RPC (não em `CHECK`), para que um tipo novo seja aditivo.
2. `monde.sb_fonte` — a chave por base (D1): `(base PK, fonte 'upload'|'api' DEFAULT 'upload', alterada_em,
   alterada_por)`, as 5 bases semeadas em `upload`. **Nenhum leitor nesta migration** (M6).
3. `monde.sb_lista_nominal` — os 12 permanentes da Movimentação (D2): `(base, numero, motivo, incluida_em)`, semeada.
4. Cruas-sombra, no formato da crua do upload + rastreio:
   `sb_movimentacao` (colunas de `raw.lancamentos_movimentacao` + `conta_id`, `movimento_id`, `ramo`,
   `conta_bancaria_fonte`, `provisoria`); `sb_aberto` (colunas de `raw.titulos_em_aberto` + `conta_id`);
   `sb_contas_receber` (colunas de `raw.contas_receber` + `conta_id`).
5. `sb_centro_custo_rateio (numero, centro, peso)` — formato de `financeiro.centro_custo_rateio`.
6. `sb_fato_fluxo` — formato de `financeiro.fato_fluxo`.
7. Foto diária de Contas a receber (D5): `sb_cr_foto_dia` (formato de `contas_receber_foto_carga`, chave
   `data_posicao`) + `sb_cr_foto` (detalhe por título).
8. `sb_regeneracao` — log de cada regeneração (início, ms, contagens, avisos): mede o custo por tick (D4) e é a hora do
   carimbo "Atualizado às HH:MM · API Monde" (D3).
9. Conferências em tabelas próprias (§8): `sb_conferencia` (execução: base, janela, contagens, amostra) e
   `sb_divergencia` (por chave: primeira/última vez, execuções, classe, `lista_nominal`).

**RPCs**
- `monde_sb_nomes_upsert(p_tipo, p_itens jsonb)` — upsert por `(tipo, id)`; recusa tipo desconhecido e, em `pessoa`,
  qualquer chave além de `id`/`nome`.
- `monde_sb_regenerar()` — `pg_try_advisory_xact_lock(4017090)` (lock próprio; ocupado ⇒ devolve `pulado`, não espera);
  reconstrói as tabelas-sombra na ordem crua → rateio → fato; grava a foto do dia de CR se ainda não houver; grava o
  log; devolve contagens, ms e avisos (categoria/conta sem dimensão, linhas provisórias, pessoa sem nome, centro sem
  nome). Regras:
  - **Movimentação:** a regra da `0318` (normal; fatura de >1 movimento liquidada → compras na data de liquidação;
    aberta → pela fatura; fatura de 1 movimento → compras na data do movimento; item cuja compra é outra fatura sai),
    desde `2024-01-01`; repartida pelas categorias da conta, proporcional ao valor (conta de **soma zero** → cada
    categoria inteira); sem categoria → uma linha sem categoria; cada linha arredondada a centavo, com o resto na última
    categoria (Σ = valor do movimento). Conta bancária como no 9.1. Grupo da categoria pela `dim_categoria` (nome),
    senão pelo `sb_nome`.
  - **Em aberto:** como no 9.1.
  - **Contas a receber:** natureza `credit`, não cancelada, não excluída, com número, vencimento entre `2024-01-01` e o
    fim do ano corrente (SP); `conferido` da conta; `operacao_propria` = nome da operação da conta.
  - **Rateio:** `conta_rateio` (centro de custo) da conta de cada número da sombra da Movimentação, com as mesmas
    regras de `promover_carga_centro_custo` (participantes, normalização do %, partes iguais quando Σ% = 0, resto no
    último centro pela `ordem`, sem rateio → `sem_centro`); nome do centro por `btrim` do `sb_nome` contra
    `centro_custo.nome_monde`.
  - **Fato-sombra:** as regras de `regenerar_fluxo_caixa()` (realizado ≤ hoje SP; movimentação futura e Em aberto como
    previsto; `pos_corte`) sobre as cruas-sombra; `categoria_id` e `conta_bancaria_id` **lidos** das dimensões por nome
    (sem escrever; ausente ⇒ NULL + aviso).
  - **Foto do dia (CR):** as mesmas contagens de `promover_carga_contas_receber`, uma vez por dia SP
    (`ON CONFLICT DO NOTHING`).
- `monde_sb_conferir(p_base)` — só lê; compara o upload com a sombra e devolve contagens + divergentes (até 2.000):
  - `fluxo`: `fato_fluxo` × `sb_fato_fluxo`, **realizado dos meses fechados** dentro da janela do upload, no grão
    mês × categoria × conta bancária, com a diferença atribuída por número (marca `lista_nominal` e `provisoria`); o
    previsto vai só como diagnóstico (o upload congela na hora da carga);
  - `centro`: rateio × rateio-sombra (número × centro × peso) e a DRE por centro (centro × categoria × mês, realizado)
    nos meses fechados da janela do upload de centro;
  - `contas-receber`: título a título (vencimento, liquidação, valor, conferido) e os agregados da foto.
- `monde_sb_conferencia_gravar(p_base, p_resultado jsonb)` — grava a execução e as divergências; a classificação
  (em trânsito × real) fica no TS (M5), com a prova da v6.6.2 (`ct_prova`).

**Fora da 0319:** sombra de Operação (migration própria, após fixar a regra — M4); leitura da chave pelas regenerações
vivas (M6); fila de detalhe de movimentos e carga de nomes (M4, código).

**Prova antes do push:** ensaio em transação revertida contra produção (corpo da 0319 + `monde_sb_regenerar()` +
`monde_sb_conferir` nas três bases), medindo o tempo da regeneração (cabe no tick? — D4) e o resultado contra os números
do 9.1.

### 9.4 Ensaio da 0319 e decisões técnicas que ele gerou (11/12/2026)

Ensaio em transação revertida contra produção (`sonda-v6-6-3/ensaio-0319.mjs`): classificador `aditiva`; grants, RLS e
"nada vivo mudou" ok; **Movimentação: de 100.773 linhas do upload (número × data × categoria), 100.748 iguais ao centavo e 8 a até 2 centavos**; **Em aberto
17.599 de 17.864** no grão da dimensão; rateio-sombra com Σ pesos = 1 em todos os números. Conferências (só leitura):
**fluxo** — 94 número × mês divergentes no realizado dos meses fechados (de 59.985); no grão mês × categoria 3.428 de
3.444 células iguais; no grão com conta bancária a maioria diverge porque a conta ainda é provisória (M4).
**Centro** — 19.009 de 19.913 pares iguais; os divergentes são números cujo centro **mudou no Monde depois do upload de
centro (23/11)** — defasagem, classificada na M5. **Contas a receber** — 37.114 de 37.180 títulos iguais.

- **Custo da regeneração: 77–109 s**, dominado por I/O de disco: `monde.conta` tem 131 MB (o JSON cru, ~1,4 KB por linha,
  fica dentro da linha) num banco com 224 MB de `shared_buffers` e 2 MB de `work_mem`; dar mais `work_mem` não ajudou.
  ⇒ **Decisão técnica:** na Fase A (nada lê a sombra a cada tick) a regeneração roda **1×/dia, logo antes da conferência
  (M5)**; o custo por tick do D4 só existe com a chave LIGADA e fica para a **M6**: projeção estreita e incremental do
  espelho (`monde.conta` tem `atualizado_em`), medida antes de qualquer chave poder ser ligada. O log
  `sb_regeneracao.passos` (ms por passo) é a base dessa otimização.
- **As 5 tabelas derivadas são `UNLOGGED`** (refeitas inteiras a cada regeneração; o passo do fato caiu de ~21 s para
  ~6 s sem WAL). Num crash voltam vazias: a conferência devolve `sem_sombra` e a próxima regeneração as refaz. Fotos,
  nomes, chave, lista nominal, log e conferências continuam LOGGED.
- **Leitura da sombra sob lock consultivo compartilhado** (4017090, o da regeneração): o TRUNCATE não é MVCC-safe; com
  leitor em curso a regeneração sai `pulado`, com regeneração em curso o leitor espera. Vale para o leitor da M6.
- Janela do `fluxo` começa na data exata do 1º movimento do upload.

**`revisor-db` (11/12): APROVADA COM RESSALVAS** — nenhum CRÍTICO/ALTO. Os cinco MÉDIOs foram corrigidos antes de aplicar:
- **M-1** — teto de espera nos locks: o TRUNCATE da regeneração espera no máximo 5 s (`lock_not_available` ⇒ `pulado`,
  motivo `tabela_em_uso`, sem `WHEN OTHERS`); a conferência espera o lock compartilhado no máximo 30 s (estourou ⇒
  `55P03`, o chamador tenta de novo). A regeneração (~75–100 s) **não cabe no gateway HTTP (~100 s)**: na M5 ela roda
  por `pg_cron` direto no banco, nunca por REST.
- **M-2** — categoria citada por uma conta e ausente de `monde.categoria` deixa de sumir (LEFT JOIN; a linha fica com
  nome NULL e é contada em `avisos.categorias_fora_do_espelho`). Hoje: 0.
- **M-3** — a foto diária de Contas a receber guarda `sem_detalhe` (títulos cuja conta ainda não teve o detalhe lido,
  de onde vem o `conferido`) e é refeita na regeneração seguinte do mesmo dia enquanto `sem_detalhe > 0`. Hoje: 0.
- **M-4** — avisos `abertas_sem_detalhe` e `aberto_sem_valor_final` (o título sem valor fica visível na sombra, fora
  do fato). Hoje: 0 e 0.
- **M-5** — `monde_sb_conferencia_gravar` serializada pelo lock 4017091; a resolução compara `ultima_em < agora`.

Ficam para o out-briefing: **B-1** a regra do rateio-sombra difere da viva (soma × máximo; peso por |valor| entre
contas) — documentada, a conferência de centro mede o efeito; **B-3** o CHECK de `sb_fonte` aceita só `upload|api`
(a validação de "pode ligar" é da RPC da M6); **B-4** a conferência não classifica (o TS da M5 classifica, fail-closed);
**B-5** retenção de `sb_cr_foto` (~12 mil linhas/dia), `sb_regeneracao` e `sb_conferencia` sem poda — decidir na M5;
**B-6** passos leem retratos de instantes diferentes (cosmético).

**Aplicada em 11/12** (`db:migrate --aditiva`, backup-gate VERDE 116/116, restore-test ok). Ensaio final antes do push
21/21. Pós-push (REST com `service_role`, `sonda-v6-6-3/pos-push-0319.mjs`) 9/9: nomes carregados (90 contas bancárias,
12 centros, 410 operações); 1ª regeneração real **73,5 s** (A 25,0 s · C 14,6 s · G 10,0 s · E 9,0 s · D 6,9 s ·
B 5,0 s); conferências com a sombra real: **fluxo 20** número × mês divergentes (o upload de Movimentação/Em aberto foi
recarregado às 14:53 UTC, entre o ensaio e o push — os 94 do ensaio eram defasagem do upload anterior), **centro 1.058**
(a defasagem do upload de 23/11, igual ao ensaio), **Contas a receber 117**. Classificação das divergências: M5.

## 10. M4 — desenho (11/12/2026)

A M4 se divide em três partes, nesta ordem: **M4a** alimenta a sombra pelo tick de contas (nomes, conta bancária do
movimento, nomes de pessoa); **M4b** estende o espelho a 10/2022–12/2023 para as contas que o robô cita (D9); **M4c**
monta a sombra de Operação (migration própria) com as 109 vendas ausentes e as comissões em "Sem operação" (D11).

### 10.1 M4a — o que o tick precisa fazer (medido em 11/12, só leitura)

- **Conta bancária do movimento:** 61.671 movimentos desde 2024 sem o detalhe lido — todos LIGADOS a uma conta. A fila
  que a v6.6.2 já tem (`monde_ct_movimentos_sem_detalhe`) só devolve os **soltos**; os ligados nunca eram lidos.
- **Nomes de pessoa (D6):** 7.986 pessoas citadas pelas contas; 1.793 têm nome no espelho de vendas (`monde.pessoa`);
  **6.193 sem nome** (6.070 com conta desde 2024). O `raw` guardado da conta só tem ids; o nome vem do **detalhe da conta**
  (`person {id, name}`), que o transform hoje descarta.
- **Orçamento:** o tick de contas usa 30–52 chamadas (p50 85 s de 230 s) ⇒ ~120 chamadas livres por tick ⇒ os ~68 mil
  detalhes levam **~6 dias**, sem cron novo e sem linha no Histórico. Até lá a linha da sombra segue **provisória** e a
  conferência não a conta como divergência real.
- **Nomes:** o detalhe da conta traz `{id, name}` de pessoa, conta bancária, operação e centro de custo; o detalhe do
  movimento, da conta bancária. O **tipo** da conta bancária (`card_account`, usado na regra do cartão) só vem da lista
  `/accounts` ⇒ lista `/accounts` e `/cost_centers` **1×/dia** (~3 linhas no Histórico por dia). Operações: do relatório
  de vendas por produto (`own_operation`), por SQL. Grupo de categoria: as 135 categorias casam com a dimensão (aviso
  `categorias_sem_dim` = 0) — o grupo pela API fica para quando aparecer categoria nova (o aviso já acusa).
- **Achado:** `monde_sb_nomes_upsert` grava `extra = '{}'` quando o item não traz `extra` — um nome vindo do detalhe
  apagaria o tipo `card_account` vindo de `/accounts`. A 0320 corrige: sem a chave `extra`, o `extra` atual fica.

### 10.2 Migration `0320` (aditiva) — contrato

- `monde.sb_pendencia_tentativa (tipo, id)` — memória de tentativa (`movimento_detalhe` | `pessoa_nome`; motivo
  `nao_encontrado` | `sem_nome` | `erro`): o pendente tentado espera 6 h; com 5 tentativas sai da fila e é contado.
- Índice parcial em `monde.movimentacao (data DESC, id)` onde `detalhe_lido_em IS NULL AND excluida_em IS NULL`.
- `monde_sb_movimentos_pendentes(p_limite)` — movimentos ligados sem detalhe desde 2024 (o início da regeneração), mais
  novos primeiro, fora da espera; devolve também o total pendente e os travados.
- `monde_sb_pessoas_pendentes(p_limite)` — uma conta por pessoa que a **sombra** cita sem nome; idem. Lê a sombra
  (não `monde.conta`): pela conta inteira a fila custava ~18 s por chamada (medido no ensaio, 11/12); pela sombra,
  ~0,1–2,5 s. Como a sombra é refeita por `TRUNCATE`, lê sob o lock compartilhado 4017090 **sem esperar**: com a
  regeneração em curso devolve fila vazia e `ocupada: true` (o tick segue).
- `monde_sb_pendencia_falha(p_tipo, p_ids, p_motivo)` — marca a tentativa.
- `monde_sb_nomes_upsert` (REPLACE, mesma assinatura) — item sem a chave `extra` preserva o `extra` gravado.
- `monde_sb_nomes_operacao_relatorio()` — nomes de operação a partir de `monde.vendas_produto_linha`.

- **Ensaio revertido contra produção (11/12): 24/24** — fila de movimentos 0,8 s (61.672 pendentes); fila de pessoas
  2,5 s a frio (6.017); `ocupada` em 31 ms com a regeneração simulada; `extra` preservado; operações 410, idempotente.

### 10.3 Código (tick de contas, `src/lib/monde/contas/`)

Três passos novos, DEPOIS dos que existem (nunca disputam com a fila de contas nem com os avisos do webhook): **nomes do
dia** (1×/dia SP: `/accounts`, `/cost_centers`, operações) → **pessoas** (até 40 contas por tick) → **detalhe de
movimentos** (até 150 por tick, com o saldo que sobrar). A extração de nomes acontece em todo detalhe de conta e de
movimento lido (também nos passos que já existem). Nome nunca vai a `raw`, erro, log ou `resultado` — só contagens.
Falha em "nomes do dia" espera 2 h antes de tentar de novo (cada página de lista é uma linha no Histórico do Monde). A
conferência (`contas-conferencia`) não grava nomes. Conta que dá 404 no passo de pessoas só marca a pendência; quem
marca a conta como excluída continua sendo a varredura.

### 10.4 M4b — D9: as contas de 10/2022–12/2023 que o robô cita (11/12)

- **Recorte medido:** o robô cita **1.080 números** com liquidação de 24/10/2022 a 31/12/2023 (de 1 a 220 por mês, quase
  tudo em 2023); **49 já estão no espelho**. O arquivo de Contas a receber começa em 01/01/2024.
- **Onde gravar — decisão técnica: no próprio espelho, pelo DETALHE** (não pela lista). Mapa dos consumidores
  (`explorador`, 11/12): gravar pela lista enfileiraria as contas e seguraria o portão de todas as conferências até
  drenar; pelo detalhe a conta é criada sem fila. Com contas liquidadas antes de 2024: Em aberto e Movimentação não as
  veem (só abertas / só pelo movimento); Contas a receber não, porque o arquivo começa em 2024 e o histórico da v6.6.2
  já lista todo crédito com vencimento desde 2024; o passo de referências não segue nada liquidado antes de 2024 (corte
  da 0317); exclusão e poda não tocam contas liquidadas; nenhum alarme conta linhas do espelho. Muda só o aviso
  `categorias_fora_do_espelho` da sombra, se alguma conta antiga citar categoria que a lista de hoje não tem. Uma
  tabela à parte evitaria isso, mas faria a Operação ler duas fontes.
- **Como:** migration `0321` (aditiva) — `monde_sb_operacao_numeros(p_de, p_ate)` devolve os números do robô no
  intervalo (só números, D6). Modo novo da rota, `contas-anterior` (avulso, sob o lock `contas`, sem registro em
  `ingestao.execucao`): lista as liquidadas de cada mês de 10/2022 a 12/2023 (~375 páginas = linhas no Histórico, uma
  vez), lê o detalhe **só** dos números do robô (~1.030, com os nomes) e guarda o cursor em `ct_anterior`. Roda
  supervisionado da máquina local, nas janelas entre os crons de produção, com o prazo de cada chamada cabendo na
  janela.
- **Ressalva (D12):** se a resposta for "todas as operações", o recorte de 2022–2023 fica restrito ao que o robô cita;
  trazer o resto do período custa ~15–18 mil detalhes (o mesmo modo, sem o filtro).

- **Carga D9 CONCLUÍDA (11/12, 16:46 UTC)** pela rota local, nas janelas sem cron: 0 falhas, 0 erros, 0×429. Cobertura:
  os **1.080 números que o robô cita antes de 2024 têm conta no espelho (1.080/1.080)**, todas com liquidação antes de
  2024 e nenhuma excluída — 1.719 contas pré-2024 no espelho (há números com mais de uma conta). O estado `ct_anterior`
  ficou `concluido`; o modo `contas-anterior` não tem mais o que fazer.

### 10.5 M4c — sombra de Operação (11/12)

- **Migration `0322` (aditiva):** `monde.sb_operacao` (formato de `raw.lancamentos_operacao` + rastreio conta/venda/regra),
  refeita por `monde_sb_regenerar_operacao()` (mesmo lock 4017090 da `monde_sb_regenerar`; log próprio em
  `sb_regeneracao_operacao`, porque `sb_regeneracao` é o frescor das outras bases). Universo: contas não excluídas, não
  canceladas, tipo ≠ fatura de cartão, liquidação ≥ 10/2022 (D9) ou em aberto; todas as operações (D12 em aberto).
- **Regras** (grão conta × venda, §9.1): `itens` (venda do item; valor = |valor final| com uma venda, senão |Σ itens|; tipo
  pelo sinal da Σ), `venda_da_conta`, `operacao_da_conta`, `direto_fornecedor` (§8 item 5: `payments` sob `vendor` da venda
  espelhada, Entrada + Saída por venda × dia, descrição "Direto no Fornecedor", sem número, pessoa vazia), e as duas de
  **"Sem operação"** (D7/D11): `sem_operacao_comissao` (toda conta de comissão) e `sem_operacao_itens`. Operação da linha =
  a da venda (chave nova `operation` ou antiga `operation_id`), senão a lida do detalhe (`sb_venda_operacao`), senão a da conta.
- **Venda sem operação NÃO entra** (decisão técnica, medida): incluí-la trazia 46,8 mil linhas / R$ 114,8 mi de vendas
  comuns, que não pertencem à base "lançamentos por operação" — o robô também não as mostra. Fica contada em `avisos`.
- **Vendas ausentes do espelho de vendas:** 852 vendas citadas por contas (mesma empresa, fechadas — buraco do espelho de
  vendas, fora do escopo). A regeneração grava a lista (`sb_venda_ausente`); o tick lê o detalhe de até 20 por vez
  (`passoVendasAusentes`) e grava só venda → operação em `sb_venda_operacao`. Venda ausente nova entra na fila na próxima
  regeneração. ~852 × 1,3 s ≈ 18 min de API, ~43 ticks.
- **Ensaio revertido contra produção (11/12, 28/29):** regeneração 47 s, idempotente (hash igual em retrato fixo);
  operação igual em **99,96%** e valor igual em **98,6%** dos pares casados (2024+); "Direto no Fornecedor" **98,1%** das
  linhas do robô iguais (R$ 36,6 de 37,9 mi); fila 1,0 s (antes 19 s frio, lendo `monde.conta`). Pares do robô 2024+ com
  par: 84,75% — o resto são as vendas ausentes (780 pares, R$ 17,8 mi, que a fila resolve), as comissões (3.668 pares,
  D11), 118 pares de tipo trocado (os 0,4% do §9.1, R$ 3,4 mi) e 3 contas ausentes.
- 🔴 **Pergunta ao Yan (escopo da D11):** a D11 foi decidida sobre as comissões que o robô cita (274 contas, R$ 0,89 mi;
  atribuídas R$ 0,67 mi desde 2024). A API não separa comissão de venda de operação da de venda comum: **todas** as
  comissões desde 2024 são 679 contas, **R$ 2,81 mi**. A sombra segue o texto da D11 (todas em "Sem operação"); a
  alternativa é deixá-las fora até o Monde trazer o vínculo.
- **Revisões (11/12).** `revisor-db` na 0322: aprovada com ressalvas, sem CRÍTICO/ALTO. Corrigido antes de aplicar:
  `direto_fornecedor` em `abs()` (o robô não tem valor negativo — 0 em 43.867 linhas; a direção é o tipo), flag `sob`
  sem NULL, nota do DOWN (`sb_venda_operacao` guarda leitura da API) e aviso novo `contas_sem_detalhe` ("ainda não
  lido" ≠ "fora da base"). `revisor` no tick: 1 ALTO corrigido — na carga D9 (`contas-anterior`), falha de detalhe
  sumia (a carga não enfileira, e a marcação de falha só age na fila): agora a página com falha **não avança o estado**
  e devolve erro (fail-closed); estado inválido vira erro em vez de recomeçar de 10/2022 calado. MÉDIOs corrigidos no
  passo de vendas ausentes: lê também a chave antiga `operation_id` (como o SQL) e grava o nome da operação ANTES da
  venda (nome que falha deixa a venda na fila, com tentativa).
- **Requisitos que ficam para a M5/M6** (achados do `revisor-db`): a conferência/promoção da Operação reprova se a
  regeneração "encolher" (`linhas_venda_sem_operacao` fora da faixa medida, ou nenhuma linha) — a regeneração devolve
  `ok` mesmo se a API mudar o formato de `operation`; o cron da regeneração de Operação não pode coincidir com o da
  `monde_sb_regenerar` (mesmo lock — uma sairia `pulado`) nem cair em minuto múltiplo de 15.
- **APLICADA 11/12 (~16:23 UTC)**, gate verde. Pós-push 10/10: 1ª regeneração real em **32 s** — 41.811 linhas,
  R$ 142,0 mi (itens 35.809; Direto no Fornecedor 4.336 / R$ 51,3 mi; Sem operação 757 / R$ 3,13 mi, das quais 733
  comissões / R$ 3,0 mi); fila de vendas ausentes **854**, lida em 1,2 s; recusas 22023 do upsert, da fila e da
  `pendencia_falha`. A fila drena pelo tick (20 vendas por tick, ~43 ticks) — que só roda o código novo depois do merge.

## 11. M5 — desenho (11/12/2026)

Mapa da v6.6.2 levantado em 11/12 (só leitura). Três restrições mandam no desenho: (1) processo novo no vigia exige
ampliar dois CHECKs e a lista de `ingestao_execucao_abrir` — **destrutiva**, ato do Yan; (2) a prova "mudou depois do
upload" (`monde.ct_prova`) não é executável por `service_role`; (3) nenhum cron atual chama função SQL direto. Tempo
medido das conferências hoje (REST): fluxo 13,6 s, centro 7,1 s, Contas a receber 2,5 s.

**Decisões técnicas**
- **Regenerações por `pg_cron` direto no banco** (sem rota, sem gateway): `monde_sb_regenerar()` às **03:13 UTC** e
  `monde_sb_regenerar_operacao()` às **03:19 UTC** (00:13/00:19 em SP; minutos livres no mapa do ADR-0187 e distintos —
  mesmo lock 4017090), com nova tentativa às 04h e 05h **só se a do dia (SP) ainda não saiu `ok`**, e
  `statement_timeout` explícito no comando. Nascem LIGADAS: escrevem só nas tabelas-sombra.
- **Conferência diária = passo do modo `contas-conferencia`** (cron :05 de hora em hora, já vigiado — sem processo novo e
  sem destrutiva). O passo roda quando há regeneração mais nova que a última conferência da sombra (na prática às 04:05
  UTC); erro do passo vai ao resultado da execução. As quatro bases: `fluxo`, `centro`, `contas-receber` (RPC da 0319) e
  `operacao` (RPC nova).
- **Classificação** (a da v6.6.2, reaproveitada — `conferencia.ts`/`api-conferencia.ts`): lista nominal → `lista_nominal`
  (não conta — D2); conta bancária ainda não lida → `provisoria`; item de grão agregado (DRE por centro, operação × tipo ×
  mês) → `agregado`; comissão na Operação → `sem_operacao` (D7/D11, sem alarme); alteração conhecida depois do upload
  (prova no banco por RPC nova que embrulha `ct_prova`) → `em_transito`; o resto passa pela releitura do detalhe e
  `/logs` sob o lock, com teto diário — mudou depois do upload ⇒ `em_transito` (e a alteração é registrada); prova
  negativa completa ⇒ `real`; sem prova ⇒ `nao_classificada`, que vira `real` na 3ª execução (regra do ADR-0187 item 4).
- **Alarmes de estado (só notificam ao abrir):** divergência `real` numa base (chave por base); regeneração parada
  (mais velha que 26 h); sombra que **encolheu** (contagem de uma tabela-sombra < 90% da regeneração anterior, ou zero;
  na Operação também `linhas_venda_sem_operacao` > 120% — requisito do `revisor-db`, §10.5). "Sem operação" contada,
  sem alarme (D7).
- **Conferência de Operação** (`monde_sb_conferir_operacao`): só operações que o robô conhece (D12 em aberto); meses
  fechados em relação ao upload do robô; grão número × mês (valor com sinal pelo tipo) + agregado operação × tipo × mês
  (critério "ao centavo" do D2); pagamentos Direto no Fornecedor por venda × mês; "Sem operação" e o que está fora do
  robô só contados.
- **Retenção (B-5):** `sb_regeneracao*` e `sb_conferencia` crescem poucas linhas por dia — sem poda. 🔴 **`sb_cr_foto`
  (~12 mil linhas/dia) depende da decisão de retenção da foto de Contas a receber, que é do Yan** (a mesma pendente desde
  a v6.5.0, inv. 8) — registrada, sem poda nesta versão (poda por `DELETE` é destrutiva).

**Migration `0323` (aditiva):** os dois jobs; `monde_sb_conferir_operacao()`; `monde_sb_prova(p_base, p_numeros)`
(`SECURITY DEFINER`, só números e ids — D6); `monde_sb_saude()` (últimas regenerações e conferências); `CREATE OR
REPLACE monde_sb_conferencia_gravar` a partir do catálogo vivo (base `operacao`, classes `agregado`/`sem_operacao`,
promoção da 3ª execução, contagem por classe no retorno).
**Código:** `src/lib/monde/contas/conferencia-sombra.ts` (+ testes), o passo no modo `contas-conferencia` da rota e o tipo
de alarme novo (união do e-mail, ramo em `comoAlarmeIngestao`, template).


### 11.1 Ensaio da 0323, revisão e o que mudou no desenho (11/12)

**Ensaio revertido contra produção (`ensaio-0323.mjs`, 42/42):** aditiva; ACL; t_upload das 4 bases; jobs ativos com o
`statement_timeout` no comando; guarda "já regenerou hoje (SP)" pula em 26–34 ms; sem regeneração no dia o comando
regenera a Operação (48 s); `monde_sb_conferir_operacao` em **2,3 s**; prova de 964 números em 2,1 s; promoção da 3ª
execução, zera com outra classe, resolução respeita truncado e não-ok; D6 (nenhum nome de operação no resultado).

**`statement_timeout` no comando do cron (ALTO do `revisor-db`) — provado:** PG 17.6, `cron.use_background_workers =
off` (o pg_cron manda o comando por libpq, mensagem simples com vários statements). Com a sessão em 1 s,
`SET statement_timeout='10s'; SELECT pg_sleep(3)` terminou em 3,1 s; com `SET '2s'; pg_sleep(4)` caiu em 2,07 s (57014).
O default do banco é 120 s — sem o `SET` a regeneração (75–110 s) ficaria no limite (`m5c-timeout-multi.mjs`).

**O que a 1ª conferência real da Operação mostrou (janela 2022-10..2026-10, `m5d`–`m5i`):**
- Casar operação por **nome** é frágil: o robô tem 238 ids = 238 nomes, mas 1 operação renomeada (18 linhas,
  R$ 385 mil) cairia em "fora do robô". **Passa a casar por id.** Os R$ 26,6 mi "fora do robô" são 164 operações que o
  robô não tem — é a D12, não erro de chave.
- Grão número × mês: 93,7% das células iguais. Das 1.113 divergentes fora comissão, **819 (R$ 8,9 mi de R$ 9,4 mi)
  são números cuja conta cita venda ainda não lida** (fila `sb_venda_ausente`, 873 vendas; só o tick depois do merge a
  esvazia). A sombra sabe que está incompleta ali ⇒ **`provisoria`**, sem alarme. Comissão (356 células) ⇒
  `sem_operacao` (D11).
- Resíduo: ~255 células com um número, uma venda, uma conta. Em 241 o robô usa `valor` e a sombra `valor_final` — mas
  em TODO o upload, onde os dois diferem, o robô usa `valor_final` em 22.004 contas e `valor` em só 292, e a liquidação
  é a mesma nos dois lados. **Não é trânsito, é regra:** a amostra de `/logs` (12 contas, 12 chamadas GET, sem linha no
  Histórico) não mostrou nenhuma alteração depois do upload, e o **tipo da conta** separa os dois grupos — onde valor ≠
  valor final, `vendor_standalone` 150/0, `vendor_invoice` 104/1, `customer_invoice` 36/0 usam `valor`; `sale_payment`
  2/21.994 usa `valor_final` (`m5j`, `m5k`). A Análise de Operações mostra conta avulsa/fatura pelo valor ORIGINAL e
  conta de venda pelo valor final. **Regra levada à sombra (0323 §4-bis, `valor_robo`):** simulação revertida
  (`m5m`) — somem 240 divergências número × mês e 95 do agregado, **nenhuma nasce**; não provisórias 651 → 411
  (R$ 1,28 mi → R$ 0,97 mi). Dos 410 números que sobram: 356 comissão (`sem_operacao`, D11), 3 sem conta, 6 alterados
  depois do upload (trânsito) e **45 para a Fase B** — cabe no orçamento diário.
- O agregado operação × tipo × mês fica em 60% de igualdade porque herda tudo acima; classe `agregado`, sem alarme.

**Correções que a revisão e o ensaio pediram (feitas):**
- **0323:** casar por id; `provisoria` por número com venda pendente; teto POR GRÃO (o agregado ocupava 1.036 das
  2.000 vagas e deixava a lista truncada para sempre, o que desliga a resolução); contador zera na resolução e quando
  a chave volta; **só a tentativa conta para a 3ª execução** (`prova_tentada`) — o orçamento diário da Fase B (~54
  chamadas em 70 s) não alcança centenas de itens, e "não deu tempo" não é "sem prova"; `nao_classificada` não rebaixa
  um `real`; `reais_sem_prova` no retorno; DOWN na ordem certa.
- **TS:** reprova que falha não vira `real` (ALTO do `revisor`); `t_upload` mudou no meio ⇒ base `pulado`; prazo da
  Fase B limitado ao `maxDuration` (pula a Fase B, base segue devida, se faltar tempo); falha por base; o aviso
  `linhas_venda_sem_operacao` sai do "encolheu" (varia com a fila de vendas pendentes — não é encolhimento); "parada"
  em 28 h.

### 11.2 Aplicação da 0323 e o que fica registrado (11/12)

- **Revisão, 2ª rodada (contexto limpo):** `revisor-db` aprovou com ressalvas, sem CRÍTICO ou ALTO. Os dois MÉDIOs
  foram fechados:
  - `valor` nulo cai em `valor_final` (`COALESCE`; 0 contas com `valor` nulo hoje);
  - linha do upload sem `operacao_id` sai da comparação e é só contada (`upload_sem_operacao_id`; 0 de 43.867 hoje).

  O `revisor` aprovou o TS com ressalvas, e todos os itens foram fechados:
  - o ALTO: `prova_tentada` só com resposta LEGÍVEL. Busca, releitura ou `/logs` que falhou não conta para a 3ª
    execução; senão viraria `real` falso e mudo;
  - os MÉDIOs:
    - exceção ao aplicar o alarme depois do `gravar` vai ao pendente;
    - o `t_upload` do conferir da Operação é amarrado ao da prova;
    - pendente `abrir` com mais de 26 h é descartado.
- **Ensaio revertido final: 48/48.** Gates: tsc 0, lint 0, 472 testes da área.
- **0323 APLICADA (11/12, 17:28 UTC)**, `db:migrate --aditiva`, backup-gate VERDE
  (`~/wt-finance-backups/2026-12-11-pre-migration-172830`). Verificação REST com `service_role`:
  - `monde_sb_saude` 200;
  - `monde_sb_conferir_operacao` 200 em 6,6 s, ainda sobre a sombra de 09/12 com a regra antiga;
  - `monde_sb_prova` 200, e 400/22023 com base inválida.

  Os 2 jobs estão ativos (`13 3,4,5`, `19 3,4,5` UTC). Baseline e `database.ts` foram regenerados. A 1ª regeneração
  agendada roda às 00:13/00:19 (horário de São Paulo) de 12/12, antes do merge, e só escreve nas tabelas-sombra.
- **Para o out-briefing (MÉDIO/BAIXO registrados, sem correção nesta missão):**
  - `promovidas` conta repetição de chave num mesmo lote (só contagem; o TS manda chave única por base);
  - a foto de Contas a receber das 00:13 SP não é refeita no mesmo dia pelo cron (a guarda é por dia SP);
  - nas bases da 0319, o `monde_sb_conferir` não devolve `t_upload`. Um upload novo entre o conferir e a 1ª prova só
    é pego na reprova;
  - item sem número nunca é promovido (divergência real sem número fica em `nao_classificada`, sem alarme);
  - retentativa da regeneração às 05:13 depois de uma conferência às 04:05 torna a base devida de novo no mesmo dia (2
    execuções no dia);
  - espelho lido antes do upload com `/logs` limpo conta como tentativa (mesma regra da v6.6.2, ADR-0187);
  - `monde_sb_conferir_operacao` leva 7–11 s frio, porque `monde.conta`/`conta_item` não têm índice em `venda_id`
    (CTE `pv` ~3 s). Cabe no `maxDuration`; índice fica como melhoria;
  - o ensaio consumiu ids de `sb_conferencia` (sequência não volta no ROLLBACK; tabela interna);
  - fixtures xlsx ausentes na worktree derrubam 6 arquivos de oráculo no `npm test` (pré-existente, ambiente).

## 12. M6 — desenho (11/12/2026)

A M6 tem quatro entregas: chave por base (toda desligada), carimbo da D3, custo por tick (D4) e guarda "encolheu" na
promoção. Vai em três partes, cada uma com commit próprio: **M6a** (custo por tick, migration `0324`), **M6b** (chave e
promoção, migration `0325`) e **M6c** (carimbo na UI, só código).

### 12.1 Medições (11/12, SÓ LEITURA; scripts `m6a`–`m6f` na sonda)

- **Carimbos:** 14 pontos de chamada, todos pelo componente único `UltimaAtualizacao`, com quatro semânticas:
  - `max(carregado_em)` da crua: DRE "Caixa", Marketing e o painel de upload;
  - `concluido_em` da carga aplicada: Fluxo "Movimentação"/"Em aberto", DRE "Centro de custo" e Weddings "Operações";
  - `gravado_em` da foto: Geral "Contas a receber";
  - `max(gerado_em)` do fato: Geral "Caixa".

  O componente não tem variante "HH:MM".
- **Leitores das cruas fora das regenerações:** quase todos só para carimbo (`status_*`, `ultimaCarga` do Marketing,
  anos e carimbo da DRE por centro). As exceções são `get_geral_recebiveis`, que lê a posição atual de Contas a receber
  direto da crua, e as `ingestao_*`, que são do caminho do upload.
- **Custo da regeneração:** o disco frio de produção lê a ~7–10 MB/s (1ª varredura de `monde.conta` 19 s, 2ª 7 s,
  3ª 1 s). `monde.conta` tem 142 MB de heap, e o JSON cru é 1,36 de 1,66 KB por linha. O passo C (14,6 s) é leitura
  aleatória do heap pelo índice de vencimento (11.345 páginas do disco para 37 mil linhas). A regeneração-sombra usa
  **18 colunas tipadas** de `monde.conta` e nenhum JSON dela. A de Operação lê o JSON de `monde.venda` (`operation`,
  `payments`) no TOAST (~123 MB).
- **Escritores do espelho:**
  - `monde.conta` é gravada por `monde_ct_contas_lista_upsert` (`atualizado_em` sobe quando o hash da lista muda) e por
    `monde_ct_contas_detalhe_upsert` (sobe sempre, inclusive na exclusão);
  - `monde.venda` é gravada só por `monde_ingest_promover` (`raw_hash`, `sincronizado_em`).

  Não há gatilho. Mudam ~6,4 mil contas e ~125 vendas por dia.
- **Tick de contas:** p50/p95 de 227/229 s; termina por volta de :13:47 nos ticks de :10/:25/:40/:55.

### 12.2 Decisões técnicas

1. **Custo por tick = projeção estreita do espelho**, LOGGED: `conta` sem o JSON, e `venda` com a operação e os
   pagamentos a fornecedor já extraídos. O próprio ciclo a mantém: incremental por marca d'água com 1 h de
   sobreposição, e completa 1×/dia como rede. O espelho vivo não ganha gatilho (gatilho que falha derrubaria o tick).
2. **Ciclo da sombra a cada tick:** job `pg_cron` `monde-sb-ciclo` nos minutos **14, 29, 44 e 59**, logo depois do tick
   de contas. Nenhum cron do mapa do ADR-0187 usa esses minutos, e o ciclo não chama a API nem pega o lock dela, só o
   4017090. A cada execução ele:
   - sincroniza a projeção;
   - regenera se a 1ª regeneração do dia (SP) ainda não saiu `ok` ou se o espelho mudou desde a última;
   - senão, sai `sem_mudanca`.

   Os dois jobs diários da 0323 ficam **inativos** (`cron.alter_job`, reversível). A cadência só se confirma depois de o
   ensaio medir o ciclo frio e quente. Teto: 30 s quente; acima disso, cadência horária e registro ao Yan (D4).
3. **A conferência segue DIÁRIA:** a base fica devida quando não teve conferência hoje (SP) e já teve regeneração ok
   hoje (SP). Sem isso, a regeneração por tick faria a conferência rodar de hora em hora, e a regra da 3ª execução
   (ADR-0187 item 4) passaria a valer em 3 horas.
4. **A chave é seletor de LEITURA, e o upload vira fallback dormente** (molde do ADR-0151). O upload continua gravando as
   cruas e o derivado dele, e continua sendo o oráculo da conferência depois da troca. Com `api`, a tela lê o que o
   espelho produziu. Voltar a `upload` é instantâneo, porque as cruas do upload ficam intactas.
5. **O que a tela lê em modo `api` mora em tabelas LOGGED `monde.api_*`**, cópias da sombra feitas pela **promoção**.
   As `sb_*` não servem para isso: são UNLOGGED e truncadas (num crash voltam vazias), e um leitor bloquearia a
   regeneração. A promoção só roda para base com chave `api`; com tudo desligado, o custo é zero.
6. **Guarda "encolheu" na promoção:** se a contagem da sombra ficar abaixo de 90% da última promovida (na 1ª vez, da crua
   do upload) ou for zero, a base **não é promovida**. Fica a cópia anterior, `sb_promocao.situacao` vira `encolheu` e o
   alarme de estado da M5 abre.
7. **Onde a chave atua:**
   - **Movimentação e Em aberto:** dentro de `regenerar_fluxo_caixa()`, com cada fonte lida por uma visão com filtro
     pela chave (`monde.vw_fonte_*`). A função continua a única escritora de `fato_fluxo` (os ~20 leitores ficam
     intocados) e do auto-sync das dimensões. O risco 5 do §5 (fato misto) fica resolvido por base.
   - **Operação:** a derivação do fato sai de `promover_carga_operacao` para
     `analytics.derivar_fato_lancamento_operacao()`, com o mesmo SQL e a fonte pela visão. Chamam-na a promoção do
     upload, a promoção da API e a troca de chave.
   - **Centro de custo e Contas a receber** (poucos leitores): visões "vigentes" lidas por `dre_caixa_centro_nucleo` e
     `get_geral_recebiveis`. As promoções do upload ficam intocadas.
   - **Fotos de Contas a receber em modo `api` (D5):** a série junta as fotos do upload anteriores à data da troca e as
     fotos diárias do espelho a partir dela, com id sintético por data.
8. **Trocar a chave é ato do Yan**, por script com `service_role`, pela RPC `monde_sb_fonte_definir` (B-3):
   - para `api`, exige `monde_sb_pode_ligar` (critério D2) e faz cópia e derivação na mesma transação;
   - para `upload`, rederiva das cruas.

   `p_forcar` só vale com motivo, que fica registrado: ligar fora do critério é decisão do Yan.
9. **O carimbo (D3) é resolvido no TS.** A RPC `fonte_bases()` (qualquer usuário ativo) devolve, por base, a fonte e a
   hora do espelho da última promoção ok (`espelho_ate` = início da regeneração promovida). Com `api`, o carimbo da base
   vira "Atualizado às HH:MM · API Monde" (com a data junto, se não for hoje); com `upload`, fica o de hoje. O "Caixa"
   da Geral e da DRE segue a Movimentação.

### 12.3 M6a — migration `0324` (aditiva), contrato

- `monde.sb_conta`: as 18 colunas que as regenerações leem de `monde.conta` + `atualizado_em`, PK `id`.
- `monde.sb_venda`: `id`, `venda_numero`, `sale_id`, `status`, `status_raw`, `operacao_raw` (a expressão de operação que
  a 0322 usa), `pagamentos` (o `payments` só quando a regra da 0322 o usa, senão NULL) e `raw_hash`.
- Índice em `monde.conta (atualizado_em)`.
- `monde_sb_projecao_sincronizar(p_completa boolean)`:
  - incremental: contas com `atualizado_em` ≥ (marca − 1 h) e vendas com `raw_hash` diferente; upsert só quando a linha
    muda (`IS DISTINCT FROM`);
  - completa: tudo, e apaga da projeção o id que saiu do espelho.

  Devolve contagens e ms.
- `CREATE OR REPLACE` de `monde_sb_regenerar()` e `monde_sb_regenerar_operacao()` a partir do catálogo vivo:
  `monde.conta` vira `monde.sb_conta`, e o JSON de `monde.venda` vira `monde.sb_venda`. A **saída é idêntica** (prova
  por hash das tabelas-sombra, antigo × novo, na mesma transação revertida).
- `monde_sb_ciclo()`: `pg_try_advisory_xact_lock(4017090)` (ocupado ⇒ `pulado`). Faz a sincronização (completa na 1ª
  do dia SP) e decide a regeneração pela marca do espelho. A marca é o máximo de `sb_conta.atualizado_em`,
  `monde.movimentacao.atualizado_em`, `monde.sb_nome.atualizado_em` e da fila de vendas, contra a gravada na última
  regeneração. Depois regenera as duas sombras e grava o log `monde.sb_ciclo`. A promoção (M6b) entra aqui.
- Job `monde-sb-ciclo` (`14,29,44,59 * * * *`), com `SET statement_timeout` no comando (molde da 0323). Os jobs
  `monde-sb-regenerar` e `-operacao` passam a inativos.
- **TS:** `conferencia-sombra.ts` passa ao critério diário (decisão 3), com teste.

### 12.4 M6b — migration `0325` (aditiva), contrato

- `monde.sb_fonte_de(p_base) RETURNS text STABLE` (base sem linha ⇒ `upload`).
- Cópias LOGGED `monde.api_movimentacao`, `api_aberto`, `api_contas_receber`, `api_centro_custo_rateio` e
  `api_operacao`, no formato das `sb_*`. Log `monde.sb_promocao` (base, situação, linhas, linhas antes,
  `espelho_ate`, regeneração de origem, detalhe).
- Visões, sem grant a `anon`/`authenticated`:
  - fonte: `monde.vw_fonte_movimentacao`, `vw_fonte_aberto` e `vw_fonte_operacao` (crua quando `upload`, cópia `api_*`
    quando `api`; `UNION ALL` com filtro pela chave sem coluna, que vira one-time filter);
  - vigentes: `financeiro.vw_centro_custo_rateio_vigente`, `vw_contas_receber_vigente`, `vw_cr_foto_carga_vigente` e
    `vw_cr_foto_vigente`.
- `CREATE OR REPLACE` do catálogo vivo:
  - `regenerar_fluxo_caixa` (fontes pelas visões);
  - `promover_carga_operacao` (a derivação passa a ser um `PERFORM`/contagem da função nova);
  - `financeiro.dre_caixa_centro_nucleo` (rateio e `anos_com_centro` pela chave);
  - `get_geral_recebiveis` (posição e fotos pelas visões vigentes).

  Com toda chave em `upload`, a **saída é idêntica** (ensaio antes × depois, chave a chave).
- `monde_sb_promover()`, chamada pelo ciclo depois de uma regeneração ok: guarda "encolheu", cópia e derivação, por
  base com chave `api`.
- `monde_sb_pode_ligar(p_base)`: devolve o critério D2 com as evidências. A RPC conta as conferências diárias dos
  últimos 14 dias (SP), a divergência `real` fora da lista nominal vista na janela e a última conferência sem classe
  além de `em_transito`/`lista_nominal`. Bases e conferências que valem:
  - Movimentação: sombra `fluxo` + espelho `movimentacao` da v6.6.2, e 0 linhas provisórias;
  - Em aberto: espelho `aberto`;
  - Contas a receber: sombra + espelho;
  - Centro de custo: sombra `centro`;
  - Operação: sombra `operacao`, e reprova enquanto a D12 estiver aberta.
- `monde_sb_fonte_definir(p_base, p_fonte, p_motivo, p_forcar)` (só `service_role`).
- `fonte_bases()` (`exigir_acesso` de usuário ativo) e o script `scripts/monde/fonte-base.mjs`, que mostra o critério
  sem `--aplicar`.

### 12.5 M6c — carimbo (D3), só código

`UltimaAtualizacao` ganha o modo `fonte="api"`, que renderiza "<Base> · Atualizado às HH:MM · API Monde" (com
"em DD/MM às" se não for hoje em SP). Um helper de servidor lê `fonte_bases()` uma vez por requisição. Os carimbos das
5 bases (DRE "Caixa"/"Centro de custo", Fluxo "Movimentação"/"Em aberto", Geral "Contas a receber"/"Caixa", Marketing,
Weddings "Operações") passam pelo helper. O painel de upload mostra "Fonte vigente: API Monde" na base ligada. Com
toda chave em `upload`, o render é idêntico ao de hoje (teste).

### 12.6 Provas

- **Ensaio 0324**, numa transação revertida e num único retrato: as sombras com a regeneração antiga e com a nova saem
  com o mesmo hash, e o ciclo é medido frio e quente.
- **Ensaio 0325:**
  - com toda chave em `upload`, as saídas de `regenerar_fluxo_caixa` (hash do fato), `get_dre_caixa_centro_rateio`,
    `get_geral_recebiveis` e da derivação de Operação ficam idênticas antes e depois;
  - com a chave `api` ligada **dentro** da transação: a promoção, os totais contra a sombra, a guarda "encolheu" (sombra
    zerada ⇒ não promove), a volta a `upload` restaurando o hash original e o custo do ciclo com promoção.
- `revisor-db` antes de cada aplicação; `revisor` e `verificador-visual` (carimbo) no fim.


### 12.7 Aplicação da 0325 e o incidente que mudou o ensaio (11/12 → 14/12)

- **11/12, ~20:00–21:48 UTC — produção fora do ar** por causa do ensaio v2 (transação única com as 5 bases): a sessão
  ficou presa no ROLLBACK, o banco parou de atender e só voltou com o restart pelo Yan. Disco não encheu ⇒ I/O esgotado
  por dois ensaios pesados seguidos (~800 MB de WAL cada). Regra que fica: **ensaio revertido em produção é por base, em
  transação curta, com timeout curto, um por vez e fora do horário de uso.**
- **14/12, ensaio v3** (`ensaio-0325-v3.mjs`, 30 s, 10/10): com tudo em `upload` nada muda; o corpo novo de
  `regenerar_fluxo_caixa` custa 22,9 s / 113 MB de WAL por upload, dos quais o `DELETE` no lugar do `TRUNCATE` é 2,5 s /
  16,8 MB. **0325 aplicada às 09:21 UTC** (backup-gate verde); REST, baseline, tipos, contrato e allowlist conferidos.
- O que a chave `api` faz com uma base de verdade (promoção a cada hora, guarda "encolheu", custo) fica para o ensaio
  por base que precede cada ligação — ato do Yan, fora desta versão (§7), e depende da decisão de custo (D4).

## 13. M7 — medição real sombra × upload (14/12/2026, SÓ LEITURA)

Script `m7e-medicao.mjs` (conexão travada `READ ONLY`; log `m7e-medicao-2026-12-14.log`). São as RPCs de conferência
**sem** a classificação por API (releitura do detalhe e `/logs`), que é do passo diário da rota e só roda depois do
merge — rodar a rota local abriria alarme de produção. Sombra de 14/12 05:14 UTC contra o último upload de cada base.

| Base (grão, janela) | Último upload | Divergências | Já explicadas pelo grão/regra | Soma \|dif.\| |
|---|---|---|---|---|
| Fluxo — Movimentação (número × mês, 01/2024–11/2026) | 11/12 | **31** | 9 lista nominal (D2) + 15 provisórias | R$ 36,3 mil |
| Centro de custo (2026) | **09/11** | 1.073 | 937 no rateio (922 provisórias, R$ 79) + 136 na DRE por centro (agregado) | R$ 338,4 mil (DRE) |
| Contas a receber (título, 2024–2026) | 08/12 | 157 | — (campos: liquidação/vencimento/conferido) | R$ 432,1 mil |
| Operação (número × mês, 10/2022–10/2026) | 24/11 | 1.234 de 23.756 células (94,8% iguais) | 817 provisórias; 1.018 só no upload, 30 só na sombra | — |

Leitura: o fluxo, com upload de 3 dias, sobra **7** divergências fora de regra em ~100 mil linhas — o que a classificação
por API deve mostrar como alteração depois do upload. Centro de custo e Operação estão com upload **velho** (35 e 20
dias): a diferença é dominada pelo que mudou depois, e o "só no upload" da Operação inclui as vendas que ainda não estão
no espelho (fila de vendas ausentes, ~850 em 11/12). Fora do robô (D12) R$ 27,1 Mi em 186 operações e "Sem operação"
R$ 3,3 Mi em 767 linhas — contados, sem alarme (D7/D11). **O critério D2 (2 semanas de conferência limpa) começa a contar
no merge**, quando o passo diário passa a classificar e gravar; `monde_sb_pode_ligar` hoje responde `pode: false`
(0 dias de conferência).
