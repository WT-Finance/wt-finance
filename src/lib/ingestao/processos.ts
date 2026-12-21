// Os processos agendados que gravam execução em `ingestao.execucao` — FONTE ÚNICA do lado TypeScript.
//
// Módulo PURO de propósito (sem `server-only`): a UI (`ROTULO_PROCESSO` em components/admin/ingestao/tipos.ts,
// chaveado por `ProcessoAgendado` para o `tsc` exigir rótulo de processo novo) e os testes a importam sem arrastar
// o cliente admin. Até a v6.6.0 o schema Zod do painel tinha a SUA cópia literal da lista, com os 4 processos
// antigos: a 1ª execução de `monde-vendas-produto` em produção (03/12 14:52) derrubou a tela /admin/ingestao
// inteira. Desde a v6.6.1 aquele campo é texto livre (ver o comentário em `schemas-rpc.ts`).
//
// O banco tem a mesma lista em três lugares (os CHECKs `ingestao_execucao_processo_valido` e
// `ingestao_expectativa_alvo_valido`, e o array de `ingestao_execucao_abrir` — migration 0311); o
// `bases-paridade.test.ts` confere os três contra esta constante. Processo novo = migration destrutiva que
// alarga os CHECKs (aplicação humana em TTY) + o nome aqui, no MESMO PR.
export const PROCESSOS_AGENDADOS = [
  'monde-incremental', 'monde-reconciliacao', 'cdi-mensal', 'ingestao-vigia',
  'monde-vendas-produto', 'monde-vendas-conferencia',
  // v6.6.2 — espelho de contas (ADR-0187): CHECKs alargados pela destrutiva 0314 (supabase/patches/ até o Yan aplicar
  // em TTY; o `bases-paridade.test.ts` só fica verde depois dela em supabase/migrations/).
  'monde-contas', 'monde-contas-conferencia',
  // v6.6.5 — tick de Pessoas pela API: CHECKs alargados pela destrutiva 0333 (aplicada pelo Yan em TTY).
  'monde-pessoas',
] as const

export type ProcessoAgendado = (typeof PROCESSOS_AGENDADOS)[number]
