// Vínculo Cadastro de Clientes × pessoa do Monde (v6.6.5, D7). Lógica PURA da aba Cadastro:
// chave de casamento, rótulos por situação e texto compacto da pessoa. Sem React, sem I/O —
// vai para o bundle client.

/** Mesma regra do `app.norm_nome` do banco (lower + trim + colapso de espaço): a RPC devolve `empresa`
 *  como está no Cadastro, e o front casa o item pela chave normalizada. Mudar uma exige mudar a outra. */
export function chaveEmpresa(nome: string | null | undefined): string {
  return (nome ?? '').replace(/\s+/g, ' ').trim().toLowerCase()
}

/** Situação conhecida do vínculo. O valor que chega do banco é `string` (o schema não usa enum): valor novo
 *  cai no ramo 'desconhecida' e a tela exibe de forma neutra. */
export type SituacaoVinculo =
  | 'manual' | 'auto' | 'homonimo' | 'sem_par' | 'pessoa_ausente' | 'aguardando_passada' | 'desconhecida'

const CONHECIDAS: ReadonlySet<string> = new Set(['manual', 'auto', 'homonimo', 'sem_par', 'pessoa_ausente', 'aguardando_passada'])

export function situacaoConhecida(s: string | null | undefined): SituacaoVinculo {
  return s != null && CONHECIDAS.has(s) ? (s as SituacaoVinculo) : 'desconhecida'
}

/** Rótulo curto da situação (texto da célula quando não há pessoa para mostrar). */
export function rotuloSituacao(s: string | null | undefined, candidatos?: number | null): string {
  switch (situacaoConhecida(s)) {
    case 'manual':             return 'Vínculo manual'
    case 'auto':               return 'Vínculo automático'
    case 'homonimo':           return `${candidatos != null && candidatos > 1 ? candidatos : 'Várias'} pessoas com esse nome`
    case 'sem_par':            return 'Sem par no Monde'
    case 'pessoa_ausente':     return 'Pessoa não está mais no Monde'
    case 'aguardando_passada': return 'Aguardando a 1ª leitura do Monde'
    default:                   return '—'
  }
}

/** Há ação de escolher/trocar? (`aguardando_passada` e valor desconhecido: não.) */
export function permiteEscolher(s: string | null | undefined): boolean {
  const k = situacaoConhecida(s)
  return k === 'manual' || k === 'auto' || k === 'homonimo' || k === 'sem_par' || k === 'pessoa_ausente'
}

/** Só o vínculo manual pode ser desfeito (o automático é refeito pelo banco a cada passada). */
export function permiteDesfazer(s: string | null | undefined): boolean {
  return situacaoConhecida(s) === 'manual'
}

export interface PessoaTexto {
  codigo?: number | null
  nome: string
  documento?: string | null
  cidade?: string | null
  uf?: string | null
}

/** "Cidade/UF", "Cidade" ou "UF" — '' quando nenhum dos dois. */
export function cidadeUf(p: Pick<PessoaTexto, 'cidade' | 'uf'>): string {
  const c = (p.cidade ?? '').trim()
  const u = (p.uf ?? '').trim()
  if (c && u) return `${c}/${u}`
  return c || u
}

/** Detalhe compacto da pessoa (sem o nome): "cód. 123 · 12.345.***\/0001-** · Cidade/UF". */
export function detalhePessoa(p: PessoaTexto): string {
  const partes: string[] = []
  if (p.codigo != null) partes.push(`cód. ${p.codigo}`)
  const doc = (p.documento ?? '').trim()
  if (doc) partes.push(doc)
  const loc = cidadeUf(p)
  if (loc) partes.push(loc)
  return partes.join(' · ')
}

/** Texto completo para o `title` / opção da lista: "Nome · cód. 123 · doc · Cidade/UF". */
export function textoPessoa(p: PessoaTexto): string {
  const d = detalhePessoa(p)
  return d ? `${p.nome} · ${d}` : p.nome
}
