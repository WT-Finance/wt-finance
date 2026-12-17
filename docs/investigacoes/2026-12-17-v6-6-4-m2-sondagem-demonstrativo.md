# v6.6.4 / M2 — sondagem do Demonstrativo pela API (17/12/2026)

**Natureza:** só `GET` na API do Monde e sessão `READ ONLY` no banco. Ritmo 2,6 s com a trava de produção ocupada
(1,3 s livre), **zero 429** em 273 chamadas. Scripts fora do repositório: `~/projects/relatorios-janus/sonda-v6-6-4/`
(`m2a*`, `m2b`, `m2c*`, `m2d`, `m3*`). Nada aqui identifica pessoa.

**Oráculo:** o upload do Demonstrativo de **17/12 às 13:53 UTC** (3.618 linhas, 01/2024 → 12/2026, 142 pares). O upload
chega pela **RPA** e a expectativa do vigia está **ativa** (tolerância 2h40) — o gabarito é quase simultâneo à API.

## 1. Bloco de categorias (M2a)

- Regra congelada do estudo (§3.1): **3.052/3.134 conta × mês ao centavo** (01/2024–11/2026), no nível de 16/12.
- **Hipótese do briefing refutada:** "todo o grupo Receita de Vendas sem faturas" piora (107/170 → 88/164 no grupo).
- **Regras por tipo de conta, achadas por ajuste e validadas fora da amostra** (resíduos antes → depois):

  | Categoria | Fora de | 2024–25 | 2026 |
  |---|---|---|---|
  | Diferença Taxa de Câmbio Dia C | `vendor_standalone`, `sale_payment` | 19 (R$ 33.712) → 2 (R$ 2.953) | 1 → 0 |
  | Diferença Apuração de Baixas C | `sale_payment` | 11 → 5 | 6 → 1 |
  | Reversão de Perdas Financeiras | `vendor_standalone`, `vendor_invoice` | 6 → 1 | 2 → 0 |
  | Carta de Crédito | `vendor_invoice`, `sale_payment` | 2 → 0 | 0 → 0 |
  | Reembolso | `customer_invoice` | 1 → 1 (menor) | 1 → 0 |
  | Ações Judiciais e Extrajudiciais - C | `customer_invoice` | 1 → 0 | 0 → 0 |

  Todas juntas: **2024–25 de 61 resíduos (R$ 56,8 mil) para 30 (R$ 12,1 mil); 2026 de 21 (R$ 3,2 mil) para 12
  (R$ 2,3 mil)**, sem quebrar mês que fechava. ⚠️ São **ajuste**, não metadado (mesma natureza da regra das três
  categorias do estudo): a conferência diária é quem as mantém honestas. Sobram sem regra: Comissão e Reembolso
  Fornecedor - C (nenhum subconjunto de tipos explica), Taxa do Cartão (R$ 289 em 7 meses), Acréscimos Cobrados
  (a borda do estudo §6a).
- **Grupo:** a API não traz o grupo da categoria (`monde.categoria` não tem a coluna; `monde.sb_nome` não tem
  `grupo_categoria`). Por nome via `financeiro.dim_categoria`: **126/127 iguais ao upload**. A exceção, **Welcome Labs**,
  são **duas categorias de mesmo nome** (uma `revenue`, uma `expense`): o upload põe a de receita em "Receitas Não
  Operacionais" e a de despesa em "Custo dos Serviços Prestados" — pelo sinal da linha, 40/40 mês × grupo. O grupo da
  sombra sai de (descrição, natureza) e não só do nome.
- O upload traz **linhas de valor zero** (ex.: "Estacionamento Vaga Rotativa", 03/2025): na conferência, ausente ≡ 0.

## 2. Bloco da venda (M2b)

Relatório `sales_by_products` com `status=closed` e `product_status=active,canceled`, eixo `sale_date`, regra do estudo
§2.1 (Taxa de Serviço sem produto de operação; Operação própria = `total_amount` dos produtos `kind = operation` do
catálogo): **27/27 linhas ao centavo** em set, out e nov/2026 (o espelho da v6.6.0, só ativos, dava 2/9). Causa do
briefing provada: produto cancelado entra; só venda fechada conta. Custo: 16–21 páginas por mês (≈ 1 exportação por
página no Histórico do Monde); 1 empresa no relatório; nenhum produto sem `kind` no catálogo.

## 3. Reembolsos (M2c)

- `GET /refunds` ignora `issue_date_from`, `updated_since`, `date_from`, `sort` e `order` (mesma página); o cursor é
  keyset por **vencimento desc** + id. Lista: `id, refund_type, amount, description, issue_date, due_date`; o detalhe
  acrescenta `sale, sale_product, person, company, bill`. **Sem filtro incremental: manter em dia = reler tudo.**
- Lista completa: **208 páginas, 10.388 reembolsos, 434 s** no ritmo gentil (≈ 270 s a 1,3 s/chamada).
- Regra: cliente e fornecedor **separados pelo sinal** (positivo → "Receitas da venda", negativo → "Descontos da
  venda"), mês pela `issue_date`: **111/111 mês × linha ao centavo** (01/2024–12/2026). O bloco da venda tem 13 linhas
  (8 + 5), com os dois reembolsos dos dois lados.

## 4. Custo horário (M2d, D7)

- Trava do Monde nas últimas 24 h: ocupada **1.068 s/h na mediana, 1.598 s/h no máximo**. `monde-contas` está no teto
  (mediana 215 s de 230; 79/96 ticks acima de 200 s) enquanto drena a fila da sombra (previsão ~22/12).
- **Leitura com cancelados:** mesmo perfil do espelho de Vendas por produto — 0–74 páginas/h (mediana 2, p90 35).
  Cabe no tick de `monde-vendas-produto` (5–35 s hoje).
- **Reembolsos:** 208 páginas por passada (~270 s). **Não há janela contínua de ~270 s no mapa de minutos atual.**
  Dividida pelos ticks de contas (cursor guardado), hoje sobram ~15 s por tick (≈ 44 páginas/h → uma passada a cada
  ~4–5 h); depois de drenada a fila, uma passada a cada ~30–60 min. → **checkpoint da D7 ao Yan.**

## 5. Para a M4

Visão de fonte sob `vw_dre_competencia` (e os quatro leitores diretos); grupo por (descrição, natureza); as regras por
tipo de conta do §1 entram como lista declarada (com a origem "ajuste" ao lado); conferência mês × grupo × descrição com
ausente ≡ 0; reembolsos e vendas com cancelados em espelhos próprios.
