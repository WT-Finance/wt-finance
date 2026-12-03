import { OrcamentoEsgotado, ErroTransitorio, ErroMonde, type ClienteMonde } from '../client'
import { carregarCampos } from '../nomes'
import type { MondeDb } from '../ingest'
import { ErroRelatorioVendas, transformarPagina, somaCentavos, type LinhaVendaProduto } from './transform'
import { toCentavos } from '@/lib/carga/coercao'

// Um TICK da carga da base paralela de Vendas pela API (v6.6.0, ADR-0186): `monde.vendas_produto_linha`
// alimentada por `/reports/sales_by_products` e conferida contra o upload (`./conferencia.ts`). Biblioteca
// PURA em relação à rota: recebe `db` (RPC frouxa), o cliente (que carrega o ORÇAMENTO de tempo da
// invocação e o ritmo de 1 chamada / 1,3 s) e o relógio. Nunca decide nada sobre o lock — a rota o segura.
//
// Ordem do tick (cada passo é idempotente e se cura no tick seguinte se a função morrer no meio):
//   a. COBERTURA — 1ª vez: `vp_cobertura_inicio` = 2023-01-01 e TODOS os dias de [cobertura, hoje] ficam
//      pendentes (`inicial`); a carga inicial já conta como a releitura do mês.
//   b. MENSAL — 1º tick de um mês novo (Brasília): todos os dias de [cobertura, hoje] pendentes (`mensal`).
//   c. DESCOBERTA — `/sales?updated_since=<checkpoint − 5 min>` até acabar; registra as vendas alteradas
//      (o banco marca os dias a reler) e SÓ ENTÃO avança o checkpoint.
//   d. PENDÊNCIAS — faixas de dias contíguos, mais recente primeiro: lê o relatório inteiro da faixa e
//      substitui o intervalo atomicamente. Orçamento esgotado no meio da faixa ⇒ descarta a faixa.
//
// Fuso: checkpoint e `updated_since` são relógio de parede de BRASÍLIA sem fuso (`AAAA-MM-DDTHH:MM:SS`);
// tudo que vai ao banco como instante (`p_listagem_inicio`, `p_inicio_leitura`) segue em ISO com `Z`.

export const CONTROLE_COBERTURA = 'vp_cobertura_inicio'
export const CONTROLE_CHECKPOINT = 'vp_updated_since'
export const CONTROLE_RELEITURA_MENSAL = 'vp_releitura_mensal'
/** Primeiro dia que o upload cobre (medido: 02/01/2023). */
export const COBERTURA_PADRAO = '2023-01-01'
/** Folga da descoberta: recomeça 5 min ANTES do checkpoint (a doc oficial manda partir com folga de minutos). */
export const FOLGA_DESCOBERTA_MIN = 5
/** Sem checkpoint: olha 7 dias para trás. */
export const JANELA_SEM_CHECKPOINT_DIAS = 7
/** Teto de páginas da descoberta — estourou ⇒ parâmetro ignorado em silêncio; não registra nada. */
export const TETO_PAGINAS_DESCOBERTA = 100
/** Teto de páginas por faixa — uma faixa cabe num mês (~1.500 linhas ≈ 30 páginas). */
export const TETO_PAGINAS_FAIXA = 80
/** Faixas pedidas ao banco por tick. */
export const LIMITE_PENDENCIAS = 30
const RE_DATA = /^\d{4}-\d{2}-\d{2}$/
const RE_DATA_HORA = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$/

// ── Tempo em Brasília ───────────────────────────────────────────────────────────────────────
const FORMATO_BRASILIA = new Intl.DateTimeFormat('en-CA', {
  timeZone: 'America/Sao_Paulo', hourCycle: 'h23',
  year: 'numeric', month: '2-digit', day: '2-digit', hour: '2-digit', minute: '2-digit', second: '2-digit',
})

