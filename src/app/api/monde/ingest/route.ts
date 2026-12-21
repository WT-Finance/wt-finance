// API Route de ingestão do Monde (v5.1.2/M5; alcance corrigido na v5.4.4; API oficial v3 na v6.2.0).
// runtime nodejs, server-only. Aciona `sincronizar` (varredura de cabeçalhos → fila de detalhe →
// transform → staging → promover → marcar → refresh) com um client SERVICE-ROLE (as RPCs monde_* são
// service_role-only).
//
// Auth (duas portas):
//   • Vercel Cron / pg_cron → header `Authorization: Bearer $CRON_SECRET`. Sem sessão/cookies.
//   • Disparo manual (backfill/window/auditoria) → sessão com área `admin/uploads`.
//
// Modos (?mode=):
//   • incremental (default quando `mode` ausente, cron de 15 min) — v6.6.0: lista as vendas ALTERADAS
//     (`/sales?updated_since`, checkpoint − 5 min) e drena a fila sob orçamento; o que não couber fica
//     para o próximo tick. Modo desconhecido → 400.
//   • vendas-produto — um tick da carga da base de Vendas pela API (v6.6.0, ADR-0186).
//   • vendas-conferencia — um tick da carga + a conferência contra o upload (e o alarme de divergência).
//   • contas — um tick do espelho de contas do Monde (v6.6.2, ADR-0187); `?historico_paginas=0..500` opcional.
//   • pessoas — um tick do espelho de Pessoas (v6.6.5): pendências do webhook, cache de cidades e a passada diária de /people.
//   • contas-anterior — carga AVULSA (v6.6.3, D9): contas de 10/2022–12/2023 que a base Operação cita; `?paginas=1..500`, `?segundos=20..230`.
//   • contas-conferencia — confere o espelho contra Em aberto, Movimentação e Contas a receber (e o alarme de estado);
//     depois, o passo diário da SOMBRA (v6.6.3): saúde da regeneração/promoção, conferência das 4 bases da sombra
//     contra o upload e alarmes `sombra_api`.
//   • reconciliacao (3×/dia, um mês por invocação em ciclo) — varre fundo (janela de 3 meses + margem
//     de criação), drena, e APURA o mês pela tabela de cabeçalhos para a CURA e o TRIPWIRE.
//   • auditoria&from&to — SÓ LEITURA: lista a API e pergunta ao banco quais vendas faltam.
//   • window&from&to[&max=N] — força a releitura de um intervalo de data de venda; resumível (re-invocar
//     até `done:true`).
//   • backfill[&from=YYYY-MM-DD] — `window` mês a mês por cursor, resumível.
//
// ── v6.2.0: POR QUE A FORMA MUDOU ──────────────────────────────────────────────────────────
// A `monde-data` (TTARS) foi desligada em 02/10/2026. A v3 não filtra por data, ordena por CRIAÇÃO, não
// tem `total`, e aceita 1 chamada a cada 1,3 s. Ver o topo de `ingest.ts`. A rede AUTO-CURATIVA da
// v5.4.4 continua: a reconciliação é a varredura FUNDA + a cura.
// v6.6.0: o `updated_since` (que a v3 ganhou depois da v6.2.0; estudo de 19/11) substituiu a varredura por criação NO
// INCREMENTAL — a venda editada entra pela listagem de alteradas, mesmo antiga; a reconciliação não mudou.
export const runtime = 'nodejs'
export const maxDuration = 300

import { NextRequest, NextResponse } from 'next/server'
import { requireAreaApi } from '@/lib/auth/sessao'
import { getAdminClient } from '@/lib/supabase/admin'
import { criarClienteMonde, type RitmoCompartilhado } from '@/lib/monde/client'
import {
  sincronizar, apurarMes, bloqueioDaApuracao, corteDoDia,
  type MondeDb, type ResultadoSincronizacao,
} from '@/lib/monde/ingest'
import {
  MESES_RECONCILIACAO,
  MESES_TRIPWIRE,
  TETO_REMOCOES_RECONCILIACAO,
  mesesRecentes,
  rangeDoMes,
  proximoMesReconciliacao,
  podeCurar,
  avaliarMes,
  mesclarTripwire,
  type Tripwire,
} from '@/lib/monde/reconciliacao'
import { listarJanelaDaApi, menosDias, MARGEM_CRIACAO_DIAS } from '@/lib/monde/auditoria'
import { abrirExecucao, concluirExecucao } from '@/lib/ingestao/execucao'
import { executarCargaVendasProduto } from '@/lib/monde/vendas-produto/carga'
import { executarConferenciaVendas, formatarAmostra } from '@/lib/monde/vendas-produto/conferencia'
import { executarCargaContas, executarCargaContasAnterior } from '@/lib/monde/contas/carga'
import { executarConferenciaContas, statusDaExecucao, type ApiConferencia } from '@/lib/monde/contas/conferencia'
import { criarApiConferencia } from '@/lib/monde/contas/api-conferencia'
import { executarConferenciaSombra, statusDaSombra, type ResumoSombra } from '@/lib/monde/contas/conferencia-sombra'
import { executarCargaPessoas } from '@/lib/monde/pessoas/carga'
import { executarConferenciaPessoas, type ResumoConferenciaPessoas } from '@/lib/monde/pessoas/conferencia'
import { executarLeiturasDemonstrativo } from '@/lib/monde/demonstrativo/carga'
import { executarConferenciaDemonstrativo, type ResumoConferenciaDemonstrativo } from '@/lib/monde/demonstrativo/conferencia'

// v5.10.0/D4-011: `unknown` em vez de `any` — o retorno já é estreitado por cast/validação.
type Rpc = (fn: string, args?: Record<string, unknown>) => Promise<{ data: unknown; error: { message: string } | null }>

