-- ---------------------------------------------------------------------------
-- 0330 (v6.6.4, M7) — semente da lista nominal do Demonstrativo (D3). ADITIVA: só INSERT de linhas novas
-- (ON CONFLICT DO NOTHING); nenhum DDL, nenhum UPDATE/DELETE.
--
-- D3 (decisão do Yan, 17/12): as diferenças de 2024–2025 entram na lista nominal com o VALOR MEDIDO, mesmo sem causa;
-- de 2026 em diante só entra o que tiver causa. A conferência (monde_sb_conferir_demonstrativo) aceita um item da lista
-- só se a diferença de hoje for IGUAL ao centavo à guardada aqui — se o Monde ou o upload mudar o mês, volta a ser real.
--
-- Medição: sombra × upload em produção, 17/12/2026, com os três blocos (categorias, venda com cancelados, reembolsos).
-- 34 linhas, Σ diferença -18174.99. Só competência, grupo, descrição de LINHA do Demonstrativo e valores.
-- ---------------------------------------------------------------------------
INSERT INTO monde.sb_lista_nominal_dem (competencia, grupo, descricao, diferenca, motivo, origem) VALUES
  (DATE '2024-01-01', 'Receita de Vendas', 'Diferença Apuração de Baixas C', 0.03, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 0.21 × sombra 0.24', 'd3_2024_2025'),
  (DATE '2024-01-01', 'Receita de Vendas', 'Reembolso Fornecedor - C', -125.62, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 125.62 × sombra 0.00', 'd3_2024_2025'),
  (DATE '2024-02-01', 'Receita de Vendas', 'Reembolso Fornecedor - C', -0.03, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 533.45 × sombra 533.42', 'd3_2024_2025'),
  (DATE '2024-03-01', 'Receita de Vendas', 'Comissão', -0.40, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 0.40 × sombra 0.00', 'd3_2024_2025'),
  (DATE '2024-04-01', 'Descontos da venda', 'Desconto', -536.00, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload -580123.53 × sombra -580659.53', 'd3_2024_2025'),
  (DATE '2024-04-01', 'Impostos e Deduções da Receita Bruta', 'Reembolso / Carta de Crédito', -3.18, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload -165.00 × sombra -168.18', 'd3_2024_2025'),
  (DATE '2024-04-01', 'Receita de Vendas', 'Reembolso Fornecedor - C', -766.29, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 991.73 × sombra 225.44', 'd3_2024_2025'),
  (DATE '2024-05-01', 'Receita de Vendas', 'Reembolso Fornecedor - C', -102.35, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 24326.87 × sombra 24224.52', 'd3_2024_2025'),
  (DATE '2024-05-01', 'Receita de Vendas', 'Comissão', -0.10, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 0.10 × sombra 0.00', 'd3_2024_2025'),
  (DATE '2024-06-01', 'Receita de Vendas', 'Reembolso Fornecedor - C', -891.81, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 4054.43 × sombra 3162.62', 'd3_2024_2025'),
  (DATE '2024-07-01', 'Descontos da venda', 'Desconto', -1257.67, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload -849715.55 × sombra -850973.22', 'd3_2024_2025'),
  (DATE '2024-07-01', 'Receita de Vendas', 'Reembolso Fornecedor - C', 61.90, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 709.17 × sombra 771.07', 'd3_2024_2025'),
  (DATE '2024-07-01', 'Receita de Vendas', 'Comissão', -0.10, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 0.10 × sombra 0.00', 'd3_2024_2025'),
  (DATE '2024-07-01', 'Receitas e Rendimentos Financeiros', 'Desconto Obtido', 0.01, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 0.01 × sombra 0.02', 'd3_2024_2025'),
  (DATE '2024-08-01', 'Receita de Vendas', 'Reembolso Fornecedor - C', -87.42, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 152.52 × sombra 65.10', 'd3_2024_2025'),
  (DATE '2024-09-01', 'Descontos da venda', 'Desconto', -4989.32, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload -482241.64 × sombra -487230.96', 'd3_2024_2025'),
  (DATE '2024-09-01', 'Receita de Vendas', 'Reembolso Fornecedor - C', -484.49, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 3304.53 × sombra 2820.04', 'd3_2024_2025'),
  (DATE '2024-09-01', 'Receitas e Rendimentos Financeiros', 'Desconto Obtido', 0.08, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 0.00 × sombra 0.08', 'd3_2024_2025'),
  (DATE '2024-10-01', 'Receita de Vendas', 'Diferença Apuração de Baixas C', 0.01, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 0.00 × sombra 0.01', 'd3_2024_2025'),
  (DATE '2024-10-01', 'Receita de Vendas', 'Reembolso Fornecedor - C', 20.00, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 19301.61 × sombra 19321.61', 'd3_2024_2025'),
  (DATE '2024-10-01', 'Receita de Vendas', 'Reversão de Perdas Financeiras', -432.07, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 432.07 × sombra 0.00', 'd3_2024_2025'),
  (DATE '2024-11-01', 'Receita de Vendas', 'Comissão', -3686.11, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 3686.11 × sombra 0.00', 'd3_2024_2025'),
  (DATE '2024-11-01', 'Receitas e Rendimentos Financeiros', 'Acréscimos Cobrados', 67.58, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 1044.89 × sombra 1112.47', 'd3_2024_2025'),
  (DATE '2024-12-01', 'Receita de Vendas', 'Comissão', -314.31, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 26235.58 × sombra 25921.27', 'd3_2024_2025'),
  (DATE '2024-12-01', 'Receita de Vendas', 'Diferença Apuração de Baixas C', 322.42, 'D3: diferença de 2024 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 4.88 × sombra 327.30', 'd3_2024_2025'),
  (DATE '2025-01-01', 'Receita de Vendas', 'Reembolso Fornecedor - C', -1500.00, 'D3: diferença de 2025 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 4700.00 × sombra 3200.00', 'd3_2024_2025'),
  (DATE '2025-01-01', 'Receitas Não Operacionais', 'Reembolso', -159.51, 'D3: diferença de 2025 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 9059.26 × sombra 8899.75', 'd3_2024_2025'),
  (DATE '2025-02-01', 'Receita de Vendas', 'Diferença Taxa de Câmbio Dia C', -2569.51, 'D3: diferença de 2025 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 2878.99 × sombra 309.48', 'd3_2024_2025'),
  (DATE '2025-02-01', 'Receitas e Rendimentos Financeiros', 'Acréscimos Cobrados', 25.02, 'D3: diferença de 2025 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 34.55 × sombra 59.57', 'd3_2024_2025'),
  (DATE '2025-03-01', 'Receita de Vendas', 'Diferença Taxa de Câmbio Dia C', -383.95, 'D3: diferença de 2025 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 2305.76 × sombra 1921.81', 'd3_2024_2025'),
  (DATE '2025-04-01', 'Receita de Vendas', 'Diferença Apuração de Baixas C', 27.77, 'D3: diferença de 2025 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 34.36 × sombra 62.13', 'd3_2024_2025'),
  (DATE '2025-07-01', 'Descontos da venda', 'Desconto', -388.00, 'D3: diferença de 2025 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload -1016845.88 × sombra -1017233.88', 'd3_2024_2025'),
  (DATE '2025-08-01', 'Receita de Vendas', 'Comissão', -21.58, 'D3: diferença de 2025 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 9624.71 × sombra 9603.13', 'd3_2024_2025'),
  (DATE '2025-10-01', 'Receita de Vendas', 'Diferença Apuração de Baixas C', 0.01, 'D3: diferença de 2025 sem causa identificada; medida em 17/12/2026 (upload 17/12 18:53, sombra regeneração 8): upload 2078.72 × sombra 2078.73', 'd3_2024_2025')
ON CONFLICT (competencia, grupo, descricao) DO NOTHING;
