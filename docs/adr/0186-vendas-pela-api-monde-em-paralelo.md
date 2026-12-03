# ADR-0186 — Vendas pela API do Monde: base paralela ao upload, releitura por faixas de dias, conferência "na mesma hora"

**Status:** aceito (v6.6.0, em implementação) · **Data:** 2026-12-03 ·
**Contexto:** v6.6.0, "Fonte API, etapa 1: Vendas pela API do Monde" (primeira da série v6.6.0 → v6.6.4 → v7.0.0, decidida pelo Yan em 03/12/2026; Rota A) ·
**Briefing:** `docs/briefings/briefing-v6-6-0-fonte-api-vendas.md` ·
**Migrations:** `0310` (aditiva: tabelas, view, 7 RPCs, 2 crons inativos) e `0311` (destrutiva por classificação — alarga CHECKs do vigia; nasceu como patch em `supabase/patches/`, aplicada pelo Yan em TTY em 03/12; a versão funciona sem ela) ·
**Código:** `src/lib/monde/` (cliente do relatório, transform, orquestração), `src/app/api/monde/ingest/route.ts` (modos `vendas-produto` e `vendas-conferencia`)

> Numeração conferida contra `docs/adr/` (último real: ADR 0185) e contra as worktrees irmãs (nenhum `0186*`) em 03/12/2026.

## O problema

As bases do Janus nascem de planilhas exportadas do Monde (uploads e RPAs). A série "Fonte API" as aposenta uma a uma. A base de Vendas
("Vendas por produto") é a mais usada e a primeira a migrar. A API oficial v3 entrega o mesmo conteúdo em `/reports/sales_by_products`
(provado em 01/10/2026: 40 linhas, 29 vendas, 9 vendedores no dia), mas com três restrições que mandam no desenho:

1. **Cada página lida do relatório é UMA exportação no Histórico do Monde** (e traz e-mail, telefone e CPF do pagante). Reler tudo todo dia daria
   ~900 registros por dia.
2. **Não há "alterado desde" no relatório.** O filtro `updated_since` existe só em `/sales`, e a listagem não devolve `updated_at` — só
   diz que a venda mudou (cabeçalho, produtos, passageiros, comissões, pagamentos, contas vinculadas).
3. **O upload e a API são fotos de instantes diferentes.** Comparar a base da API de hoje com uma exportação de ontem produz "divergência" que é só
   edição feita no Monde entre as duas leituras.

## A decisão

1. **Base PARALELA, no schema `monde`, sem FK para o upload.** `monde.vendas_produto_linha` (uma linha por produto da venda; PK = `data[].id` do
   relatório), mais `..._pendencia`, `..._leitura`, `..._alteracao` e `..._conferencia`. Nada da versão escreve em `raw.vendas_excel`,
   `analytics.fato_venda*` ou `dim_*`, e nenhuma tabela nova referencia essas: a promoção do upload faz `TRUNCATE … CASCADE` + `RESTART IDENTITY`
   (0278) e uma FK seria varrida junto. **Nenhuma tela troca de fonte** nesta versão. A view `monde.vendas_produto_para_fato` repete o predicado de
   `analytics.vendas_excel_para_fato` (sem Welcome, sem venda sem setor) para as duas bases serem comparáveis.
2. **Descoberta por `updated_since`, releitura por FAIXAS de DIAS contíguos — não por mês.** A descoberta lista `/sales?updated_since=…` (com
   `status=opened,closed,canceled`, senão a venda cancelada some sem aviso), registra cada venda e marca como pendentes o dia novo dela **e** todo
   dia em que ela já tem linha (venda que mudou de data altera dois dias). A leitura pega faixas de dias contíguos, cada uma dentro de um único mês
   civil, e substitui o intervalo **atomicamente** (`monde_vp_substituir_intervalo`: apaga o intervalo e os ids do payload, insere, limpa só as
   pendências marcadas até o início da leitura; falha em qualquer ponto = base anterior intacta).
3. **Releitura mensal completa** como rede de segurança: 1º tick de cada mês marca todos os dias com motivo `mensal`. É ela que pega o que o
   `updated_since` não vir (mudança que a API não sinalize, dia que a leitura incremental perdeu).
4. **Conferência diária por venda, ao centavo, com a regra "em trânsito".** `monde_vp_conferir` compara, por número de venda, a soma de Valor Total e
   de Receitas do upload (lido pela VIEW, nunca pelo cru) contra a base da API; venda presente de um lado só também diverge. A janela vai até o dia da
   exportação do upload (`ingestao.carga.extraido_em`, senão `concluido_em`) e exclui dias pendentes. Divergência de venda que **pode ter sido
   alterada no Monde depois da exportação** (`alterada_ate ≥ exportação − 5 min`) é "em trânsito" — registrada, não alarmada; o resto é "real" e
   vira alarme `vendas_api_divergencia` pelo canal do vigia. Zero reais com a comparação COMPLETA (nenhum dia pendente) resolve o alarme; zero
   reais com dias pendentes não resolve (comparação parcial não prova nada — evita fechar e reabrir o alarme a cada virada de mês).
5. **Unidade de releitura = o dia, e a justificativa é medida.** Em 03/12/2026, 166 vendas alteradas em **1 dia** tocaram **19 meses e 79 dias**
   distintos; 642 vendas em ~2 dias. Releitura por mês custaria ~475 exportações/dia, por faixa de dias contíguos ~80–90. O briefing supôs
   "poucas dezenas por dia" por mês; a medição desmentiu, e a intenção do Yan (poucas exportações) é preservada trocando só a unidade.
