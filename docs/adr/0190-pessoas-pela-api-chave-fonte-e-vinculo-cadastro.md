# ADR-0190 — Pessoas pela API: espelho de lista fechada, releitura diária em pedaços + webhook, conferência nos nomes faturados, chave de fonte em `upload` e vínculo do Cadastro por id; duas regras novas do Demonstrativo (emenda ao ADR-0189)

**Status:** aceito (v6.6.5) · **Data:** 2026-12-21 ·
**Contexto:** v6.6.5, "Fonte API, etapa 5: Pessoas pela API" (quinta da série v6.6.0 → v7.0.0, decidida pelo Yan em 03/12/2026; Rota A; decisões D1–D11 do Yan em 21/12/2026, revisadas com o advisor, mais seis leituras confirmadas no mesmo dia) ·
**Briefing:** `docs/briefings/briefing-v6-6-5-fonte-api-pessoas.md` (o §4-bis vale sobre o §4) · **Spec técnica:** `docs/specs/v6-6-5-desenho.md` ·
**Migrations:** `0331` (Demonstrativo: regras 1 e 2, D8, D9) e `0332` (Pessoas), aditivas, aplicadas em 21/12/2026; `0333` (processo `monde-pessoas` no vigia + 5 linhas da lista nominal), **destrutiva, aplicada pelo Yan em TTY**. Rollback dos corpos vivos em `supabase/patches/0331-rollback-corpos-vivos.sql` e `0332-rollback-corpos-vivos.sql`; o DOWN da 0333 vai comentado no próprio arquivo ·
**Código:** `src/lib/monde/pessoas/` (carga, conferência), `src/lib/monde/client.ts`, `src/lib/monde/schemas.ts`, `src/app/api/monde/ingest/route.ts`, `src/app/api/monde/webhook/route.ts`, `src/app/financeiro/faturamento-corp/cadastro-actions.ts`, `src/components/financeiro/vinculo-pessoa.tsx`, `src/components/ui/combobox.tsx`, `src/lib/email/template.ts`, `scripts/monde/fonte-base.mjs`

## O problema

Pessoas é a última base do Monde que só chega por planilha, e a única que ainda parseia no cliente. Quem a lê é o
Faturamento Corporativo, por `buscar_pessoas`, para montar boleto, NF e o cliente no Asaas: CPF/CNPJ, endereço, CEP,
cidade, UF e e-mail. Restrições medidas na sondagem (M2, 21/12) que mandam no desenho:

1. **A API não informa quando uma pessoa mudou.** `/people` não tem `updated_at`, e o filtro `updated_since` é ignorado.
   A lista vem em **ordem alfabética**, com cursor = nome em base64 (dado pessoal na URL) e no máximo 50 por página.
   Uma passada completa custa ~1.335 páginas, ~30 min da trava da API, que é uma só para todos os ticks.
2. **A API traz muito mais que o upload:** passaporte, nascimento, gênero, nome da mãe e, no detalhe, cartões de
   crédito, anexos e foto.
3. **O upload de Pessoas é esporádico** (o último em 01/12). O protocolo da série, "base inteira igual ao upload por
   duas semanas", não se aplica: toda edição no Monde viraria divergência.
4. **A cidade vem só como id.** UF e país só existem em `/cities/{id}`.
5. **O faturamento casa por nome.** Hoje vale "o primeiro que aparece" para homônimo, sem ordem garantida, e 52
   clientes do Cadastro não acham pessoa pelo nome.
6. **A reimportação do Cadastro recria as linhas com id novo** (`importar_clientes_corp`, 0307), então um vínculo
   guardado na linha do cliente não sobrevive.
7. **`monde.pessoa` (0290) já existe:** é um cache de nomes, com 3.014 linhas, que nunca apaga e é lido por outros
   fluxos.

## A decisão

