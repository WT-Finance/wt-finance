'use client'

import { useCallback, useEffect, useId, useRef, useState, type KeyboardEvent, type ReactNode } from 'react'
import { createPortal } from 'react-dom'
import { CAMPO_COMPACTO } from '@/lib/ui/campos'

// ── <Combobox> — campo de busca com lista de opções (v6.6.5) ───────────────────────────────────
// Padrão WAI-ARIA combobox (editável, lista em listbox): o foco fica SEMPRE no input; a opção ativa
// é anunciada por `aria-activedescendant`. Teclas: ↑/↓ movem (e abrem), Enter escolhe, Esc fecha a
// lista (com a lista já fechada, chama `onFechar`), Tab/blur fecham.
//
// Genérico e sem dado próprio: recebe `buscar(termo) => Promise<T[]>`. A busca só dispara com
// `minimoCaracteres` (3) e depois de `debounceMs` (300 ms) sem digitar; resposta atrasada de um
// termo anterior é descartada (compara com o último PEDIDO — react-padroes §3b). `buscar` que
// rejeita vira o estado de erro (com `mensagemErro`); lista vazia vira "Nenhum resultado".
//
// A lista é renderizada num PORTAL, posicionada em `fixed` a partir do input: dentro de uma tabela com
// scroll interno (ScrollAutoHide) uma lista `absolute` seria cortada pelo overflow. O portal vai para o
// elemento em tela cheia, se houver (fora dele o conteúdo não aparece), senão para o <body>.

interface ComboboxProps<T> {
  buscar:            (termo: string) => Promise<T[]>
  chave:             (opcao: T) => string
  renderOpcao:       (opcao: T) => ReactNode
  onEscolher:        (opcao: T) => void
  /** Rótulo acessível do campo (obrigatório: não há <label> visível). */
  rotulo:            string
  placeholder?:      string
  minimoCaracteres?: number
  debounceMs?:       number
  autoFocus?:        boolean
  /** Bloqueia digitar e escolher SEM tirar o foco do campo (readOnly + aria-disabled, não `disabled`): quem salva a
   *  escolha e falha devolve o usuário de teclado ao mesmo campo. */
  desabilitado?:     boolean
  mensagemErro?:     string
  /** Esc com a lista já fechada (ex.: sair do modo de escolha). */
  onFechar?:         () => void
  className?:        string
}

type Estado = 'ocioso' | 'carregando' | 'erro' | 'pronto'

interface Posicao { left: number; width: number; top?: number; bottom?: number; maxHeight: number }

const LARGURA_MIN = 320
const MARGEM = 8

function calcularPosicao(el: HTMLElement): Posicao {
  const r = el.getBoundingClientRect()
  const width = Math.min(Math.max(r.width, LARGURA_MIN), window.innerWidth - 2 * MARGEM)
  const left = Math.min(Math.max(r.left, MARGEM), Math.max(MARGEM, window.innerWidth - width - MARGEM))
  const abaixo = window.innerHeight - r.bottom - MARGEM
  const acima = r.top - MARGEM
  if (abaixo < 200 && acima > abaixo) {
    return { left, width, bottom: window.innerHeight - r.top + 4, maxHeight: Math.min(280, acima - 4) }
  }
  return { left, width, top: r.bottom + 4, maxHeight: Math.min(280, abaixo - 4) }
}