export interface InstanteBrasilia {
  /** `AAAA-MM-DD` */ data: string
  /** `AAAA-MM-DDTHH:MM:SS` (relógio de parede de Brasília, sem fuso — o formato do `updated_since`) */ dataHora: string
  /** `AAAA-MM` */ mes: string
}

export function brasilia(d: Date): InstanteBrasilia {
  const p: Record<string, string> = {}
  for (const parte of FORMATO_BRASILIA.formatToParts(d)) p[parte.type] = parte.value
  const data = `${p.year}-${p.month}-${p.day}`
  return { data, dataHora: `${data}T${p.hour}:${p.minute}:${p.second}`, mes: `${p.year}-${p.month}` }
}

/** Relógio de parede de Brasília (`AAAA-MM-DDTHH:MM:SS`) → instante. Brasília é UTC-3 fixo desde 2019. */
export function instanteDeBrasilia(dataHora: string): Date {
  if (!RE_DATA_HORA.test(dataHora)) throw new Error(`instante de Brasília inválido: "${dataHora}"`)
  return new Date(`${dataHora}-03:00`)
}

/** Recua `minutos` de um relógio de parede de Brasília. */
export function recuarMinutos(dataHora: string, minutos: number): string {
  return brasilia(new Date(instanteDeBrasilia(dataHora).getTime() - minutos * 60_000)).dataHora
}

// ── Tipos ───────────────────────────────────────────────────────────────────────────────────
export interface OpcoesCargaVendasProduto {
  db: MondeDb
  /** Cliente da API já criado com o `prazo` da invocação (`criarClienteMonde({ prazo })`). */
  cliente: ClienteMonde
  /** Relógio injetável (teste). */
  agora?: () => Date
  /** Id do campo "Setor"; ausente ⇒ `carregarCampos(cliente)` (1 chamada, só se houver faixa a ler). */
  campoSetor?: number
  tetoPaginasDescoberta?: number
  tetoPaginasFaixa?: number
  limitePendencias?: number
  onLog?: (mensagem: string) => void
}

export interface ResumoCargaVendasProduto {
  /** Páginas lidas na API (descoberta + relatório). */
  paginas: number
  cobertura_inicial: boolean
  releitura_mensal: boolean
  descoberta: {
    /** A listagem terminou (`has_next_page=false`) e foi registrada. */
    completa: boolean
    paginas: number
    vendas: number
    dias_marcados: number | null
    /** Checkpoint gravado neste tick (`null` = não avançou). */
    checkpoint: string | null
  }
  faixas_lidas: number
  /** Faixas que o banco listou e este tick não leu (ficam pendentes). */
  faixas_pendentes: number
  linhas: number
  orcamento_esgotado: boolean
  erros: string[]
}

/** Teto de páginas estourado — a API ignorou um filtro ou a paginação não termina. */
export class ErroTetoPaginas extends Error {
  constructor(contexto: string, teto: number) {
    super(`[monde:vendas-produto] ${contexto}: mais de ${teto} páginas — filtro ignorado ou paginação sem fim; nada foi gravado.`)
    this.name = 'ErroTetoPaginas'
  }
}

async function rpc(db: MondeDb, fn: string, args?: Record<string, unknown>): Promise<unknown> {
  const { data, error } = await db.rpc(fn, args)
  if (error) throw new Error(`RPC ${fn} falhou: ${JSON.stringify(error)}`)
  return data
}

function objeto(v: unknown): Record<string, unknown> | null {
  return typeof v === 'object' && v !== null && !Array.isArray(v) ? (v as Record<string, unknown>) : null
}

interface VendaAlterada { sale_id: string; venda_numero: string; sale_date: string; status: string }

/** Cabeçalho da listagem → o que a RPC recebe. Cabeçalho sem id/data ABORTA (pular perderia uma alteração). */
function vendaAlterada(c: { id?: string | null; sale_number: string; sale_date: string; status: string }): VendaAlterada {
  const id = c.id?.trim()
  const numero = String(c.sale_number ?? '').trim()
  if (!id || !numero || !RE_DATA.test(c.sale_date)) {
    throw new Error(`[monde:vendas-produto] cabeçalho inválido na listagem de alteradas (id="${id ?? ''}", número="${numero}", data="${c.sale_date}").`)
  }
  return { sale_id: id, venda_numero: numero, sale_date: c.sale_date, status: c.status }
}

