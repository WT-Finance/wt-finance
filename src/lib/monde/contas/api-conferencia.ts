import type { MondeDb } from '../ingest'
import { OrcamentoEsgotado, ErroMonde, type ClienteMonde } from '../client'
import { lerDetalhesDeContas, buscarContasPorNumero } from './carga'
import { instanteMonde } from './transform'
import type { ApiConferencia } from './conferencia'

// Liga o cliente da API do Monde à interface que a CONFERÊNCIA do espelho de contas recebe por injeção (v6.6.2,
// ADR-0187). Regra única: falta de orçamento ou erro da API vira AUSÊNCIA DE PROVA (`falhas`, `null`, exceção que a
// conferência já trata como "não classificada") — nunca erro da base inteira e nunca prova de "real".

/** Tipos de registro do `/logs` que ALTERAM a conta. `export` (consulta pela API) e `email` não mudam valor; tipo
 *  desconhecido também NÃO conta — melhor um "real" a investigar do que esconder uma divergência como "em trânsito". */
export const KINDS_QUE_ALTERAM: ReadonlySet<string> = new Set(['insertion', 'edition', 'deletion', 'custom'])

/** Páginas de `/logs` por conta. Conta com mais registros do que isso ⇒ `null` (sem prova), nunca a lista cortada:
 *  a ordem das páginas não é documentada, e um corte poderia esconder justamente a edição mais recente. */
export const PAGINAS_LOGS_MAX = 3

function textoErro(e: unknown): string {
  if (e instanceof OrcamentoEsgotado) return 'orçamento de API esgotado'
  if (e instanceof ErroMonde) return `API do Monde ${e.message}`
  return e instanceof Error ? e.message : String(e)
}

export function criarApiConferencia(op: {
  db: MondeDb
  cliente: ClienteMonde
  onLog?: (m: string) => void
}): ApiConferencia {
  const { db, cliente, onLog } = op
  return {
    async relerDetalhes(ids) {
      try {
        return await lerDetalhesDeContas({ db, cliente, ids, onLog })
      } catch (e) {
        if (!(e instanceof OrcamentoEsgotado || e instanceof ErroMonde)) throw e
        // `lerDetalhesDeContas` já gravou o que baixou; quem não foi relido segue com o `detalhe_lido_em` antigo, e a
        // conferência o trata como sem prova.
        onLog?.(`[contas/conferencia] releitura interrompida (${textoErro(e)}) — o já baixado ficou gravado`)
        return { lidas: 0, excluidas: 0, falhas: ids.length }
      }
    },

    async instantesDeLogs(contaId) {
      const instantes: string[] = []
      let cursor: string | null = null
      for (let pagina = 0; pagina < PAGINAS_LOGS_MAX; pagina++) {
        let p: Awaited<ReturnType<ClienteMonde['logsDoRegistro']>>
        try {
          p = await cliente.logsDoRegistro(contaId, cursor)
        } catch (e) {
          if (e instanceof OrcamentoEsgotado || e instanceof ErroMonde) return null
          throw e
        }
        for (const item of p.data) {
          if (typeof item.kind !== 'string' || !KINDS_QUE_ALTERAM.has(item.kind)) continue
          if (typeof item.created_at !== 'string') continue
          const t = instanteMonde(item.created_at)
          if (Number.isFinite(t)) instantes.push(new Date(t).toISOString())
        }
        const prox = p.pagination.next_cursor
        if (!p.pagination.has_next_page || !prox) return instantes
        cursor = prox
      }
      return null
    },

    buscarPorNumero: (numero) => buscarContasPorNumero({ db, cliente, numero, onLog }),
  }
}
