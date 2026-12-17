# JANUS · Briefing v6.6.4 — Fonte API, etapa 4: Demonstrativo pela API — **APROVADA**

> **Status: APROVADA em 17/12/2026** — o Yan respondeu D1–D9 (§4-bis, que **vale sobre o §4**; o §4 fica como registro
> da proposta escrita pelo agente em 16/12). Divergem da recomendação: **D3** (tudo pela API), **D4** (manter o texto do
> carimbo), **D7** (leitura a cada hora) e **D9** (aceitar e esperar o upload). **Checkpoint:** se a leitura horária da
> D7 não couber no orçamento da API, o número volta ao Yan antes de implementar a carga (§4-bis, D7).

**PATCH** da série "Fonte API" (v6.6.0 Vendas → v6.6.2 espelho de contas → v6.6.3 bases financeiras → **v6.6.4
Demonstrativo** → v6.6.5 Pessoas → v7.0.0 desliga uploads) · **Base:** `main` (v6.6.3 mergeada em 16/12, PR #323) ·
**Branch:** `feat/v6-6-4-fonte-api-demonstrativo` · **Migrations:** a partir de `0326` (conferida no remoto em 16/12;
banco na 0325) · **ADR:** `0189` (conferido em 16/12) · **Rota A**.

*Quarta etapa para aposentar as planilhas: o Demonstrativo de Resultado por competência passa a poder vir da API do
Monde em vez do upload. Primeiro em sombra, conferido todo dia contra o upload no grão que a DRE por competência lê;
depois trocando a fonte por chave reversível. Inclui a correção da regra `itens` da sombra de Operação (decisão de 16/12).*

Referências obrigatórias:
- `docs/investigacoes/2026-11-24-demonstrativo-via-api-monde.md` — a regra de remontagem (§2.1 bloco da venda, §3.1
  bloco de categorias), a rodada de 02/12 (§6a) e o que ficou não verificado (§7).
- Briefing, out-briefing e ADR-0188 da v6.6.3: sombra, chave `monde.sb_fonte`, conferência diária, carimbo D3, ciclo
  horário (`monde-sb-ciclo`) e a regra de ensaio do incidente de 11/12.
- `docs/WORKING-CONTEXT.md`, seção "Próxima — v6.6.4": a especificação da correção `itens`.
- ADR-0170 (DRE por competência, de-para por Grupo + Descrição), ADR-0171 (ponte competência × caixa).
- Sonda desta proposta (fora do repo, SÓ LEITURA, sem nome de pessoa): `~/projects/relatorios-janus/sonda-v6-6-4/`
  (`b664a`–`b664j`); os números do §2 saem deles.

---

## 1. Já decidido pelo Yan (embutir, não rediscutir)

- **Roteiro (03/12):** etapa 4 = "Demonstrativo remontado sobre o espelho de contas".
- **Correção da regra `itens` da sombra de Operação entra nesta versão (16/12).** Achado da 1ª conferência da v6.6.3
  (conta 144291): com uma venda só nos itens, a sombra usa a conta inteira mesmo quando há item sem venda; o robô grava
  só os itens da venda. Especificação e prova no WORKING-CONTEXT (seção "Próxima — v6.6.4").
- **Protocolo da série (D2 da v6.6.3, 11/12):** uma base liga depois de **2 semanas** de conferência diária sem
  divergência real nova **e** sombra igual ao upload ao centavo nos meses fechados; só "em trânsito" é tolerado.
  Ligar é **ato do Yan, fora de versão** (D1 da v6.6.3). O §4 pergunta se isso vale igual para o Demonstrativo (D2).
- **Invariantes da série:** só `GET` na API; chave nunca no cliente; webhook é ato do Yan; destrutiva só pelo Yan em
  TTY; ensaio que escreve muito em produção vai **por base, curto, à noite, um de cada vez** (incidente de 11/12).

## 2. Evidência medida em 16/12 (SÓ LEITURA)

**Oráculo:** o upload do Demonstrativo de **16/12 às 19:25 UTC** (`raw.demonstrativo_competencia`, 3.615 linhas,
01/2024 → 12/2026, 138 contas em 16 grupos). O espelho de contas estava em dia (tick de 15 min + webhook).

**Bloco de categorias (14 dos 16 grupos)** remontado de `monde.sb_conta` + `monde.conta_categoria` +
`monde.categoria`, com a regra **congelada** do estudo (§3.1: eixo pela emissão; conta cancelada ou excluída fora;
categoria de repasse fora; sinal pela natureza; "Comissão", "Reembolso Fornecedor - C" e "Reembolso / Carta de Crédito"
fora de `customer_invoice`, `vendor_invoice` e `vendor_standalone`):

- **3.058 de 3.133 conta × mês ao centavo (97,6%) em 35 meses** (01/2024 → 11/2026), inclusive todo o ano de 2024 e dois
  dezembros, que o estudo não tinha testado (§7 dele).
- Meses 100%: mar/2025, jan/2026, jul/2026, **nov/2026 (85/85)**. Nov/2025 repete o resíduo do estudo (Diferença
  Apuração de Baixas C, 23,05); set/2026 também (Acréscimos Cobrados, 1.112,23); out/2026 tem uma categoria
  "Reembolso" de 44,61 que só a API traz.
- **Resíduo por conta** (meses com diferença; soma dos módulos):

  | Conta | Meses | Σ\|Δ\| (R$) |
  |---|---:|---:|
  | Diferença Taxa de Câmbio Dia C | 20 | 34.315,70 (quase tudo em 2024–2025) |
  | Ações Judiciais e Extrajudiciais - C | 1 | 7.042,00 (dez/2025) |
  | Reembolso Fornecedor - C | 10 | 4.039,91 |
  | Comissão (categoria) | 6 | 4.022,60 |
  | Carta de Crédito | 2 | 3.868,47 |
  | Reversão de Perdas Financeiras | 8 | 3.280,51 |
  | Acréscimos Cobrados | 4 | 1.231,15 |
  | Reembolso / Carta de Crédito, Reembolso, Diferença Apuração de Baixas C, outras | — | < 1.900 somadas |

  Quase todo o resíduo está em categorias do grupo **"Receita de Vendas"**, o mesmo das três categorias que já têm regra
  por tipo de conta. Hipótese para a M2: a regra por tipo de conta vale para mais categorias desse grupo.
- Custo: a consulta dos 35 meses leva **~2 s** (a projeção estreita `sb_conta` da 0324). Regenerar o bloco a cada ciclo
  é barato.

**Bloco da venda (13 linhas: 8 em "Receitas da venda", 5 em "Descontos da venda")** — o espelho do relatório Vendas por
produto que a v6.6.0 guarda (`monde.vendas_produto_linha`) **não serve como está**:

- Sem os reembolsos, só **2 de 9 linhas ao centavo** em set, out e nov/2026. O Desconto difere em R$ 89,9 mil (set),
  **R$ 673,8 mil (out)** e R$ 92,7 mil (nov); Comissão, Over, Taxa RAV e Taxa de Serviço ficam abaixo do upload.
- **Causa provável (não provada):** o espelho lê o relatório só com **produto ativo**
  (`STATUS_PRODUTO_RELATORIO = 'active'`, `src/lib/monde/client.ts:42`), porque a base Vendas exclui cancelado; a regra
  do estudo **inclui produto cancelado** (§2.1). Medido: nenhuma das 51.301 linhas do espelho é de produto cancelado.
  Mudar o parâmetro do espelho de Vendas mudaria a base Vendas, então o Demonstrativo precisa de leitura própria.
- **Reembolsos:** não existe espelho de `/refunds`. Pelo estudo, a lista completa tem ~200 páginas sem filtro de data
  (10 mil reembolsos desde 2015) e o eixo é a data de emissão do reembolso.
- **"Operação própria"** sai do tipo do produto no catálogo (`monde.produto_catalogo.kind = 'operation'`, 760 produtos).
  ⚠️ O campo `own_operation` do relatório é a **operação de Weddings** (traz nome de pessoas), não esse indicador.
- **Custo no Histórico do Monde:** cada página do relatório Vendas por produto fica registrada como **exportação**
  (estudo §5). Uma leitura a mais por dia, com cancelados, soma páginas a esse registro; a M2 mede quantas.

**Consumidores** (mapa de 16/12; o que trocar de fonte significa de verdade):
- `financeiro.vw_dre_competencia` (upload + de-para `dre_comp_par`) → `get_dre_competencia_mensal` → **DRE por
  competência** (`/financeiro/dre`) e o **editor de estrutura** (`/financeiro/dre/estrutura-competencia`).
- `get_marketing_proporcao_receita` lê as **mesmas views** → **Despesas de Marketing** (proporção sobre a receita).
- A promoção do upload chama `provisionar_dre_comp_par` (par Grupo + Descrição novo vai para a **bandeja** e dispara
  e-mail). A sombra não passa por ali.
- `ingestao_soma_por_ano` → alarme **"ano fechado alterado"**; expectativa de upload do vigia; `mes-parcial.ts` e o
  carimbo "Competência · Última atualização em" usam o `max(carregado_em)` da base inteira.
- **O grupo não vem da API.** A sombra o resolve por nome (`financeiro.dim_categoria`, fallback `monde.sb_nome`), como a
  v6.6.3 já faz. ⚠️ A paridade acima comparou por **descrição**; o grupo que a sombra daria a cada categoria ainda não
  foi conferido contra o grupo do upload (M2). Há categoria que só a API traz ("Reembolso": 594,37 em set/2024 e 44,61
  em out/2026) — falta saber se o Monde a deixa fora do Demonstrativo por regra.
- **Welcome:** o Demonstrativo não filtra empresa e a paridade de 97,6% foi medida sem filtro. O relatório espelhado
  traz uma empresa só.
- **Chave:** `monde.sb_fonte` e `monde.sb_conferencia` não têm `CHECK` na lista de bases. Acrescentar o Demonstrativo
  é `INSERT` + `CREATE OR REPLACE` das funções da chave que listam bases (`fonte_bases()`, `monde_sb_fonte_definir`,
  conferir no catálogo vivo) + a lista `BASES_COM_FONTE` do TS: **aditivo**, sem patch em TTY.

## 3. Proposta de escopo — duas fases (molde da v6.6.3)

**Fase A — sombra (nenhuma tela muda).**
1. **Correção `itens`** da sombra de Operação (decidida). Independente do resto: pode ser a primeira entrega.
2. **Bloco de categorias pela sombra:** tabela-sombra no formato de `raw.demonstrativo_competencia` (tipo, grupo,
   descrição, ano, mês, competência, valor), regenerada no ciclo horário que já existe.
3. **Bloco da venda:** leitura própria do relatório Vendas por produto **com produtos cancelados** e espelho de
   reembolsos (`/refunds`), com a regra do estudo §2.1.
4. **Conferência diária** sombra × upload no grão que a tela lê (mês × grupo × descrição), com as classes da v6.6.3
   (real / em trânsito) e alarme de estado `sombra_api` da base.
5. **Chave** da base (desligada) e, atrás dela, o carimbo e o mês parcial (D4) e o provisionamento da bandeja (D5).

**Fase B — troca de fonte, por chave reversível** (ato do Yan, fora de versão, quando o critério D2 bater). Com a chave
em `api`, `vw_dre_competencia` lê a sombra; voltar a `upload` é a mesma chave, sem migration.

## 4. Decisões de produto — proposta (recomendação entre parênteses)

- **D1 — Escopo desta versão.** (Recomendo: **Fase A inteira + chave desligada + correção `itens`**, como na v6.6.3.)
- **D2 — Critério para ligar e tolerância de resíduo.** O estudo deixou a pergunta aberta (§6, item 5): exigir centavo
  ou aceitar uma tolerância. (Recomendo: **o protocolo da v6.6.3** — 2 semanas sem divergência real nova e meses
  fechados ao centavo — **com uma lista nominal** dos resíduos que a M2 explicar, que não conta para o critério;
  nenhuma tolerância em reais.)
- **D3 — Histórico 2024–2025.** O resíduo de câmbio (R$ 34 mil) e o de "Reversão de Perdas" estão quase todos em
  2024–2025, e o Monde ainda altera esses anos (alarme "ano fechado alterado"). (Recomendo: **decidir depois da M2**. Se
  o resíduo tiver regra, remontar tudo pela API; se não, **congelar 2024–2025 do último upload** e remontar pela API de
  2026 em diante. É o mesmo tipo de escolha da D9 da v6.6.3.)
- **D4 — Carimbo e mês corrente.** Hoje a DRE mostra "Competência · Última atualização em <hora do upload>", e o mês
  corrente é marcado parcial pela data da carga. (Recomendo: **"Atualizado às HH:MM · API Monde"**, como na D3 da
  v6.6.3, com o mês corrente sempre marcado parcial até virar o mês; tudo atrás da chave.)
- **D5 — Categoria nova no Monde.** Hoje vai para a bandeja do editor e dispara e-mail no upload. (Recomendo:
  **igual**: a regeneração com a chave em `api` provisiona a bandeja do mesmo jeito.)
- **D6 — Alarme "ano fechado alterado".** Hoje dispara na carga do upload. Com fonte contínua, o número de um ano
  fechado pode mudar a qualquer ciclo. (Recomendo: **manter o alarme**, apurado uma vez por dia na conferência,
  com o mesmo destino de hoje.)
- **D7 — Custo do bloco da venda no Histórico do Monde.** A leitura com cancelados e a de reembolsos aparecem como
  exportações no Histórico. (Recomendo: **uma leitura por dia** de cada, no horário da conferência; o número de
  páginas medido na M2 volta ao Yan antes da implementação — checkpoint.)
- **D8 — Welcome.** (Recomendo: **manter igual**, sem filtro de empresa; a paridade foi medida assim.)
- **D9 — Renumeração de título no Monde** (achado da 1ª conferência da v6.6.3, PR #327). Ao desmembrar um título, o
  Monde renomeia "N" para "N-1" e cria "N-2"; a conferência por número exato acusa "real" até o upload seguinte.
  (Recomendo: **a prova liga "N" a "N-1" quando o valor é o mesmo e classifica como "em trânsito"**. Vale para as
  bases da v6.6.3; o Demonstrativo não confere por número.)

## 4-bis. Decisões do Yan (17/12/2026) — valem sobre o §4

*Entre parênteses, o que cada decisão obriga na implementação.*

- **D1 — Escopo: tudo, com a fonte desligada.** Bloco de categorias + bloco da venda + conferência diária + chave
  desligada + correção `itens`. Nenhuma tela muda nesta versão; ligar é ato do Yan, fora de versão.
- **D2 — Critério: o da v6.6.3 + lista nominal.** 2 semanas sem divergência real nova e meses fechados ao centavo; as
  diferenças com causa explicada vão para uma lista nominal que não conta para o critério. Nenhuma tolerância em reais.
- **D3 — 2024–2025: tudo pela API** (diverge da recomendação). O Demonstrativo inteiro passa a seguir o Monde vivo, e as
  diferenças de 2024–2025 são aceitas como estão. (Leitura do agente, a confirmar pelo Yan: essas diferenças entram na
  lista nominal da D2 com o valor medido, mesmo sem causa; de 2026 em diante só entra na lista o que tiver causa. A M2
  continua tentando explicar o resíduo, porque a regra achada vale também para os meses novos.)
- **D4 — Carimbo: manter o texto de hoje** (diverge da recomendação). "Competência · Última atualização em …", com a hora
  do último ciclo da API no lugar da hora do upload, sem citar a fonte. (O mês corrente segue marcado parcial pela regra
  de hoje, com a hora do último ciclo no lugar da hora da carga. Só vale com a chave em `api`.)
- **D5 — Categoria nova: bandeja + e-mail, igual a hoje.** (A regeneração com a chave em `api` chama o mesmo
  provisionamento da bandeja que a promoção do upload chama, e o e-mail de "par novo" sai uma vez por par.)
- **D6 — Alarme "ano fechado alterado": manter, apurado uma vez por dia** na conferência, com o destino de hoje.
- **D7 — Leituras novas a cada hora** (diverge da recomendação). Relatório Vendas por produto com cancelados e
  `/refunds` acompanham o ciclo horário: número mais fresco, cerca de 24 vezes mais páginas no Histórico do Monde que a
  leitura diária. (Condição técnica: a lista de reembolsos tem ~200 páginas, ~4–5 min a 1 chamada por 1,3 s, sob a MESMA
  trava dos outros processos do Monde — mapa de minutos do ADR-0187. A M2 mede páginas e tempo por hora; se não couber
  na janela, **volta ao Yan com o número**, sem reduzir a cadência por conta própria.)
- **D8 — Welcome: sem filtro de empresa**, igual a hoje.
- **D9 — Renumeração de título: aceitar e esperar o upload** (diverge da recomendação). A conferência das bases da
  v6.6.3 segue comparando por número exato; o alarme fica aberto até o upload seguinte daquela base. (Sai do escopo.)

## 5. Riscos que quebram em silêncio (viram teste ou conferência)

1. **Fonte mista:** DRE e Marketing leem as mesmas views. A troca de fonte é **dentro** de `vw_dre_competencia`, não
   por tabela; senão uma tela muda e a outra não.
2. **Junção por nome** de categoria e grupo vira NULL sem erro (categoria nova, nome com espaço). `btrim` dos dois lados;
   par sem grupo vai à bandeja, nunca some.
3. **Sinal:** o upload traz valor com sinal; a API dá valor positivo + natureza da categoria.
4. **Produto cancelado:** o bloco da venda precisa dele, a base Vendas não. Uma leitura não pode servir às duas.
5. **`mes-parcial.ts` e o carimbo** dependem do `max(carregado_em)` da base inteira; com regeneração por ciclo, todo mês
   pareceria "recém-carregado".
6. **Bandeja, alarme de ano fechado e vigia** estão ligados à promoção do upload e precisam de equivalente com a chave em
   `api` (D5, D6).
7. **Lock e `pg_safeupdate`:** a promoção do upload faz `TRUNCATE` + `INSERT` sob o lock 4017010. A regeneração
   com fonte API tem de disputar o mesmo lock e apagar com `DELETE … WHERE` (lição da 0325: `DELETE` sem `WHERE`
   quebra quando vem pelo app).
8. **Oráculo de teste:** o `demonstrativo-cru.xlsx` está perdido desde a v6.0.0. A paridade nova usa o upload vivo como
   gabarito, nunca a fixture.
9. **Dado pessoal:** `own_operation` e a operação trazem nome de pessoas. Nada disso vai para medição commitada.

## 6. Missões (proposta — validar em plan mode)

| # | Missão | Saída |
|---|---|---|
| M1 | Briefing aprovado (D1–D9 respondidas, §4-bis) | ✅ 17/12 |
| M2 | Sondagem só leitura e `GET`: (a) regra dos resíduos do bloco de categorias (grupo "Receita de Vendas" por tipo de conta?) e o grupo de cada categoria contra o do upload; (b) bloco da venda com cancelados, lido direto do relatório em 3 meses; (c) `/refunds`: paridade dos três reembolsos e se há filtro incremental; (d) páginas e tempo de uma leitura horária (D7) contra o mapa de minutos do ADR-0187 | checkpoint ao Yan **só se a D7 não couber** |
| M3 | Correção `itens` da sombra de Operação: `CREATE OR REPLACE` de `monde_sb_regenerar_operacao` a partir do **catálogo vivo**; prova com as 14 contas do padrão (as 5 do robô passam a bater; nenhum outro par conta × venda muda); ensaio curto, à noite | migration aditiva |
| M4 | Migration aditiva: tabela-sombra do Demonstrativo, espelho de reembolsos e de produtos cancelados, regeneração no ciclo, conferência diária e alarme | banco |
| M5 | Carga: relatório com cancelados (leitura própria) e `/refunds`, a cada hora (D7) | código |
| M6 | Chave (desligada) em `vw_dre_competencia`, carimbo com o texto de hoje e mês parcial (D4), bandeja + e-mail (D5), alarme de ano fechado 1×/dia (D6) e vigia, tudo atrás da chave | código |
| M7 | Medição real (sombra × upload em produção), revisores, gates, fechamento | PR |

## 7. Fora desta versão

- Ligar a chave (Fase B): ato do Yan, depois do critério D2.
- Pessoas (etapa 5); desligar os uploads (v7.0.0); escrita ou conciliação pela API.
- Mudar o espelho de Vendas da v6.6.0 (o parâmetro de produto ativo fica como está).

## 8. Ações do Yan

1. ✅ D1–D9 respondidas (17/12). Confirmar a leitura do agente na D3 (diferenças de 2024–2025 na lista nominal).
2. Mergear o PR #327 (traz este briefing e a investigação dos alarmes).
3. Abrir a versão com `/nova-versao v6-6-4-fonte-api-demonstrativo`.