// ── Passos ──────────────────────────────────────────────────────────────────────────────────
async function controle(db: MondeDb, chave: string): Promise<string | null> {
  const v = await rpc(db, 'monde_ingest_control_get', { p_chave: chave })
  return v === null || v === undefined || v === '' ? null : String(v)
}

async function definirControle(db: MondeDb, chave: string, valor: string): Promise<void> {
  await rpc(db, 'monde_ingest_control_set', { p_chave: chave, p_valor: valor })
}

async function marcarDias(db: MondeDb, de: string, ate: string, motivo: string): Promise<void> {
  await rpc(db, 'monde_vp_marcar_dias', { p_de: de, p_ate: ate, p_motivo: motivo })
}

/** Passos a e b. Devolve a cobertura vigente. */
async function prepararCobertura(db: MondeDb, hoje: InstanteBrasilia, resumo: ResumoCargaVendasProduto): Promise<string> {
  const cobertura = await controle(db, CONTROLE_COBERTURA)
  if (cobertura === null) {
    // Ordem: cobertura → marcar dias → releitura do mês (por ÚLTIMO). A cobertura vem antes porque o SQL
    // limita as marcações a [cobertura, hoje]; queda no meio ⇒ o tick seguinte vê "releitura ≠ mês" e
    // remarca como `mensal` — idempotente, nunca deixa o mês carimbado sem os dias marcados.
    await definirControle(db, CONTROLE_COBERTURA, COBERTURA_PADRAO)
    await marcarDias(db, COBERTURA_PADRAO, hoje.data, 'inicial')
    await definirControle(db, CONTROLE_RELEITURA_MENSAL, hoje.mes)
    resumo.cobertura_inicial = true
    return COBERTURA_PADRAO
  }
  if ((await controle(db, CONTROLE_RELEITURA_MENSAL)) !== hoje.mes) {
    await marcarDias(db, cobertura, hoje.data, 'mensal')
    await definirControle(db, CONTROLE_RELEITURA_MENSAL, hoje.mes)
    resumo.releitura_mensal = true
  }
  return cobertura
}

/**
 * Passo c. Lança `OrcamentoEsgotado`/`ErroTransitorio` (o tick para); falhas de CONTEÚDO (teto, cabeçalho
 * inválido, RPC) ficam no `resumo.erros` e o tick segue para as pendências — sem avançar o checkpoint.
 */