1. **Espelho próprio de lista fechada (`0332`, D2).** `monde.pessoa_api` guarda só as 17 colunas do upload, mais id do
   Monde, tipo (PF/PJ), data de criação, hash, `mudou_em` e `faltas`. Fica separado de `monde.pessoa`, cujo contrato de
   cache não muda. A gravação (`monde_pessoa_gravar`/`monde_pessoa_aplicar`) aceita uma **lista fechada de 18 chaves**:
   chave a mais recusa o lote inteiro. IE só de PJ, porque em PF o `rg_ie` é o RG. **Nenhuma resposta crua da API é
   guardada.**
2. **Releitura diária em pedaços + webhook (D3, D4).**
   - O tick `pessoas` roda nos minutos **1, 16, 31 e 46**, com 160 s de leitura e até 45 s de espera pela trava.
     Os minutos saíram de 3 dias de `ingestao.execucao`: a janela termina antes da conferência de :05. O cron
     `monde-pessoas` **nasce inativo**; ligar é ato do Yan.
   - Cada tick faz três passos:
     - **pendências do `people.*`**, relidas por `GET /people/{id}`; 404 = exclusão;
     - **cidades pendentes**, no máximo 40 e 30% do orçamento, num cache `monde.cidade`. Cidade 404 ou sem nome
       fica `ausente` e é relida em 7 dias;
     - **a passada do dia**, com o cursor gravado **depois** da página.
   - A passada fecha com guarda "encolheu" (menos de 90% do conhecido). Item que falta em duas passadas sai.
   - Se a passada encolher, a próxima espera 20 h. O banco recusa fechar uma passada que não é a vigente
     (`PASSADA_DESATUALIZADA`).
   - O webhook só marca a pessoa para reler. O conteúdo do aviso nunca é gravado.
3. **Conferência só no que o faturamento usa (D5).**
   - Roda 1×/dia, a partir das 07h SP, como passo do tick `contas-conferencia`.
   - **População:** os nomes faturados em produção e os clientes do Cadastro com par. As outras ~66 mil pessoas só
     geram estatística.
   - **Campos comparados:** os fiscais (CPF/CNPJ, endereço, CEP, cidade, UF, e-mail), na forma do upload
     (`pessoa_como_upload`). A Razão Social igual ao nome vem vazia, como o upload a exporta.
   - **Classes:**
     - `igual`;
     - `em_transito`: pessoa mudada depois do upload;
     - `vinculo_manual`: escolha do Yan diferente do upload pelo nome. Não trava a chave;
     - `vinculo_auto`: extensão técnica da D5, registrada para o Yan confirmar;
     - `real`.
   - **Alarmes `sombra_api`:**
     - `divergencia:pessoas`, de estado;
     - `parada:pessoas`: 28 h sem passada completa, só depois da primeira.
   - **Espelho velho:** com mais de 28 h, a conferência devolve `sem_sombra` e não conta o dia.
   - **Critério de ligar a chave** (`monde_sb_pode_ligar('pessoas')`, 6 critérios): o Yan sobe um export completo no
     dia em que a 1ª releitura terminar, e depois são duas semanas de conferência limpa.
4. **Chave de fonte `pessoas` em `upload` (D1, D6).**
   - `buscar_pessoas` ramifica pela chave.
   - **Ramo `upload`:** fica idêntico (ensaio com md5 igual nos 68 nomes faturados).
   - **Ramo `api`** (só com a chave ligada):
     - caminho: nome da planilha → Cadastro (`norm_nome`) → vínculo → pessoa, devolvida **sob o nome consultado**,
       porque o faturamento casa pelo nome;
     - o nome nos documentos continua o da planilha;
     - sem vínculo, vale o nome, com regra fixa de homônimo: o cadastro mais completo e, no empate, o mais recente.
   - `pessoas` aparece em `fonte_bases()` como **base com chave e sem carimbo de tela**, porque nenhuma tela a mostra.
     É exceção declarada no contrato.