export function Combobox<T>({
  buscar, chave, renderOpcao, onEscolher, rotulo, placeholder, minimoCaracteres = 3, debounceMs = 300,
  autoFocus, desabilitado, mensagemErro = 'Não foi possível buscar agora.', onFechar, className,
}: ComboboxProps<T>) {
  const idBase = useId()
  const idLista = `${idBase}-lista`
  const idOpcao = (i: number) => `${idBase}-opcao-${i}`

  const refInput = useRef<HTMLInputElement>(null)
  const refPopup = useRef<HTMLDivElement>(null)
  const refTimer = useRef<ReturnType<typeof setTimeout> | null>(null)
  const refPedido = useRef(0)

  const [texto, setTexto] = useState('')
  const [estado, setEstado] = useState<Estado>('ocioso')
  const [opcoes, setOpcoes] = useState<T[]>([])
  const [ativo, setAtivo] = useState(-1)
  const [aberto, setAberto] = useState(false)
  const [pos, setPos] = useState<Posicao | null>(null)
  const [alvo, setAlvo] = useState<HTMLElement | null>(null)

  // Ao desmontar: cancela o timer e invalida qualquer resposta em voo.
  useEffect(() => () => {
    if (refTimer.current) clearTimeout(refTimer.current)
    refPedido.current += 1
  }, [])

  // Lista aberta: reposiciona ao rolar/redimensionar. O scroll em CAPTURE pega o de qualquer
  // descendente — o da própria lista (rolável) é ignorado (ui-design-system §2.1).
  useEffect(() => {
    if (!aberto) return
    const reposicionar = (e: Event) => {
      if (e.type === 'scroll' && e.target instanceof Node && refPopup.current?.contains(e.target)) return
      if (refInput.current) setPos(calcularPosicao(refInput.current))
    }
    window.addEventListener('scroll', reposicionar, true)
    window.addEventListener('resize', reposicionar)
    return () => {
      window.removeEventListener('scroll', reposicionar, true)
      window.removeEventListener('resize', reposicionar)
    }
  }, [aberto])

  const abrir = useCallback(() => {
    if (refInput.current) setPos(calcularPosicao(refInput.current))
    setAlvo((document.fullscreenElement as HTMLElement | null) ?? document.body)
    setAberto(true)
  }, [])

  function executar(termo: string) {
    const pedido = ++refPedido.current
    buscar(termo).then(
      lista => {
        if (refPedido.current !== pedido) return
        setOpcoes(lista)
        setAtivo(lista.length > 0 ? 0 : -1)
        setEstado('pronto')
      },
      () => {
        if (refPedido.current !== pedido) return
        setOpcoes([])
        setAtivo(-1)
        setEstado('erro')
      },
    )
  }

  function aoDigitar(valor: string) {
    setTexto(valor)
    if (refTimer.current) clearTimeout(refTimer.current)
    refPedido.current += 1 // invalida resposta de um termo anterior
    abrir()
    const termo = valor.trim()
    if (termo.length < minimoCaracteres) {
      setOpcoes([]); setAtivo(-1); setEstado('ocioso')
      return
    }
    setEstado('carregando')
    refTimer.current = setTimeout(() => executar(termo), debounceMs)
  }

  function escolher(o: T) {
    if (desabilitado) return
    setAberto(false)
    onEscolher(o)
  }

  function aoTeclar(e: KeyboardEvent<HTMLInputElement>) {
    // Salvando: nada de navegar, escolher ou sair (o Esc fecharia a escolha com o Cancelar travado). Tab segue normal.
    if (desabilitado) return
    const n = opcoes.length
    if (e.key === 'ArrowDown') {
      e.preventDefault()
      if (!aberto) abrir()
      if (n > 0) setAtivo(a => (a + 1) % n)
    } else if (e.key === 'ArrowUp') {
      e.preventDefault()
      if (!aberto) abrir()
      if (n > 0) setAtivo(a => (a <= 0 ? n - 1 : a - 1))
    } else if (e.key === 'Enter') {
      if (aberto && estado === 'pronto' && ativo >= 0 && ativo < n) {
        e.preventDefault()
        escolher(opcoes[ativo])
      }
    } else if (e.key === 'Escape') {
      if (aberto) { e.preventDefault(); setAberto(false) }
      else onFechar?.()
    }
  }

  const termoCurto = texto.trim().length < minimoCaracteres
  const comOpcoes = aberto && estado === 'pronto' && opcoes.length > 0

  let aviso: string | null = null
  if (aberto) {
    if (termoCurto) aviso = `Digite ao menos ${minimoCaracteres} caracteres.`
    else if (estado === 'carregando') aviso = 'Buscando…'
    else if (estado === 'erro') aviso = mensagemErro
    else if (estado === 'pronto' && opcoes.length === 0) aviso = 'Nenhum resultado.'
  }

  return (
    <>
      <input
        ref={refInput}
        type="text"
        role="combobox"
        aria-label={rotulo}
        aria-expanded={aberto}
        aria-controls={aberto ? idLista : undefined}
        aria-autocomplete="list"
        aria-activedescendant={comOpcoes && ativo >= 0 ? idOpcao(ativo) : undefined}
        autoComplete="off"
        autoFocus={autoFocus}
        readOnly={desabilitado}
        aria-disabled={desabilitado || undefined}
        placeholder={placeholder}
        value={texto}
        onChange={e => aoDigitar(e.target.value)}
        onKeyDown={aoTeclar}
        onFocus={() => { if (texto.trim().length > 0) abrir() }}
        onBlur={() => setAberto(false)}
        className={`${CAMPO_COMPACTO} w-full min-w-0 py-1! text-xs!${desabilitado ? ' opacity-60' : ''}${className ? ` ${className}` : ''}`}
      />
      {aberto && pos && alvo && createPortal(
        <div
          ref={refPopup}
          // O foco não pode sair do input ao clicar na lista (onBlur fecharia antes do click).
          onMouseDown={e => e.preventDefault()}
          style={{ left: pos.left, width: pos.width, top: pos.top, bottom: pos.bottom, maxHeight: pos.maxHeight }}
          className="fixed z-50 flex flex-col overflow-hidden rounded-lg border border-zinc-200 bg-white text-xs text-zinc-700 shadow-lg"
        >
          {aviso && (
            <p role="status" className={`px-3 py-2 ${estado === 'erro' ? 'text-danger' : 'text-[var(--text-muted)]'}`}>{aviso}</p>
          )}
          <ul id={idLista} role="listbox" aria-label={rotulo} hidden={!comOpcoes} className="min-h-0 overflow-y-auto py-1">
            {comOpcoes && opcoes.map((o, i) => (
              <li
                key={chave(o)}
                id={idOpcao(i)}
                role="option"
                aria-selected={i === ativo}
                onMouseEnter={() => setAtivo(i)}
                onClick={() => escolher(o)}
                className={`cursor-pointer px-3 py-1.5 ${i === ativo ? 'bg-action-soft' : ''}`}
              >
                {renderOpcao(o)}
              </li>
            ))}
          </ul>
        </div>,
        alvo,
      )}
    </>
  )
}

export default Combobox
