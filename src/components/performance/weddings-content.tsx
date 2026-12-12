import { Suspense } from 'react'
import PeriodoFilter from '@/components/shared/periodo-filter'
import TopSection from '@/components/shared/top-section'
import WeddingsKpisSection from '@/components/weddings/weddings-kpis-section'
import WeddingsMixSection from '@/components/weddings/weddings-mix-section'
import VendasReceitaNegativaCard from '@/components/weddings/vendas-receita-negativa-card'
import CarteiraMartrixCard from '@/components/weddings/carteira-matrix-card'
import ProximosCasamentosCard from '@/components/weddings/proximos-casamentos-card'
import OperacoesSection from '@/components/weddings/operacoes-section'
import FluxoCaixaCard from '@/components/weddings/fluxo-caixa-card'
import FluxoCaixaTotaisCard from '@/components/weddings/fluxo-caixa-totais-card'
import DropdownOperacao from '@/components/weddings/dropdown-operacao'
import VendasEmAbertoCard from '@/components/weddings/vendas-em-aberto-card'
import UltimaAtualizacao from '@/components/metas/ultima-atualizacao'
import CabecalhoPerformance from '@/components/performance/cabecalho-performance'
import { JANELA_LARGA_ATRAS, JANELA_LARGA_FRENTE } from '@/lib/weddings/janela-fluxo'
import { getServerClient } from '@/lib/supabase/server'
import { unwrapRpc } from '@/lib/rpc'
import { parseRpc, carteiraWeddingsSchema } from '@/lib/schemas-rpc'
import { taxasCdiSchema } from '@/lib/weddings/schemas-float'
import { getBenchmarks } from '@/lib/config'
import { buscarUltimaCargaDaBase } from '@/lib/ingestao/ultima-carga-da-base'
import { carimboDaBase } from '@/lib/ingestao/fonte-bases'
import { lerFontesBases } from '@/lib/ingestao/fonte-bases-servidor'
import type {
  ProximosCasamentos, AcumuladoWeddings, VendasEmAberto,
  OperacoesLista, VendasReceitaNegativa,
} from '@/types/api'

interface Props {
  searchParams: { operacao?: string | string[] }
}

/** Assinatura frouxa — helper LEGADO (o `database.ts` era tratado como congelado até a v5.10.0; hoje é GERADO — ADR-0173). */
type RpcFrouxa = (
  fn: string,
  args?: Record<string, unknown>,
) => Promise<{ data: unknown; error: { message: string } | null }>

// OCULTADO v4.8.2 — cards de diagnóstico (Vendas em Aberto / Receita Negativa)
// mantidos no código para possível retorno; basta alternar a flag para true.
// MANTIDA (F12, v4.12): DESTRAVA = decisão da gestão de Weddings de reexpor o
// diagnóstico na visão principal (hoje esses cards vivem ativos em Trips/Corp).
const MOSTRAR_VENDAS_DIAGNOSTICO = false