/** Modos aceitos em `?mode=` (ausente = `incremental`). */
const MODOS = [
  'incremental', 'reconciliacao', 'auditoria', 'window', 'backfill', 'vendas-produto', 'vendas-conferencia', 'contas',
  'contas-conferencia', 'contas-anterior', 'pessoas',
] as const

/**
 * Orçamento da API do tick `pessoas` (v6.6.5): 160 s do início da invocação (o `maxDuration` é 300 s e o pg_net do cron
 * `monde-pessoas` espera 320 s; sobram ~130 s para a espera do lock e as RPCs). Não há outro passo no tick. A passada de
 * Pessoas é dividida entre os ticks pelo cursor; o orçamento esgotado não é erro.
 */
const PRAZO_API_PESSOAS_MS = 160_000
/** Espera da trava no tick de Pessoas: o incremental de :00/:15/:30/:45 às vezes passa de 1 min (p95 224 s). */
const ESPERA_LOCK_PESSOAS_MS = 45_000

/**
 * Orçamento de chamadas à API por invocação. A 1 chamada / 1,3 s cabem ~175 chamadas; o resto do
 * `maxDuration` (70 s) fica para staging/promover/marcar/refresh e para a cura.
 */
const PRAZO_API_MS = 230_000

/**
 * Reserva das leituras do Demonstrativo (v6.6.4), passo do tick `vendas-produto`: o passo tem CLIENTE PRÓPRIO com prazo
 * em `PRAZO_API_MS − 120 s`, isto é, para em ~110 s do início da invocação — e o prazo vale também para as esperas de
 * repetição (429/5xx/timeout), não só entre páginas. O ritmo da API (1 chamada / 1,3 s) é compartilhado com o cliente da
 * carga de Vendas (`RitmoCompartilhado`). Razões: o pg_net do cron espera 120 s pela resposta, e o tick do `contas` das
 * :10 não pode encontrar o lock preso por este (os de :07 terminam bem antes). Hoje o tick usa 5–35 s; sobram ~75–100 s
 * para faixas de vendas e páginas de reembolso.
 */
const RESERVA_DEMONSTRATIVO_MS = 120_000

/**
 * As CONFERÊNCIAS esperam o lock (com teto) em vez de pular na 1ª tentativa (v6.6.2): a de Vendas saiu `pulado` no
 * 1º dia por colidir com o incremental no mesmo segundo, e conferência pulada não confere nada — desde a 0314 o vigia
 * só conta `ok` delas como sinal. O incremental segura o lock ~46 s no típico.
 */
const ESPERA_LOCK_CONFERENCIA_MS = 60_000
const PASSO_ESPERA_LOCK_MS = 5_000

/**
 * API da conferência de contas por execução (releitura de detalhe, `/logs`, busca por número), contada do INÍCIO da
 * invocação (a espera do lock consome este orçamento).
 * Curta de propósito: roda no minuto 5 e não deveria segurar o lock até o `monde-vendas-produto` do minuto 7. O que não
 * couber sai "não classificada" e é retomado na hora seguinte. (A conferência da SOMBRA, abaixo, pode estender o lock
 * além do minuto 7 UMA vez por dia, no tick de ~04:05 UTC; o do minuto 7 espera ou pula e o tick seguinte o recupera.)
 */
const PRAZO_API_CONFERENCIA_CONTAS_MS = 100_000

/**
 * API da conferência da SOMBRA das bases financeiras (v6.6.3, M5) — passo SEGUINTE ao da conferência de contas na mesma
 * invocação. Prazo PRÓPRIO, contado da AQUISIÇÃO do lock (o prazo absoluto desde `inicio` da v6.6.2 já estaria gasto):
 * `min(agora + 70 s, inicio + 260 s)`. E, se ao ter o lock sobrarem menos de 90 s até o `maxDuration` (300 s), a Fase B
 * NÃO começa: o passo recebe "sem lock" e as bases com candidatos saem `pulado` (não gravam, seguem devidas; a próxima
 * hora tem orçamento cheio). A sombra só chega à Fase B quando há regeneração nova (1×/dia, ~04:05 UTC); nos outros ticks
 * o passo é só a saúde (banco).
 */
const PRAZO_API_CONFERENCIA_SOMBRA_MS = 70_000
const PRAZO_TETO_CONFERENCIA_SOMBRA_MS = 260_000
const FOLGA_MINIMA_FASE_B_SOMBRA_MS = 90_000

/** Uma venda já lida só é RE-lida (revisita) depois deste intervalo. */
const REVISITA_HORAS = 12

/** Valor de `window_cursor:<intervalo>` quando a varredura do intervalo já chegou ao corte. */
const VARREDURA_CONCLUIDA = 'concluida'

const RE_DIA = /^\d{4}-\d{2}-\d{2}$/
/** `from`/`to` válidos (AAAA-MM-DD, from ≤ to) ou a mensagem de erro para o 400. */
function intervaloInvalido(from: string | null, to: string | null): string | null {
  if (!from || !to) return 'faltam from/to (YYYY-MM-DD)'
  if (!RE_DIA.test(from) || !RE_DIA.test(to) || Number.isNaN(Date.parse(from)) || Number.isNaN(Date.parse(to))) return 'from/to fora do formato YYYY-MM-DD'
  if (from > to) return 'from depois de to'
  return null
}

/**
 * TTL do lock de ingestão. ⚠️ Tem de ficar > 2× `maxDuration` (ver o corpo de `monde_ingest_claim`,
 * migration 0232): não há heartbeat nem fencing token.
 */
const LOCK_TTL_SEGUNDOS = 900

function hojeSP(): string {
  return new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }).format(new Date())
}
/** Mês seguinte a um `YYYY-MM` — cursor do backfill. */
function proxMes(ym: string): string {
  const [y, m] = ym.split('-').map(Number)
  const d = new Date(Date.UTC(y, m, 1))
  return `${d.getUTCFullYear()}-${String(d.getUTCMonth() + 1).padStart(2, '0')}`
}

