import { z } from 'zod'
import { parseRpc } from '@/lib/schemas-rpc'
import type { RpcLike } from '@/lib/rpc'
import { BASES_COM_FONTE, ehBaseComFonte, FONTES_TODAS_UPLOAD, type FontesBases } from './fonte-bases'

// Validação do payload de `public.fonte_bases()` (0325) — separada de `fonte-bases.ts` para o zod não entrar no
// bundle client do `UltimaAtualizacao` (presente em quase toda tela). Quem a usa é só o servidor
// (`fonte-bases-servidor.ts`) e os testes.

// `fonte` é z.string() (não z.enum): o front só DECIDE por 'api'; valor desconhecido cai em `upload` em vez de
// derrubar o payload inteiro (skill contrato-rpc-front §4c). Campos de data `.optional()` por tolerância.
const itemSchema = z
  .object({
    base: z.string(),
    fonte: z.string(),
    espelho_ate: z.string().nullable().optional(),
    promovida_em: z.string().nullable().optional(),
  })
  .passthrough()

export const fonteBasesSchema = z.array(itemSchema)

/** ISO válido ou `null` (data ilegível não vira carimbo — não inventar data). */
function isoValido(v: string | null | undefined): string | null {
  if (!v) return null
  return Number.isNaN(Date.parse(v)) ? null : v
}

/**
 * RPC → fontes por base. NUNCA lança: erro de RPC, payload fora do formato, base ausente ou `fonte` desconhecida
 * ⇒ `upload` (com `console.error` do motivo, exceto no estado normal).
 */
export function interpretarFontes(res: RpcLike): FontesBases {
  const itens = parseRpc(fonteBasesSchema, res, 'fonte_bases')
  if (!itens) return FONTES_TODAS_UPLOAD

  const fontes: FontesBases = { ...FONTES_TODAS_UPLOAD }
  const vistas = new Set<string>()
  for (const it of itens) {
    if (!ehBaseComFonte(it.base)) continue // base que este código não conhece: ignora
    vistas.add(it.base)
    if (it.fonte === 'api') {
      const espelhoAte = isoValido(it.espelho_ate)
      // Sem data válida o carimbo some (não cai no instante do upload — carimboDaBase); o sumiço não fica mudo.
      if (!espelhoAte) console.error(`[fonte_bases] ${it.base} em api sem espelho_ate válido — carimbo omitido`)
      fontes[it.base] = { fonte: 'api', espelhoAte, promovidaEm: isoValido(it.promovida_em) }
    } else if (it.fonte !== 'upload') {
      console.error(`[fonte_bases] fonte desconhecida "${it.fonte}" em ${it.base} — tratada como upload`)
    }
  }
  for (const b of BASES_COM_FONTE) {
    if (!vistas.has(b)) console.error(`[fonte_bases] base ausente do payload: ${b} — tratada como upload`)
  }
  return fontes
}

