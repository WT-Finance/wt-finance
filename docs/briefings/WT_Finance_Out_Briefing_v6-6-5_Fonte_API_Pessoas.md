# Out-briefing — v6.6.5 · Fonte API, etapa 5: Pessoas pela API

**PATCH** da série "Fonte API".
- **PR:** #331 (draft).
- **Branch:** `feat/v6-6-5-fonte-api-pessoas`, base `main` (o briefing veio no PR #330, mergeado em 21/12).
- **Briefing:** `docs/briefings/briefing-v6-6-5-fonte-api-pessoas.md` (APROVADO 21/12; o §4-bis vale sobre o §4).
- **Spec:** `docs/specs/v6-6-5-desenho.md`.
- **Migrations:** **0331** e **0332**, aditivas, **APLICADAS** em 21/12 (backup-gate verde). **0333 DESTRUTIVA, APLICADA pelo Yan em TTY em 21/12** (§3).
- **ADR:** **0190** (inclui a emenda ao ADR-0189 com as duas regras do Demonstrativo).
- **Numeração:** banco na **0332** (0333 na pasta, aguardando o Yan); livre **0334**. ADR livre **0191**.

## 1. Origem

É a quinta etapa da série "Fonte API" (decidida em 03/12): Pessoas passa a vir da API do Monde em paralelo ao upload.
Na mesma versão entram as duas regras do Demonstrativo reinvestigadas na v6.6.4. O Yan pediu: "inclua as regras na
próxima versão (não vamos abrir um patch só pra isso)".

Rota A: briefing aprovado em 21/12, com as decisões D1–D11 revisadas com o advisor a pedido do Yan, mais seis leituras
confirmadas no mesmo dia (§4-bis):
- **D1:** sombra + chave desligada + as 2 regras. Nenhuma troca de fonte.
- **D2:** só as 17 colunas do upload. Nunca passaporte, nascimento, nome da mãe, cartões, anexos ou foto, e nunca a
  resposta crua.
- **D3:** releitura completa 1×/dia, em pedaços.
- **D4:** webhook `people.*` ligado; cadastrar no Monde é ato do Yan.
- **D5:** export novo do Yan depois da 1ª releitura + 2 semanas nos campos fiscais dos nomes faturados.
  - **Leitura confirmada:** vínculo manual diferente do upload é classe própria e não trava a chave.
- **D6:** regra fixa de homônimo **só atrás da chave**.
- **D7:** vínculo do Cadastro por id **nesta versão**.
  - **Leituras confirmadas:**
    - automático quando o nome é único, escolha manual na aba Cadastro para os demais;
    - o faturamento só usa o id com a chave ligada;
    - o nome nos documentos continua o da planilha;
    - candidatos com nome, código, documento parcial e cidade/UF.
- **D8:** reembolsos gravam só o que mudou, e entra o webhook `refunds.*`.
- **D9:** correção do "em trânsito".
- **D10:** os resíduos de 2026 sem causa **não** são aceitos. O Yan abre as faturas 221867, 223625 e 207897.
  - **Confirmado:** o alarme do Demonstrativo fica aberto e mudo, e a chave não liga até haver causa.
  - As 5 linhas da lista nominal que as regras explicam são **apagadas** pelo Yan em TTY.
- **D11:** o upload de Pessoas não muda.

## 2. Entregue

| Missão | Commits | O quê |
|---|---|---|
| Abertura | `b9ebb865` | Validação briefing × repo (§9) e plano aprovado |
| M2 | `c9594152` | Sondagem só `GET`: custo da passada, paridade nos 68 faturados, encaixe da trava, D10 (spec §1) |
| M3 | `4d1727b2` | **0331**: regras 1 e 2 do Demonstrativo, D8 (só o que mudou + webhook `refunds.*`), D9 |
| M4 | `c5fd0cb9` | **0332**: espelho de Pessoas, cidades, webhook, conferência, vínculo, chave `pessoas`, cron inativo |
| Patch destrutivo | `da15b161` | **0333**: processo `monde-pessoas` no vigia + 5 linhas da lista nominal (Yan, TTY) |
| M5 | `8ef9b80c` | Tick de Pessoas, conferência diária, alarmes, webhook `people.*` |
| M6 | `8ca7f242` | Aba Cadastro: coluna "Pessoa no Monde" + combobox |
| Revisão | `1f1a8d22` | Achados do `revisor` no TS (1 ALTO, 4 MÉDIOS, BAIXOS) |
| Fechamento | este | ADR-0190, versão 6.6.5, CHANGELOGs, out-briefing, WORKING-CONTEXT, tipos |

## 3. Banco

As duas aditivas foram aplicadas por `npm run db:migrate -- --aditiva` com backup-gate verde. A cada uma: baseline
regenerado e `schema-baseline` verde.

- **0331** (16:32 UTC; a 1ª tentativa abortou no gate porque o tick de contas escreveu durante o export, e nada
  tocou a produção):
  - **Regra 1:** Desconto = 0 em produto de operação.
  - **Regra 2:** `sale_payment` em "Reembolso / Carta de Crédito" é a 19ª linha de `dem_regra_exclusao`.
  - **D8:**
    - `dem_reembolso_visto` (UNLOGGED), coluna `faltas`, upsert só do novo ou mudado;
    - webhook `refunds.*` com dedup e pendências;
    - rastro de 7 dias do que sai (`dem_reembolso_excluido`), para o trânsito da conferência;
    - frescor de 26 h com o webhook ativo.
  - **D9:** `dem_venda_produto.mudou_em`, herdado quando o item volta igual.
  - **Pós-push via REST (`service_role`):**
    - Desconto **35/35** e Carta **17/17** meses iguais ao upload;
    - conferência com 4 reais (os resíduos da D10), 2 em trânsito e 29 na lista nominal (eram 34).
  - Rollback dos corpos vivos: `supabase/patches/0331-rollback-corpos-vivos.sql`.
- **0332** (17:17 UTC):
  - **Tabelas:** `monde.pessoa_api` (lista fechada), `pessoa_visto` (UNLOGGED), `monde.cidade`,
    `monde.pessoa_pendencia` e `app.cliente_pessoa_vinculo`.
  - **RPCs `service_role`:** `monde_pessoa_*` e `monde_cidade_*`.
  - **RPCs `authenticated` com gate** `financeiro/faturamento-corp`: `faturamento_vinculos`,
    `faturamento_pessoa_candidatos` e `faturamento_vinculo_definir`.
  - **Chave `pessoas`:** `buscar_pessoas` ramificada, mais `fonte_definir`, `pode_ligar` (6 critérios), `fonte_bases`
    e `conferencia_gravar`.
  - **Cron `monde-pessoas`** em 1/16/31/46, **inativo**.
  - **Ensaios revertidos (2×):**
    - o ramo upload de `buscar_pessoas` dá md5 igual nos 68 nomes faturados (70 linhas);
    - escala com 66 mil pessoas sintéticas: cidades pendentes 0,7 s, conferência 1,3 s, candidatos 0,6 s, vínculo
      automático 0,6 s;
    - a troca forçada para `api` e a volta para `upload` dão resultado idêntico.
  - **Pós-push via REST (`service_role`, só leitura):**
    - 7 bases em `fonte_bases` (`pessoas` em upload);
    - conferência `sem_sombra/sem_passada_completa`;
    - `buscar_pessoas` com 70 linhas;
    - 251 clientes "aguardando a 1ª leitura";
    - cron inativo;
    - ACL conferida.
  - Rollback dos corpos vivos: `supabase/patches/0332-rollback-corpos-vivos.sql`.
- **0333 — DESTRUTIVA, NÃO aplicada** (`supabase/migrations/0333_ingestao_processo_pessoas_e_lista_nominal.sql`):
  - CHECKs de `ingestao.execucao`/`expectativa` e `ingestao_execucao_abrir` com o 9º processo, mais a expectativa
    inativa;
  - `DELETE` das 5 linhas da lista nominal por chave + valor, que aborta se não forem exatamente 5.
  - Guarda de efetividade (literais exatos dos CHECKs, `ELSE false`, função e expectativa) e DOWN literal, por pedido
    do `revisor-db` (§7).
  - Ensaios revertidos (17:03 e 17:51 UTC): lista 34 → 29; reais do Demonstrativo inalterados (4); a 2ª execução
    aborta sem apagar nada; um nome errado na lista aborta na guarda.
  - **APLICADA pelo Yan em TTY em 21/12** (`npm run db:migrate -- --destrutiva`, backup-gate verde). Conferência
    só leitura logo depois (~18:24 UTC):
    - o CHECK de `ingestao.execucao` tem os 9 processos; o de `expectativa` tem `monde-pessoas` e o `ELSE false`;
    - a função aceita `monde-pessoas`, o comentário cita os 9 e a ACL é só `postgres`/`service_role`;
    - a expectativa `monde-pessoas` existe, inativa, com 2 h;
    - a lista nominal tem 29 linhas e as 5 saíram;
    - os outros processos seguem registrando execuções, e o cron `monde-pessoas` segue inativo.
  - Baseline regenerado na 0333; `schema-baseline` e `bases-paridade` verdes.
- **Tipos (`src/types/database.ts`):**
  - As RPCs novas entraram no formato do arquivo.
  - **Achado:** 11 RPCs do Demonstrativo (v6.6.4) estavam no bloco `graphql_public` e foram movidas para `public`.
  - Com isso o conjunto de funções é **igual ao do gerador** (386 + 1).
  - Não regeneramos o arquivo inteiro: o CLI fixado (2.122.1) emite outro formato (`Args: Record<PropertyKey, never>`
    no lugar de `Args: never`), o que dá ~430 linhas de diferença sem mudança real (§11).

## 4. Sondagem (M2, só `GET`)

Spec §1:
- **Passada completa de `/people`:** ~1.335 páginas, ~30 min de API, 0×429.
- **Paridade nos 68 nomes faturados:**
  - 67 pares 1:1 e 1 homônimo dos dois lados;
  - iguais em documento, e-mail, telefones, número, complemento, bairro, cidade, IE e IM;
  - 1 endereço e 1 CEP diferentes, por edição depois do upload.
- **Regra de exportação nova:** o upload deixa a Razão Social vazia quando ela é igual ao nome.
- **Cidades:** só `/cities/{id}` traz UF e país.
- **Webhook:** evento desconhecido já volta 200, então cadastrar antes do deploy é inofensivo.
- **D10:** os R$ 0,01 e os R$ 2,00 seguem sem causa pelos dados. Há uma pista registrada para os R$ 0,01.

## 5. Medição real (M7)

- **Demonstrativo (0331):** medido em produção no pós-push (§3).
- **Pessoas:** a conferência completa **só existe depois de três atos do Yan**, todos posteriores ao deploy:
  1. ligar o cron;
  2. deixar a 1ª releitura terminar (~11 ticks);
  3. subir o export completo de Pessoas no mesmo dia.
- **Não rodei uma carga local da passada:** seriam 66 mil gravações e ~30 min da trava em horário comercial, o
  perfil das cargas suspeitas dos incidentes de 11/12 e 17/12. A medição pré-deploy de Pessoas fica sendo a paridade
  da M2 nos 68 faturados.
- **Não verificado por causa disso:** classes da conferência em dados reais, vínculo automático real (estimado em
  ~197 de 251) e cobertura real do cache de cidades.

## 6. Gates, conferência visual e revisão

### Gates (fechamento)
- `npx tsc --noEmit` e `npm run lint`: limpos.
- `npm run build`: verde.
- `npm test` (rodada final, 21/12 ~18:00 UTC): **3.526 verdes, 6 pulados, 1 vermelho + 1 arquivo vermelho**.
  - Arquivo vermelho: `oraculo-demonstrativo.test.ts`, por ENOENT da fixture `demonstrativo-cru.xlsx`, perdida
    desde a v6.0.0 (vermelho conhecido).
  - Vermelho: "Rendimento potencial do float", por timeout 57014 em `get_operacoes_weddings` no banco. É a mesma
    família dos timeouts antigos da rodada completa (§10) e passou isolado (4/4).
- Depois das correções da revisão:
  - áreas tocadas 1.027/1.027;
  - contrato (`rpc-contrato`, casos novos do vínculo e de `fonte_bases`), `schema-baseline` e `bases-paridade`
    verdes;
  - os grupos de Marketing e DRE caixa por centro deram timeout na rodada completa (antigo, §10) e passaram isolados.

### Conferência visual — NÃO FEITA (🔴 Yan)
- O `verificador-visual` depende do MCP Playwright, que não conectou.
- Pelo Chrome, o Janus local pediu login. **Não digitei senha:** o login autentica contra o Supabase de produção.
- O repositório não tem biblioteca de teste de componente.
- **Conferir no preview da Vercel do PR, com o seu login** (aba Faturamento Corporativo → Cadastro):
  - coluna "Pessoa no Monde", com todos "aguardando a 1ª leitura" (o espelho está vazio até o cron ser ligado);
  - aviso no rodapé enquanto a fonte for `upload`;
  - largura da tabela em tela normal e cheia.
- **A escolha manual só aparece depois da 1ª releitura.** Antes dela, todo cliente está em "aguardando a 1ª leitura"
  e não tem "escolher" (`permiteEscolher`). Por isso o combobox e a volta do foco do teclado **não rodaram em
  browser nenhum**, e a conferência deles fica para depois do deploy (§10, item 4.5).

## 7. Parecer da revisão

### `revisor-db` — 0331 (aprovada com ressalvas, sem CRÍTICO/ALTO)
Corrigidos antes do push:
- **M1:** `SET LOCAL lock_timeout`.
- **M2:** rastro de exclusão para o trânsito.
- **B6:** o webhook zera `faltas`.
- **B8:** chave `mudou_em` recusada.
- **B11:** helper sem EXECUTE para `service_role`.
- **B12:** nota do rollback.

Dispensado:
- **M3** (ordem de aplicação): a medição mostrou que as 5 linhas ficam com diferença zero e saem da conferência
  sozinhas.

Riscos aceitos:
- **B7:** a guarda "encolheu" tolera até 10% de vistos perdidos.
- **B9:** id venenoso na fila do webhook de reembolsos.
- **B5:** webhook morto invisível; a passada diária cobre.
- **B10:** relógios do banco × TS; ids minúsculos.

### `revisor-db` — 0332 (aprovada com ressalvas, sem CRÍTICO/ALTO)
Corrigidos antes do push:
- **M1:** fila de cidades com semi-join não correlacionado, mais índice em `cliente_pessoa_vinculo(pessoa_id)`.
- **M2:** vínculo de cliente fora do Cadastro fica inerte.
- **M3:** espelho com mais de 28 h não conta dia.
- **M4:** minuto do cron, por medição de 3 dias da trava: 1/16/31/46, com 160 s.
- **B2, B3, B4, B6, B9, B10**, mais a guarda `PASSADA_DESATUALIZADA`.

Registrados:
- **B1:** pseudônimo md5 fraco (não sai em e-mail).
- **B5:** enumeração na busca de candidatos. Limite de 20, documento parcial (máscara no padrão do Portal da
  Transparência), só com a área; campos aprovados pelo Yan na D7.
- **B7:** vínculo para pessoa ausente fica mudo na conferência.
- **B8:** sem histórico de troca de vínculo.

### `revisor-db` — 0333 (destrutiva; aprovada com ressalvas, sem CRÍTICO/ALTO)
Conferido pelo revisor:
- os dois CHECKs e o array de `ingestao_execucao_abrir` são os 8 da 0314 + `monde-pessoas`;
- o ramo `base` é idêntico, com o `ELSE false`;
- as 5 linhas do `DELETE` batem com a 0330 (chave, valor, origem);
- `BEGIN … COMMIT` atômico: o aborto do `DO` reverte também os CHECKs;
- o classificador a marca destrutiva pelos `DROP CONSTRAINT` de topo;
- não usar `NOT VALID` (a validação custa milissegundos).

Corrigido antes de entregar ao Yan:
- **MÉDIO 1:** o DOWN agora é SQL literal: CHECKs de 8, corpo e comentário da 0314, e as 5 linhas com o `motivo` da
  0330.
- **MÉDIO 2:** guarda de efetividade no molde da 0314. Ela confere o conjunto exato de literais dos dois CHECKs, o
  `ELSE false`, que a função aceita `monde-pessoas` e que a expectativa existe inativa.
- **BAIXOS:** `COMMENT ON FUNCTION` com os 9 processos; texto do teste de paridade.

Reensaio revertido depois das correções (17:51 UTC):
- aplicou em 2 s; lista 34 → 29; expectativa inativa;
- o processo novo é aceito e o inválido é recusado;
- a conferência mantém real 4;
- a 2ª execução aborta sem apagar;
- **prova negativa:** um nome errado na lista do CHECK aborta na guarda, com tudo revertido.

### `revisor` — TS de M3/M5/M6 (aprovado com ressalvas, sem CRÍTICO)
Corrigido em `1f1a8d22`:
- **ALTO:** foco do teclado na aba Cadastro. Ao sair da escolha, o foco volta ao botão "escolher/trocar" ou à célula.
  Salvar não tira o foco do campo (`readOnly` + `aria-disabled`). Alvo de clique de 24 px pelo `::after`, sem mudar
  a altura da linha.
- **MÉDIO 1:** `gravar()` com `try/finally` (spinner eterno com sessão expirada).
- **MÉDIO 2:** pessoa do webhook sem nome válido sai da fila como excluída, contada em `ignorados` e registrada
  **uma vez** em `erros`, só com o id. Cidade com forma inesperada vira ausente. Antes, as duas viravam erro a cada
  tick.
- **MÉDIO 3:** rua, CEP, documento e telefone que chegam como número são coagidos. Antes, a pessoa sumia do espelho em
  silêncio. Item da listagem fora da forma ainda fica de fora, mas agora o tick registra uma linha em `erros` com a
  contagem (pedido do advisor, abaixo).
- **MÉDIO 4:** o e-mail do alarme de Pessoas (assunto, título, linhas, amostra) fala de boleto e NF, não de tela.
- **BAIXOS:**
  - 401/403 na lista não zera a passada;
  - id fora da forma uuid fica fora do lote;
  - `aria-controls` só com a lista aberta;
  - espaço no `className` do combobox;
  - exceção das Server Actions logada só pelo nome.

Registrados:
- Queda entre `fechar` e `limpar()` da passada: 1 erro e espera de 20 h. Cura sozinho.
- Erro da conferência de Pessoas marca a execução inteira de `contas-conferencia` como `erro`, o mesmo acoplamento da
  sombra e do Demonstrativo.
- `reembolso(id)` usa `encodeURIComponent` e não `caminhoPorId`. É seguro (uuid vindo do banco), mas inconsistente.

### Advisor no fechamento (depois das correções)
Pontos levantados e o que foi feito:
- **A correção do MÉDIO 2 trocava um erro barulhento por exclusão calada.** Se o formato de `GET /people/{id}` fosse
  diferente da lista, toda pessoa avisada pelo webhook sairia do espelho.
  - Sondagem só GET em 21/12 18:01 UTC: a lista (50/50) e o detalhe (5/5) passam no schema da carga, e o detalhe vem
    sem envelope. A saída tinha só contagens, nomes de campo e tipos.
  - Mesmo assim, `ignorados > 0` agora vira uma linha em `erros` (o tick fica `erro` no Log de Ingestão), no webhook
    e na passada.
- **Os casos de contrato da aba passavam no vazio:** o espelho real está vazio, então nenhum item tinha `pessoa`.
  - Ensaio revertido em 18:03 UTC, com duas pessoas e dois clientes fictícios.
  - `faturamento_vinculos` (com um vínculo `auto` e um `manual`) e `faturamento_pessoa_candidatos` (2 linhas)
    passam no Zod.
  - O documento sai mascarado, e as chaves da pessoa são só nome, código, documento, cidade, UF e id.
- **O Esc saía da escolha durante a gravação**, com o Cancelar travado. Corrigido: enquanto salva, o teclado do
  combobox fica inerte, e só o Tab segue.
- **O combobox e o foco nunca rodaram em browser.** Declarado no §6, e a conferência passou para depois do deploy
  (§10).

### Auto-auditoria do orquestrador (depois das correções)
- **Briefing × realidade:**
  - D1–D11 e as seis leituras cumpridas como respondidas;
  - a classe `vinculo_auto` é extensão técnica da D5, para o Yan confirmar (§10);
  - a cadência dos reembolsos cai para 1/dia só depois da 1ª entrega do webhook (D8).
- **Erros do briefing:** o §4 previa o vínculo na linha do cliente, mas a reimportação recria as linhas (§9.1).
  O processo novo no vigia exige destrutiva, então foi junto do `DELETE` da D10 (§9.4).
- **Código das correções:** os diffs de `1f1a8d22` foram relidos e testados: 45 testes da carga, 27 do e-mail e lint
  dos componentes.

## 8. Advisor

- **Orquestrador, fase de briefing:** 1 consulta, a pedido do Yan ("revise com o advisor antes de fechar as
  decisões"). **Mudou o rumo:** gerou 4 perguntas extras (D10 confirmado, D5 × vínculo, campos da D7, nome nos
  documentos).
- **Orquestrador, implementação:** a contagem fina não foi preservada (sessão compactada).
- **Orquestrador, fechamento:** 1 consulta antes de declarar concluído. **Mudou o rumo:** 2 bloqueios (forma real de
  `/people/{id}` e contrato com pessoa preenchida), 1 correção (Esc durante a gravação) e a conferência de teclado
  declarada como não verificada (§7).
- **Retornos dos subagentes:**
  - `revisor` (TS): "Advisor: nenhuma";
  - `revisor-db` 0331: "não consultei advisor";
  - os demais não foram preservados.
- **Custo:** pendência do Yan (`/usage` é comando humano e não separa por agente).

## 9. Divergências briefing × repo e decisões técnicas que o desenho mudou

1. **Vínculo em tabela própria:** `importar_clientes_corp` (0307) apaga e recria as linhas `origem='planilha'` com id
   novo. O vínculo é chaveado por `norm_nome(empresa)`.
2. **`buscar_pessoas`, ramo `api`:** devolve a pessoa **sob o nome consultado**, porque o faturamento casa pelo nome
   (`mapaPorNome`).
3. **Combobox novo:** não havia seleção com busca em `src/components/ui/`.
4. **Processo novo = CHECK ampliado = destrutivo:** entrou no mesmo patch da D10 (0333), em vez de rodar como passo de
   outro tick. Pessoas precisa da janela própria de 160 s.
5. **`monde.pessoa` (0290) não foi reaproveitada:** é cache de nomes que nunca apaga e tem outros leitores. O espelho
   novo é `monde.pessoa_api`.
6. **Cron em 1/16/31/46:** o :02 da spec colidia com o incremental longo (p95 224 s) e com a conferência de :05.
7. **`pessoas` em `fonte_bases()` sem carimbo:** nenhuma tela a mostra. Fica fora de `BASES_COM_FONTE` e é declarada
   no caso de contrato.

## 10. 🔴 Pendências do Yan

1. ✅ ~~Aplicar a 0333 destrutiva~~: aplicada em 21/12, conferida e com o baseline regenerado.
2. 🔴 **Conferência visual da aba Cadastro** no preview da Vercel do PR (§6).
3. 🔴 **Merge do PR** e `/pos-merge`.
4. 🔴 **Depois do deploy, nesta ordem:**
   1. **Ligar o cron:** `select public.monde_pessoa_cron_definir(true);` como `service_role`. Posso preparar o comando.
   2. **Webhook:** acrescentar `people.changed`, `people.deleted`, `refunds.changed` e `refunds.deleted` ao webhook
      `1b18e1f6` no Monde. O formato do corpo só se confirma na 1ª entrega.
   3. **Export completo de Pessoas** no dia em que a 1ª releitura terminar (critério D5).
   4. **Vínculos manuais** na aba Cadastro, para os homônimos e os sem par.
   5. **Conferir o teclado na escolha** (nunca exercitado em browser):
      - Tab até "escolher", Enter, digitar, setas e Enter: o foco volta à linha;
      - Esc e Cancelar também devolvem o foco à linha;
      - durante "Salvando", o Esc não fecha.
5. **D10:** abrir no Monde as faturas 221867, 223625 e 207897 (Acréscimos Cobrados). Os R$ 2,00 de Prejuízos (set/26)
   e os R$ 0,01 da Apuração (mar/26) seguem sem causa pelos dados. O alarme do Demonstrativo fica aberto.
6. **Confirmar a classe `vinculo_auto`** (extensão técnica da D5): divergência entre o vínculo automático e o upload
   pelo nome é contada à parte e não trava a chave, como o manual.
7. **Painel da Supabase:** Disk IO e CPU do incidente de 17/12 19:00 → 18/12 07:00 (SP). Também a máquina do robô.
8. **`rpc-contrato`:** timeouts antigos em Marketing e DRE caixa por centro, só na rodada completa.

## 11. Fora desta versão (registros técnicos)

- Os BAIXOS registrados do §7.
- **`database.ts` e o gerador fixado:** o CLI 2.122.1 emite `Args: Record<PropertyKey, never>`, enquanto o arquivo
  vigente usa `Args: never`. Regenerar dá ~430 linhas de diferença sem mudança real, e as edições à mão já deixaram 11
  entradas no bloco errado (v6.6.4).
  - **Sugestão (destino 1 da régua):** um teste que compare o conjunto de funções do arquivo com o catálogo vivo.
  - Registrado também no ritual de fechamento.
- **Webhook de reembolsos ou de Pessoas que para de entregar** não tem alarme próprio; as passadas cobrem. Dá para
  vigiar por `max(recebida_em)` de `monde.webhook_entrega`.
- **Pessoas com nome vazio no Monde** ficam fora do espelho. Não afetam o faturamento, que casa pelo nome.

## 12. Arquivos

**Banco:**
- `supabase/migrations/0331_monde_demonstrativo_regras_d8_d9.sql`
- `0332_monde_pessoas_api.sql`
- `0333_ingestao_processo_pessoas_e_lista_nominal.sql` (destrutiva, aplicada pelo Yan em 21/12)
- `supabase/patches/0331-rollback-corpos-vivos.sql`, `0332-rollback-corpos-vivos.sql`
- `supabase/baseline/schema-v6.json`

**Código:**
- `src/lib/monde/pessoas/{carga,conferencia}.ts` (+ testes)
- `src/lib/monde/{client,schemas}.ts`
- `src/lib/monde/demonstrativo/carga.ts` (+ teste)
- `src/app/api/monde/ingest/route.ts`
- `src/app/api/monde/webhook/route.ts` (+ teste)
- `src/app/financeiro/faturamento-corp/cadastro-actions.ts`
- `src/components/financeiro/{cadastro-clientes,vinculo-pessoa}.tsx`
- `src/components/ui/combobox.tsx`
- `src/lib/faturamento/vinculo.ts` (+ teste)
- `src/lib/schemas-rpc.ts`
- `src/lib/email/template.ts` (+ `alarme-ingestao.test.ts`)
- `src/lib/ingestao/processos.ts`
- `src/components/admin/ingestao/tipos.ts`
- `src/lib/ingestao/bases-paridade.test.ts`
- `src/lib/rpc-contrato.test.ts`
- `src/types/database.ts`
- `scripts/monde/fonte-base.mjs`

**Docs:**
- `docs/adr/0190-pessoas-pela-api-chave-fonte-e-vinculo-cadastro.md`
- `docs/specs/v6-6-5-desenho.md`
- este out-briefing
- `CHANGELOG.md`, `src/data/changelog-diretoria.ts`, `docs/WORKING-CONTEXT.md`
