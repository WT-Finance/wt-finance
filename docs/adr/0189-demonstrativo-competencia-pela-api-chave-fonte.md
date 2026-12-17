# ADR-0189 — Demonstrativo por competência remontado pela API: sombra de três blocos, leituras no tick de Vendas por produto, conferência diária com lista nominal e chave de fonte sob `vw_dre_competencia` (em `upload`)

**Status:** aceito (v6.6.4) · **Data:** 2026-12-17 ·
**Contexto:** v6.6.4, "Fonte API, etapa 4: Demonstrativo remontado" (quarta da série v6.6.0 → v7.0.0, decidida pelo Yan em 03/12/2026; Rota A; decisões D1–D9 do Yan em 17/12/2026, mais as leituras de D7 e D3 confirmadas no mesmo dia) ·
**Briefing:** `docs/briefings/briefing-v6-6-4-fonte-api-demonstrativo.md` · **Spec técnica:** `docs/specs/v6-6-4-m4-m6-desenho.md` ·
**Migrations:** `0326` (correção da regra `itens` da sombra de Operação), `0327` (sombra, espelhos, conferência, costuras da chave) e `0328` (visão de fonte e leitores), aplicadas em 17/12/2026, mais `0329` (mês corrente cortado no dia, como o upload, achado da medição real) e `0330` (semente da lista nominal); todas aditivas. DOWNs em `supabase/patches/0326-rollback-corpo-vivo.sql`, `0327-down-sombra-demonstrativo.sql`, `0328-down-visao-fonte-demonstrativo.sql` (aplicar 0328 → 0327) e `0329-rollback-corpos-vivos.sql` ·
**Código:** `src/lib/monde/demonstrativo/` (transform, carga, conferência), `src/lib/monde/client.ts`, `src/app/api/monde/ingest/route.ts`, `src/lib/ingestao/fonte-bases.ts`, `src/lib/monde/contas/conferencia-sombra.ts`, `scripts/monde/fonte-base.mjs`

## O problema

O Demonstrativo por competência (`raw.demonstrativo_competencia`) é a última base financeira lida pela DRE que ainda nasce só de planilha. A API do Monde não tem o relatório. O estudo de 24/11/2026 mostrou que ele pode ser remontado com três fontes, e a sondagem da M2 (17/12) mediu cada uma contra o upload. Restrições medidas que mandam no desenho:

1. **Quatro leitores leem o upload direto.** Além de `financeiro.vw_dre_competencia`, leem `raw.demonstrativo_competencia` sem passar pela visão: `get_dre_competencia_mensal`, `get_marketing_proporcao_receita`, `dre_comp_estrutura` e `provisionar_dre_comp_par__nucleo`. Repontar só a visão deixaria a DRE metade numa fonte, metade na outra.
2. **O bloco da venda inclui produtos cancelados.** O espelho de Vendas por produto da v6.6.0 só lê produtos ativos e dava 2/9 linhas; com cancelados, 27/27 ao centavo (set–nov/2026). Ampliar o CHECK `situacao` daquele espelho é destrutivo e mudaria a conferência de Vendas.
3. **`/refunds` não tem filtro incremental.** Cada passada relê a lista inteira: 208 páginas, ~270 s no ritmo de 1 chamada / 1,3 s. A trava da API é uma só para todos os ticks. O tick de contas está no teto (mediana 215 s de 230) até a fila da sombra drenar (~22/12).
4. **A categoria da API não traz o grupo**, e Welcome Labs são duas categorias homônimas (receita e despesa), em grupos diferentes no upload.
5. **Três categorias e seis regras por tipo de conta** que deixam conta × categoria fora do Demonstrativo foram achadas por ajuste, não por metadado. Elas levam os resíduos de 2024–25 de 61 para 30 e os de 2026 de 21 para 12. Só a conferência diária as mantém honestas.
6. **Upload e API são fotos de instantes diferentes** (premissa do ADR-0187).

## A decisão

