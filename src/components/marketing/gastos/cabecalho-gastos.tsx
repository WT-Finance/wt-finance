import UltimaAtualizacao from '@/components/metas/ultima-atualizacao'
import { carimboDaBase, type FonteBase } from '@/lib/ingestao/fonte-bases'

// Componente A — cabeçalho: título, subtítulo e o carimbo de última atualização.
//
// O carimbo é o `UltimaAtualizacao` vigente, com `vigiarAtraso={false}` como na DRE: a base de
// movimentação é de cadência HUMANA (upload da controladoria), e a régua de 45 min do cron do
// Monde acusaria atraso quase sempre — alerta permanente é ruído. NÃO há sufixo "· parcial" no
// mês corrente. A cobertura de datas e a defasagem do cartão (`ultimaDataCartao`) seguem no dado
// da RPC, mas não são exibidas. A última carga é GLOBAL (a RPC não filtra por ano): vale a do
// resumo mais recente que carregou (`ultimaCargaDe`).

export default function CabecalhoGastos({ ultimaCarga, fonteMovimentacao }: {
  /** `null` = nenhum resumo carregou; o título fica, o carimbo some. */
  ultimaCarga: string | null
  /** Fonte vigente da base de Movimentação (v6.6.3/M6c) — o `ultimaCarga` vem de `raw.lancamentos_movimentacao`.
   *  Ausente = `upload` (o carimbo de sempre). Em `api` o carimbo é o do espelho do Monde. */
  fonteMovimentacao?: FonteBase
}) {
  const carimbo = carimboDaBase(fonteMovimentacao ?? { fonte: 'upload' }, ultimaCarga)
  return (
    <div className="flex flex-wrap items-start justify-between gap-x-6 gap-y-3">
      <div className="min-w-0">
        <h1 className="text-xl font-semibold text-text-primary">Despesas de Marketing</h1>
        <p className="mt-0.5 text-sm text-text-subtle">Detalhamento das despesas de marketing</p>
      </div>

      {carimbo.iso && (
        <div className="flex flex-col items-start gap-y-0.5 text-2xs sm:items-end">
          <UltimaAtualizacao iso={carimbo.iso} iconSize={12} vigiarAtraso={false} fonte={carimbo.fonte} />
        </div>
      )}
    </div>
  )
}