async function descobrir(op: OpcoesCargaVendasProduto, agora: () => Date, resumo: ResumoCargaVendasProduto): Promise<void> {
  const { db, cliente } = op
  const teto = op.tetoPaginasDescoberta ?? TETO_PAGINAS_DESCOBERTA
  const checkpoint = await controle(db, CONTROLE_CHECKPOINT)
  // Instante de início capturado ANTES da 1ª página: o que mudar durante a leitura fica para a próxima.
  const instanteInicio = agora()
  const inicio = brasilia(instanteInicio)
  const desde = checkpoint !== null && RE_DATA_HORA.test(checkpoint)
    ? recuarMinutos(checkpoint, FOLGA_DESCOBERTA_MIN)
    : recuarMinutos(inicio.dataHora, JANELA_SEM_CHECKPOINT_DIAS * 24 * 60)

  try {
    const vendas = new Map<string, VendaAlterada>()
    let cursor: string | null = null
    for (;;) {
      const pagina = await cliente.listarAlteradasDesde(desde, cursor)
      resumo.paginas++
      resumo.descoberta.paginas++
      for (const c of pagina.data) {
        const v = vendaAlterada(c)
        vendas.set(v.sale_id, v)
      }
      if (!pagina.pagination.has_next_page) break
      if (resumo.descoberta.paginas >= teto) throw new ErroTetoPaginas('descoberta (updated_since)', teto)
      cursor = pagina.pagination.next_cursor ?? null
      if (!cursor) throw new Error('[monde:vendas-produto] descoberta: has_next_page sem next_cursor.')
    }
    resumo.descoberta.vendas = vendas.size
    if (vendas.size > 0) {
      const r = objeto(await rpc(db, 'monde_vp_registrar_alteracoes', {
        p_vendas: [...vendas.values()],
        // Limite SUPERIOR do instante da alteração (a venda mudou em [desde, início da listagem]): é o que
        // torna exata a regra "em trânsito" da conferência, qualquer que seja a largura da janela.
        p_listagem_inicio: instanteInicio.toISOString(),
      }))
      resumo.descoberta.dias_marcados = typeof r?.dias_marcados === 'number' ? r.dias_marcados : null
    }
    // Só depois de a listagem TERMINAR e de o banco registrar.
    await definirControle(db, CONTROLE_CHECKPOINT, inicio.dataHora)
    resumo.descoberta.completa = true
    resumo.descoberta.checkpoint = inicio.dataHora
  } catch (e) {
    if (e instanceof OrcamentoEsgotado || e instanceof ErroTransitorio || e instanceof ErroMonde) throw e
    resumo.erros.push(`descoberta: ${e instanceof Error ? e.message : String(e)}`)
  }
}

interface Faixa { de: string; ate: string }

function lerFaixas(data: unknown): Faixa[] {
  if (data === null || data === undefined) return []
  if (!Array.isArray(data)) throw new Error('RPC monde_vp_pendencias devolveu formato inesperado.')
  return data.map((f) => {
    const o = objeto(f)
    const de = typeof o?.de === 'string' ? o.de.slice(0, 10) : ''
    const ate = typeof o?.ate === 'string' ? o.ate.slice(0, 10) : ''
    if (!RE_DATA.test(de) || !RE_DATA.test(ate)) throw new Error('RPC monde_vp_pendencias devolveu faixa inválida.')
    return { de, ate }
  })
}

async function lerFaixa(
  op: OpcoesCargaVendasProduto, faixa: Faixa, campoSetor: number, resumo: ResumoCargaVendasProduto,
): Promise<LinhaVendaProduto[]> {
  const teto = op.tetoPaginasFaixa ?? TETO_PAGINAS_FAIXA
  const ctx = { de: faixa.de, ate: faixa.ate, campoSetor, vistos: new Set<string>() }
  const linhas: LinhaVendaProduto[] = []
  let cursor: string | null = null
  let paginas = 0
  for (;;) {
    const pagina = await op.cliente.relatorioVendasPorProduto(faixa.de, faixa.ate, cursor)
    paginas++
    resumo.paginas++
    linhas.push(...transformarPagina(pagina.data, ctx))
    if (!pagina.pagination.has_next_page) return linhas
    if (paginas >= teto) throw new ErroTetoPaginas(`faixa ${faixa.de}..${faixa.ate}`, teto)
    cursor = pagina.pagination.next_cursor ?? null
    if (!cursor) throw new Error(`[monde:vendas-produto] faixa ${faixa.de}..${faixa.ate}: has_next_page sem next_cursor.`)
  }
}