export default async function WeddingsContent({ searchParams: sp }: Props) {
  // v4.19/M6: 'operacao' agora é LISTA. Normaliza string|string[]|undefined → string[].
  // Conjunto vazio === "Todas as operações" (sem filtro). v5.4.2: quem reage é a
  // TopSection "Fluxo de Caixa" inteira — o card de totais E o card dos gráficos.
  const operacoes = ([] as string[]).concat(sp.operacao ?? [])
  const db = await getServerClient()

  const [
    cartCasRes,
    proximosRes, benchmarks, acumuladoRes, taxasRes,
    vendasAbertoRes, operacoesRes, prejRes,
    ultimaCargaVendas, ultimaCargaOperacao, fontesBases,
  ] = await Promise.all([
    db.rpc('get_carteira_weddings', { p_metric: 'casamentos' }),
    db.rpc('get_proximos_casamentos', { p_horizonte_meses: 18 }),
    getBenchmarks(db),
    // v5.4.2/M3: a janela LARGA, buscada uma vez — o slider fatia no cliente, sem
    // refetch. Cabe folgada nos limites da própria RPC (120/60, migration 0141), por
    // isso alargar não exigiu migration. Payload medido: 3,9 KB → 6,6 KB.
    db.rpc('get_acumulado_weddings', {
      p_meses_passados: JANELA_LARGA_ATRAS,
      p_meses_futuros:  JANELA_LARGA_FRENTE,
      p_operacoes:      operacoes.length ? operacoes : null,
    }),
    // v5.5.0/M5: série do CDI na MESMA janela larga do acumulado, para as duas
    // curvas do float coincidirem mês a mês com os demais gráficos. Tipagem frouxa
    // porque `get_taxas_cdi` nasceu fora do `database.ts` de então (congelado) — e o
    // `.bind(db)` porque `rpc` é método de protótipo (v5.3.5).
    (db.rpc as unknown as RpcFrouxa).bind(db)('get_taxas_cdi', {
      p_meses_passados: JANELA_LARGA_ATRAS,
      p_meses_futuros:  JANELA_LARGA_FRENTE,
    }),
    db.rpc('get_vendas_em_aberto_weddings', { p_limite: 50, p_offset: 0 }),
    db.rpc('get_operacoes_lista_weddings'),
    // Vendas com Receita Negativa: exibe histórico completo (ADR-0053)
    db.rpc('get_vendas_prejuizo_weddings', { p_from: '2020-01-01', p_to: '2099-12-31' }),
    // v6.0.0/M7: carimbo de carga das duas bases (Vendas por Produto + Lançamentos por
    // Operação) — mesmo estágio, sem serializar um round-trip novo à frente do resto.
    buscarUltimaCargaDaBase('vendas-produto'),
    buscarUltimaCargaDaBase('lancamentos-operacao'),
    // v6.6.3/M6c: fonte vigente das bases (fail-safe: erro ⇒ tudo `upload`, nunca rejeita).
    lerFontesBases(),
  ])

  // "Operações" é base com chave de fonte; "Vendas" não é (segue só o upload).
  const carimboOperacao = carimboDaBase(fontesBases['lancamentos-operacao'], ultimaCargaOperacao)

  const cartCas       = parseRpc(carteiraWeddingsSchema, cartCasRes, 'get_carteira_weddings') // F7
  const proximos      = unwrapRpc<ProximosCasamentos>(proximosRes, 'get_proximos_casamentos')
  const acumulado     = unwrapRpc<AcumuladoWeddings>(acumuladoRes, 'get_acumulado_weddings')
  const vendasAberto  = unwrapRpc<VendasEmAberto>(vendasAbertoRes, 'get_vendas_em_aberto_weddings')
  const operacoesList = unwrapRpc<OperacoesLista>(operacoesRes, 'get_operacoes_lista_weddings') ?? [] as OperacoesLista
  const prejuizos     = unwrapRpc<VendasReceitaNegativa>(prejRes, 'get_vendas_prejuizo_weddings')
  // DEGRADA em silêncio: se a ingestão do CDI nunca rodou, a RPC falha alto (é o
  // certo para ELA, invariante 9) — mas a aba inteira de Weddings não pode cair por
  // causa disso. Sem taxas, o gráfico do float apenas não é desenhado. `parseRpc`
  // soma um segundo motivo de degradação silenciosa: shape inesperado (contrato
  // divergiu) também vira `null` — com log de drift — em vez de vazar um objeto
  // malformado para o gráfico.
  const taxasCdiParsed = parseRpc(taxasCdiSchema, taxasRes, 'get_taxas_cdi')
  const taxasCdi = taxasCdiParsed?.meses ?? undefined

  // v4.19/M6: rótulo dos 2 gráficos — nome único quando 1 op, "N operações" quando >1,
  // undefined quando 0 (Todas → sem sufixo no título).
  const nomeExibido = (op: string) =>
    operacoesList.find(o => o.operacao === op)?.label.split(' - ')[1] ?? op
  const operacaoLabel =
    operacoes.length === 0 ? undefined
    : operacoes.length === 1 ? nomeExibido(operacoes[0])
    : `${operacoes.length} operações`

  return (
    <div>

      {/* ── CABEÇALHO + CARIMBO DE CARGA (v6.0.0/M7; alinhado ao título na v6.1.1/M2) ──
          Título à esquerda e dois selos (Vendas por Produto + Lançamentos por Operação) à
          direita, NA MESMA LINHA — o arranjo da DRE; os selos empilham no bloco da direita
          (`CabecalhoPerformance` já traz o `flex-col items-end text-2xs`). MESMO componente/
          convenção da DRE (`vigiarAtraso={false}`: cadência humana). O título deixou o layout
          para dividir a linha com o selo; `CabecalhoPerformance` também é renderizado no
          `loading.tsx` e na tela "em construção" (sem selos), com a mesma marcação. */}
      <CabecalhoPerformance>
        <UltimaAtualizacao
          iso={ultimaCargaVendas}
          prefixo="Vendas · Última atualização em"
          iconSize={12}
          vigiarAtraso={false}
        />
        <UltimaAtualizacao
          iso={carimboOperacao.iso}
          prefixo="Operações · Última atualização em"
          iconSize={12}
          vigiarAtraso={false}
          fonte={carimboOperacao.fonte}
          rotulo="Operações"
        />
      </CabecalhoPerformance>

      {/* ── VISÃO GERAL ──────────────────────────────────────────── */}
      <TopSection titulo="Visão Geral">

        {/* Filtro de período — pills posicionadas no início da Visão Geral */}
        <div className="mb-6">
          <Suspense>
            <PeriodoFilter />
          </Suspense>
        </div>

        {/* 1. KPIs — panorama agregado */}
        <div className="mb-6">
          <WeddingsKpisSection benchmarks={benchmarks} />
        </div>

        {/* 2. Próximos Casamentos | Mix por Produto — ação + composição imediata */}
        <div className="grid grid-cols-1 lg:grid-cols-2 gap-6 mb-6">
          <ProximosCasamentosCard data18m={proximos} />
          <WeddingsMixSection />
        </div>

        {/* 3. Carteira: Vendas × Entregas — par estratégico */}
        <div className="mb-6">
          <CarteiraMartrixCard casamentos={cartCas} />
        </div>

        {/* 4. Vendas em Aberto | Vendas com Receita Negativa — exceções operacionais */}
        {/* OCULTADO v4.8.2 — manter para possível retorno (alternar MOSTRAR_VENDAS_DIAGNOSTICO) */}
        {MOSTRAR_VENDAS_DIAGNOSTICO && (
          <div className="grid grid-cols-1 lg:grid-cols-2 gap-6">
            <VendasEmAbertoCard data={vendasAberto} />
            <VendasReceitaNegativaCard data={prejuizos} />
          </div>
        )}

      </TopSection>

      {/* ── VISÃO ANALÍTICA POR OPERAÇÃO ─────────────────────────── */}
      <TopSection titulo="Visão Analítica por Operação">
        <OperacoesSection />
      </TopSection>

      {/* ── FLUXO DE CAIXA (v5.4.2/M2) ───────────────────────────── */}
      {/* TopSection própria: o filtro por operação vale para os DOIS cards e por isso
          vive no TOPO dela, não no cabeçalho de um gráfico. Ordem pedida no briefing:
          filtro → totais → card único dos gráficos. */}
      <TopSection titulo="Fluxo de Caixa">

        {/* Compromisso TOTAL em aberto — do escopo filtrado, não da janela do slider
            (a RPC calcula os dois totais sem recorte de data; medido idêntico em
            janelas diferentes). O filtro vive DENTRO deste card: vale para ele e
            para o card dos gráficos, e solto no fundo da página não dizia a quê
            pertencia. */}
        <div className="mb-6">
          <FluxoCaixaTotaisCard
            totalAReceber={acumulado?.total_a_receber}
            totalAPagar={acumulado?.total_a_pagar}
            filtro={
              <Suspense>
                <DropdownOperacao
                  operacoes={operacoesList}
                  selecionadas={operacoes}
                />
              </Suspense>
            }
          />
        </div>

        <FluxoCaixaCard data={acumulado} operacaoLabel={operacaoLabel} taxasCdi={taxasCdi} />

      </TopSection>
    </div>
  )
}