1. **Sombra de três blocos, paralela, sem tocar nada vivo (`0327`).** `monde.sb_demonstrativo` (`UNLOGGED`, grão competência × grupo × descrição, com o bloco de origem) é refeita por `monde_sb_regenerar_demonstrativo()` a partir de:
   - **categorias:** `sb_conta` ⋈ `conta_categoria` ⋈ `categoria`, fora canceladas, excluídas, repasse e as regras de exclusão declaradas em `monde.dem_regra_exclusao` (9 do estudo + 9 de ajuste, com a origem ao lado), mês da emissão, sinal pela natureza. Grupo pela exceção por (descrição, natureza) (`dem_categoria_grupo`, Welcome Labs), depois por `financeiro.dim_categoria`, senão "Sem grupo" com aviso.
   - **venda:** o espelho próprio com cancelados, nas 13 linhas do bloco.
   - **reembolsos:** cliente e fornecedor pelo tipo, mês pela emissão.

   Tipo (Receitas/Despesas) vem do grupo (`dem_grupo_tipo`). **Os três blocos cortam no dia (SP) da regeneração (`0329`):** o upload é exportado com emissão até o dia da exportação, e a sombra levava contas já lançadas com emissão futura (folha, pró-labore, DAS…), o que dava 38 divergências no mês em curso. Com o corte, o mês corrente fica como o do upload de hoje. A regeneração roda por `pg_cron` direto no banco (`monde-sb-demonstrativo`, minuto 44, livre no mapa do ADR-0187), com lock próprio (4017090, sempre `try`) e log em `monde.sb_regeneracao_demonstrativo`. **`completa`** só quando as leituras estão em dia: 0 pendências `inicial`, nenhuma pendência de venda marcada há mais de 12 h, espelho de vendas não vazio, passada de reembolsos fechada nas últimas 6 h e projeção `sb_conta` regenerada nas últimas 3 h.
2. **Espelhos próprios, sem mexer na v6.6.0 (`0327`).**
   - `monde.dem_venda_produto` guarda os produtos ativos e cancelados, com só os valores que o bloco usa (nada de pagante nem passageiro).
   - `monde.dem_reembolso` guarda id, tipo, valor e datas (a `description` não é guardada).
   - Os dias a reler (`monde.dem_venda_pendencia`) nascem de uma semente `inicial` (2024-01-01 → hoje) e depois espelham, por gatilho, toda marcação da v6.6.0. Um dia da semente ainda não lido continua `inicial`.
3. **Leituras como passo do tick de Vendas por produto (execução técnica da D7).** As leituras rodam depois da carga da v6.6.0, sob a mesma trava, nos minutos 7, 22, 37 e 52, onde esse tick usa hoje 5–35 s de 230.
   - O passo tem **cliente próprio com prazo em ~110 s do início**, que vale também para as esperas de repetição, e **ritmo da API compartilhado** com o cliente da carga. Assim cabe nos 120 s do `pg_net` e nunca encontra o tick de contas das :10 com a trava presa.
   - Primeiro vêm as faixas de vendas pendentes, depois páginas de reembolso. A passada é **dividida entre ticks com cursor** em `monde.ingest_control` e fecha com guarda "encolheu" (menos de 90% do conhecido). Item que falta em duas passadas sai.
   - Erro de conteúdo numa faixa pula a faixa. Falha de infraestrutura encerra o passo. Nenhum dos dois muda o status de Vendas por produto: a saúde é vigiada pela conferência.
4. **Promoção para `monde.api_demonstrativo` (`LOGGED`) e chave sob a DRE (`0327`, `0328`).**
   - Com a chave em `api`, o ciclo promove a sombra completa por cópia: `DELETE … WHERE true` + `INSERT`, nunca `TRUNCATE`, porque a visão `UNION ALL` a lê.
   - A promoção usa guarda "encolheu", com o upload como referência na primeira vez. Os locks são 4017090 → 4017010 (o da promoção do upload), sempre `try`.
   - `monde.vw_fonte_demonstrativo` é `UNION ALL` do raw e da cópia, com filtro pela chave sem coluna (vira one-time filter). `vw_dre_competencia` e os quatro leitores passam a ler essa visão.
   - Ficam no raw, de propósito, o que mede o **arquivo**: status do upload, soma por ano e promoção da carga.
   - Com a chave em `upload`, a saída é idêntica: ensaio revertido com 8/8 saídas de conteúdo igual, e o ramo da API aparece como *never executed* no plano.
   - A chave nasce em `upload`. A troca (`monde_sb_fonte_definir` → `monde.sb_fonte_definir_demonstrativo`) exige `monde_sb_pode_ligar` e é **ato do Yan, fora desta versão**.
