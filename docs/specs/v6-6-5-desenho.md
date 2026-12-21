# v6.6.5 — Pessoas pela API: M2 medida e desenho das missões M3–M6

Briefing: `docs/briefings/briefing-v6-6-5-fonte-api-pessoas.md` (o §4-bis vale sobre o §4). Plano aprovado em 21/12.
Sonda fora do repo: `~/projects/relatorios-janus/sonda-v6-6-5/` (`m2a`–`m2g`). Só `GET` e leitura do banco; o log de
chamadas omite `cursor`, `name`, documento e contatos. Nada abaixo traz nome, documento ou contato de pessoa.

## 1. M2 — o que foi medido (21/12)

**(a) Custo da passada de `/people`**
- Amostra: 40 páginas (2.000 pessoas), **1,36 s por página** no ritmo de 1,3 s, 0×429.
- Passada completa: ~66,5 mil pessoas ≈ 1.335 páginas ≈ **30 min de API**.

**(b) Paridade upload × API nos 68 nomes faturados em produção**
- Os 68 acham pessoa pela API com o nome exato. O filtro `name` da API é "contém": 6 nomes trouxeram outros juntos, e
  o casamento tem de ser exato.
- **67 pares 1:1.** Um nome é homônimo nos dois lados.
- **Iguais em todos os pares com valor:** CPF, CNPJ, e-mail, telefone, celular, número, complemento, bairro, cidade,
  IE e IM.
- **Diferenças:** 1 endereço e 1 CEP (mesmo prefixo de 5 dígitos), ambos de pessoas criadas antes do upload de 01/12.
  Leitura: edição posterior ao upload, que o export completo da D5 resolve.
- **Regra de exportação nova:** o upload deixa a Razão Social **vazia quando ela é igual ao nome**. Foram 12 de 12
  casos "só na API", todos PJ. A conferência normaliza assim.
- **Formatos:**
  - documento: só dígitos (11 em PF, 14 em PJ);
  - `rg_ie`: é RG em PF (556 de 1.606 na amostra) e IE em PJ (24 de 394).

**(c) Cidades**
- A lista `/cities` traz só `id, name, ibge, siafi`. Já `/cities/{id}` traz também `state` e `country`, de onde saem
  UF e País.
- A amostra tem 215 cidades distintas em 2.000 pessoas. Cache por id, preenchido aos poucos; cidade pendente fica
  vazia, nunca errada.

**(d) Webhooks**
- Evento desconhecido com assinatura válida já volta 200 e é ignorado (`route.ts:130`), então cadastrar antes do deploy
  é inofensivo.
- O id de reembolso é uuid (10.312 de 10.312), compatível com o `AvisoSchema`.
- `PATCH /webhooks/{id}` existe, então os eventos novos podem entrar no webhook `1b18e1f6` (ato do Yan).
- O formato do corpo de `people.*`/`refunds.*` só se confirma na 1ª entrega. A rota rejeita (400) corpo fora de
  `data[].id` uuid, e isso fica vigiado na 1ª entrega.

**(e) Encaixe da D3 (trava da API, mediana em 48 h, por quarto de hora)**
- incremental :00 (12 s, máx. 224 s);
- conferência :05 (2 s);
- vendas-produto :07 (110 s);
- contas :10 (216 s);
- a fila histórica de contas **drenou** (0).
- **Janela livre:** de ~:00:12 até :07:00 de cada quarto de hora.
- **Tick de Pessoas:** minutos **1/16/31/46** (corrigido na M4 por medição: o :02 colidia com o incremental longo e a
  conferência de :05), com até 160 s de leitura. A passada diária sai em **~11 ticks**; não precisa
  de checkpoint.

**(f) D10: os dois resíduos pequenos, investigados pelos dados**
- **Apuração de Baixas C mar/26 +0,01.**
  - "Conta avulsa de fornecedor (`vendor_standalone`) fora do upload nesta categoria" explica exatamente jan/24 (0,03),
    dez/24 (322,42) e mar/26 (0,01), e quase abr/25 (27,77 contra 27,62).
  - **Mar/25 contradiz:** o upload conta o mesmo tipo (0,10), e a linha bate.
  - **Sem regra:** segue real (D10). Fica registrado como pista.
- **Prejuízos set/26 +2,00:** 16 contas, nenhuma de 2,00, nenhuma excluída. A soma da API é 36.245,69 e a do upload
  36.247,69. Sem candidato pelos dados.

## 2. M3 — Demonstrativo (migration 0331, aditiva; corpos a partir do catálogo vivo)

- **Regra 1:** em `monde_sb_regenerar_demonstrativo`, a linha Desconto vira `CASE WHEN COALESCE(pc.kind = 'operation',
  false) THEN 0 ELSE -v.desconto END`, no molde da Taxa de Serviço. Atualizar o `COMMENT`.
