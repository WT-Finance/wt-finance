import Link from 'next/link'
import { SquarePen } from 'lucide-react'
import { getServerClient } from '@/lib/supabase/server'
import { requireArea } from '@/lib/auth/sessao'
import { type RpcLike } from '@/lib/rpc'
import { parseRpc } from '@/lib/schemas-rpc'
import { hojeSP } from '@/lib/fmt'
import { rpcDre } from '@/lib/dre/rpc-dre'
import { buscarUltimaCargaMovimentacao } from '@/lib/dre/ultima-carga-movimentacao'
import { carimboDaBase } from '@/lib/ingestao/fonte-bases'
import { lerFontesBases } from '@/lib/ingestao/fonte-bases-servidor'
import {
  dreMensalSchema,
  dreCompMensalSchema,
  type DreMensalLike,
  type DreLinha,
  type DreBandejaLinha,
} from '@/lib/dre/schemas'
import { chaveDeLinha, chaveDeBandeja } from '@/lib/dre/identidade'
import { janelaYtdCompetencia, rotuloJanela } from '@/lib/dre/janela-competencia'
import { mesParcialCompetencia, type MesParcial } from '@/lib/dre/mes-parcial'
import { montarDecomposicao } from '@/lib/dre/decomposicao-variacao'
import { montarPonte } from '@/lib/dre/ponte-regimes'
import CascataCard from '@/components/financeiro/dre/cascata-card'
import GradeProporcao from '@/components/financeiro/dre/grade-proporcao'
import UltimaAtualizacao from '@/components/metas/ultima-atualizacao'
import { montarProporcaoGrupos } from '@/lib/dre/proporcao-grupos'
import { rankingCaixaSchema, type RankingCaixa as RankingCaixaData } from '@/lib/fluxo/rpc-fluxo'
import RankingCaixa from '@/components/financeiro/ranking-caixa'
import TopSection from '@/components/shared/top-section'
import TabelaDre from '@/components/financeiro/dre/tabela-dre'
import ResumoExecutivo from '@/components/financeiro/dre/resumo-executivo'
import { LINHAS_COMPETENCIA } from '@/lib/dre/linhas-resumo'
import { PILL, PILL_NEUTRO } from '@/components/shared/botoes'
import TabelaDreCentro, { type TabelaDreCentroProps } from '@/components/financeiro/dre/tabela-dre-centro'
import { dreCaixaCentroSchema, paraDreCentroAno } from '@/lib/dre-centro/schemas'
import { montarAnoCentro } from '@/lib/dre-centro/montar'
import { rateioCscSchema } from '@/lib/dre-centro/rateio'
import { salvarRateioCsc } from './actions'

// DRE por Fluxo de Caixa (v5.3.0 · Onda 2) — a tabela hierárquica da controladoria
// (159 linhas) na aba definitiva. M4: a tabela lê a estrutura viva + o fato real via
// `get_dre_mensal` (a fixture da M0 saiu deste caminho — ver tabela-dre.tsx). Ano
// navegável por `?ano=` (pills na própria TabelaDre), janela de 3 anos
// [corrente-2, corrente], default = ano corrente no fuso de São Paulo. O editor da
// estrutura viva vive em página própria (/financeiro/dre/estrutura), atrás do botão
// "Editar estrutura" da toolbar.
//
// ⚠️ A **Decomposição dos Lançamentos** SAIU desta página na v5.7.1 (decisão do Yan). O
// "caminho de volta" que se guardava aqui CADUCOU com a acumulação da v5.9.2, e o
// componente `decomposicao-lancamentos.tsx` foi APAGADO na v5.10.0 (auditoria D1-007).
// Ainda restam, e saem juntos na migration destrutiva da v5.10.0: o
// `decomposicaoBlocoSchema` em `@/lib/dre/schemas` (com seus casos em
// `rpc-contrato.test.ts`) e a RPC `get_decomposicao_bloco` (0209) no banco.
// O `?preset=&from=&to=` era dele e ficou órfão: a página hoje só lê `?ano=`.
//
// RBAC: área própria 'financeiro/dre' (0197) — cobre ver E editar a estrutura (decisão
// firme; divisão ver/editar = futuro se precisar).

// ── Regime de COMPETÊNCIA (v5.8.0) ───────────────────────────────────────────
// A página passou a ter DUAS TopSections, e a de competência vem PRIMEIRO (decisão do
// Yan): fato gerador = data de EMISSÃO, fonte = `raw.demonstrativo_competencia` (upload
// próprio) lida por `get_dre_competencia_mensal` (0257), com árvore e de-para PRÓPRIOS
// (`financeiro.dre_comp_bloco`/`dre_comp_map`). O motor de caixa não é tocado.
//
// Cada regime navega o SEU parâmetro de URL — `?ano=` (caixa) e `?anoComp=` (competência).
// Um só faria a pill de um mover o outro.
//
// FAIL-SAFE: a seção nova só renderiza se a RPC do ano pedido respondeu. Ela é a primeira
// coisa da página, então um bloco quebrado no topo seria pior que a ausência dela — e o
// regime de caixa, que é a leitura consolidada da casa, segue inteiro de qualquer forma.

