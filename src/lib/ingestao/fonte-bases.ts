import type { BaseIngestao } from './bases'

// Fonte vigente das bases financeiras (v6.6.3 · M6c) — módulo PURO e SEM zod (sem server-only: o painel de upload
// e o `UltimaAtualizacao`, client, importam daqui — e o carimbo está em quase toda tela). A validação do payload
// (zod) mora em `fonte-bases-rpc.ts`; a leitura da RPC, em `fonte-bases-servidor.ts`.
//
// `public.fonte_bases()` (0325) devolve as 5 bases com a chave `fonte` ('upload' | 'api'). Aqui se decide, só
// pelo dado, o que cada tela mostra no carimbo. Regra de ouro: tudo que não for CLARAMENTE `api` é `upload` — o
// comportamento de hoje (fail-safe).

/** As 6 bases que têm chave de fonte (a 6ª, o Demonstrativo, entrou na v6.6.4 — mesma ordem de `fonte_bases()`). Mesmos identificadores da ingestão (`BASES_INGESTAO`). */
export const BASES_COM_FONTE = [
  'lancamentos-movimentacao',
  'lancamentos-aberto',
  'contas-receber',
  'lancamentos-centro-custo',
  'lancamentos-operacao',
  'demonstrativo-competencia',
] as const satisfies readonly BaseIngestao[]

export type BaseComFonte = (typeof BASES_COM_FONTE)[number]

export function ehBaseComFonte(x: unknown): x is BaseComFonte {
  return typeof x === 'string' && (BASES_COM_FONTE as readonly string[]).includes(x)
}

/** A fonte vigente de UMA base. `espelhoAte` = o momento do espelho do Monde que os dados da tela refletem. */
export type FonteBase =
  | { fonte: 'upload' }
  | { fonte: 'api'; espelhoAte: string | null; promovidaEm: string | null }

export type FontesBases = Record<BaseComFonte, FonteBase>

const UPLOAD: FonteBase = { fonte: 'upload' }

/** Estado de hoje e o fail-safe: todas as bases em `upload`. */
export const FONTES_TODAS_UPLOAD: FontesBases = {
  'lancamentos-movimentacao': UPLOAD,
  'lancamentos-aberto': UPLOAD,
  'contas-receber': UPLOAD,
  'lancamentos-centro-custo': UPLOAD,
  'lancamentos-operacao': UPLOAD,
  'demonstrativo-competencia': UPLOAD,
}

/** O que o carimbo de uma base mostra: o instante e de qual fonte. `iso: null` ⇒ não renderizar. */
export interface CarimboResolvido {
  iso: string | null
  fonte: 'upload' | 'api'
}

/**
 * Decide o carimbo de UMA base. `upload` ⇒ o instante de hoje (`isoUpload`), intocado. `api` ⇒ `espelho_ate`;
 * `api` sem `espelho_ate` ⇒ sem carimbo (nunca cair no instante do upload: ele não descreve o dado exibido).
 */
export function carimboDaBase(fonte: FonteBase, isoUpload: string | null): CarimboResolvido {
  if (fonte.fonte === 'api') return { iso: fonte.espelhoAte, fonte: 'api' }
  return { iso: isoUpload, fonte: 'upload' }
}

/**
 * Carimbo da "Caixa" da Financeiro · Geral: o fato de fluxo muda com Movimentação E Em aberto. Só vale `api`
 * quando as DUAS estão em api (e então mostra o espelho MAIS ANTIGO dos dois — o dado inteiro é fresco só até
 * ali); com qualquer uma em upload, o fato é misto e vale o carimbo de hoje.
 */
export function carimboDoCaixaGeral(fontes: FontesBases, isoUpload: string | null): CarimboResolvido {
  const mov = fontes['lancamentos-movimentacao']
  const aberto = fontes['lancamentos-aberto']
  if (mov.fonte === 'api' && aberto.fonte === 'api') {
    const a = mov.espelhoAte
    const b = aberto.espelhoAte
    if (!a || !b) return { iso: null, fonte: 'api' }
    return { iso: Date.parse(a) <= Date.parse(b) ? a : b, fonte: 'api' }
  }
  return { iso: isoUpload, fonte: 'upload' }
}

// ── Texto do carimbo em modo API ─────────────────────────────────────────────
// Dia e hora SEMPRE no fuso de São Paulo (nunca split de string: 02:30Z é 23:30 do dia anterior).
const FMT_DIA_SP = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Sao_Paulo' }) // AAAA-MM-DD
const FMT_HORA_SP = new Intl.DateTimeFormat('pt-BR', {
  timeZone: 'America/Sao_Paulo', hour: '2-digit', minute: '2-digit', hourCycle: 'h23',
})

/**
 * `[<rotulo> · ]Atualizado às HH:MM · API Monde` (instante de HOJE em SP) ou
 * `[<rotulo> · ]Atualizado em DD/MM às HH:MM · API Monde` (outro dia). `agora` é injetável (testes).
 * `null` quando `iso` não é uma data válida.
 */
export function textoCarimboApi(iso: string | null, agora: Date | number, rotulo?: string): string | null {
  if (!iso) return null
  const dt = new Date(iso)
  if (Number.isNaN(dt.getTime())) return null
  const diaDoDado = FMT_DIA_SP.format(dt)
  const hoje = FMT_DIA_SP.format(agora)
  const hora = FMT_HORA_SP.format(dt)
  const quando = diaDoDado === hoje
    ? `às ${hora}`
    : `em ${diaDoDado.slice(8, 10)}/${diaDoDado.slice(5, 7)} às ${hora}`
  return `${rotulo ? `${rotulo} · ` : ''}Atualizado ${quando} · API Monde`
}

/** O mesmo, com o relógio real (usado pelo componente client). O render DEPENDE do relógio: o `UltimaAtualizacao`
 *  suprime o aviso de hidratação no modo api (servidor e cliente podem cair em dias SP diferentes à meia-noite). */
export function textoCarimboApiAgora(iso: string | null, rotulo?: string): string | null {
  return textoCarimboApi(iso, Date.now(), rotulo)
}
