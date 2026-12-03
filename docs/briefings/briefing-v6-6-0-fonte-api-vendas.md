# JANUS · Briefing v6.6.0 — Fonte API, etapa 1: Vendas pela API do Monde

**MINOR** (abre a série "Fonte API": v6.6.0 → v6.6.1–v6.6.4 → v7.0.0, decidida pelo Yan em 03/12/2026) ·
**Migration:** aditiva, a partir de `0310` · **ADR:** `0186` — base de Vendas alimentada pelo relatório
`sales_by_products` da API Monde, em paralelo ao upload · **Base:** `main` após o merge do PR #313 (`fda75220`) ·
**Branch:** `feat/v6-6-0-fonte-api-vendas` · **Rota A** (decisões do Yan em 03/12, nesta sessão)

*Primeira etapa para aposentar as planilhas: a base de Vendas passa a ser alimentada também pela API oficial do
Monde, rodando em paralelo com o upload de "Vendas por produto" e conferida contra ele todo dia, venda a venda,
ao centavo. Nenhuma tela troca de fonte nesta versão. De carona, o espelho de vendas passa a usar o filtro
"alterado desde" da API e a reconhecer o produto Visto.*

Referências obrigatórias: `docs/investigacoes/2026-11-19-api-monde-v3-evolucao-e-bases-manuais.md` (§4.1, §7a, §7b)
e `docs/investigacoes/2026-11-24-demonstrativo-via-api-monde.md` (regras do relatório, lição da mesma hora).

---

## 1. Decisões do Yan (firmes — embutir, não rediscutir)

**Escopo: construir + conferir.**
- Nova base de Vendas alimentada pela API, **em paralelo** com o upload. **Nenhuma tela troca de fonte** nesta
  versão — hoje leem só o upload: Weddings (carteira, operações, pipeline, histórico por subsetor, convidados),
  Mix de produto, CAGR, Prejuízos, sumário por subsetor e os rankings mensais de produtos e vendedores. A troca
  vem depois de ~4 semanas de paridade, em versão própria.
- O upload de Vendas (card + RPA) continua exatamente como está.

**Atualização: incremental + mensal.**
- Cada execução relê do relatório **só os meses** (por data da venda) que tiveram venda alterada desde a última
  execução, descobertos pelo filtro `updated_since` de `/sales` (inclui venda retrodatada, cancelada e edição de
  produto/pagamento — provado no estudo de 19/11 §3.2 e no changelog de 27/10).
- **Uma releitura completa por mês** como rede de segurança.
- Motivo: cada página lida do relatório fica registrada como **exportação** no Histórico do Monde; a releitura
  diária completa daria ~900 registros por dia.

**Conferência: centavo por venda.**
- Todo dia, comparar a base da API com a do upload **venda a venda**: Valor Total e Receitas iguais ao centavo;
  venda presente só de um lado também conta como divergência.
- Divergência → alarme pelo vigia (o mesmo canal dos alarmes de ingestão).
- A comparação tem de ser feita **na mesma janela de tempo** das duas fontes (lição de 02/12: quase todo
  resíduo contra um oráculo de dias atrás era edição feita no Monde entre a exportação e a leitura).

## 2. Fatos medidos que o plano deve respeitar

- `/reports/sales_by_products`, com os filtros padrão do Monde (venda `opened,closed`; produto `active`), bateu com
  o upload em 01/10/2026: 40 linhas, 29 vendas, 9 vendedores, Σ Valor Total 146.895,40 e Σ Receitas 31.020,68.
  **Um dia só** — a paridade de período longo é a primeira prova desta versão.
- Colunas do upload × campos do relatório (estudo §4.1): Venda Nº `sale.number`, Data Venda `sale.date`,
  Data Início `departure_date`, Pagante, Vendedor, Intermediário (com nome), Setor `custom_fields.sale`,
  Passageiros, Produto `product.name`, Valor Total `amounts.total_amount`, Receitas `commission.revenue`,
  Total Produtos Moeda Origem `origin_amounts.total_products`, Fornecedor, Contr./Voucher `document`, Situação
  `status`, Reembolso ao Cliente `amounts.customer_refund`, Operação Própria `own_operation.name`.
- `commission` só vem com a permissão "Visualizar comissão, over e receitas" — liberada em 23/11.
- Com mais de uma moeda, o relatório não traz abatimentos/over sobre (doc oficial).
- Venda da **Welcome**: mesma regra do upload (fica no cru, sai na view que alimenta o fato).
- Ritmo: 1 chamada a cada 0,7 s rodou 6,1 mil chamadas sem 429 (limite oficial: 10 a cada 3 s por IP).
- `TIPOS_PRODUTO` (`src/lib/monde/transform.ts:107`) não tem `visas` (produto Visto, criado no Monde em 05/11).

## 3. Missões (proposta — validar em plan mode)

| # | Missão |
|---|---|
| M1 | Este briefing (1º commit, via `/nova-versao`) |
| M2 | Migration `0310`: base de Vendas da API em estrutura **paralela** (nunca sobrescreve a do upload) + RPCs de carga e de conferência; `database.ts` + baseline |
| M3 | Cliente do relatório `sales_by_products` + transform para as colunas do upload + carga incremental (`updated_since` → meses afetados) e releitura mensal |
| M4 | Conferência diária venda a venda contra o upload, alarme no vigia, expectativa de execução |
| M5 | Espelho de vendas (`monde.*`): trocar a varredura por criação + revisita diária pelo `updated_since`; `visas` no transform |
| M6 | Prova de paridade de período longo (todos os meses carregados) antes de fechar; fechamento (`/fechamento-versao`) |

## 4. Invariantes

- **Nenhuma tela, RPC de leitura ou view existente muda de fonte.** O upload segue sendo a verdade das telas.
- A base da API é **paralela**: nada da v6.6.0 escreve nas tabelas do upload (`raw.vendas_excel`,
  `analytics.fato_venda` e derivados).
- Só `GET` na API do Monde (a credencial pode gravar desde out/2026 — o código não usa nenhum endpoint de escrita).
- Chave só no servidor (`MONDE_V3_API_KEY`, `import 'server-only'`).
- Orçamento de tempo por invocação e 429 tratados como no cliente da v6.2.0 (parar e continuar no próximo tick).
- Execução que falha não apaga a base anterior (carga atômica, como o pipeline de ingestão).

## 5. Fora desta versão (registrar no out-briefing)

- Trocar as telas para a base da API (depois de ~4 semanas de paridade; versão própria).
- Espelho de contas e as bases financeiras (v6.6.1–v6.6.2), Demonstrativo (v6.6.3), Pessoas (v6.6.4),
  desligar os uploads (v7.0.0).
- Webhooks (`sales.changed`) — avaliados na v6.6.1, junto com `bills.changed`.

## 6. Ações do Yan

- Conferir na tela da credencial do Monde que a chave do Janus tem **só permissões de visualizar**.
- Ciência: a leitura do relatório gera registros de exportação no Histórico do Monde (poucas dezenas por dia no
  modo incremental; ~900 na releitura mensal).

## 7. Skills a ler

`banco-e-rpc`, `ingestao-planilhas`, `contrato-rpc-front`, `orquestracao`.