5. **Conferência diária e lista nominal (D2, D3, D6).**
   - **Execução:** `monde_sb_conferir_demonstrativo()` compara sombra × upload na janela da sombra, com ausente ≡ 0. O TS a roda 1×/dia a partir das 07h SP, no tick `contas-conferencia`.
   - **Classes:**
     - `lista_nominal`: diferença igual ao centavo à guardada em `monde.sb_lista_nominal_dem`.
     - `em_transito`: conta, item ou dia que mudou depois do corte, que ainda está pendente, ou com data entre o dia da exportação do upload e o dia da regeneração (`0329`).
     - `real`: todo o resto.
   - **Gravação e alarmes:** a conferência grava pela mesma `monde_sb_conferencia_gravar` da v6.6.3 e abre o alarme `sombra_api` `divergencia:demonstrativo` quando há real. A saúde vira `parada:demonstrativo` com mais de 28 h sem regeneração completa. Com a chave em `api`, a D6 alarma "ano fechado alterado" pela API.
   - **Lista nominal (D3):** recebe todas as diferenças de 2024–2025 com o valor medido: 34 linhas, Σ −R$ 18.174,99 (semente `0330`). De 2026 em diante, só o que tiver causa.
   - **Critério D2 em `pode_ligar`:** os critérios da v6.6.3, mais meses fechados ao centavo fora da lista e leituras completas hoje. A função passa a **falhar fechada** para todas as bases: lista de critérios vazia ou `ok` nulo reprova.
6. **Carimbo e bandeja (D4, D5).** O texto do carimbo não muda: "Competência · Última atualização em …", com a hora do ciclo da API quando ligado. O mês parcial segue a regra de hoje. Par novo vindo de promoção da API vai para a bandeja e o e-mail que já existem (`par_novo_bandeja`), por promoção.
7. **Correção da regra `itens` da sombra de Operação (`0326`, decisão do Yan de 16/12).**
   - **Regra nova:** conta com item sem venda de valor ≠ 0 passa a valer só a soma dos itens da venda, como faz o robô.
   - **Conferido no ciclo seguinte à aplicação:** mudaram exatamente os 14 pares conta × venda do padrão, e os 5 que o robô tem passam a bater. As outras cinco regras ficaram idênticas em linhas e soma.

## Alternativas descartadas

- **Estender o espelho da v6.6.0 para cancelados.** Ampliar o CHECK `situacao` é destrutivo e mudaria a conferência de Vendas. Daí o espelho próprio.
- **Cron próprio de reembolsos ou processo novo no vigia.** Processo novo exige ampliar os CHECKs de `ingestao.execucao`/`expectativa`, o que é destrutivo.
- **Passada de reembolsos no tick de contas** (o texto da opção da D7). Esse tick está no teto até ~22/12. No de Vendas por produto a passada fica horária desde já, com a mesma decisão (dividida em ticks, sem cron próprio).
- **Repontar só `vw_dre_competencia`.** Quatro leitores leem o raw direto, e a DRE ficaria mista.
- **Congelar 2024–2025 do último upload** (a alternativa da D3). O Yan escolheu tudo pela API, com as diferenças desses anos na lista nominal.
- **Tolerância em reais** (D2). Nenhuma: a lista nominal é nominal, ao centavo.
- **Grupo só pelo nome da categoria.** Welcome Labs tem duas categorias homônimas em grupos diferentes. O grupo sai de (descrição, natureza).
- **`TRUNCATE` na cópia lida pela tela.** Não é MVCC-safe sob leitor: a cópia usa `DELETE`, como as `api_*` da v6.6.3.

## Consequências

- **Nenhuma tela mudou:** a chave está em `upload`. O critério D2 só começa a contar no deploy, quando o tick `contas-conferencia` passa a conferir.
- **2026 tem 6 resíduos sem causa conhecida nos meses fechados** (M7, 17/12: Acréscimos Cobrados set +1.112,23 e abr +26,32; Reembolso / Carta de Crédito mar −857,00; Prejuízos set +2,00; Desconto da venda jun −1,58; Diferença Apuração de Baixas C mar +0,01). Pela D3 eles **não** entram na lista nominal. A conferência os classifica como `real`, o alarme `divergencia:demonstrativo` abre no 1º dia e fica aberto (alarme de estado só notifica ao abrir). O critério D2 não fecha enquanto o Yan não decidir a causa, ou outra regra, para cada um.
- **As regras de ajuste podem envelhecer.** Se o Monde mudar o padrão de lançamento, o mês volta a divergir como `real`.
- **O tick de Vendas por produto passa a segurar a trava da API por até ~110 s** a cada 15 min (era 5–35 s), porque a passada de reembolsos quase sempre tem trabalho.
- **Com a chave em `api`, os alarmes do upload continuam:** o "ano fechado alterado" calculado pelo arquivo segue disparando junto do D6 pela API. Desligar os do upload é da v7.0.0.
- **Caso-limite aceito:** venda só com produtos cancelados cuja data de venda muda não marca o dia antigo, porque a v6.6.0 não tem linha dela. A releitura mensal corrige.
- **Voltar atrás** é pela chave, sem migration. Os DOWNs existem para remover a estrutura, na ordem 0328 → 0327, com a chave em `upload` (os dois verificam).