- **Regra 2:** `INSERT` em `dem_regra_exclusao` (`'Reembolso / Carta de Crédito'`, `'sale_payment'`, `'ajuste'`, nota).
- **D8, gravar só o que mudou:**
  - A marca de "visto" vai para uma tabela `UNLOGGED` por passada.
  - `dem_reembolso` ganha `faltas` (anulável→default 0).
  - `gravar` insere o novo e atualiza só o que mudou.
  - `fechar_passada`, com a guarda de 90% mantida, soma `faltas` só de quem faltou, zera quem voltou e apaga com 2
    faltas.
  - O critério de frescor da regeneração para reembolsos (passada completa em 6 h) passa a 26 h quando o webhook
    estiver ativo.
- **D8, webhook `refunds.*`:**
  - Tabela de entregas e de pendências próprias, e RPC de registro (`service_role`).
  - O tick relê `GET /refunds/{id}`; 404 confirma a exclusão.
  - A passada completa cai para 1 por dia só depois da 1ª entrega vista (chave em `ingest_control`).
- **D9:** `dem_venda_produto` ganha `mudou_em`. `monde_dem_venda_substituir` herda o `mudou_em` da linha antiga quando
  os valores são iguais. O `tv` da conferência troca `lido_em` por `coalesce(mudou_em, lido_em)`.
- **Prova:** regenerar via REST (`service_role`) e conferir Desconto 35/35 e Carta 18/18. As 5 linhas da lista nominal
  ficam com diferença zero. Só então vem o patch destrutivo.

## 3. M4 — Pessoas no banco (0332+, aditiva)

- **Espelho:** `monde.pessoa_api` com lista fechada de colunas (D2): id, código, tipo, nome, razão social, documento,
  e-mail, telefone, celular, endereço, número, complemento, bairro, CEP, cidade (id), IE (só PJ), IM, data de criação,
  hash, `mudou_em`, `faltas`.
  - Sem payload cru.
  - Teste estático no molde de `lista-fechada-centro-custo.test.ts`.
  - A marca de "visto" fica em tabela `UNLOGGED` por passada, como no D8.
- **Cidades:** `monde.cidade` (id, nome, ibge, UF, país).
- **Webhook de Pessoas:** tabela de entregas e de pendências de `people.*`.
- **Vínculo:** `app.cliente_pessoa_vinculo`, com chave `norm_nome(empresa)`, `pessoa_id`, origem `auto`/`manual` e
  autor/data.
  - O vínculo automático nunca sobrescreve o manual.
  - Sobrevive à reimportação do Cadastro e ao "Apagar todos".
- **Conferência diária** (passo no `contas-conferencia`):
  - população: nomes faturados mais Cadastro com par;
  - classes: igual, em trânsito (pessoa mudada depois do `carregado_em` do upload), vínculo manual (D5) e real;
  - alarme `sombra_api`: `divergencia:pessoas` e `parada:pessoas` (sem passada completa em 28 h).
- **RPC de candidatos** (gate `financeiro/faturamento-corp`): devolve id, código, nome, documento com máscara parcial e
  cidade/UF; no máximo 20.
- **Chave `pessoas`** em `upload`:
  - `buscar_pessoas` ramifica pela chave, e o ramo `upload` fica idêntico.
  - `CREATE OR REPLACE`, a partir do catálogo vivo, de `fonte_definir` (despacho próprio), `pode_ligar` (critério da
    D5), `fonte_bases`, `conferencia_gravar`/`conferir` e da lista TS.

## 4. Patch destrutivo (fora de `supabase/migrations/` até a hora; o Yan roda em TTY)

- `DELETE` das 5 linhas da lista nominal pela chave primária (0330:17, :18, :23, :28 e :44), depois da M3 regenerada.
- Processo `monde-pessoas` no CHECK de `ingestao.execucao` e em `ingestao_execucao_abrir` (molde 0311/0314). A
  expectativa do processo vem junto, se o vigia pedir.

## 5. M5/M6 — carga e app

- **M5:**
  - modo `pessoas` na rota `/api/monde/ingest` (`MODOS`) e cron em 1/16/31/46, nascido desligado;
  - em cada tick: pendências do webhook, depois cidades pendentes, depois a passada do dia em fatias de ~170 s;
  - no fim da passada: fecha, vincula automático e marca o dia;
  - a rota do webhook ganha o despacho evento → RPC.
- **M6:**
  - `buscar_pessoas`, ramo `api`: nome da planilha → Cadastro (`norm_nome`) → vínculo → pessoa, devolvida **sob o nome
    consultado**; sem vínculo, pelo nome com a regra de homônimo (D6);
  - combobox novo em `components/ui` e coluna de vínculo na aba Cadastro.
