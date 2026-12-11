import 'server-only'

import { cache } from 'react'
import { getServerClient } from '@/lib/supabase/server'
import { FONTES_TODAS_UPLOAD, type FontesBases } from './fonte-bases'
import { interpretarFontes } from './fonte-bases-rpc'

// Leitura de `fonte_bases()` (0325) para as telas — UMA vez por requisição (React `cache`: a DRE, o Fluxo, a
// Geral etc. chamam sem coordenar e o banco é consultado uma só vez). Cliente do USUÁRIO logado (a RPC libera
// qualquer usuário ativo); a RPC é tipada pelo `database.ts` gerado e chamada direto no cliente (o `this` não se
// perde).
//
// FAIL-SAFE: qualquer falha (cliente, RPC, rejeição, payload fora do formato) ⇒ todas as bases em `upload`, o
// comportamento de hoje, com `console.error` do motivo. Nunca lança — o carimbo não derruba a página.
export const lerFontesBases = cache(async (): Promise<FontesBases> => {
  try {
    const db = await getServerClient()
    // `.rpc()` é thenable (sem `.catch`): o `await` cobre erro de rede via try/catch e o erro de API vem em `error`.
    const res = await db.rpc('fonte_bases')
    return interpretarFontes(res)
  } catch (err) {
    console.error('[fonte_bases] falha ao ler a fonte vigente das bases — tratadas como upload:', err)
    return FONTES_TODAS_UPLOAD
  }
})
