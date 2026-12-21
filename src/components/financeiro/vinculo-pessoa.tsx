'use client'

// Coluna "Pessoa no Monde" da aba Cadastro (v6.6.5, D7): mostra o vínculo do cliente com a pessoa do
// espelho do Monde e deixa escolher/trocar/desfazer à mão. Só o CONTEÚDO da célula — o <td> é da tabela.
// Documento sempre PARCIAL (mascarado no banco). Situação desconhecida (valor novo) ⇒ exibição neutra.

import { useEffect, useRef, useState } from 'react'
import { Loader2 } from 'lucide-react'
import { Combobox } from '@/components/ui/combobox'
import { buscarPessoasMonde, definirVinculoPessoa } from '@/app/financeiro/faturamento-corp/cadastro-actions'
import type { VinculoCliente, VinculoPessoa } from '@/lib/schemas-rpc'
import {
  detalhePessoa, textoPessoa, rotuloSituacao, situacaoConhecida, permiteEscolher, permiteDesfazer,
} from '@/lib/faturamento/vinculo'

// Texto pequeno (tabela densa), mas a ÁREA de clique tem 24 px de altura: o ::after expande o alvo sem mudar o desenho
// nem a altura da linha (WCAG 2.5.8). O `gap-2` entre botões vizinhos mantém os alvos sem sobreposição.
const BOTAO_LINK = "foco-neutro relative rounded text-3xs text-[var(--text-muted)] underline-offset-2 after:absolute after:-inset-x-1 after:-inset-y-1.5 after:content-[''] hover:text-zinc-800 hover:underline disabled:opacity-50"

async function buscarOpcoes(termo: string): Promise<VinculoPessoa[]> {
  const r = await buscarPessoasMonde(termo)
  if (!r.ok) throw new Error(r.motivo)
  return r.pessoas
}

function OpcaoPessoa({ p }: { p: VinculoPessoa }) {
  return (
    <div className="min-w-0">
      <span className="block truncate font-medium text-zinc-800">{p.nome}</span>
      <span className="block truncate text-2xs text-[var(--text-muted)]">{detalhePessoa(p) || '—'}</span>
    </div>
  )
}

interface Props {
  empresa: string
  /** undefined = ainda sem resposta para este cliente (carregando, falha, ou cliente criado depois da leitura). */
  item: VinculoCliente | undefined
  carregando: boolean
  falhou: boolean
  onAtualizado: (item: VinculoCliente) => void
}

export function VinculoPessoaCell({ empresa, item, carregando, falhou, onAtualizado }: Props) {
  const [escolhendo, setEscolhendo] = useState(false)
  const [salvando, setSalvando] = useState(false)
  const [erro, setErro] = useState<string | null>(null)
  // Foco do teclado: ao sair da escolha (escolheu, Esc, Cancelar) o combobox desmonta e o foco cairia no <body>.
  // Volta ao botão "escolher/trocar" da mesma célula; se ele não existir mais, à própria célula.
  const refBotao = useRef<HTMLButtonElement>(null)
  const refCelula = useRef<HTMLDivElement>(null)
  const refDevolverFoco = useRef(false)
  useEffect(() => {
    if (escolhendo || !refDevolverFoco.current) return
    refDevolverFoco.current = false
    ;(refBotao.current ?? refCelula.current)?.focus()
  })

  function sairDaEscolha() {
    refDevolverFoco.current = true
    setEscolhendo(false); setErro(null)
  }

  async function gravar(pessoaId: string | null) {
    setSalvando(true); setErro(null)
    try {
      const r = await definirVinculoPessoa(empresa, pessoaId)
      if (!r.ok) { setErro(r.motivo); return }
      refDevolverFoco.current = true
      setEscolhendo(false)
      onAtualizado(r.item)
    } catch {
      // Sessão expirada (requireAreaAction lança), rede, deploy no meio: sem isto o spinner ficava eterno.
      setErro('Não foi possível salvar agora.')
    } finally {
      setSalvando(false)
    }
  }

  if (!item) {
    if (carregando) return <span className="text-3xs text-zinc-400" aria-live="polite">Carregando…</span>
    return <span className="text-xs text-zinc-400" title={falhou ? 'Não foi possível carregar os vínculos.' : undefined}>—</span>
  }

  const situacao = situacaoConhecida(item.situacao)
  const pessoa = item.pessoa ?? null
  const mostraPessoa = pessoa != null && (situacao === 'auto' || situacao === 'manual')

  if (escolhendo) {
    return (
      <div className="space-y-1">
        <Combobox<VinculoPessoa>
          rotulo={`Buscar pessoa no Monde para ${empresa}`}
          placeholder="Nome ou código…"
          buscar={buscarOpcoes}
          chave={p => p.id}
          renderOpcao={p => <OpcaoPessoa p={p} />}
          onEscolher={p => void gravar(p.id)}
          onFechar={sairDaEscolha}
          desabilitado={salvando}
          autoFocus
        />
        <div className="flex items-center gap-2">
          <button type="button" className={BOTAO_LINK} disabled={salvando} onClick={sairDaEscolha}>Cancelar</button>
          {salvando && <Loader2 size={10} className="animate-spin text-zinc-400" aria-label="Salvando" />}
        </div>
        {erro && <p role="alert" className="text-3xs text-danger">{erro}</p>}
      </div>
    )
  }

  return (
    <div ref={refCelula} tabIndex={-1} className="min-w-0 space-y-0.5 py-0.5 outline-none">
      {mostraPessoa ? (
        <>
          <div className="flex min-w-0 items-center gap-1.5">
            <span className="block min-w-0 truncate text-xs text-zinc-800" title={textoPessoa(pessoa)}>{pessoa.nome}</span>
            <span className={`shrink-0 rounded-full border px-1.5 text-3xs font-medium ${situacao === 'manual'
              ? 'border-[var(--action-soft-border)] bg-[var(--action-soft)] text-[var(--action-soft-fg)]'
              : 'border-zinc-200 bg-zinc-100 text-zinc-500'}`}>{situacao === 'manual' ? 'manual' : 'auto'}</span>
          </div>
          <span className="block truncate text-3xs text-[var(--text-muted)]" title={textoPessoa(pessoa)}>{detalhePessoa(pessoa) || '—'}</span>
        </>
      ) : (
        <span className={`block truncate text-xs ${situacao === 'pessoa_ausente' ? 'text-warning-deep' : 'text-[var(--text-muted)]'}`}
          title={rotuloSituacao(item.situacao, item.candidatos)}>
          {rotuloSituacao(item.situacao, item.candidatos)}
        </span>
      )}
      {(permiteEscolher(item.situacao) || permiteDesfazer(item.situacao)) && (
        <div className="flex items-center gap-2">
          {permiteEscolher(item.situacao) && (
            <button ref={refBotao} type="button" className={BOTAO_LINK} disabled={salvando} onClick={() => { setEscolhendo(true); setErro(null) }}>
              {mostraPessoa ? 'trocar' : 'escolher'}
            </button>
          )}
          {permiteDesfazer(item.situacao) && (
            <button type="button" className={BOTAO_LINK} disabled={salvando} onClick={() => void gravar(null)}>desfazer</button>
          )}
          {salvando && <Loader2 size={10} className="animate-spin text-zinc-400" aria-label="Salvando" />}
        </div>
      )}
      {erro && <p role="alert" className="text-3xs text-danger">{erro}</p>}
    </div>
  )
}