5. **Vínculo do Cadastro por id em tabela própria (D7).**
   - `app.cliente_pessoa_vinculo` é chaveada por `norm_nome(empresa)` e sobrevive à reimportação e ao "Apagar
     todos".
   - O vínculo `auto` é preenchido quando o nome acha exatamente uma pessoa. O `manual` vem da aba Cadastro, nunca é
     sobrescrito pelo automático e pode ser desfeito.
   - Vínculo de cliente que saiu do Cadastro fica **inerte**.
   - A aba mostra a coluna "Pessoa no Monde". A escolha é feita por combobox (WAI-ARIA, novo em `components/ui`),
     com candidatos de **documento parcial** (máscara no banco) e cidade/UF, no máximo 20, atrás do gate
     `financeiro/faturamento-corp` + `app.exigir_acesso`.
   - O faturamento só usa o id com a chave ligada (D7 × chave).
6. **Processo `monde-pessoas` no vigia, em patch destrutivo (`0333`).** Ampliar o CHECK de `ingestao.execucao`/
   `expectativa` é destrutivo. Entrou no mesmo patch do `DELETE` das 5 linhas da lista nominal, com guarda por valor:
   se não forem exatamente as 5, aborta sem apagar.
   Até a 0333, `abrirExecucao('monde-pessoas')` degrada para `null` e o tick roda sem registro.

## Emenda ao ADR-0189 — duas regras novas do Demonstrativo (`0331`)

As duas foram reinvestigadas na v6.6.4: subconjunto exato ao centavo, sem caso contra.

- **Regra 1:** desconto de produto que é operação fica fora da linha Desconto, no molde da Taxa de Serviço. O Monde já
  embute esse desconto no valor líquido, que entra em "Operação própria". Resultado: Desconto **35/35** meses iguais ao
  upload (eram 28).
- **Regra 2:** conta `sale_payment` em "Reembolso / Carta de Crédito" é a 19ª exclusão declarada em
  `dem_regra_exclusao`. Resultado: **17/17** meses iguais.

**Junto, também na 0331:**
- **D8, reembolsos:**
  - grava só o que mudou: a marca de "visto" fica em tabela `UNLOGGED` por passada, e só o item alterado é
    atualizado;
  - webhook `refunds.*`, com releitura por id;
  - a passada completa só cai para 1/dia depois da 1ª entrega do webhook.
- **D9, em trânsito:** item relido com o mesmo valor herda o `mudou_em` antigo e deixa de marcar o mês como "em
  trânsito".
- **Lista nominal:** as 5 linhas que as regras explicam deixam de divergir e saem na 0333. Os 4 resíduos de 2026 sem
  causa seguem `real` (D10: o Yan não aceita sem causa).

## Consequências

- **Nada muda nas telas nem no boleto/NF hoje.** A chave fica em `upload`, e a única tela alterada é a aba Cadastro
  (coluna nova).
- **A conferência de Pessoas só começa a valer depois de três atos do Yan:** ligar o cron, completar a 1ª releitura e
  subir o export completo. Antes disso, a conferência fica em `sem_sombra`.
- O webhook de Pessoas e o de reembolsos dependem de o Yan acrescentar `people.*`/`refunds.*` ao webhook já cadastrado.
  O formato do corpo só se confirma na 1ª entrega; corpo fora de `data[].id` uuid volta 400.
- O alarme do Demonstrativo segue aberto pelos 4 resíduos sem causa, e a chave dele não liga até haver causa (D10).
- **Riscos aceitos:**
  - pseudônimo md5 da amostra interna (fraco, não sai em e-mail);
  - enumeração possível na busca de candidatos, limitada a 20, com documento parcial e só para quem tem a área;
  - vínculo para pessoa que sumiu do espelho fica mudo na conferência;
  - sem histórico de troca de vínculo;
  - id venenoso na fila do webhook de reembolsos;
  - webhook que para de entregar sem aviso próprio (a passada completa segue cobrindo).