async function handle(req: NextRequest): Promise<Response> {
  const inicio = Date.now()
  // ── auth: cron secret OU sessão admin ──
  const secret = process.env.CRON_SECRET
  const cronOk = !!secret && req.headers.get('authorization') === `Bearer ${secret}`
  if (!cronOk) {
    const guard = await requireAreaApi(['admin/uploads'])
    if (guard instanceof Response) return guard
  }

  const sp = req.nextUrl.searchParams
  // `mode` AUSENTE = incremental (o cron de 15 min). Modo desconhecido NÃO cai mais em incremental em
  // silêncio (v6.6.0): um erro de digitação num disparo manual rodaria o modo errado sem aviso.
  const mode = sp.get('mode') ?? 'incremental'
  if (!(MODOS as readonly string[]).includes(mode)) {
    return NextResponse.json({ error: `modo desconhecido: "${mode}"`, modos: MODOS }, { status: 400 })
  }
  const admin = getAdminClient()
  const db: MondeDb = { rpc: (fn, args) => (admin.rpc as unknown as Rpc)(fn, args) }
  const log: string[] = []
  const onLog = (m: string) => { log.push(m); console.info(`[monde-ingest] ${m}`) }

  async function rpc(fn: string, args?: Record<string, unknown>): Promise<unknown> {
    const { data, error } = await db.rpc(fn, args)
    if (error) throw new Error(`RPC ${fn} falhou: ${JSON.stringify(error)}`)
    return data
  }
  async function controle(chave: string): Promise<string | null> {
    const v = await rpc('monde_ingest_control_get', { p_chave: chave })
    return v === null || v === undefined || v === '' ? null : String(v)
  }

  /**
   * Roda `corpo` com o lock de ingestão tomado, ou devolve `null` se outra ingestão já está em curso.
   * O recurso protegido é a STAGING COMPARTILHADA (TRUNCATE a cada lote) e, desde a v6.2.0, também o
   * RITMO da API: duas ingestões simultâneas dobrariam a taxa e levariam 429.
   */
  async function comLock<T>(rotulo: string, corpo: () => Promise<T>, esperaMs = 0): Promise<T | null> {
    const dono = `${rotulo}:${crypto.randomUUID()}`
    const limite = Date.now() + esperaMs
    let ganhou = await rpc('monde_ingest_claim', { p_ttl_segundos: LOCK_TTL_SEGUNDOS, p_dono: dono })
    let tentativas = 1
    while (ganhou !== true && Date.now() + PASSO_ESPERA_LOCK_MS <= limite) {
      await new Promise((r) => setTimeout(r, PASSO_ESPERA_LOCK_MS))
      ganhou = await rpc('monde_ingest_claim', { p_ttl_segundos: LOCK_TTL_SEGUNDOS, p_dono: dono })
      tentativas++
    }
    if (ganhou !== true) {
      onLog(`lock de ingestão ocupado — ${rotulo} PULADO (outra ingestão em curso${tentativas > 1 ? `; ${tentativas} tentativas` : ''})`)
      return null
    }
    if (tentativas > 1) onLog(`lock de ingestão obtido na ${tentativas}ª tentativa (${rotulo})`)
    try {
      return await corpo()
    } finally {
      try {
        const soltou = await rpc('monde_ingest_release', { p_dono: dono })
        if (soltou !== true) onLog(`aviso: release devolveu ${JSON.stringify(soltou)} — TTL expirou antes do fim?`)
      } catch (e) {
        onLog(`aviso: release do lock falhou — ${(e as Error).message}`)
      }
    }
  }

  const hoje = hojeSP()
  const janela = mesesRecentes(hoje, MESES_RECONCILIACAO)
  /** Início do mês mais antigo da janela de reconciliação — piso da revisita. */
  const inicioJanela = rangeDoMes(janela[janela.length - 1]).from
  const revisitaAntes = new Date(Date.now() - REVISITA_HORAS * 3_600_000).toISOString()
  const novoCliente = () => criarClienteMonde({ prazo: inicio + PRAZO_API_MS })

  /**
   * Força a releitura de [from, to] e drena — o corpo de `window` e `backfill`. Resumível: o cursor da
   * varredura e o "já forçado" moram em `monde.ingest_control`, por intervalo.
   */
  async function releitura(from: string, to: string, maxFila: number | undefined) {
    const chave = `${from}..${to}`
    const cursorSalvo = await controle(`window_cursor:${chave}`)
    // `VARREDURA_CONCLUIDA` = a varredura deste intervalo já chegou ao corte: as próximas invocações só
    // drenam a fila, em vez de re-varrer do topo (MÉDIO do revisor).
    const varrer = cursorSalvo !== VARREDURA_CONCLUIDA
    const cliente = novoCliente()
    const r = await sincronizar(db, cliente, {
      corte: corteDoDia(menosDias(from, MARGEM_CRIACAO_DIAS)),
      cursorInicial: varrer ? cursorSalvo : null,
      varrer,
      revisitaDesde: inicioJanela,
      revisitaAntes,
      limiteFila: maxFila,
      onLog,
      antesDaFila: async () => {
        if ((await controle(`window_forcado:${chave}`)) === null) {
          const n = await rpc('monde_cabecalho_forcar', { p_from: from, p_to: to })
          await rpc('monde_ingest_control_set', { p_chave: `window_forcado:${chave}`, p_valor: new Date().toISOString() })
          onLog(`releitura forçada de ${n} venda(s) já lidas em ${chave}`)
        }
      },
    })
    await rpc('monde_ingest_control_set', {
      p_chave: `window_cursor:${chave}`,
      p_valor: r.varredura.chegou_no_corte ? VARREDURA_CONCLUIDA : (r.varredura.cursor_final ?? ''),
    })
    const situacao = await apurarMes(db, from, to, '-infinity')
    const done = r.varredura.chegou_no_corte && situacao.pendentes === 0 && situacao.erros === 0
    if (done) {
      // Intervalo concluído: limpa as marcas, para uma releitura futura do mesmo intervalo varrer e forçar de novo.
      await rpc('monde_ingest_control_set', { p_chave: `window_forcado:${chave}`, p_valor: '' })
      await rpc('monde_ingest_control_set', { p_chave: `window_cursor:${chave}`, p_valor: '' })
    }
    return { resultado: r, pendentes: situacao.pendentes, erros: situacao.erros, done }
  }

  try {
    // ── auditoria (SÓ LEITURA — sem lock, não toca staging nem o índice de cabeçalhos) ─────
    if (mode === 'auditoria') {
      const from = sp.get('from'); const to = sp.get('to')
      const invalido = intervaloInvalido(from, to)
      if (invalido || !from || !to) return NextResponse.json({ error: invalido }, { status: 400 })
      const janelaApi = await listarJanelaDaApi(novoCliente(), { from, to, onLog })
      const diff = await rpc('monde_vendas_ausentes', { p_numeros: janelaApi.numeros, p_from: from, p_to: to })
      return NextResponse.json({
        mode,
        api: { total: janelaApi.total, paginas: janelaApi.paginas, sem_sale_id: janelaApi.sem_sale_id, parcial: janelaApi.parcial },
        diff,
        // ⚠️ `diff.ausentes` inclui vendas que a transformação exclui por regra (Welcome/sem setor) —
        // ausência CORRETA. A contagem exata do defeito está no `tripwire` de `monde_ingest_status`.
        nota: 'ausentes inclui vendas que a transformação excluiria por regra; a contagem exata do defeito está no tripwire (monde_ingest_status)',
        log,
      })
    }

    if (mode === 'window') {
      const from = sp.get('from'); const to = sp.get('to')
      const invalido = intervaloInvalido(from, to)
      if (invalido || !from || !to) return NextResponse.json({ error: invalido }, { status: 400 })
      const maxTexto = sp.get('max')
      const max = maxTexto === null ? undefined : Number(maxTexto)
      if (max !== undefined && (!Number.isInteger(max) || max <= 0)) {
        return NextResponse.json({ error: 'max deve ser inteiro positivo' }, { status: 400 })
      }
      const saida = await comLock('window', () => releitura(from, to, max))
      if (saida === null) return NextResponse.json({ mode, pulado: 'lock', log })
      return NextResponse.json({ mode, ...saida, log })
    }

    if (mode === 'backfill') {
      const inicioYm = (sp.get('from') ?? '2023-01-01').slice(0, 7)
      const fimYm = hoje.slice(0, 7)
      const cursor = await controle('backfill_cursor')
      const alvoYm = cursor ? proxMes(cursor) : inicioYm
      if (alvoYm > fimYm) return NextResponse.json({ mode, done: true, cursor })
      const { from, to } = rangeDoMes(alvoYm)
      const saida = await comLock('backfill', () => releitura(from, to, undefined))
      if (saida === null) return NextResponse.json({ mode, pulado: 'lock', log })
      // O cursor só avança com o mês CONCLUÍDO (varredura no corte e fila do mês vazia).
      if (saida.done) await rpc('monde_ingest_control_set', { p_chave: 'backfill_cursor', p_valor: alvoYm })
      return NextResponse.json({ mode, mes: alvoYm, ...saida, mes_concluido: saida.done, done: saida.done && proxMes(alvoYm) > fimYm, log })
    }

    // ── reconciliacao ─────────────────────────────────────────────────────────────────────
    // UM mês por invocação (cursor em ciclo sobre a janela de 3). A varredura é FUNDA (até a criação
    // anterior ao início da janela − margem); a apuração e a cura são do mês do cursor.
    if (mode === 'reconciliacao') {
      // v6.0.0/M6: registra a PRÓPRIA execução em `ingestao.execucao` — camada adicional.
      const execId = await abrirExecucao('monde-reconciliacao')
      try {
      const cursorAtual = await controle('reconciliacao_cursor')
      const mes = proximoMesReconciliacao(cursorAtual, janela)
      const { from, to } = rangeDoMes(mes)
      const fechaCiclo = mes === janela[janela.length - 1]
      onLog(`reconciliação: mês ${mes} (${from}..${to}); janela=${janela.join(',')}`)

      const saida = await comLock('reconciliacao', async () => {
        const resultado: ResultadoSincronizacao = await sincronizar(db, novoCliente(), {
          corte: corteDoDia(menosDias(inicioJanela, MARGEM_CRIACAO_DIAS)),
          revisitaDesde: inicioJanela,
          revisitaAntes,
          onLog,
        })
        // Cursor avança só com a rodada concluída sem exceção — falha retoma o MESMO mês.
        await rpc('monde_ingest_control_set', { p_chave: 'reconciliacao_cursor', p_valor: mes })
        await rpc('monde_ingest_control_set', { p_chave: 'ultima_reconciliacao', p_valor: new Date().toISOString() })

        const apuracao = await apurarMes(db, from, to, resultado.varredura.inicio_banco ?? 'infinity')
        const bloqueio = bloqueioDaApuracao(resultado.varredura, apuracao)
        if (bloqueio) {
          // Sem apuração íntegra NÃO há cura nem tripwire do mês: pendente não é "sem sale_id" e não
          // pode acender alarme. O mês volta ao ciclo na próxima volta do cursor.
          onLog(`apuração de ${mes} adiada — ${bloqueio}`)
          return { resultado, apuracao: { ...apuracao, espelhaveis_ids: apuracao.espelhaveis_ids.length }, tripwire: null, adiada: bloqueio }
        }
        // Mapeamento para as funções puras da v5.x: `lidas` = tudo que tem veredito (inclui erro), de modo
        // que `api − lidas` = pendentes = 0 aqui e a conta fecha por construção.
        const excluidas = { welcome: apuracao.welcome, sem_setor: apuracao.sem_setor, sem_item_ativo: 0 }
        const lidas = apuracao.espelhaveis + apuracao.welcome + apuracao.sem_setor + apuracao.erros

        // ── CURA (v5.6.3): remove do espelho o que deixou de ser espelhável ────────────────
        let removidas = 0
        try {
          const cura = podeCurar({
            apiTotal: apuracao.api, lidas, espelhaveis: apuracao.espelhaveis,
            espelhaveisIds: apuracao.espelhaveis_ids.length, excluidas, erros: apuracao.erros,
          })
          if (!cura.ok) {
            onLog(`cura pulada (apuração não íntegra): ${cura.bloqueio}`)
          } else {
            const r = (await rpc('monde_ingest_remover_vendas', {
              p_espelhaveis_ids: apuracao.espelhaveis_ids, p_from: from, p_to: to, p_teto: TETO_REMOCOES_RECONCILIACAO,
            })) as { removidas: number; bloqueado: boolean; candidatas: number; vendas: { venda_numero: string }[] }
            if (r.bloqueado) {
              onLog(`cura BLOQUEADA pelo teto: ${r.candidatas} candidatas > ${TETO_REMOCOES_RECONCILIACAO} — nada removido`)
            } else if (r.removidas > 0) {
              removidas = r.removidas
              onLog(`cura: ${r.removidas} venda(s) retida(s) removida(s) do espelho — ${JSON.stringify(r.vendas)}`)
              // Rastro e mv PRIMEIRO, logo depois do DELETE: se o passo seguinte falhar, a remoção já está
              // auditada e a mv já não soma a venda apagada (MÉDIO do revisor).
              await rpc('monde_ingest_control_set', {
                p_chave: 'ultima_remocao',
                p_valor: JSON.stringify({ em: new Date().toISOString(), mes, removidas: r.removidas, vendas: r.vendas }),
              })
              await rpc('monde_refresh_mv')
              // Venda removida volta a ser "não lida": se reaparecer na lista com o mesmo cabeçalho, é relida.
              try {
                await rpc('monde_cabecalho_invalidar', { p_numeros: r.vendas.map((v) => v.venda_numero) })
              } catch (e) {
                onLog(`ERRO: cura removeu ${r.removidas} venda(s) mas não invalidou o cabeçalho delas — se voltarem à ` +
                  `lista sem mudar, não serão relidas até a revisita: ${(e as Error).message}`)
              }
            }
          }
        } catch (e) {
          onLog(`aviso: cura falhou (a reconciliação segue válida) — ${(e as Error).message}`)
        }

        // ── TRIPWIRE: subproduto da apuração, sem chamada extra à API ──────────────────────
        let tripwire: unknown = null
        try {
          const contagem = (await rpc('monde_vendas_ausentes', { p_numeros: [], p_from: from, p_to: to })) as { espelho?: number } | null
          const apurado = avaliarMes({
            mes, apiTotal: apuracao.api, lidas, espelhaveis: apuracao.espelhaveis, excluidas, erros: apuracao.erros,
            espelho: contagem?.espelho ?? 0, removidas, verificadoEmISO: new Date().toISOString(),
          })
          const anteriorRaw = await controle('tripwire')
          let anterior: Tripwire | null = null
          try {
            anterior = anteriorRaw ? (JSON.parse(anteriorRaw) as Tripwire) : null
          } catch (e) {
            anterior = null
            onLog(`aviso: tripwire anterior corrompido — histórico do painel reiniciado — ${(e as Error).message}`)
          }
          const t = mesclarTripwire(anterior, apurado, mesesRecentes(hoje, MESES_TRIPWIRE), new Date().toISOString())
          await rpc('monde_ingest_control_set', { p_chave: 'tripwire', p_valor: JSON.stringify(t) })
          onLog(
            `tripwire ${mes}: api=${apurado.api} espelhaveis=${apurado.espelhaveis} espelho=${apurado.espelho} ` +
            `sobrando=${apurado.sobrando} removidas=${apurado.removidas ?? 0} erros=${apurado.erros} ` +
            `conta_fecha=${apurado.conta_fecha} · geral ${t.acendeu ? `ACESO (${t.motivos.join('; ')})` : 'apagado'}`,
          )
          tripwire = t
        } catch (e) {
          onLog(`aviso: tripwire falhou (a reconciliação segue válida) — ${(e as Error).message}`)
        }
        return { resultado, apuracao: { ...apuracao, espelhaveis_ids: apuracao.espelhaveis_ids.length }, tripwire, adiada: null }
      })

      if (saida === null) {
        await concluirExecucao(execId, 'pulado', { mes, motivo: 'lock_ocupado' })
        return NextResponse.json({ mode, mes, pulado: 'lock', log })
      }
      // Apuração ADIADA conclui como `erro` (com o motivo), não `ok` (MÉDIO do revisor): o vigia mede o
      // último `ok`, então cura e tripwire desligados por mais de 30 h acendem "processo sem resultado"
      // em vez de passar calados. Uma adiada isolada (ex.: fila ainda drenando) não alarma — a tolerância
      // de 30 h cobre várias voltas do ciclo.
      if (saida.adiada) {
        await concluirExecucao(execId, 'erro', { mes, ciclo_fechado: fechaCiclo }, `apuração de ${mes} adiada — ${saida.adiada}`)
      } else {
        await concluirExecucao(execId, 'ok', { mes, ciclo_fechado: fechaCiclo })
      }
      return NextResponse.json({ mode, mes, janela, ciclo_fechado: fechaCiclo, ...saida, log })
      } catch (e) {
        await concluirExecucao(execId, 'erro', null, e instanceof Error ? e.message : String(e))
        throw e
      }
    }

    // ── vendas-produto / vendas-conferencia (v6.6.0, ADR-0186) ─────────────────────────────
    // Base paralela de Vendas pela API (`monde.vendas_produto_linha`). Mesmo lock do espelho: o RITMO da
    // API (1 chamada / 1,3 s) é compartilhado. `abrirExecucao` devolve `null` até o banco aceitar o
    // processo (patch aplicado pelo Yan): sem registro, mas a rota funciona.
    if (mode === 'vendas-produto' || mode === 'vendas-conferencia') {
      const comConferencia = mode === 'vendas-conferencia'
      const execIdVendas = await abrirExecucao(comConferencia ? 'monde-vendas-conferencia' : 'monde-vendas-produto')
      try {
        const saida = await comLock(mode, async () => {
          const ritmo: RitmoCompartilhado = { ultima: Number.NEGATIVE_INFINITY }
          const cliente = criarClienteMonde({ prazo: inicio + PRAZO_API_MS, ritmo })
          // Na conferência, a carga roda ANTES: traz a API para "agora" (descoberta + pendências).
          const carga = await executarCargaVendasProduto({ db, cliente, onLog })
          // v6.6.4: leituras do Demonstrativo (vendas com cancelados + reembolsos) como passo do tick — mesmo lock,
          // cliente próprio com prazo mais curto (vale também nas repetições) e o MESMO ritmo da API. SÓ no tick
          // `vendas-produto`; a conferência não as roda.
          const demonstrativo = comConferencia ? null
            : await executarLeiturasDemonstrativo({
              db, reservaMs: 0, onLog,
              cliente: criarClienteMonde({ prazo: inicio + PRAZO_API_MS - RESERVA_DEMONSTRATIVO_MS, ritmo }),
            })
          const conferencia = comConferencia ? await executarConferenciaVendas({ db }) : null
          return { carga, conferencia, demonstrativo }
        }, comConferencia ? ESPERA_LOCK_CONFERENCIA_MS : 0)
        if (saida === null) {
          await concluirExecucao(execIdVendas, 'pulado', { motivo: 'lock_ocupado' })
          return NextResponse.json({ mode, pulado: 'lock', log })
        }
        // Sem nomes de pessoa: só o resumo da carga e, da conferência, contagens + amostra por allowlist.
        const conf = saida.conferencia
        const conferencia = conf === null ? null : {
          decisao: conf.decisao.acao,
          motivo: conf.decisao.acao === 'nada' ? conf.decisao.motivo : null,
          notificado: conf.notificado,
          resultado: conf.resultado === null ? null : {
            ...conf.resultado,
            amostra: formatarAmostra(conf.resultado.amostra),
          },
        }
        // Resumo do Demonstrativo (só contagens e mensagens de erro; sem nomes). Os erros dele NÃO entram no status
        // abaixo: a saúde das leituras é vigiada pela conferência diária do Demonstrativo.
        const corpo = { carga: saida.carga, conferencia, demonstrativo: saida.demonstrativo }
        // `OrcamentoEsgotado` não é erro (o resto fica pendente); erro de conteúdo na carga é.
        if (saida.carga.erros.length > 0) {
          await concluirExecucao(execIdVendas, 'erro', corpo, saida.carga.erros.join(' | ').slice(0, 500))
        } else {
          await concluirExecucao(execIdVendas, 'ok', corpo)
        }
        return NextResponse.json({ mode, ...corpo, log })
      } catch (e) {
        await concluirExecucao(execIdVendas, 'erro', null, e instanceof Error ? e.message : String(e))
        throw e
      }
    }

    // ── contas (v6.6.2, ADR-0187) ────────────────────────────────────────────────────────────
    // Espelho de contas/movimentações/categorias do Monde (`monde.conta`, `monde.movimentacao`…). Um tick: categorias,
    // descoberta, movimentos de hoje, varredura das abertas, histórico, fila de detalhes. Mesmo lock (o RITMO da API é
    // compartilhado). `?historico_paginas=` (0–500) ajusta o teto de páginas de LISTA do histórico no tick
    // (carga supervisionada). Resposta e `resultado` SÓ com contagens — nenhum nome, descrição ou documento.
    if (mode === 'contas') {
      const hp = sp.get('historico_paginas')
      let historicoPaginas: number | undefined
      if (hp !== null) {
        historicoPaginas = hp.trim() === '' ? Number.NaN : Number(hp)
        if (!Number.isInteger(historicoPaginas) || historicoPaginas < 0 || historicoPaginas > 500) {
          return NextResponse.json({ error: 'historico_paginas deve ser inteiro de 0 a 500' }, { status: 400 })
        }
      }
      const execIdContas = await abrirExecucao('monde-contas')
      try {
        const saida = await comLock('contas', async () => {
          const cliente = novoCliente()
          const carga = await executarCargaContas({ db, cliente, onLog, historicoPaginas })
          return { carga, api: { paginas_lista: cliente.paginasLista, chamadas: cliente.metricas.chamadas, c429: cliente.metricas.c429 } }
        })
        if (saida === null) {
          await concluirExecucao(execIdContas, 'pulado', { motivo: 'lock_ocupado' })
          return NextResponse.json({ mode, pulado: 'lock', log })
        }
        // `OrcamentoEsgotado` não é erro (o resto fica para o próximo tick); erro de conteúdo/API é.
        if (saida.carga.erros.length > 0) {
          await concluirExecucao(execIdContas, 'erro', saida, saida.carga.erros.join(' | ').slice(0, 500))
        } else {
          await concluirExecucao(execIdContas, 'ok', saida)
        }
        return NextResponse.json({ mode, ...saida, log })
      } catch (e) {
        await concluirExecucao(execIdContas, 'erro', null, e instanceof Error ? e.message : String(e))
        throw e
      }
    }

    // ── pessoas (v6.6.5, desenho §3) ──────────────────────────────────────────────────────────
    // Espelho de /people: pendências do webhook, cache de cidades e a passada diária dividida entre os ticks. Mesmo lock (o
    // RITMO da API é compartilhado); prazo próprio de 160 s a partir do início da invocação e espera da trava até 45 s
    // (cron 1/16/31/46: acaba antes da conferência de :05 — medido na M4). `abrirExecucao` devolve `null`
    // até o banco aceitar o processo (patch aplicado pelo Yan): sem registro, mas a rota funciona. Resposta e `resultado`
    // SÓ com contagens — nenhum nome, documento, e-mail, telefone nem cursor.
    if (mode === 'pessoas') {
      const execIdPessoas = await abrirExecucao('monde-pessoas')
      try {
        const saida = await comLock('pessoas', async () => {
          const cliente = criarClienteMonde({ prazo: inicio + PRAZO_API_PESSOAS_MS })
          const carga = await executarCargaPessoas({ db, cliente, onLog })
          return { carga, api: { chamadas: cliente.metricas.chamadas, c429: cliente.metricas.c429 } }
        }, ESPERA_LOCK_PESSOAS_MS)
        if (saida === null) {
          await concluirExecucao(execIdPessoas, 'pulado', { motivo: 'lock_ocupado' })
          return NextResponse.json({ mode, pulado: 'lock', log })
        }
        // `OrcamentoEsgotado` não é erro (o resto fica para o próximo tick); erro de conteúdo/API é.
        if (saida.carga.erros.length > 0) {
          await concluirExecucao(execIdPessoas, 'erro', saida, saida.carga.erros.join(' | ').slice(0, 500))
        } else {
          await concluirExecucao(execIdPessoas, 'ok', saida)
        }
        return NextResponse.json({ mode, ...saida, log })
      } catch (e) {
        await concluirExecucao(execIdPessoas, 'erro', null, e instanceof Error ? e.message : String(e))
        throw e
      }
    }

    // ── contas-anterior (v6.6.3, D9) ─────────────────────────────────────────────────────────
    // Carga AVULSA e supervisionada: estende o espelho a 10/2022–12/2023 com SÓ as contas que a base Operação cita.
    // `?paginas=` (1–500, padrão 20) = páginas de LISTA por chamada; `?segundos=` (20–230) = prazo da API desta chamada.
    // Resumível (`ct_anterior`). Sem `ingestao.execucao` (a lista de processos é fechada) e sem outro passo do tick.
    // Resposta SÓ com contagens — nenhum nome, descrição ou documento.
    if (mode === 'contas-anterior') {
      const pg = sp.get('paginas')
      let paginas: number | undefined
      if (pg !== null) {
        paginas = pg.trim() === '' ? Number.NaN : Number(pg)
        if (!Number.isInteger(paginas) || paginas < 1 || paginas > 500) {
          return NextResponse.json({ error: 'paginas deve ser inteiro de 1 a 500' }, { status: 400 })
        }
      }
      const sg = sp.get('segundos')
      let segundos: number | undefined
      if (sg !== null) {
        segundos = sg.trim() === '' ? Number.NaN : Number(sg)
        if (!Number.isInteger(segundos) || segundos < 20 || segundos > 230) {
          return NextResponse.json({ error: 'segundos deve ser inteiro de 20 a 230' }, { status: 400 })
        }
      }
      const saida = await comLock('contas', async () => {
        const cliente = segundos === undefined ? novoCliente() : criarClienteMonde({ prazo: inicio + segundos * 1000 })
        const carga = await executarCargaContasAnterior({ db, cliente, paginas, onLog })
        return { carga, api: { chamadas: cliente.metricas.chamadas, c429: cliente.metricas.c429 } }
      })
      if (saida === null) return NextResponse.json({ mode, pulado: 'lock', log })
      return NextResponse.json({ mode, ...saida, log })
    }

    // ── contas-conferencia (v6.6.2, ADR-0187) ──────────────────────────────────────────────
    // Confere o espelho contra as três bases de upload. O que é só banco (conferir, portão, pedidos ao carregador,
    // registro parcial) roda SEM lock; o lock (com espera) só é tomado se alguma base tem portão verde E divergentes.
    // Status da execução: `pulado` SÓ quando o lock não veio; "nada a fazer"/parcial é `ok` (revisor-db, M8).
    // Resposta e `resultado`: contagens, motivos genéricos e pedidos — nenhum nome, descrição ou documento.
    if (mode === 'contas-conferencia') {
      const execIdConf = await abrirExecucao('monde-contas-conferencia')
      try {
        let api: { paginas_lista: number; chamadas: number; c429: number } | null = null
        async function comApi<T>(fn: (a: ApiConferencia) => Promise<T>): Promise<T | null> {
          return comLock('contas-conferencia', async () => {
            // Prazo ABSOLUTO desde o início da invocação: a espera do lock come o orçamento, não o estende.
            const cliente = criarClienteMonde({ prazo: inicio + PRAZO_API_CONFERENCIA_CONTAS_MS })
            try {
              return await fn(criarApiConferencia({ db, cliente, onLog }))
            } finally {
              api = { paginas_lista: cliente.paginasLista, chamadas: cliente.metricas.chamadas, c429: cliente.metricas.c429 }
            }
          }, ESPERA_LOCK_CONFERENCIA_MS)
        }
        const bases = await executarConferenciaContas({ db, comApi, onLog })
        let status = statusDaExecucao(bases)
        const msgs = bases.filter((b) => b.situacao === 'erro').map((b) => `${b.base}: ${b.motivo ?? 'erro'}`)

        // v6.6.3 (M5): conferência diária da SOMBRA das bases financeiras — passo ISOLADO: exceção dele vai para os
        // erros desta execução, sem desfazer a conferência do espelho acima. Só contagens no resultado (D6).
        let apiSombra: { paginas_lista: number; chamadas: number; c429: number } | null = null
        async function comApiSombra<T>(fn: (a: ApiConferencia) => Promise<T>): Promise<T | null> {
          return comLock('contas-conferencia', async () => {
            // Prazo contado da aquisição do lock (a espera e a conferência de contas já gastaram o prazo desde `inicio`).
            const agora = Date.now()
            if (inicio + maxDuration * 1000 - agora < FOLGA_MINIMA_FASE_B_SOMBRA_MS) return null   // sem tempo: igual a "sem lock"
            const cliente = criarClienteMonde({ prazo: Math.min(agora + PRAZO_API_CONFERENCIA_SOMBRA_MS, inicio + PRAZO_TETO_CONFERENCIA_SOMBRA_MS) })
            try {
              return await fn(criarApiConferencia({ db, cliente, onLog }))
            } finally {
              apiSombra = { paginas_lista: cliente.paginasLista, chamadas: cliente.metricas.chamadas, c429: cliente.metricas.c429 }
            }
          }, ESPERA_LOCK_CONFERENCIA_MS)
        }
        let sombra: (ResumoSombra & { api: { paginas_lista: number; chamadas: number; c429: number } | null }) | { erro: string }
        try {
          const resumo = await executarConferenciaSombra({ db, comApi: comApiSombra, onLog })
          sombra = { ...resumo, api: apiSombra }
          if (statusDaSombra(resumo) === 'erro') {
            status = 'erro'
            for (const b of resumo.bases.filter((x) => x.situacao === 'erro')) msgs.push(`sombra ${b.base}: ${b.motivo ?? 'erro'}`)
          }
        } catch (e) {
          const m = e instanceof Error ? e.message : String(e)
          onLog(`[contas/conferencia-sombra] passo da sombra falhou: ${m}`)
          sombra = { erro: m.slice(0, 300) }
          status = 'erro'
          msgs.push(`sombra: ${m}`)
        }

        // v6.6.4: bandeja de pares novos + conferência diária do Demonstrativo (só banco; nunca lança, mas o try/catch
        // isola qualquer surpresa para não desfazer os passos acima). Só contagens no resultado.
        let demonstrativo: ResumoConferenciaDemonstrativo | { erro: string }
        try {
          demonstrativo = await executarConferenciaDemonstrativo({ db, onLog })
          if (demonstrativo.erros.length > 0) {
            status = 'erro'
            msgs.push(`demonstrativo: ${demonstrativo.erros.join(' | ')}`.slice(0, 300))
          }
        } catch (e) {
          const m = e instanceof Error ? e.message : String(e)
          onLog(`[demonstrativo/conferencia] passo do Demonstrativo falhou: ${m}`)
          demonstrativo = { erro: m.slice(0, 300) }
          status = 'erro'
          msgs.push(`demonstrativo: ${m}`)
        }

        // v6.6.5: conferência diária de Pessoas (só banco; nunca lança, mas o try/catch isola qualquer surpresa). Só contagens.
        let pessoas: ResumoConferenciaPessoas | { erro: string }
        try {
          pessoas = await executarConferenciaPessoas({ db, onLog })
          if (pessoas.erros.length > 0) {
            status = 'erro'
            msgs.push(`pessoas: ${pessoas.erros.join(' | ')}`.slice(0, 300))
          }
        } catch (e) {
          const m = e instanceof Error ? e.message : String(e)
          onLog(`[pessoas/conferencia] passo de Pessoas falhou: ${m}`)
          pessoas = { erro: m.slice(0, 300) }
          status = 'erro'
          msgs.push(`pessoas: ${m}`)
        }

        const corpo = { bases, api, sombra, demonstrativo, pessoas }
        if (status === 'erro') {
          const msg = msgs.join(' | ')
          await concluirExecucao(execIdConf, 'erro', corpo, msg.slice(0, 500))
        } else {
          await concluirExecucao(execIdConf, status, corpo)
        }
        return NextResponse.json({ mode, ...corpo, log })
      } catch (e) {
        await concluirExecucao(execIdConf, 'erro', null, e instanceof Error ? e.message : String(e))
        throw e
      }
    }

    // ── incremental (default) ──────────────────────────────────────────────────────────────
    // v6.6.0: lista por ALTERAÇÃO (`/sales?updated_since=<checkpoint − 5 min>`), não mais por criação —
    // a edição só de produto/pagamento também entra. A fila (`drenarFila`) e a revisita de 12 h seguem.
    const execIdIncremental = await abrirExecucao('monde-incremental')
    try {
      const resultado = await comLock('incremental', () =>
        sincronizar(db, novoCliente(), {
          corte: '', // ignorado com `porAlteracao`
          porAlteracao: {},
          revisitaDesde: inicioJanela, revisitaAntes, onLog,
        }))
      // Lock ocupado é NORMAL (o tick caiu durante uma reconciliação).
      // Responde 200 e NÃO grava o marcador: pular não é sincronizar.
      if (resultado === null) {
        await concluirExecucao(execIdIncremental, 'pulado', { motivo: 'lock_ocupado' })
        return NextResponse.json({ mode: 'incremental', pulado: 'lock', log })
      }
      // Marcador do alarme de atraso de /metas: só quando a listagem por alteração TERMINOU (e o
      // checkpoint avançou) — aí o índice está em dia; a fila que sobrar é drenada nos próximos ticks.
      const varredura = resultado.varredura as typeof resultado.varredura & { desde?: string }
      if (varredura.chegou_no_corte) {
        await rpc('monde_ingest_control_set', { p_chave: 'ultimo_incremental', p_valor: `alteradas desde ${varredura.desde ?? 'checkpoint'}` })
      }
      await concluirExecucao(execIdIncremental, 'ok', { varredura: resultado.varredura, fila: resultado.fila, api: resultado.api })
      return NextResponse.json({ mode: 'incremental', resultado, log })
    } catch (e) {
      await concluirExecucao(execIdIncremental, 'erro', null, e instanceof Error ? e.message : String(e))
      throw e
    }
  } catch (e) {
    const msg = (e as Error).message
    console.error(`[monde-ingest] ERRO: ${msg}`)
    return NextResponse.json({ error: msg, log }, { status: 500 })
  }
}

export const GET = handle
export const POST = handle