6. **Trava e ritmo próprios do que é próprio.** A substituição usa advisory lock próprio (`hashtextextended('monde.vendas_produto', 0)`), não a
   4017001 do pipeline do upload. A chamada à API segue sob o MESMO lock do espelho (`monde_ingest_claim`) e o ritmo de 1,3 s do cliente: é a mesma
   chave e o mesmo IP, e o lock protege também o ritmo.
7. **Crons nascem INATIVOS.** A 0310 é aplicada antes do deploy, e a rota da versão anterior trata modo desconhecido como `incremental`. Ativação
   pós-deploy por RPC (`monde_vp_cron_definir`), que relê `cron.job.active`.
8. **Privacidade na origem.** O `raw` da base nova é montado por allowlist (o payload do relatório traz e-mail/telefone/CPF/pessoa do pagante); as RPCs
   recusam linha inválida citando só posição e nome de campo, nunca o conteúdo.

## Prova da regra "em trânsito" (dado real)

Sonda de 03/12/2026 (somente GET, uma exportação): dia 01/10/2026 — 40 linhas, 40 ids únicos, 29 vendas. Σ Valor Total 147.466,73 (API) × 146.895,40
(upload exportado em 01/12 09:41 BRT); Σ Receitas 29.530,81 × 31.028,02. **Quatro vendas divergentes (74822, 74823, 74824, 74832) — todas alteradas
no Monde depois da exportação** (`updated_since=2026-12-01T09:36` as devolve). Sem a regra, a conferência acusaria quatro "erros" que são edições legítimas.

## Alternativas descartadas

- **Reler o mês inteiro a cada alteração.** ~475 exportações/dia (item 5). Fica só como rede mensal.
- **Releitura completa diária.** ~900 exportações/dia no Histórico do Monde e carga de API desnecessária.
- **Substituir o upload já nesta versão.** O briefing fixa a ordem: ~4 semanas de paridade comprovada antes de trocar qualquer tela, em versão própria.
- **Fundir na base do upload (ou usar FK para `fato_venda`).** Acoplaria a base nova ao `TRUNCATE … CASCADE` do upload e tornaria a conferência circular
  (comparar uma base com ela mesma).
- **Conferir só pelo total por dia/mês.** Compensa erro de uma venda com o de outra; a decisão do Yan é venda a venda, ao centavo.
- **Comparar sem a janela de tempo.** Foi o erro de 02/12 (resíduo contra oráculo de dias atrás era quase todo edição posterior).
- **Ler o relatório sem os filtros explícitos de status.** O padrão do Monde (`opened,closed` / produto `active`) pode mudar; os filtros vão na
  requisição, e a leitura aborta o intervalo se vier linha com `sale.date` fora dele (parâmetro ignorado em silêncio).

## Consequências

- Passa a existir uma segunda base de Vendas, com custo de armazenamento e de API (≈ 80–90 exportações/dia em regime, ~900 na releitura mensal; o
  Yan tem ciência, registrada no briefing §6).
- A listagem `/sales` não traz `updated_at`. `alterada_ate` é o instante em que **começou** a listagem que trouxe a venda — **limite superior** do
  instante da alteração. Com ele, "pode ter sido alterada depois da exportação" é teste exato, qualquer que seja a largura da janela (a 1ª descoberta
  olha 7 dias numa janela só); a folga de 5 min cobre só a diferença de relógio. O erro possível é só desculpar por um dia uma divergência de venda
  editada pouco ANTES da exportação (ambos os lados já a refletem) — nunca alarme falso; a próxima carga do upload a reexamina. Se o upload parar de
  chegar, o alarme "carga esperada não chegou" do vigia cobre. (Primeiro desenho usava o limite INFERIOR — início da janela — e exigiria folga ≥ a
  largura da janela; na 1ª execução, 7 dias de edições virariam alarme falso. Trocado antes da aplicação.)
- Sem a 0311 (destrutiva, humano em TTY) o vigia não registra execução nem expectativa dos dois processos — a carga e a conferência rodam igual. O
  alarme de divergência não depende dela (`ingestao.alarme.tipo` é aberto).
- **Linha malformada na listagem de alteradas trava o checkpoint até alguém agir.** Venda sem id, número ou data não pode ser enfileirada; avançar
  o checkpoint perderia a alteração. Na base nova, a descoberta aborta com id/número/data no erro; no espelho (`varrerAlteradas`) as válidas são
  registradas, o checkpoint fica parado e o log cita até 10 linhas recusadas. Nos dois casos a janela é refeita a cada tick até a venda ser
  corrigida no Monde: é ação de operador, não se cura sozinha (o atraso aparece no marcador `ultimo_incremental` e no alarme de atraso de /metas).
- `monde.vendas_produto_alteracao` e os logs (`..._leitura`, `..._conferencia`) crescem sem retenção (a primeira tem uma linha por venda alterada já vista; as
  outras, até ~100 leituras e uma conferência por dia) — decidir retenção junto das demais bases da série.
- A conferência só vale para o recorte que o upload cobre e a API já carregou (`vp_cobertura_inicio`); dias pendentes ficam fora e são contados, e a
  execução é registrada como parcial — o dia 1 da carga inicial tem tudo pendente.
- A paridade de período longo (todos os meses carregados) é a primeira prova de aceitação da versão; resíduo se explica venda a venda no out-briefing.