interface SearchParams {
  ano?: string
  anoComp?: string
}

function clamp(v: number, min: number, max: number): number {
  return Math.min(Math.max(v, min), max)
}

export default async function DrePage({
  searchParams,
}: {
  searchParams: Promise<SearchParams>
}) {
  await requireArea('financeiro/dre')

  const sp = await searchParams

  // Ano corrente NO FUSO DE SÃO PAULO — nunca `new Date().getFullYear()` cru (o
  // runtime do servidor roda em UTC; perto da virada do ano isso adiantaria/
  // atrasaria em relação ao calendário de SP). `hojeSP()` é o helper canônico.
  const anoCorrente     = parseInt(hojeSP().slice(0, 4), 10)
  const anoPedido       = parseInt(sp.ano ?? '', 10) || anoCorrente
  const ano             = clamp(anoPedido, anoCorrente - 2, anoCorrente)
  const anosDisponiveis = [anoCorrente - 2, anoCorrente - 1, anoCorrente]

  // Ano da seção de COMPETÊNCIA — parâmetro PRÓPRIO, mesma janela de 3 anos. A cobertura
  // real da base vem no payload (`anos`), e a pill de um ano sem dado fica desabilitada
  // pelo mesmo caminho que o caixa já usa (`consolidadoAnos` sem o ano ⇒ `semBase`).
  // ⚠️ Registrado: cobertura FORA da janela de 3 anos não é oferecida — é a mesma
  // limitação que o regime de caixa já tem, e hoje a base começa exatamente em 2024.
  const anoComp = clamp(
    parseInt(sp.anoComp ?? '', 10) || anoCorrente,
    anoCorrente - 2,
    anoCorrente,
  )

  const db = await getServerClient()

  // TODAS as chamadas em UM `Promise.allSettled` (não serializar) — `rpcDre` é o helper
  // de tipagem frouxa genérico do módulo (não específico de DRE apesar do nome),
  // reaproveitado aqui para as duas RPCs de Composição também, unificando o tipo
  // de retorno (`RpcLike`) sem o cast ad-hoc local que existia antes.
  //
  // Anos buscados = os da JANELA NAVEGÁVEL (`anosDisponiveis`, que a visão Consolidado
  // usa como caixas de seleção — qualquer combinação pode ser pedida sem ida ao servidor)
  // ∪ os DOIS anos seguintes (a coluna "Total do ano" da Mensal abre, por um toggle, o
  // previsto de ano+1/ano+2, como no modelo da controladoria). É sempre a MESMA RPC com
  // outro `p_ano` — nenhuma migration nova, e como tudo corre em paralelo o custo em
  // wall-clock é o da chamada mais lenta (medido: ~240ms aquecido para o conjunto).
  const anosSeguintesNums = [ano + 1, ano + 2]
  const anosDre = [...new Set([...anosDisponiveis, ...anosSeguintesNums])]

  // ⚠️ Tudo num `Promise.allSettled` ÚNICO, e o tratamento de falha é o `status` de cada
  // item — NUNCA `.catch()` na chamada. O que `rpcDre` devolve é o *thenable* do Supabase
  // (um builder com `.then`), não uma Promise: `.catch` não existe nele e estoura
  // "rpcDre(...).catch is not a function" em RUNTIME, sem o `tsc` reclamar.
  //
  // O frescor da base (`buscarUltimaCargaMovimentacao`) corre no MESMO tempo de espera,
  // mas FORA do `allSettled` acima: ele devolve `string | null`, não um `RpcLike`, e
  // enfiá-lo naquele array quebraria a indexação posicional que casa `anosDre[i]` com
  // `resultados[i]`. O `Promise.all` externo é seguro porque essa função é fail-safe por
  // construção (try/catch → `null`): ela nunca rejeita, então não derruba as outras.
  const empty: RpcLike = { data: null, error: null }
  const [resultados, ultimaCargaMovimentacao, fontesBases] = await Promise.all([
    Promise.allSettled([
      ...anosDre.map(a => rpcDre(db, 'get_dre_mensal', { p_ano: a })),
      // "Maiores variações" (v5.7.0) — veio do Fluxo de Caixa. Entra no MESMO estágio:
      // é mais uma chamada em paralelo, então não custa wall-clock nenhum.
      rpcDre(db, 'get_fluxo_ranking'),
      // ⚠️ COMPETÊNCIA ENTRA NO FIM, e nunca no meio (v5.8.0). Os índices deste array são
      // POSICIONAIS: a v5.7.1 já pagou por isso — tirar uma chamada do meio fez o ranking
      // ler o payload de um ANO da DRE, o `parseRpc` rejeitou em silêncio e o card virou
      // "sem movimentações". Acrescentar no fim não desloca ninguém.
      ...anosDisponiveis.map(a => rpcDre(db, 'get_dre_competencia_mensal', { p_ano: a })),
      // v6.5.1 — DRE de caixa por centro de custo do ANO CORRENTE, numa ÚNICA leitura pesada: a com o rateio
      // do CSC (0308). Sem rateio salvo ela é idêntica à sem rateio (provado no ensaio e no contrato), e o rateio
      // não tem mais chave liga/desliga (decisão do Yan, 24/11). Chamar as DUAS em paralelo com as outras
      // leituras da página estourava o statement_timeout de 8 s do `authenticated` (logs do preview, 24/11).
      // Entra no FIM (índices posicionais, ver acima). Os demais anos com centro vêm num 2º estágio abaixo.
      rpcDre(db, 'get_dre_caixa_centro_rateio', { p_ano: anoCorrente }),
      // Os percentuais do rateio (leitura leve).
      rpcDre(db, 'get_dre_rateio_csc'),
    ]).then(rs => rs.map(r => (r.status === 'fulfilled' ? r.value : empty))),
    buscarUltimaCargaMovimentacao(),
    // v6.6.3/M6c: fonte vigente das bases (fail-safe: erro ⇒ tudo `upload`, nunca rejeita).
    lerFontesBases(),
  ])

  const dreAnos = new Map(
    anosDre.map((a, i) => [a, parseRpc(dreMensalSchema, resultados[i], `get_dre_mensal(${a})`)]),
  )
  // ⚠️ Índice POSICIONAL: `resultados` espelha a ordem do `allSettled` acima. Quando a
  // Decomposição saiu (v5.7.1), o ranking andou de `+1` para `+0` — tirar uma chamada do
  // meio do array sem mexer aqui faria o ranking ler o payload de um ANO da DRE, que o
  // `parseRpc` rejeitaria em silêncio e o card viraria "sem movimentações".
  const rankingRes = resultados[anosDre.length]

  // Competência: os `anosDisponiveis.length` últimos itens, na ordem em que foram pedidos.
  // O deslocamento é `anosDre.length + 1` (os anos do caixa + o ranking) — declarado aqui
  // uma vez, e não espalhado em índices literais.
  const OFFSET_COMP = anosDre.length + 1
  const dreCompAnos = new Map(
    anosDisponiveis.map((a, i) => [
      a,
      parseRpc(dreCompMensalSchema, resultados[OFFSET_COMP + i], `get_dre_competencia_mensal(${a})`),
    ]),
  )

  const dre = dreAnos.get(ano) ?? null

  // ── DRE DE CAIXA POR CENTRO DE CUSTO (v6.5.1) ─────────────────────────────────
  // `get_dre_caixa_centro` (0306): árvores por centro (mesma fonte e mapa da tabela acima),
  // recebíveis antecipados identificados, taxa do Monde, eventos e cobertura. A atribuição das
  // antecipações (§3.4) roda no módulo puro (`montarAnoCentro`), o mesmo que os testes provam
  // contra o protótipo. FAIL-SAFE POR CARD: falha da RPC ⇒ o card mostra o erro sozinho; a tabela
  // da Empresa e o resto da página seguem.
  const OFFSET_CENTRO = OFFSET_COMP + anosDisponiveis.length
  const centroCorrente = parseRpc(dreCaixaCentroSchema, resultados[OFFSET_CENTRO], 'get_dre_caixa_centro_rateio')
  // Rateio do CSC (0308): os percentuais (null = a leitura falhou; o drawer avisa).
  const rateioCsc = parseRpc(rateioCscSchema, resultados[OFFSET_CENTRO + 1], 'get_dre_rateio_csc')
  // Só os anos com centro de custo no dado (derivado, nunca fixo — inv. 12). O corrente já veio;
  // os demais da janela, se houver, num 2º estágio (hoje só 2026 tem centro: não custa nada).
  const anosComCentro = (centroCorrente?.anos_com_centro ?? []).filter(a => anosDisponiveis.includes(a))
  const outrosAnosCentro = anosComCentro.filter(a => a !== anoCorrente)
  const outrosCentro = await Promise.allSettled(
    outrosAnosCentro.map(a => rpcDre(db, 'get_dre_caixa_centro_rateio', { p_ano: a })),
  ).then(rs => rs.map((r, i) =>
    parseRpc(dreCaixaCentroSchema, r.status === 'fulfilled' ? r.value : empty, `get_dre_caixa_centro_rateio(${outrosAnosCentro[i]})`)))
  const montarLeitura = (
    corrente: typeof centroCorrente,
    outros: ReadonlyArray<typeof centroCorrente>,
    rotulo: string,
  ): TabelaDreCentroProps['leitura'] => {
    if (!corrente) return { ok: false, motivo: 'erro' }
    if (anosComCentro.length === 0) return { ok: false, motivo: 'vazio' }
    const porAno = new Map([[anoCorrente, corrente], ...outrosAnosCentro.map((a, i) => [a, outros[i] ?? null] as const)])
    // Um ano com centro que não voltou NÃO some calado: número incompleto apresentado como completo é
    // pior que o card de erro (revisor, MÉDIO). A tabela da Empresa segue de qualquer forma.
    const leituras = anosComCentro.map(a => porAno.get(a) ?? null)
    if (leituras.some(r => r === null)) return { ok: false, motivo: 'erro' }
    try {
      const anos = (leituras as NonNullable<(typeof leituras)[number]>[])
        .sort((x, y) => x.ano - y.ano)
        .map(r => montarAnoCentro(paraDreCentroAno(r)))
      return { ok: true, anos }
    } catch (err) {
      // FAIL-SAFE POR CARD de verdade: uma exceção na montagem vira o estado de erro do card, não
      // derruba a página (que tem a tabela da Empresa).
      console.error(`[DRE por centro] montagem ${rotulo}`, err)
      return { ok: false, motivo: 'erro' }
    }
  }
  const leituraCentro = montarLeitura(centroCorrente, outrosCentro, 'com rateio (vazio = sem rateio)')
  const carimbosCentro = {
    centroCusto: centroCorrente?.centro_carregado_em ?? null,
    antecipacoes: centroCorrente?.antecipacoes_atualizado_em ?? null,
  }
  // v6.6.3/M6c: "Caixa" e "Centro de custo" são bases com chave de fonte; em `api` o carimbo vira o do espelho.
  // Com `upload` o resultado é o instante de sempre, intocado.
  const carimboCaixa = carimboDaBase(fontesBases['lancamentos-movimentacao'], ultimaCargaMovimentacao)
  const carimboCentroCusto = carimboDaBase(fontesBases['lancamentos-centro-custo'], carimbosCentro.centroCusto)

  // ── JANELA DO YTD ────────────────────────────────────────────────────────────
  // Quantos meses entram no "YTD" de TODOS os anos comparados. Ancorado em HOJE
  // (mês corrente no fuso de SP), NUNCA no ano exibido: "year to date" é, por
  // definição, jan..mês-corrente do calendário — não muda porque o usuário está
  // olhando um ano fechado. Fixar a janela num número só é o que torna a comparação
  // honesta: "mesmo período" = a MESMA fatia do calendário em cada ano.
  //
  // ⚠️ Custou caro: antes isto era `dre?.mes_corrente ?? 12`, o mês do ano EXIBIDO.
  // Com `?ano=2025` (ano fechado, sem mês corrente) a janela virava 12 e o YTD de
  // TODO ano passava a ser o ano inteiro — a coluna "YTD 25" ficava idêntica à coluna
  // "2025" e o "YTD 26" somava dezembro de um ano que ainda não terminou. Números
  // plausíveis, silenciosamente errados; nenhum gate pega isso.
  const mesJanela = parseInt(hojeSP().slice(5, 7), 10)

  /** Indexa um payload por linha: `b:<chave>` (blocos/totalizadores) e `c:<categoria_id>`
   *  (categorias e bandeja) — o MESMO par de chaves que a tabela usa para casar as linhas
   *  entre anos (a estrutura pode ter mudado de um ano para o outro; casar por chave, e
   *  não por posição, é o que impede a coluna de escorregar de linha). */
  //
  // ⚠️ A convenção de chave NÃO mora aqui: vem de `@/lib/dre/identidade`, o MESMO módulo
  // que a TABELA usa para CONSULTAR estes mapas. Enquanto eram duas implementações (uma
  // aqui, outra lá), a igualdade dependia de ninguém mexer numa só — e divergir é
  // silencioso: a coluna do Consolidado passa a ler o valor de outra linha. A função
  // serve aos DOIS regimes, porque a identidade de cada espécie de folha está resolvida
  // dentro dela. (Deduplicação feita na v5.8.0, achado MÉDIO do `revisor`.)
  function indexar<T>(
    p: DreMensalLike,
    valor: (l: DreLinha | DreBandejaLinha) => T,
  ): Record<string, T> {
    const m: Record<string, T> = {}
    for (const l of p.linhas) {
      const k = chaveDeLinha(l)
      if (k) m[k] = valor(l)
    }
    for (const b of p.bandeja) m[chaveDeBandeja(b)] = valor(b)
    return m
  }

  // Totais por linha de cada ano seguinte (visão Mensal, toggle do "Total do ano").
  // Ano que falhar sai da lista — fail-safe: a coluna simplesmente não aparece.
  const anosSeguintes = anosSeguintesNums
    .map(a => {
      const p = dreAnos.get(a)
      return p ? { ano: a, totais: indexar(p, l => l.total) } : null
    })
    .filter((x): x is { ano: number; totais: Record<string, number> } => x !== null)

  // ── Base do CONSOLIDADO (visão ano-a-ano, seleção MÚLTIPLA de anos) ──────────
  // Um registro por ano da janela navegável, com os três números que a visão precisa
  // por linha: o ano CHEIO (`total`), o YTD na janela acima e os vencidos em aberto
  // (`venc`). Tudo já resolvido aqui para que marcar/desmarcar um ano na tela seja
  // puramente client-side — nenhuma ida ao servidor ao mudar a seleção.
  const consolidadoAnos = anosDisponiveis
    .map(a => {
      const p = dreAnos.get(a)
      if (!p) return null
      return {
        ano: a,
        // `corrente` decide quem pode exibir previsto/vencidos: num ano FECHADO,
        // `total − ytd` é realizado de ago..dez, não previsão — rotulá-lo de "previsto"
        // seria mentira. Só o ano corrente tem previsto em aberto.
        corrente: p.relacao === 'corrente',
        porLinha: indexar(p, l => ({
          total: l.total,
          ytd:   l.meses.slice(0, mesJanela).reduce((s, v) => s + v, 0),
          venc:  l.venc,
        })),
      }
    })
    .filter((x): x is NonNullable<typeof x> => x !== null)

  // Maiores variações: categorias que mais pioraram/melhoraram o caixa no YTD contra a
  // MESMA janela do ano anterior — jan até o mês corrente, a mesma do Demonstrativo desde
  // a `0253` (antes o card cortava o ano anterior pelo dia-do-ano e os dois números não
  // reconciliavam). Falha ⇒ objeto vazio, e o card diz "sem movimentações para ranquear"
  // por conta própria — o mesmo desenho fail-safe que ele já tinha no Fluxo de Caixa.
  const rankingCaixa: RankingCaixaData =
    parseRpc(rankingCaixaSchema, rankingRes, 'get_fluxo_ranking') ?? { pioraram: [], melhoraram: [] }

  // ── COMPETÊNCIA: mesma montagem do caixa, pelo MESMO `indexar` ────────────────
  //
  // A janela do YTD é PARÂMETRO porque a competência precisa das duas: a tabela densa
  // segue no calendário (`mesJanela`, como a v5.8.0 entregou) e o Resumo Executivo corta
  // pela cobertura real da base (`mCob`, decisão da v5.8.1). Ver `janela-competencia.ts`
  // para o porquê — e note que os dois consumidores partem do MESMO payload e do MESMO
  // `indexar`, então a diferença entre eles é só a janela, nunca a fonte.
  function consolidadoComp(janelaYtd: number) {
    return anosDisponiveis
      .map(a => {
        const p = dreCompAnos.get(a)
        if (!p) return null
        return {
          ano: a,
          // No caixa, `corrente` quer dizer "ano com previsto em aberto". Na competência
          // não existe previsto — mas o campo tem o MESMO efeito útil: ele é o que impede a
          // visão Consolidado de mostrar uma coluna "ano inteiro" para um ano que não está
          // inteiro. Aqui `relacao === 'corrente'` significa "ano ainda não coberto até
          // dezembro pela base", e é exatamente quando rotular o total de "2026" seria
          // mentira (a base cobre jan–ago). PREV/VENCIDOS não voltam por isso: o modo está
          // travado em 'realizado', e `montarColunasCons` retorna antes de chegar neles.
          corrente: p.relacao === 'corrente',
          porLinha: indexar(p, l => ({
            total: l.total,
            ytd:   l.meses.slice(0, janelaYtd).reduce((s, v) => s + v, 0),
            venc:  l.venc,
          })),
        }
      })
      .filter((x): x is NonNullable<typeof x> => x !== null)
  }

  const consolidadoAnosComp = consolidadoComp(mesJanela)

  const dreComp = dreCompAnos.get(anoComp) ?? null
  // Qualquer ano que tenha carregado serve: a data de carga descreve a BASE inteira, não o
  // ano navegado — é ela que alimenta o selo de frescor no canto do card.
  const compQualquer = dreComp ?? consolidadoAnosComp.map(c => dreCompAnos.get(c.ano)).find(Boolean) ?? null

  // ── COMPLEMENTOS DA COMPETÊNCIA (v5.8.1) ─────────────────────────────────────
  // Três leituras derivadas dos payloads que já estão em mãos: linhas-chave (sumário),
  // decomposição da variação (o que moveu o resultado de um ano para o outro) e a ponte
  // entre regimes (por que os dois demonstrativos desta página mostram números
  // diferentes). NENHUMA chamada nova — ver o aviso no `Promise.allSettled` acima: os
  // índices daquele array são posicionais e acrescentar no meio já custou caro duas vezes.
  //
  // RECORTE PRÓPRIO, ancorado no ANO CORRENTE e independente da pill `?anoComp=` — a
  // mesma decisão do card "Maiores variações" do caixa. A pill navega o DEMONSTRATIVO;
  // estes três respondem "como estamos agora", e segui-la faria a ponte comparar o
  // regime de competência de 2024 com o caixa de 2026.
  const compCorrente  = dreCompAnos.get(anoCorrente) ?? null
  const compAnterior  = dreCompAnos.get(anoCorrente - 1) ?? null
  const caixaCorrente = dreAnos.get(anoCorrente) ?? null

  // A janela dos TRÊS componentes: jan até o último mês que a base de competência
  // cobre — e não até o mês do calendário (`mesJanela`, que a tabela densa usa). A base
  // de competência é um upload periódico: cortar pelo calendário somaria meses ainda não
  // carregados como se fossem zero, subestimando o YTD em silêncio. Cada card declara a
  // janela no subtítulo, que é o que explica a divergência quando ela aparecer.
  const mCob = compCorrente ? janelaYtdCompetencia(compCorrente) : 0
  const janela = rotuloJanela(mCob)

  // ── MÊS PARCIAL (decisão 14, v6.0.0/M7b) ─────────────────────────────────────
  // Fonte: `compQualquer` — o MESMO payload que já alimenta o selo de frescor acima.
  // `cobertura_ate`/`carregado_em` são GLOBAIS à base (não do ano navegado; ver
  // migration 0257/0260), então qualquer ano carregado serve. `null` quando nenhum mês
  // é parcial — a tabela e o Resumo Executivo simplesmente não marcam nada. SÓ RÓTULO:
  // não corta janela nenhuma, não muda `mCob`/`mesJanela`/`total`/`ytd`.
  const mesParcial: MesParcial | null = mesParcialCompetencia({
    cobertura_ate: compQualquer?.cobertura_ate ?? null,
    carregado_em:  compQualquer?.carregado_em ?? null,
  })

  // O Resumo Executivo da competência lê o MESMO consolidado da tabela densa, só que
  // cortado pela cobertura. É o que garante que ele e o demonstrativo nunca discordem
  // por CAMINHO — se discordarem, é a janela, e o subtítulo diz qual é.
  const consolidadoResumoComp = mCob > 0 ? consolidadoComp(mCob) : []

  // Fail-safe POR CARD (não por seção): cada um exige o seu e some sozinho. A ponte é a
  // única que depende dos DOIS regimes.
  // ⚠️ YTD × YTD, e não "ano cheio × YTD" (avaliado e DESCARTADO na v5.9.2 — ver o
  // out-briefing). Partir do fechamento do ano anterior exigia empilhar dois exercícios,
  // e a âncora final virava a soma dos dois: um número de 20 meses que não é linha de
  // demonstrativo nenhum. Aqui as DUAS âncoras são linhas da DRE, e cada degrau é uma
  // variação real porque os dois lados têm a mesma quantidade de meses.
  const decomposicao = compCorrente && compAnterior && mCob > 0
    ? montarDecomposicao(
        compCorrente, compAnterior, mCob,
        `Resultado ${anoCorrente - 1}`, `Resultado ${anoCorrente}`,
      )
    : null

  // Proporção de cada grupo sobre a Receita Bruta, ano a ano — os MESMOS payloads de
  // competência que a página já tem. Ano fechado conta 12 meses; o corrente conta a
  // janela da cobertura, e o módulo marca o ponto como parcial.
  const seriesProporcao = mCob > 0
    ? montarProporcaoGrupos(
        anosDisponiveis
          .map(a => {
            const p = dreCompAnos.get(a)
            if (!p) return null
            return { ano: a, payload: p, meses: a === anoCorrente ? mCob : 12 }
          })
          .filter((x): x is NonNullable<typeof x> => x !== null),
      )
    : []

  const ponte = compCorrente && caixaCorrente && mCob > 0
    ? montarPonte(compCorrente, caixaCorrente, mCob)
    : null

  return (
    <div className="space-y-6">
      {/* ── CABEÇALHO DA PÁGINA (v5.9.2) ────────────────────────────────────────
          Título e propósito à esquerda; o frescor das duas bases à direita, na mesma
          linha.

          Os dois selos moravam dentro dos respectivos cards de demonstrativo, em
          TopSections diferentes: para comparar a idade das bases era preciso rolar a
          página inteira. Juntos, a comparação é imediata — e ela é a pergunta real
          ("a competência está mais velha que o caixa?"), porque as duas safras são
          INDEPENDENTES e é isso que explica metade das divergências entre os regimes.
          `UltimaAtualizacao` devolve `null` sozinho quando não há data, então cada selo
          some por conta própria sem `&&` aqui. */}
      <div className="flex flex-wrap items-start justify-between gap-x-6 gap-y-2">
        <div>
          <h1 className="text-xl font-semibold text-text-primary">Demonstrativos de Resultado</h1>
          <p className="mt-0.5 text-sm text-text-subtle">
            Painel de acompanhamento dos demonstrativos de resultado por regime de
            competência e fluxo de caixa
          </p>
        </div>

        <div className="flex flex-col items-end gap-y-0.5 text-2xs">
          <UltimaAtualizacao
            iso={compQualquer?.carregado_em ?? null}
            prefixo="Competência · Última atualização em"
            iconSize={12}
            /* A régua de 45min do componente é a do CRON do Monde. Estas duas bases são
               de cadência HUMANA (upload da controladoria), e ali o alerta ficaria
               vermelho quase sempre — alerta permanente não é alerta, é ruído. */
            vigiarAtraso={false}
          />
          <UltimaAtualizacao
            iso={carimboCaixa.iso}
            prefixo="Caixa · Última atualização em"
            iconSize={12}
            vigiarAtraso={false}
            fonte={carimboCaixa.fonte}
            rotulo="Caixa"
          />
          {/* v6.5.1 — as duas fontes da DRE por centro de custo (datas vindas de get_dre_caixa_centro). */}
          <UltimaAtualizacao
            iso={carimboCentroCusto.iso}
            prefixo="Centro de custo · Última atualização em"
            iconSize={12}
            vigiarAtraso={false}
            fonte={carimboCentroCusto.fonte}
            rotulo="Centro de custo"
          />
          <UltimaAtualizacao
            iso={carimbosCentro.antecipacoes}
            prefixo="Antecipações · Último registro em"
            iconSize={12}
            vigiarAtraso={false}
          />
        </div>
      </div>

      {/* ── VISÃO GERAL (v5.8.1, conferência do Yan) ────────────────────────────
          A primeira seção da página deixa de ser um REGIME e passa a ser a leitura
          consolidada: os dois resumos lado a lado na vertical e, logo abaixo, a ponte
          que explica a distância entre eles. É a ordem em que a pergunta nasce — vê-se
          um resultado, vê-se o outro, e a pergunta seguinte é "por que diferem?".
          Cada regime segue com a sua TopSection abaixo, com o demonstrativo inteiro e a
          decomposição que é específica dele. */}
      {(consolidadoResumoComp.length > 0 || consolidadoAnos.length > 0 || ponte || seriesProporcao.length > 0) && (
        <TopSection titulo="Visão Geral">
          <div className="space-y-6">
            {consolidadoResumoComp.length > 0 && (
              <ResumoExecutivo
                titulo="Resumo Executivo · Competência"
                anosDisponiveis={anosDisponiveis}
                consolidadoAnos={consolidadoResumoComp}
                linhas={LINHAS_COMPETENCIA}
                mesParcial={mesParcial}
                /* A janela NÃO é declarada em subtítulo (decisão do Yan): o card fica com
                   a mesma anatomia do irmão de caixa logo abaixo. A explicação continua
                   no "?" — que é onde ela é procurada quando se procura. */
                ajuda={
                  'Os anos escolhidos aqui valem só para este resumo — a seleção é independente ' +
                  'das pills dos demais cards. "YTD" compara todos os anos na MESMA janela, que ' +
                  'aqui vai de janeiro até o último mês coberto pela base de competência (e não ' +
                  'até o mês do calendário, como no regime de caixa): a base vem de um envio ' +
                  'periódico, e contar meses ainda não enviados como zero encolheria o acumulado ' +
                  'sem aviso. A coluna do ano cheio aparece só para anos já encerrados.'
                }
              />
            )}

            {/* Resumo Executivo — CARD PRÓPRIO desde a v5.4.1, irmão do card da DRE e não
                mais um bloco dentro dele. Ele nunca dependeu de `dre` (o ano NAVEGADO), só
                de `consolidadoAnos`; morando dentro da TabelaDre precisava ser repetido nos
                dois ramos de render dela e sumia junto num ramo que não era dele.
                Desde a v5.7.0 ele tem PILLS PRÓPRIAS de ano (seleção aditiva) — a ancoragem
                fixa em `anoCorrente` saiu, e a seleção segue independente das pills dos
                outros cards, de propósito. */}
            <ResumoExecutivo
              titulo="Resumo Executivo · Caixa"
              anosDisponiveis={anosDisponiveis}
              consolidadoAnos={consolidadoAnos}
            />

            {ponte && (
              <CascataCard
                titulo="Ponte Competência ↔ Caixa"
                subtitulo={`YTD ${String(anoCorrente).slice(2)} · ${janela}`}
                ajuda={
                  'Por que os dois demonstrativos desta página mostram números diferentes. ' +
                  'Cada degrau é a diferença, naquele grupo de contas, entre o que foi movimentado ' +
                  'no caixa e o que foi reconhecido por competência. O repasse só existe no caixa; ' +
                  'os reembolsos, só na competência.'
                }
                cascata={ponte}
              />
            )}

            {/* Abaixo da ponte (decisão do Yan): os dois resumos dizem QUANTO, a ponte
                diz por que os dois regimes divergem, e a grade diz como a estrutura de
                custo se moveu ao longo dos anos. É a leitura que fecha a Visão Geral. */}
            {seriesProporcao.length > 0 && (
              <GradeProporcao series={seriesProporcao} />
            )}
          </div>
        </TopSection>
      )}

      {/* ── Regime de COMPETÊNCIA ────────────────────────────────────────────────
          Só renderiza com dado: um bloco quebrado é pior que a ausência dele, e o
          regime de caixa abaixo segue inteiro em qualquer cenário. */}
      {compQualquer && (
        <TopSection titulo="Regime de Competência">
          <div className="space-y-6">
            <TabelaDre
              dados={dreComp}
              ano={anoComp}
              anosDisponiveis={anosDisponiveis}
              /* Competência não tem anos seguintes: não há projeção a mostrar. */
              anosSeguintes={[]}
              consolidadoAnos={consolidadoAnosComp}
              mesJanela={mesJanela}
              titulo="Demonstrativo de Resultado por Competência"
              paramAno="anoComp"
              semPrevisto
              mesParcial={mesParcial}
              slotAcoes={
                <Link href="/financeiro/dre/estrutura-competencia" className={`${PILL} ${PILL_NEUTRO}`}>
                  <SquarePen size={13} />
                  Editar estrutura
                </Link>
              }
            />

            {/* A decomposição fica NO REGIME que ela decompõe: os degraus dela são folhas
                da árvore de competência, e o demonstrativo logo acima é onde se confere
                cada uma. A ponte, que fala dos DOIS regimes, subiu para a Visão Geral. */}
            {decomposicao && (
              <CascataCard
                titulo="Decomposição da Variação do Resultado"
                subtitulo={`Δ% YTD ${String(anoCorrente - 1).slice(2)}·${String(anoCorrente).slice(2)}`}
                ajuda={
                  'Do resultado do ano anterior ao deste ano, um degrau por grupo de contas, ' +
                  'na mesma janela de meses nos dois anos. Verde melhora o resultado, vermelho piora. ' +
                  'Grupos que variaram menos de R$ 500 são somados em "Outros ajustes".'
                }
                cascata={decomposicao}
              />
            )}
          </div>
        </TopSection>
      )}

      <TopSection titulo="Regime de Caixa">
        <div className="space-y-6">
          <TabelaDre
            dados={dre}
            ano={ano}
            anosDisponiveis={anosDisponiveis}
            anosSeguintes={anosSeguintes}
            consolidadoAnos={consolidadoAnos}
            mesJanela={mesJanela}
            slotAcoes={
              <Link href="/financeiro/dre/estrutura" className={`${PILL} ${PILL_NEUTRO}`}>
                <SquarePen size={13} />
                Editar estrutura
              </Link>
            }
          />

          {/* Maiores variações — veio do Fluxo de Caixa na v5.7.0. Compara categorias no
              YTD contra a MESMA janela do ano anterior: é leitura de DEMONSTRATIVO, e aqui
              ela responde "o que explica a variação" logo depois da tabela que a mostra.
              Recorte PRÓPRIO (YTD do ano corrente), independente do `?ano=` da tabela —
              e desde a `0253` os números reconciliam com a coluna "YTD" dela. */}
          <RankingCaixa data={rankingCaixa} />

          {/* v6.5.1 — DRE por centro de custo num CARD SEPARADO (decisão do Yan no GATE 1): a
              tabela da Empresa acima fica exatamente como era; o seletor de centro vive só aqui.
              Depois do "Maiores variações", que lê a tabela da Empresa e fica colado a ela. */}
          <TabelaDreCentro
            leitura={leituraCentro}
            rateio={rateioCsc}
            salvarRateio={salvarRateioCsc}
            anosDisponiveis={anosDisponiveis}
            mesJanela={mesJanela}
          />
        </div>
      </TopSection>
    </div>
  )
}