/** Passo d. */
async function lerPendencias(op: OpcoesCargaVendasProduto, agora: () => Date, resumo: ResumoCargaVendasProduto): Promise<void> {
  const { db, cliente } = op
  const faixas = lerFaixas(await rpc(db, 'monde_vp_pendencias', { p_limite: op.limitePendencias ?? LIMITE_PENDENCIAS }))
  resumo.faixas_pendentes = faixas.length
  if (faixas.length === 0) return

  const campoSetor = op.campoSetor ?? (await carregarCampos(cliente)).campoSetor

  for (const faixa of faixas) {
    if (cliente.restaMs() <= 0) { resumo.orcamento_esgotado = true; return }
    // Capturado ANTES da 1ª página: pendência marcada depois não pode ser limpa por esta leitura. É o
    // relógio desta função contra o `marcado_em` do BANCO (dois relógios); sem recuo de propósito — as
    // marcas feitas neste mesmo tick (inicial/mensal/descoberta) têm de ser limpas por ele.
    const inicioLeitura = agora().toISOString()
    try {
      const linhas = await lerFaixa(op, faixa, campoSetor, resumo)
      // Faixa SEM linhas também substitui: é assim que a linha de venda cancelada/removida sai e a
      // pendência é limpa.
      const r = objeto(await rpc(db, 'monde_vp_substituir_intervalo', {
        p_de: faixa.de, p_ate: faixa.ate, p_linhas: linhas, p_inicio_leitura: inicioLeitura,
      }))
      resumo.faixas_lidas++
      resumo.faixas_pendentes--
      resumo.linhas += linhas.length
      conferirRetorno(faixa, linhas, r, resumo)
      op.onLog?.(`faixa ${faixa.de}..${faixa.ate}: ${linhas.length} linha(s)`)
    } catch (e) {
      // Orçamento esgotado no meio da faixa: descarta (nada foi gravado) e encerra sem erro.
      if (e instanceof OrcamentoEsgotado) { resumo.orcamento_esgotado = true; return }
      resumo.erros.push(`faixa ${faixa.de}..${faixa.ate}: ${e instanceof Error ? e.message : String(e)}`)
      // Falha só desta faixa (guarda de conteúdo): segue para a próxima, senão a mais recente trava a fila.
      // Qualquer outra (API fora do ar, permissão, banco) repetiria nas demais: encerra o tick.
      if (!(e instanceof ErroRelatorioVendas || e instanceof ErroTetoPaginas)) return
    }
  }
}

/** O banco devolve o que gravou: confere contagem e somas contra o que foi enviado (em centavos). */
function conferirRetorno(faixa: Faixa, linhas: readonly LinhaVendaProduto[], r: Record<string, unknown> | null, resumo: ResumoCargaVendasProduto): void {
  const rotulo = `faixa ${faixa.de}..${faixa.ate}`
  if (!r) { resumo.erros.push(`${rotulo}: retorno de monde_vp_substituir_intervalo ilegível.`); return }
  if (Number(r.inseridas) !== linhas.length) {
    resumo.erros.push(`${rotulo}: enviei ${linhas.length} linha(s) e o banco inseriu ${String(r.inseridas)}.`)
  }
  const esperado = { soma_valor_total: somaCentavos(linhas, 'valor_total'), soma_receitas: somaCentavos(linhas, 'receitas') }
  for (const campo of ['soma_valor_total', 'soma_receitas'] as const) {
    const gravado = toCentavos(r[campo])
    if (gravado !== esperado[campo]) {
      resumo.erros.push(`${rotulo}: ${campo} enviado ${esperado[campo]} centavos, gravado ${String(gravado)}.`)
    }
  }
}

/** Um tick. NUNCA lança: tudo vira `resumo.erros` (a rota registra a execução). */
export async function executarCargaVendasProduto(op: OpcoesCargaVendasProduto): Promise<ResumoCargaVendasProduto> {
  const agora = op.agora ?? (() => new Date())
  const resumo: ResumoCargaVendasProduto = {
    paginas: 0, cobertura_inicial: false, releitura_mensal: false,
    descoberta: { completa: false, paginas: 0, vendas: 0, dias_marcados: null, checkpoint: null },
    faixas_lidas: 0, faixas_pendentes: 0, linhas: 0, orcamento_esgotado: false, erros: [],
  }
  try {
    await prepararCobertura(op.db, brasilia(agora()), resumo)
    await descobrir(op, agora, resumo)
    await lerPendencias(op, agora, resumo)
  } catch (e) {
    if (e instanceof OrcamentoEsgotado) resumo.orcamento_esgotado = true
    else resumo.erros.push(e instanceof Error ? e.message : String(e))
  }
  return resumo
}
