// v4.24.2 — Template do e-mail de senha provisória (criação / reset administrativo).
// Layout em TABELAS + estilos INLINE (robusto no Outlook, que usa o motor do Word):
// logo transparente centralizado, botão real em CÉLULA DE TABELA (o Outlook ignora
// `background` em <a> inline) e cartão FLUIDO (width:100% + max-width) com media query
// para telas pequenas. Logo via CID (sem dependência externa; ver index.ts). Função
// pura — parametrizada por `tipo` e `linkAcesso`.

import { LOGO_CID, LOGO_JANUS_CID } from './logo'
import { ROTULO_BASE, type BaseIngestao } from '@/lib/ingestao/bases'
import { fmtBRL2 } from '@/lib/fmt'

export type TipoSenha = 'criacao' | 'reset'

export interface TemplateSenha {
  assunto: string
  html:    string
  text:    string
}

// `APP_NOME` é consumida TAMBÉM por `templateFaturaEmail` (e-mail de CLIENTE, intocável —
// ADR-0145/v4.40.0). NUNCA alterar o valor desta const. `APP_NOME_INTERNO` ('Janus') é usada
// SÓ pelos dois templates internos (senha provisória + notificação de solicitação).
const APP_NOME = 'WT Finance'
const APP_NOME_INTERNO = 'Janus'
// Paleta sóbria Welcome (hex inline — e-mail não aceita CSS var). Derivada dos tokens do DS.
const COR_TITULO   = '#1A1814'   // preto WT — saudação, botão, senha
const COR_TEXTO    = '#4B4F54'   // corpo
const COR_LABEL    = '#75777B'   // rótulo "Senha provisória"
const COR_TENUE    = '#9A9CA0'   // rodapé / nota discreta
const COR_LINHA    = '#E0DDD5'   // divisória (cinza claro)
const COR_BORDA    = '#ECEAE4'   // bordas do cartão / caixa da senha
const COR_FUNDO    = '#F4F4F2'   // fundo da página
const COR_SENHA_BG = '#FAF8F4'   // fundo da caixa da senha

function escaparHtml(s: string): string {
  return s
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&#39;')
}

// v4.40.0 (Rebranding Janus) — cabeçalho de LOCKUP DUPLO [JANUS] | [WELCOME GROUP], só para os
// e-mails INTERNOS (senha provisória + notificação de solicitação). Tabela de 3 "colunas" (logo +
// divisória + logo) com gaps em células vazias (nunca margin, ignorado pelo Outlook). Alturas
// ÓPTICAS: Janus 36px (147×36); Welcome LEVEMENTE menor, 32px (165×32) — harmonia entre as artes,
// ajuste do checkpoint v4.40.0. `vertical-align:middle` nas células.
// A divisória: DIV interno com height + line-height IGUAIS (+ mso-line-height-rule:exactly) —
// a 1ª versão (height só no <td> com font-size:0/line-height:0) era COLAPSADA pelo motor
// Word do Outlook e a barra saía CORTADA (visto no Outlook real, checkpoint). Nunca border-left.
function lockupDuploHtml(): string {
  return `<table role="presentation" cellpadding="0" cellspacing="0" align="center" style="margin:0 auto;">
          <tr>
            <td align="center" valign="middle" style="padding:0;">
              <img src="cid:${LOGO_JANUS_CID}" alt="Janus" width="147" height="36" style="display:block;width:147px;height:36px;max-width:147px;border:0;" />
            </td>
            <td width="18" style="width:18px;font-size:0;line-height:0;">&nbsp;</td>
            <td width="1" valign="middle" style="width:1px;padding:0;">
              <div style="width:1px;height:40px;line-height:40px;mso-line-height-rule:exactly;font-size:0;background-color:${COR_LINHA};">&nbsp;</div>
            </td>
            <td width="18" style="width:18px;font-size:0;line-height:0;">&nbsp;</td>
            <td align="center" valign="middle" style="padding:0;">
              <img src="cid:${LOGO_CID}" alt="Welcome Group" width="165" height="32" style="display:block;width:165px;height:32px;max-width:165px;border:0;" />
            </td>
          </tr>
        </table>`
}

export function templateSenhaProvisoria(input: {
  nome?: string | null
  senha: string
  tipo:  TipoSenha
  /** URL base do app para o botão "Acessar a plataforma" (vem da config). Ausente → sem botão. */
  linkAcesso?: string | null
}): TemplateSenha {
  const { senha, tipo } = input
  const nome = input.nome?.trim() || null
  const linkAcesso = input.linkAcesso?.trim() || null
  const saudacao = nome ? `Olá, ${nome}` : 'Olá'

  // Formato do assunto interno (checkpoint v4.40.0): "[Assunto] | Janus".
  const assunto = tipo === 'criacao'
    ? `Seu acesso foi criado | ${APP_NOME_INTERNO}`
    : `Sua senha foi redefinida | ${APP_NOME_INTERNO}`

  const intro = tipo === 'criacao'
    ? `Seu acesso à plataforma ${APP_NOME_INTERNO} foi criado. Use a senha provisória abaixo para entrar:`
    : `A senha de acesso à plataforma ${APP_NOME_INTERNO} foi redefinida. Use a senha provisória abaixo para entrar:`

  const text =
    `${saudacao},\n\n` +
    `${intro}\n\n` +
    `Senha provisória: ${senha}\n\n` +
    (linkAcesso ? `Acesse a plataforma: ${linkAcesso}\n\n` : '') +
    'Por segurança, você deverá definir uma nova senha no primeiro acesso.\n\n' +
    'Se você não esperava este e-mail, ignore-o ou fale com o administrador.\n\n' +
    `— ${APP_NOME_INTERNO}`

  // CTA "Acessar a plataforma" — só com URL base (config). Botão em CÉLULA DE TABELA:
  // o PADDING vai na <td> (não no <a>), porque o Outlook ignora `background`/`padding`
  // em <a> inline e renderiza o "tarjado apertado". Mesmo padrão do e-mail de
  // Solicitações (v4.25.1) — botão retangular de verdade, inclusive no Outlook.
  const botaoLinha = linkAcesso
    ? `<tr><td class="em-pad" align="center" style="padding:28px 40px 0;">
        <table role="presentation" cellpadding="0" cellspacing="0" align="center" style="margin:0 auto;">
          <tr><td align="center" bgcolor="${COR_TITULO}" style="border-radius:12px;padding:14px 34px;">
            <a href="${escaparHtml(linkAcesso)}" style="display:inline-block;font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:bold;color:#ffffff;text-decoration:none;">Acessar a plataforma</a>
          </td></tr>
        </table>
      </td></tr>`
    : ''

  // Cabeçalho: lockup duplo [JANUS] | [WELCOME GROUP] (v4.40.0) — só nos internos, ver
  // `lockupDuploHtml()`. alt text garante leitura mesmo sem render de imagem.
  const html =
`<style>
  @media only screen and (max-width:480px) {
    .em-card  { width:100% !important; }
    .em-pad   { padding-left:24px !important; padding-right:24px !important; }
    .em-senha { font-size:20px !important; letter-spacing:1px !important; }
  }
</style>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:0;padding:0;background:${COR_FUNDO};font-family:Arial,Helvetica,sans-serif;">
  <tr><td align="center" style="padding:40px 12px;">
    <table role="presentation" class="em-card" width="480" cellpadding="0" cellspacing="0" style="width:100%;max-width:480px;background:#ffffff;border:1px solid ${COR_BORDA};border-radius:14px;">
      <tr><td class="em-pad" align="center" style="padding:38px 40px 0;">
        ${lockupDuploHtml()}
      </td></tr>
      <tr><td class="em-pad" style="padding:26px 40px 0;">
        <div style="border-top:1px solid ${COR_LINHA};font-size:0;line-height:0;">&nbsp;</div>
      </td></tr>
      <tr><td class="em-pad" style="padding:24px 40px 0;">
        <p style="margin:0 0 10px;font-size:16px;color:${COR_TITULO};">${escaparHtml(saudacao)},</p>
        <p style="margin:0;font-size:14px;line-height:1.65;color:${COR_TEXTO};">${intro}</p>
      </td></tr>
      <tr><td class="em-pad" style="padding:22px 40px 0;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${COR_SENHA_BG};border:1px solid ${COR_BORDA};border-radius:10px;">
          <tr><td align="center" style="padding:22px 16px;">
            <div style="font-size:11px;letter-spacing:1.5px;text-transform:uppercase;color:${COR_LABEL};margin-bottom:10px;">Senha provisória</div>
            <div class="em-senha" style="font-family:'Courier New',Consolas,monospace;font-size:23px;font-weight:bold;color:${COR_TITULO};letter-spacing:2px;word-break:break-all;">${escaparHtml(senha)}</div>
          </td></tr>
        </table>
      </td></tr>
      ${botaoLinha}
      <tr><td class="em-pad" style="padding:30px 40px 0;">
        <p style="margin:0;font-size:13px;line-height:1.65;color:${COR_TEXTO};">Por segurança, você deverá definir uma nova senha no primeiro acesso.</p>
      </td></tr>
      <tr><td class="em-pad" style="padding:12px 40px 38px;">
        <p style="margin:0;font-size:12px;line-height:1.6;color:${COR_TENUE};">Se você não esperava este e-mail, ignore-o ou fale com o administrador.</p>
      </td></tr>
    </table>
    <table role="presentation" class="em-card" width="480" cellpadding="0" cellspacing="0" style="width:100%;max-width:480px;">
      <tr><td align="center" style="padding:18px 0 0;font-size:11px;letter-spacing:1px;color:${COR_TENUE};">JANUS&nbsp;&nbsp;·&nbsp;&nbsp;WELCOME&nbsp;GROUP</td></tr>
    </table>
  </td></tr>
</table>`

  return { assunto, html, text }
}

// ── v4.25.0/v4.25.1 — Notificação de movimentação de Solicitação (tarefas) ──────
// MESMO layout Outlook-safe (tabelas/inline/logo CID/botão em célula/responsivo).
// Um e-mail ÚNICO para TODOS os envolvidos (autor + destinatário/membros da role),
// parametrizado pela movimentação. v4.25.1: SEM "Olá"; NOMES (não e-mails); DATA/HORA;
// badge de status COLORIDO por movimentação (mesma lógica das badges da página
// Movimentações); "Atribuída a {rótulo}" (sem "permissão"); botão com padding na CÉLULA.
// Rejeição inclui a justificativa. Reusa TemplateSenha como shape de retorno. (scaffold
// duplicado de propósito — ver docs/email-layout-guide.md §5.)

// v6.5.3 — 'nota': comentário na seção Notas (0309). Não é mudança de estado: assunto e
// cabeçalho próprios ("Nova nota"), e o corpo traz quem comentou e o texto.
export type MovimentacaoEmail = 'criada' | 'aprovada' | 'concluida' | 'rejeitada' | 'cancelada' | 'nota'
const MOV_PT: Record<MovimentacaoEmail, string> = {
  criada: 'criada', aprovada: 'aprovada', concluida: 'concluída',
  rejeitada: 'rejeitada', cancelada: 'cancelada', nota: 'comentada',
}
// Cor do status (badge + faixa lateral) por movimentação — MESMA paleta das badges da
// página Movimentações: criada=dourado, aprovada=âmbar, concluída=verde,
// rejeitada=vermelho, cancelada=cinza. Hex literal (e-mail não enxerga var() de token).
// 'aprovada' usa o --warning-DEEP (#8A6413), não o --warning puro (#D9A23F): este último
// é vizinho demais do dourado de 'criada' (#BD965C) e as duas faixas ficariam quase
// indistinguíveis na caixa de entrada — que é justamente onde a distinção importa.
// 'nota' = neutro (o --text-primary), como o comentário na tela.
const MOV_COR: Record<MovimentacaoEmail, string> = {
  criada: '#BD965C', aprovada: '#8A6413', concluida: '#5F7A3D',
  rejeitada: '#A35442', cancelada: '#75777B', nota: '#2D2A26',
}

export function templateNotificacaoSolicitacao(input: {
  movimentacao:    MovimentacaoEmail
  titulo:          string
  atribuidoRotulo: string
  autorRotulo:     string
  /** 'DD/MM/AAAA às HH:MM' (fuso SP) — quando a movimentação ocorreu. */
  quando?:         string | null
  justificativa?:  string | null
  /** v6.5.3 — só em 'nota': quem comentou (e-mail) e o texto. */
  nota?:           { autor: string; texto: string } | null
  link?:           string | null
}): TemplateSenha {
  const mov    = MOV_PT[input.movimentacao]
  const cor    = MOV_COR[input.movimentacao]
  const titulo = input.titulo
  const quando = input.quando?.trim() || null
  const link   = input.link?.trim() || null
  const just   = input.movimentacao === 'rejeitada' ? (input.justificativa?.trim() || null) : null
  const nota   = input.movimentacao === 'nota' && input.nota?.texto.trim()
    ? { autor: input.nota.autor, texto: input.nota.texto.trim() } : null
  const rotuloFaixa = input.movimentacao === 'nota' ? 'Nova nota' : `Solicitação ${mov}`

  // Formato do assunto interno (checkpoint v4.40.0): "[Assunto] | Janus".
  const assunto = input.movimentacao === 'nota'
    ? `Nova nota: ${titulo} | ${APP_NOME_INTERNO}`
    : `Solicitação ${mov}: ${titulo} | ${APP_NOME_INTERNO}`

  const text =
    (nota
      ? `${nota.autor} comentou na solicitação "${titulo}"${quando ? ` em ${quando}` : ''}:\n\n${nota.texto}\n\n`
      : `A solicitação "${titulo}" foi ${mov}${quando ? ` em ${quando}` : ''}.\n\n`) +
    `Atribuída a ${input.atribuidoRotulo}, por ${input.autorRotulo}.\n\n` +
    (just ? `Justificativa: ${just}\n\n` : '') +
    (link ? `Acesse suas solicitações: ${link}\n\n` : '') +
    'Você recebe este e-mail por estar envolvido nesta solicitação.\n\n' +
    `— ${APP_NOME_INTERNO}`

  const dataLinha = quando
    ? `<div style="font-size:12px;color:${COR_TENUE};margin-top:7px;">${escaparHtml(quando)}</div>`
    : ''

  // v6.5.3 — o comentário: mesmo cartão da justificativa, com quem comentou no rótulo.
  const notaLinha = nota
    ? `<tr><td class="em-pad" style="padding:16px 40px 0;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${COR_SENHA_BG};border:1px solid ${COR_BORDA};border-radius:12px;">
          <tr><td style="padding:14px 16px;">
            <div style="font-size:11px;letter-spacing:1.2px;text-transform:uppercase;color:${COR_LABEL};margin-bottom:6px;">${escaparHtml(nota.autor)} comentou</div>
            <div style="font-size:14px;line-height:1.6;color:${COR_TEXTO};">${escaparHtml(nota.texto).replace(/\r?\n/g, '<br>')}</div>
          </td></tr>
        </table>
      </td></tr>`
    : ''

  const justLinha = just
    ? `<tr><td class="em-pad" style="padding:16px 40px 0;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${COR_SENHA_BG};border:1px solid ${COR_BORDA};border-radius:12px;">
          <tr><td style="padding:14px 16px;">
            <div style="font-size:11px;letter-spacing:1.2px;text-transform:uppercase;color:${COR_LABEL};margin-bottom:6px;">Justificativa</div>
            <div style="font-size:14px;line-height:1.6;color:${COR_TEXTO};">${escaparHtml(just)}</div>
          </td></tr>
        </table>
      </td></tr>`
    : ''

  // Botão real: padding na CÉLULA (não no <a>) → renderiza sólido mesmo onde o cliente
  // colapsa o inline-block do <a> (corrige o "tarjado apertado").
  const botaoLinha = link
    ? `<tr><td class="em-pad" align="center" style="padding:26px 40px 0;">
        <table role="presentation" cellpadding="0" cellspacing="0" align="center" style="margin:0 auto;">
          <tr><td align="center" bgcolor="${COR_TITULO}" style="border-radius:12px;padding:14px 34px;">
            <a href="${escaparHtml(link)}" style="display:inline-block;font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:bold;color:#ffffff;text-decoration:none;">Acessar a plataforma</a>
          </td></tr>
        </table>
      </td></tr>`
    : ''

  const html =
`<style>
  @media only screen and (max-width:480px) {
    .em-card { width:100% !important; }
    .em-pad  { padding-left:24px !important; padding-right:24px !important; }
  }
</style>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:0;padding:0;background:${COR_FUNDO};font-family:Arial,Helvetica,sans-serif;">
  <tr><td align="center" style="padding:40px 12px;">
    <table role="presentation" class="em-card" width="480" cellpadding="0" cellspacing="0" style="width:100%;max-width:480px;background:#ffffff;border:1px solid ${COR_BORDA};border-radius:14px;">
      <tr><td class="em-pad" align="center" style="padding:38px 40px 0;">
        ${lockupDuploHtml()}
      </td></tr>
      <tr><td class="em-pad" style="padding:26px 40px 0;">
        <div style="border-top:1px solid ${COR_LINHA};font-size:0;line-height:0;">&nbsp;</div>
      </td></tr>
      <tr><td class="em-pad" style="padding:26px 40px 0;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${COR_SENHA_BG};border:1px solid ${COR_BORDA};border-left:3px solid ${cor};border-radius:12px;">
          <tr><td style="padding:16px 18px;">
            <div style="font-size:11px;letter-spacing:1.2px;text-transform:uppercase;color:${cor};font-weight:bold;margin-bottom:7px;">${rotuloFaixa}</div>
            <div style="font-size:18px;font-weight:bold;line-height:1.4;color:${COR_TITULO};">${escaparHtml(titulo)}</div>
            ${dataLinha}
          </td></tr>
        </table>
      </td></tr>
      <tr><td class="em-pad" style="padding:18px 40px 0;">
        <p style="margin:0;font-size:14px;line-height:1.65;color:${COR_TEXTO};">Atribuída a <strong style="color:${COR_TITULO};">${escaparHtml(input.atribuidoRotulo)}</strong>, por <strong style="color:${COR_TITULO};">${escaparHtml(input.autorRotulo)}</strong>.</p>
      </td></tr>
      ${notaLinha}
      ${justLinha}
      ${botaoLinha}
      <tr><td class="em-pad" style="padding:26px 40px 38px;">
        <p style="margin:0;font-size:12px;line-height:1.6;color:${COR_TENUE};">Você recebe este e-mail por estar envolvido nesta solicitação.</p>
      </td></tr>
    </table>
    <table role="presentation" class="em-card" width="480" cellpadding="0" cellspacing="0" style="width:100%;max-width:480px;">
      <tr><td align="center" style="padding:18px 0 0;font-size:11px;letter-spacing:1px;color:${COR_TENUE};">JANUS&nbsp;&nbsp;·&nbsp;&nbsp;WELCOME&nbsp;GROUP</td></tr>
    </table>
  </td></tr>
</table>`

  return { assunto, html, text }
}

// ── v4.35.0 (Fase 4a) — E-mail de FATURA (boleto + nota anexados) ────────────────
// MESMO layout Outlook-safe (tabelas/inline/logo CID/botão em célula/responsivo). Corpo
// do legado (envio_faturas.py) com CORPO CONDICIONAL: menciona a nota fiscal SÓ quando ela
// vai anexada (boleto-only não fala em nota). Em MODO TESTE, faixa âmbar no topo com o
// destinatário REAL + prefixo no assunto (o e-mail vai para a caixa de teste, ver fatura.ts).
// Assunto: 'Fatura Welcome Trips – {cliente} – Nº {ref}'. Reusa TemplateSenha como shape.

// Tokens de teste (âmbar --gestao; e-mail usa hex inline — src/lib/email é isento do lint de cor).
const COR_TESTE_BG    = '#FAEEDA'
const COR_TESTE_BORDA = '#BA7517'
const COR_TESTE_FG    = '#633806'

export function templateFaturaEmail(input: {
  cliente:           string
  ref:               string
  /** true → o corpo menciona a nota fiscal (ela vai anexada). */
  temNota:           boolean
  /** true → modo teste: prefixo no assunto + faixa no corpo com o destinatário real. */
  teste:             boolean
  /** Destinatário(s) real(is) — exibido só em modo teste ("iria para..."). */
  destinatarioReal?: string | null
}): TemplateSenha {
  const cliente = input.cliente?.trim() || 'cliente'
  const ref     = input.ref?.trim() || ''
  const real    = input.destinatarioReal?.trim() || '(sem destinatário)'

  const assuntoBase = `Fatura Welcome Trips – ${cliente}${ref ? ` – Nº ${ref}` : ''}`
  const assunto = input.teste ? `[TESTE — destinatário real: ${real}] ${assuntoBase}` : assuntoBase

  // Corpo CONDICIONAL: a nota só é mencionada quando vai anexada. O boleto vai como ANEXO
  // (sem botão/link no corpo — v4.36.0/M0); "Caso tenham dúvidas" fecha o mesmo bloco de corpo.
  const fraseAnexo = input.temNota
    ? 'Segue em anexo a fatura referente aos serviços prestados, juntamente com boleto e nota fiscal.'
    : 'Segue em anexo a fatura referente aos serviços prestados, juntamente com boleto.'

  const text =
    (input.teste ? `[MODO TESTE — este e-mail iria para: ${real}]\n\n` : '') +
    'Prezados,\n\n' +
    `${fraseAnexo}\n\n` +
    'Caso tenham dúvidas, estamos à disposição.\n\n' +
    `— ${APP_NOME}`

  const faixaTeste = input.teste
    ? `<tr><td class="em-pad" style="padding:22px 40px 0;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${COR_TESTE_BG};border:1px solid ${COR_TESTE_BORDA};border-radius:10px;">
          <tr><td style="padding:12px 16px;">
            <div style="font-size:11px;letter-spacing:1.2px;text-transform:uppercase;color:${COR_TESTE_FG};font-weight:bold;margin-bottom:4px;">Modo teste</div>
            <div style="font-size:13px;line-height:1.55;color:${COR_TESTE_FG};">Este e-mail iria para: <strong>${escaparHtml(real)}</strong></div>
          </td></tr>
        </table>
      </td></tr>`
    : ''

  const html =
`<style>
  @media only screen and (max-width:480px) {
    .em-card { width:100% !important; }
    .em-pad  { padding-left:24px !important; padding-right:24px !important; }
  }
</style>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:0;padding:0;background:${COR_FUNDO};font-family:Arial,Helvetica,sans-serif;">
  <tr><td align="center" style="padding:40px 12px;">
    <table role="presentation" class="em-card" width="480" cellpadding="0" cellspacing="0" style="width:100%;max-width:480px;background:#ffffff;border:1px solid ${COR_BORDA};border-radius:14px;">
      <tr><td class="em-pad" align="center" style="padding:38px 40px 0;">
        <img src="cid:${LOGO_CID}" alt="WT Finance — Welcome Group" width="184" style="display:block;width:184px;max-width:184px;height:auto;border:0;margin:0 auto;" />
      </td></tr>
      <tr><td class="em-pad" style="padding:26px 40px 0;">
        <div style="border-top:1px solid ${COR_LINHA};font-size:0;line-height:0;">&nbsp;</div>
      </td></tr>
      ${faixaTeste}
      <tr><td class="em-pad" style="padding:24px 40px 38px;">
        <p style="margin:0 0 12px;font-size:16px;color:${COR_TITULO};">Prezados,</p>
        <p style="margin:0 0 14px;font-size:14px;line-height:1.65;color:${COR_TEXTO};">${escaparHtml(fraseAnexo)}</p>
        <p style="margin:0;font-size:14px;line-height:1.65;color:${COR_TEXTO};">Caso tenham dúvidas, estamos à disposição.</p>
      </td></tr>
    </table>
    <table role="presentation" class="em-card" width="480" cellpadding="0" cellspacing="0" style="width:100%;max-width:480px;">
      <tr><td align="center" style="padding:18px 0 0;font-size:11px;letter-spacing:1px;color:${COR_TENUE};">WT&nbsp;FINANCE&nbsp;&nbsp;·&nbsp;&nbsp;WELCOME&nbsp;GROUP</td></tr>
    </table>
  </td></tr>
</table>`

  return { assunto, html, text }
}

// ── v5.0.1 — Notificação de NOVA SOLICITAÇÃO DE ACESSO (auto-cadastro na tela de login) ──
// Para quem administra Usuários & Acessos. E-mail INTERNO → lockup duplo [JANUS] | [WELCOME
// GROUP] (mesmo shell Outlook-safe dos demais internos: tabelas/inline/logo CID/botão em
// célula/responsivo). Fan-out best-effort no index.ts. Reusa TemplateSenha como shape.
export function templateNotificacaoAcessoSolicitado(input: {
  emailSolicitante: string
  nomeSolicitante?: string | null
  /** Momento do pedido, JÁ formatado (ex.: "13 de julho de 2026, 11:35"). */
  quando?:          string | null
  /** URL da tela Usuários & Acessos p/ o botão. Ausente → sem botão. */
  link?:            string | null
}): TemplateSenha {
  const email  = input.emailSolicitante.trim()
  const nome   = input.nomeSolicitante?.trim() || null
  const quando = input.quando?.trim() || null
  const link   = input.link?.trim() || null

  const assunto = `Nova solicitação de acesso | ${APP_NOME_INTERNO}`

  const text =
    'Nova solicitação de acesso\n\n' +
    'Um novo pedido de acesso à plataforma foi registrado na tela de login. ' +
    'Revise e aprove ou recuse em Usuários & Acessos.\n\n' +
    `E-mail: ${email}\n` +
    (nome ? `Nome informado: ${nome}\n` : '') +
    (quando ? `Solicitado em: ${quando}\n` : '') +
    (link ? `\nAcesse a plataforma: ${link}\n` : '') +
    '\nNada é criado até a aprovação — o solicitante só recebe acesso (e a senha provisória) depois que você aprovar.\n\n' +
    'Você recebe este aviso porque administra Usuários & Acessos.\n\n' +
    `— ${APP_NOME_INTERNO}`

  // Caixa de dados: rótulo à esquerda, valor à direita, com divisórias entre as linhas.
  const linhaInfo = (rotulo: string, valor: string, bold = false) =>
    `<tr>
      <td style="padding:9px 0;font-size:13px;color:${COR_LABEL};white-space:nowrap;">${escaparHtml(rotulo)}</td>
      <td align="right" style="padding:9px 0;font-size:14px;color:${COR_TITULO};${bold ? 'font-weight:bold;' : ''}">${escaparHtml(valor)}</td>
    </tr>`
  const divisoria = `<tr><td colspan="2" style="border-top:1px solid ${COR_BORDA};font-size:0;line-height:0;">&nbsp;</td></tr>`
  const linhas = [linhaInfo('E-mail', email, true)]
  if (nome)   linhas.push(divisoria, linhaInfo('Nome informado', nome))
  if (quando) linhas.push(divisoria, linhaInfo('Solicitado em', quando))

  // Botão em CÉLULA (padding na <td>, não no <a> — Outlook). Texto "Acessar a plataforma".
  const botaoLinha = link
    ? `<tr><td class="em-pad" align="center" style="padding:28px 40px 0;">
        <table role="presentation" cellpadding="0" cellspacing="0" align="center" style="margin:0 auto;">
          <tr><td align="center" bgcolor="${COR_TITULO}" style="border-radius:12px;padding:14px 34px;">
            <a href="${escaparHtml(link)}" style="display:inline-block;font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:bold;color:#ffffff;text-decoration:none;">Acessar a plataforma</a>
          </td></tr>
        </table>
      </td></tr>`
    : ''

  const html =
`<style>
  @media only screen and (max-width:480px) {
    .em-card { width:100% !important; }
    .em-pad  { padding-left:24px !important; padding-right:24px !important; }
  }
</style>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:0;padding:0;background:${COR_FUNDO};font-family:Arial,Helvetica,sans-serif;">
  <tr><td align="center" style="padding:40px 12px;">
    <table role="presentation" class="em-card" width="480" cellpadding="0" cellspacing="0" style="width:100%;max-width:480px;background:#ffffff;border:1px solid ${COR_BORDA};border-radius:14px;">
      <tr><td class="em-pad" align="center" style="padding:38px 40px 0;">
        ${lockupDuploHtml()}
      </td></tr>
      <tr><td class="em-pad" style="padding:26px 40px 0;">
        <div style="border-top:1px solid ${COR_LINHA};font-size:0;line-height:0;">&nbsp;</div>
      </td></tr>
      <tr><td class="em-pad" style="padding:24px 40px 0;">
        <p style="margin:0 0 10px;font-size:16px;color:${COR_TITULO};">Nova solicitação de acesso</p>
        <p style="margin:0;font-size:14px;line-height:1.65;color:${COR_TEXTO};">Um novo pedido de acesso à plataforma foi registrado na tela de login. Revise os dados e aprove ou recuse em <b>Usuários &amp; Acessos</b>.</p>
      </td></tr>
      <tr><td class="em-pad" style="padding:22px 40px 0;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${COR_SENHA_BG};border:1px solid ${COR_BORDA};border-radius:10px;">
          <tr><td style="padding:6px 20px;">
            <table role="presentation" width="100%" cellpadding="0" cellspacing="0">
              ${linhas.join('')}
            </table>
          </td></tr>
        </table>
      </td></tr>
      ${botaoLinha}
      <tr><td class="em-pad" style="padding:30px 40px 0;">
        <p style="margin:0;font-size:13px;line-height:1.65;color:${COR_TEXTO};">Nada é criado até a aprovação — o solicitante só recebe acesso (e a senha provisória) depois que você aprovar.</p>
      </td></tr>
      <tr><td class="em-pad" style="padding:12px 40px 38px;">
        <p style="margin:0;font-size:12px;line-height:1.6;color:${COR_TENUE};">Você recebe este aviso porque administra Usuários &amp; Acessos.</p>
      </td></tr>
    </table>
    <table role="presentation" class="em-card" width="480" cellpadding="0" cellspacing="0" style="width:100%;max-width:480px;">
      <tr><td align="center" style="padding:18px 0 0;font-size:11px;letter-spacing:1px;color:${COR_TENUE};">JANUS&nbsp;&nbsp;·&nbsp;&nbsp;WELCOME&nbsp;GROUP</td></tr>
    </table>
  </td></tr>
</table>`

  return { assunto, html, text }
}

// ── v6.0.0/M6 — Alarme de ingestão (interno, para quem administra a ingestão) ────────────
// MESMO layout Outlook-safe (tabelas/inline/logo CID/lockup duplo/responsivo). A DECISÃO de
// alarmar é de OUTRO módulo (ingestao.alarme + carga.ts/vigia) — este template só FORMATA o
// que já foi decidido, com os números que o operador precisa para agir sem abrir a tela
// (anexo v6.0.0/M6 §4/§5): o que aconteceu, em qual base/processo, quando, e a grandeza que
// o explica. Em MODO TESTE, assunto e corpo dizem isso EXPLICITAMENTE — um alarme de teste
// não pode ser confundido com um real (mesmo espírito do prefixo de `templateFaturaEmail`).

const COR_ALARME = '#A35442'   // vermelho — mesma semântica de "rejeitada" em MOV_COR acima

function numPt(n: number): string {
  return n.toLocaleString('pt-BR')
}
/** Delta com sinal explícito ("+6" / "-3" / "0") — nunca ambíguo sobre a direção da mudança. */
function comSinal(n: number): string {
  return n > 0 ? `+${numPt(n)}` : numPt(n)
}
/** Delta monetário com sinal, a partir de CENTAVOS (a grandeza que o diff da M4 compara). */
function deltaBRL(centavosAntes: number, centavosDepois: number): string {
  const delta = centavosDepois - centavosAntes
  const sinal = delta > 0 ? '+' : delta < 0 ? '-' : ''
  return `${sinal}${fmtBRL2(Math.abs(delta) / 100)}`
}

export type TipoAlarmeIngestao =
  | 'checksum_falho'
  | 'ano_fechado_alterado'
  | 'par_novo_bandeja'
  | 'processo_sem_resultado'
  | 'carga_esperada_nao_chegou'
  | 'operacoes_puladas'
  | 'operacoes_removidas'
  | 'vendas_api_divergencia'
  | 'contas_api_divergencia'
  | 'sombra_api'

/** Carga rejeitada por checksum (ou outra rejeição de conteúdo) — chave do incidente = `cargaId`. */
export interface AlarmeChecksumFalho {
  tipo:    'checksum_falho'
  base:    BaseIngestao
  cargaId: string
  /** Mensagem ORIGINAL da rejeição (ex.: `CargaRejeitada.message`) — nunca reescrita em prosa genérica. */
  motivo:  string
  /** Código da rejeição (`ErroCarga.codigo`: `CHECKSUM_FALHOU`, `FORMATO_INVALIDO`,
   *  `ESTRUTURA_INESPERADA`, `ARQUIVO_AUSENTE`…). O tipo do alarme cobre TODA rejeição de
   *  conteúdo, mas o texto só afirma "checksum" quando o código diz isso — o e-mail não pode
   *  mandar o operador procurar a causa no lugar errado. Ausente = causa não informada. */
  codigo?: string
}

/** A rejeição foi mesmo de checksum? — decide só a PROSA do alarme `checksum_falho`. */
function rejeicaoPorChecksum(a: AlarmeChecksumFalho): boolean {
  return a.codigo === 'CHECKSUM_FALHOU'
}

/** Carga aplicada mexeu num ano anterior ao corrente — QUALQUER valor dispara (decisão 1 do
 *  anexo). Grandeza: contagem E soma (a mesma dos dois lados do diff — lição da M4). */
export interface AlarmeAnoFechadoAlterado {
  tipo:           'ano_fechado_alterado'
  base:           BaseIngestao
  ano:            number
  linhasAntes:    number
  linhasDepois:   number
  /** Centavos (evita ponto-flutuante) — mesma unidade das colunas de valor no banco. */
  centavosAntes:  number
  centavosDepois: number
  cargaId?:       string | null
}

/** Carga do Demonstrativo trouxe pares novos para a bandeja de revisão. */
export interface AlarmeParNovoBandeja {
  tipo:       'par_novo_bandeja'
  cargaId:    string
  paresNovos: number
}

/** Processo agendado (cron) sem execução `ok`/`pulado` dentro da tolerância — o vigia decide;
 *  este template só formata. */
export interface AlarmeProcessoSemResultado {
  tipo:     'processo_sem_resultado'
  processo: string
  /** 'DD/MM/AAAA às HH:MM' (fuso SP), já formatado pelo chamador — `null` = nunca registrou execução OK. */
  ultimaExecucaoOkEm?: string | null
  minutosSemResultado: number
}

/** Base com expectativa ativa sem carga aplicada dentro da janela. */
export interface AlarmeCargaEsperadaNaoChegou {
  tipo: 'carga_esperada_nao_chegou'
  base: BaseIngestao
  /** 'DD/MM/AAAA às HH:MM' (fuso SP), já formatado pelo chamador — `null` = nunca houve carga aplicada. */
  ultimaCargaEm?: string | null
  horasSemCarga:  number
}

/** Carga APLICADA de Lançamentos por Operação em que a RPA declarou (`puladas`, errata 4(b) do
 *  contrato) operações que NÃO extraiu — nome ambíguo ou ausente no dropdown. Um incidente por
 *  carga. Só nome e motivo viajam: os `ids` ficam no `diff.puladas` da linha de carga. */
export interface AlarmeOperacoesPuladas {
  tipo:    'operacoes_puladas'
  cargaId: string
  puladas: { operacao: string; motivo: string }[]
}

/** Carga APLICADA de Lançamentos por Operação cujo arquivo NÃO traz operações que a base viva tinha
 *  (errata 4(c)) — dispara mesmo que as operações constem em `puladas`: a pulada é a causa, a
 *  remoção é o efeito que a diretoria vê. Um incidente por carga. */
export interface AlarmeOperacoesRemovidas {
  tipo:      'operacoes_removidas'
  cargaId:   string
  operacoes: string[]
}

/** Conferência diária (v6.6.0): a base de Vendas lida da API do Monde diverge do upload em vendas que NÃO
 *  foram editadas depois da exportação ("reais"). Alarme de ESTADO — fica aberto até a divergência acabar.
 *  A amostra já vem aparada (número da venda e valores, nada de pessoa) e truncada. */
export interface AlarmeVendasApiDivergencia {
  tipo:         'vendas_api_divergencia'
  reais:        number
  /** Divergentes por edição posterior ao upload — registradas, não alarmadas. */
  emTransito:   number
  vendasUpload: number
  vendasApi:    number
  /** 'AAAA-MM-DD' (primeiro/último dia conferido) — `null` se o banco não informou. */
  janelaDe:     string | null
  janelaAte:    string | null
  amostra:      string[]
}

/** Conferência do espelho de contas do Monde (v6.6.2): a base lida pela API diverge do upload da base `base`
 *  em títulos que NÃO foram alterados depois da exportação ("reais"). Alarme de ESTADO, um incidente por base
 *  (chave = a base). A amostra já vem aparada (número · data · valores, nada de nome/descrição) e curta. */
export interface AlarmeContasApiDivergencia {
  tipo:         'contas_api_divergencia'
  base:         BaseIngestao
  reais:        number
  /** Divergentes por alteração posterior ao upload — registradas, não alarmadas. */
  emTransito:   number
  /** Dos `reais`, quantos o banco promoveu a real (3ª execução) SEM prova local desta execução — a falta de prova
   *  pode ter sido orçamento/erro da API, não divergência confirmada. */
  semProva:     number
  titulosUpload: number
  titulosApi:    number
  amostra:      string[]
}

/** Bases conferidas na SOMBRA das bases financeiras (v6.6.3) — não são `BaseIngestao`: a sombra não é uma base de upload. */
export const ROTULO_BASE_SOMBRA = {
  fluxo:            'Fluxo de caixa (Movimentação)',
  centro:           'Centro de custo',
  'contas-receber': 'Contas a receber',
  operacao:         'Operação',
  demonstrativo:    'Demonstrativo (competência)',
  // v6.6.5: Pessoas (Cadastro do Monde) — conferência dos campos fiscais dos nomes faturados (D5), não de valores.
  pessoas:          'Pessoas (Cadastro do Monde)',
} as const
export type BaseSombra = keyof typeof ROTULO_BASE_SOMBRA

/** Tipos de regeneração da sombra: a principal (Movimentação, Em aberto, Contas a receber, rateio de centro de
 *  custo e fato de fluxo) e a da Operação — cada uma tem o seu job no banco. */
export const ROTULO_REGENERACAO_SOMBRA = {
  principal: 'Sombra principal (Movimentação, Em aberto, Contas a receber, Centro de custo)',
  operacao:  'Sombra da Operação',
} as const
export type TipoRegeneracaoSombra = keyof typeof ROTULO_REGENERACAO_SOMBRA

/** Alvos do alarme `parada` (v6.6.4): os dois tipos acima + a sombra do Demonstrativo, que tem regeneração, ciclo e
 *  conferência próprios (`src/lib/monde/demonstrativo/conferencia.ts`) e por isso NÃO entra em `TipoRegeneracaoSombra`. */
export const ROTULO_REGENERACAO_ALARME = {
  ...ROTULO_REGENERACAO_SOMBRA,
  demonstrativo: 'Sombra do Demonstrativo (competência)',
  // v6.6.5: o "regenerar" de Pessoas é a releitura completa diária da lista (D3), em pedaços pelos ticks.
  pessoas: 'Espelho de Pessoas (releitura diária)',
} as const
export type AlvoRegeneracaoAlarme = keyof typeof ROTULO_REGENERACAO_ALARME

/** Conferência diária da SOMBRA das bases financeiras (v6.6.3) — a leitura pela API do Monde que roda em paralelo ao
 *  upload; a tela só a usa (cópia promovida) com a base em `api` na chave de fonte. Alarme de ESTADO, um incidente por (motivo, alvo): `divergencia` por base
 *  conferida; `parada` e `encolheu` por tipo de regeneração. A amostra já vem aparada (número · mês · valores — nada de
 *  nome/descrição) e curta. */
export type AlarmeSombraApi =
  | {
      tipo:  'sombra_api'
      motivo: 'divergencia'
      alvo:  BaseSombra
      reais: number
      /** Divergentes por alteração posterior ao upload — registradas, não alarmadas. */
      emTransito: number
      /** Dos `reais`, quantos o banco promoveu a real (3ª execução) sem prova local desta execução. */
      semProva: number
      amostra: string[]
    }
  | {
      tipo:  'sombra_api'
      motivo: 'parada'
      alvo:  AlvoRegeneracaoAlarme
      /** Horas desde a última regeneração concluída — `null` = nunca houve. */
      horasSemRegenerar: number | null
      /** 'DD/MM/AAAA às HH:MM' (fuso SP) da última regeneração concluída — `null` = nunca houve. */
      ultimaRegeneracaoEm: string | null
    }
  | {
      tipo:  'sombra_api'
      motivo: 'encolheu'
      alvo:  TipoRegeneracaoSombra
      /** Uma linha por tabela que encolheu: 'rótulo: antes → depois'. */
      detalhes: string[]
    }
  | {
      tipo:  'sombra_api'
      motivo: 'promocao_encolheu'
      /** Base da chave de fonte (a que está em `api`) cuja última promoção encolheu. */
      alvo:  BaseIngestao
      /** Linhas da cópia que segue valendo para a tela; `null` = não informado. */
      linhasAntes: number | null
      /** Linhas da sombra recusada; `null` = não informado. */
      linhasDepois: number | null
    }

const linhasPromocao = (n: number | null): string => (n === null ? '—' : numPt(n))

/** Um alarme de ingestão JÁ DECIDIDO — `enviarAlarmeIngestao`/este template não decidem se
 *  há alarme, só formatam e enviam o que outro módulo decidiu (anexo v6.0.0/M6 §5). */
export type AlarmeIngestao =
  | AlarmeChecksumFalho
  | AlarmeAnoFechadoAlterado
  | AlarmeParNovoBandeja
  | AlarmeProcessoSemResultado
  | AlarmeCargaEsperadaNaoChegou
  | AlarmeOperacoesPuladas
  | AlarmeOperacoesRemovidas
  | AlarmeVendasApiDivergencia
  | AlarmeContasApiDivergencia
  | AlarmeSombraApi

/** 'AAAA-MM-DD' → 'DD/MM/AAAA' sem passar por `Date` (nenhum deslocamento de fuso possível). */
function dataIsoParaBR(iso: string): string {
  const [a, m, d] = iso.split('-')
  return `${d}/${m}/${a}`
}

/** Par rótulo/valor da caixa de detalhe — MÓDULO-level (não local a uma função) para ser
 *  reusado pelo template de alarme sem duplicar o helper de `templateNotificacaoAcessoSolicitado`. */
function linhaDetalheAlarme(rotulo: string, valor: string): string {
  return `<tr>
      <td style="padding:9px 0;font-size:13px;color:${COR_LABEL};white-space:nowrap;">${escaparHtml(rotulo)}</td>
      <td align="right" style="padding:9px 0;font-size:14px;font-weight:bold;color:${COR_TITULO};">${escaparHtml(valor)}</td>
    </tr>`
}
const DIVISORIA_DETALHE_ALARME = `<tr><td colspan="2" style="border-top:1px solid ${COR_BORDA};font-size:0;line-height:0;">&nbsp;</td></tr>`

interface CorpoAlarme {
  /** Headline da caixa colorida — o que aconteceu, em uma linha. */
  titulo: string
  /** Pares rótulo/valor da caixa de detalhe — a base/processo, o `carga_id`, os números. */
  linhas: [string, string][]
  /** Parágrafo livre opcional (o `motivo` do checksum) — escapado na montagem do html. */
  extra?: string
  /** Lista opcional (um item por linha, já truncada por `listaTruncadaAlarme`) sob um rótulo —
   *  usada pelos alarmes de operações, que nomeiam o que foi pulado/removido. Escapada na montagem. */
  lista?: { rotulo: string; itens: string[] }
}

/** Teto de itens nomeados no e-mail — a lista completa fica no `diff` da linha de carga; o
 *  e-mail só precisa dizer "quais" o bastante para o operador agir (mesma régua de `ausentes`/
 *  `repetidas`, que também truncam em 20). */
const LIMITE_LISTA_ALARME = 20
function listaTruncadaAlarme(itens: readonly string[]): string[] {
  if (itens.length <= LIMITE_LISTA_ALARME) return [...itens]
  return [...itens.slice(0, LIMITE_LISTA_ALARME), `… e mais ${numPt(itens.length - LIMITE_LISTA_ALARME)}`]
}

/** Duração legível em pt-BR a partir de minutos — "50.400 minutos" não se lê numa caixa de
 *  entrada. ≥ 2 dias → dias; ≥ 2 horas → horas; senão minutos. */
function duracaoPt(minutos: number): string {
  if (minutos >= 2 * 24 * 60) return `${numPt(Math.round(minutos / (24 * 60)))} dias`
  if (minutos >= 120) return `${numPt(Math.round(minutos / 60))} horas`
  return `${numPt(minutos)} minuto(s)`
}

function montarCorpoAlarme(a: AlarmeIngestao): CorpoAlarme {
  switch (a.tipo) {
    case 'checksum_falho':
      return {
        titulo: rejeicaoPorChecksum(a)
          ? `Carga rejeitada — checksum não fechou (${ROTULO_BASE[a.base]})`
          : `Carga rejeitada (${ROTULO_BASE[a.base]})`,
        linhas: [
          ['Base', ROTULO_BASE[a.base]], ['Carga', a.cargaId],
          ...(a.codigo ? [['Código', a.codigo] as [string, string]] : []),
        ],
        extra:  a.motivo,
      }
    case 'ano_fechado_alterado':
      return {
        titulo: `Ano fechado alterado — ${ROTULO_BASE[a.base]}, ${a.ano}`,
        linhas: [
          ['Base', ROTULO_BASE[a.base]],
          ['Ano', String(a.ano)],
          ['Linhas', `${numPt(a.linhasAntes)} → ${numPt(a.linhasDepois)} (${comSinal(a.linhasDepois - a.linhasAntes)})`],
          ['Valor', `${fmtBRL2(a.centavosAntes / 100)} → ${fmtBRL2(a.centavosDepois / 100)} (${deltaBRL(a.centavosAntes, a.centavosDepois)})`],
          ...(a.cargaId ? [['Carga', a.cargaId] as [string, string]] : []),
        ],
      }
    case 'par_novo_bandeja':
      return {
        titulo: `${numPt(a.paresNovos)} par(es) novo(s) na bandeja — ${ROTULO_BASE['demonstrativo-competencia']}`,
        linhas: [['Pares novos', numPt(a.paresNovos)], ['Carga', a.cargaId]],
      }
    case 'processo_sem_resultado':
      return {
        titulo: `Processo sem resultado — ${a.processo}`,
        linhas: [
          ['Processo', a.processo],
          // Sem nenhuma execução OK registrada, o número é só o PISO (a tolerância inteira) — não
          // um fato medido; o rótulo diz isso em vez de afirmar uma duração exata.
          a.ultimaExecucaoOkEm
            ? ['Sem resultado há', duracaoPt(a.minutosSemResultado)]
            : ['Sem resultado há pelo menos', duracaoPt(a.minutosSemResultado)],
          ['Última execução OK', a.ultimaExecucaoOkEm ?? 'nunca registrada'],
        ],
      }
    case 'carga_esperada_nao_chegou':
      return {
        titulo: `Carga esperada não chegou — ${ROTULO_BASE[a.base]}`,
        linhas: [
          ['Base', ROTULO_BASE[a.base]],
          a.ultimaCargaEm
            ? ['Sem carga há', duracaoPt(a.horasSemCarga * 60)]
            : ['Sem carga há pelo menos', duracaoPt(a.horasSemCarga * 60)],
          ['Última carga aplicada', a.ultimaCargaEm ?? 'nunca houve'],
        ],
      }
    case 'operacoes_puladas':
      return {
        titulo: `${numPt(a.puladas.length)} operação(ões) pulada(s) pela RPA — ${ROTULO_BASE['lancamentos-operacao']}`,
        linhas: [
          ['Base', ROTULO_BASE['lancamentos-operacao']],
          ['Operações puladas', numPt(a.puladas.length)],
          ['Carga', a.cargaId],
        ],
        lista: {
          rotulo: 'Operações puladas (operação — motivo)',
          itens: listaTruncadaAlarme(a.puladas.map((p) => `${p.operacao} — ${p.motivo}`)),
        },
      }
    case 'operacoes_removidas':
      return {
        titulo: `${numPt(a.operacoes.length)} operação(ões) removida(s) da base — ${ROTULO_BASE['lancamentos-operacao']}`,
        linhas: [
          ['Base', ROTULO_BASE['lancamentos-operacao']],
          ['Operações removidas', numPt(a.operacoes.length)],
          ['Carga', a.cargaId],
        ],
        lista: { rotulo: 'Operações removidas', itens: listaTruncadaAlarme(a.operacoes) },
      }
    case 'vendas_api_divergencia':
      return {
        titulo: `${numPt(a.reais)} venda(s) da API divergem do upload — Vendas`,
        linhas: [
          ['Vendas divergentes', numPt(a.reais)],
          ['Em trânsito (editadas após o upload)', numPt(a.emTransito)],
          ['Vendas no upload', numPt(a.vendasUpload)],
          ['Vendas na API', numPt(a.vendasApi)],
          ...(a.janelaDe && a.janelaAte
            ? [['Período conferido', `${dataIsoParaBR(a.janelaDe)} a ${dataIsoParaBR(a.janelaAte)}`] as [string, string]]
            : []),
        ],
        lista: { rotulo: 'Amostra (venda — diferença)', itens: listaTruncadaAlarme(a.amostra) },
      }
    case 'contas_api_divergencia':
      return {
        titulo: `${numPt(a.reais)} título(s) da API divergem do upload — ${ROTULO_BASE[a.base]}`,
        linhas: [
          ['Base', ROTULO_BASE[a.base]],
          ['Títulos divergentes', numPt(a.reais)],
          ['Em trânsito (alterados após o upload)', numPt(a.emTransito)],
          ['Títulos no upload', numPt(a.titulosUpload)],
          ['Títulos na API', numPt(a.titulosApi)],
          ...(a.semProva > 0
            ? [['Sem prova de alteração após 3 conferências seguidas', numPt(a.semProva)] as [string, string]]
            : []),
        ],
        lista: { rotulo: 'Amostra (número · data · upload × API)', itens: listaTruncadaAlarme(a.amostra) },
      }
    case 'sombra_api':
      switch (a.motivo) {
        case 'divergencia':
          if (a.alvo === 'pessoas') {
            return {
              titulo: `${numPt(a.reais)} cadastro(s) do Monde divergem do upload — ${ROTULO_BASE_SOMBRA[a.alvo]}`,
              linhas: [
                ['Base', ROTULO_BASE_SOMBRA[a.alvo]],
                ['Cadastros divergentes (nomes faturados e clientes do Cadastro)', numPt(a.reais)],
                ['Em trânsito (alterados após o upload)', numPt(a.emTransito)],
                ['Efeito', 'nenhum enquanto Pessoas estiver em upload; se estiver em API Monde, boleto e NF desses clientes saem com o cadastro da API, que diverge do upload nesses campos'],
              ],
              lista: { rotulo: 'Amostra (código no Monde · campos que divergem · classe)', itens: listaTruncadaAlarme(a.amostra) },
            }
          }
          return {
            titulo: `${numPt(a.reais)} item(ns) da SOMBRA divergem do upload — ${ROTULO_BASE_SOMBRA[a.alvo]}`,
            linhas: [
              ['Base', ROTULO_BASE_SOMBRA[a.alvo]],
              ['Itens divergentes', numPt(a.reais)],
              ['Em trânsito (alterados após o upload)', numPt(a.emTransito)],
              ...(a.semProva > 0
                ? [['Sem prova de alteração após 3 conferências seguidas', numPt(a.semProva)] as [string, string]]
                : []),
              ['Efeito nas telas', 'nenhum enquanto a base estiver em upload; se estiver em API Monde, a tela mostra o valor da sombra, que diverge do upload nesses itens'],
            ],
            lista: { rotulo: 'Amostra (número · mês · upload × sombra)', itens: listaTruncadaAlarme(a.amostra) },
          }
        case 'parada':
          if (a.alvo === 'pessoas') {
            return {
              titulo: `Releitura de Pessoas parada — ${ROTULO_REGENERACAO_ALARME[a.alvo]}`,
              linhas: [
                ['Espelho', ROTULO_REGENERACAO_ALARME[a.alvo]],
                a.horasSemRegenerar !== null
                  ? ['Sem releitura completa há', duracaoPt(a.horasSemRegenerar * 60)]
                  : ['Sem releitura completa há', 'nunca completou'],
                ['Última releitura completa', a.ultimaRegeneracaoEm ?? 'nunca registrada'],
                ['Efeito', 'nenhum enquanto Pessoas estiver em upload; se estiver em API Monde, boleto e NF usam cadastro possivelmente desatualizado (as mudanças avisadas pelo webhook continuam chegando)'],
              ],
            }
          }
          return {
            titulo: `Regeneração da sombra parada — ${ROTULO_REGENERACAO_ALARME[a.alvo]}`,
            linhas: [
              ['Sombra', ROTULO_REGENERACAO_ALARME[a.alvo]],
              a.horasSemRegenerar !== null
                ? ['Sem regenerar há', duracaoPt(a.horasSemRegenerar * 60)]
                : ['Sem regenerar há', 'nunca regenerou'],
              ['Última regeneração', a.ultimaRegeneracaoEm ?? 'nunca registrada'],
              ['Efeito nas telas', 'nenhum enquanto a base estiver em upload; se estiver em API Monde, a tela mostra dado desatualizado (a última regeneração promovida)'],
            ],
          }
        case 'encolheu':
          return {
            titulo: `Sombra encolheu — ${ROTULO_REGENERACAO_SOMBRA[a.alvo]}`,
            linhas: [
              ['Sombra', ROTULO_REGENERACAO_SOMBRA[a.alvo]],
              ['Tabelas que encolheram', numPt(a.detalhes.length)],
              ['Conferência', 'suspensa até a próxima regeneração'],
              ['Efeito nas telas', 'nenhum enquanto a base estiver em upload; se estiver em API Monde, a tela fica na cópia promovida anterior até a sombra voltar ao normal'],
            ],
            lista: { rotulo: 'Tabelas (antes → depois)', itens: listaTruncadaAlarme(a.detalhes) },
          }
        case 'promocao_encolheu':
          return {
            titulo: `Promoção da base não aconteceu (sombra encolheu) — ${ROTULO_BASE[a.alvo]}`,
            linhas: [
              ['Base', ROTULO_BASE[a.alvo]],
              ['Linhas (cópia anterior → sombra)', `${linhasPromocao(a.linhasAntes)} → ${linhasPromocao(a.linhasDepois)}`],
              ['Efeito nas telas', 'a cópia anterior segue valendo — a tela não recebeu a sombra menor'],
            ],
          }
      }
  }
}

/** Primeira linha — o que aconteceu, em prosa direta (entra no topo do corpo): quem lê numa
 *  caixa cheia decide se é urgente já nesta linha. */
function primeiraLinhaAlarme(a: AlarmeIngestao): string {
  switch (a.tipo) {
    case 'checksum_falho':
      return rejeicaoPorChecksum(a)
        ? `Uma carga da base "${ROTULO_BASE[a.base]}" foi REJEITADA: o checksum não fechou.`
        : `Uma carga da base "${ROTULO_BASE[a.base]}" foi REJEITADA — o motivo está abaixo.`
    case 'ano_fechado_alterado':
      return `Uma carga aplicada MUDOU o ano fechado ${a.ano} da base "${ROTULO_BASE[a.base]}".`
    case 'par_novo_bandeja':
      return `A carga do Demonstrativo trouxe ${numPt(a.paresNovos)} par(es) NOVO(S) para a bandeja de revisão.`
    case 'processo_sem_resultado':
      return a.ultimaExecucaoOkEm
        ? `O processo "${a.processo}" está SEM RESULTADO há ${duracaoPt(a.minutosSemResultado)}.`
        : `O processo "${a.processo}" NUNCA registrou execução OK, e já passou a tolerância de ${duracaoPt(a.minutosSemResultado)}.`
    case 'carga_esperada_nao_chegou':
      return a.ultimaCargaEm
        ? `A base "${ROTULO_BASE[a.base]}" está SEM CARGA aplicada há ${duracaoPt(a.horasSemCarga * 60)}.`
        : `A base "${ROTULO_BASE[a.base]}" NUNCA teve carga aplicada, e já passou a tolerância de ${duracaoPt(a.horasSemCarga * 60)}.`
    case 'operacoes_puladas':
      return `A RPA PULOU ${numPt(a.puladas.length)} operação(ões) ao extrair "${ROTULO_BASE['lancamentos-operacao']}" — elas não estão no arquivo da carga aplicada.`
    case 'operacoes_removidas':
      return `Uma carga aplicada REMOVEU ${numPt(a.operacoes.length)} operação(ões) que a base "${ROTULO_BASE['lancamentos-operacao']}" tinha.`
    case 'vendas_api_divergencia':
      return `A conferência diária entre o upload de Vendas e a base lida da API do Monde achou ${numPt(a.reais)} venda(s) com valor diferente (ou presente só de um lado) que NÃO foram editadas depois da exportação. O alarme fica aberto até a divergência acabar.`
    case 'contas_api_divergencia':
      return `A conferência entre o upload "${ROTULO_BASE[a.base]}" e o espelho de contas lido da API do Monde achou ${numPt(a.reais)} título(s) com valor diferente (ou presente só de um lado) que NÃO foram alterados depois da exportação${a.semProva > 0 ? `, sendo ${numPt(a.semProva)} sem prova de alteração posterior à exportação por 3 conferências seguidas (por exemplo, a API não respondeu, o título não tem número ou a conta não pôde ser relida — podem não ser divergência de fato)` : ''}. O alarme fica aberto até a divergência acabar.`
    case 'sombra_api':
      switch (a.motivo) {
        case 'divergencia':
          if (a.alvo === 'pessoas') {
            return `A conferência diária entre o upload de Pessoas e o espelho lido da API do Monde achou ${numPt(a.reais)} cadastro(s), entre os nomes faturados e os clientes do Cadastro, com CPF/CNPJ, endereço, cidade, UF ou e-mail diferente do upload que NÃO foram alterados depois da exportação. Efeito: nenhum enquanto Pessoas estiver em upload; se estiver em API Monde, boleto e NF desses clientes saem com o cadastro da API. O alarme fica aberto até a divergência acabar.`
          }
          return `A conferência diária entre o upload "${ROTULO_BASE_SOMBRA[a.alvo]}" e a SOMBRA dessa base (a leitura pela API do Monde que roda em paralelo) achou ${numPt(a.reais)} item(ns) com valor diferente (ou presente só de um lado) que NÃO foram alterados depois da exportação${a.semProva > 0 ? `, sendo ${numPt(a.semProva)} sem prova de alteração posterior à exportação por 3 conferências seguidas (por exemplo, a API não respondeu ou a conta não pôde ser relida — podem não ser divergência de fato)` : ''}. Efeito nas telas: nenhum enquanto a base estiver em upload; se ela estiver em API Monde, a tela mostra o valor da sombra, que diverge do upload nesses itens. O alarme fica aberto até a divergência acabar.`
        case 'parada':
          if (a.alvo === 'pessoas') {
            return a.horasSemRegenerar !== null
              ? `A releitura completa do "${ROTULO_REGENERACAO_ALARME[a.alvo]}" não termina há ${duracaoPt(a.horasSemRegenerar * 60)} (ela roda 1 vez por dia, em pedaços, nos ticks de Pessoas). Efeito: nenhum enquanto Pessoas estiver em upload; se estiver em API Monde, boleto e NF usam cadastro possivelmente desatualizado (as mudanças avisadas pelo webhook continuam chegando).`
              : `O "${ROTULO_REGENERACAO_ALARME[a.alvo]}" NUNCA completou uma releitura. Efeito: nenhum enquanto Pessoas estiver em upload.`
          }
          return a.horasSemRegenerar !== null
            ? `A regeneração da SOMBRA "${ROTULO_REGENERACAO_ALARME[a.alvo]}" está PARADA há ${duracaoPt(a.horasSemRegenerar * 60)} (a sombra regenera de hora em hora, quando o espelho muda). Efeito nas telas: nenhum enquanto a base estiver em upload; se ela estiver em API Monde, a tela serve dado desatualizado.`
            : `A SOMBRA "${ROTULO_REGENERACAO_ALARME[a.alvo]}" NUNCA foi regenerada. Efeito nas telas: nenhum enquanto a base estiver em upload; se ela estiver em API Monde, a tela não tem dado novo para mostrar.`
        case 'encolheu':
          return `A última regeneração da SOMBRA "${ROTULO_REGENERACAO_SOMBRA[a.alvo]}" ficou MENOR que a anterior em ${numPt(a.detalhes.length)} tabela(s) — a conferência dessa sombra foi suspensa até a próxima regeneração. Efeito nas telas: nenhum enquanto a base estiver em upload; se ela estiver em API Monde, a tela fica na cópia promovida anterior até a sombra voltar ao normal.`
        case 'promocao_encolheu':
          return `A promoção da base "${ROTULO_BASE[a.alvo]}" foi RECUSADA: a sombra regenerada veio menor que a última cópia promovida (${linhasPromocao(a.linhasAntes)} → ${linhasPromocao(a.linhasDepois)} linhas). A cópia anterior segue valendo para a tela. O alarme fica aberto até uma promoção voltar ao normal.`
      }
  }
}

function assuntoBaseAlarme(a: AlarmeIngestao): string {
  switch (a.tipo) {
    case 'checksum_falho':           return rejeicaoPorChecksum(a)
      ? `Carga rejeitada (checksum) — ${ROTULO_BASE[a.base]}`
      : `Carga rejeitada — ${ROTULO_BASE[a.base]}`
    case 'ano_fechado_alterado':      return `Ano fechado alterado — ${ROTULO_BASE[a.base]} ${a.ano}`
    case 'par_novo_bandeja':         return `${numPt(a.paresNovos)} par(es) novo(s) na bandeja — Demonstrativo`
    case 'processo_sem_resultado':    return `Processo sem resultado — ${a.processo}`
    case 'carga_esperada_nao_chegou': return `Carga esperada não chegou — ${ROTULO_BASE[a.base]}`
    case 'operacoes_puladas':         return `${numPt(a.puladas.length)} operação(ões) pulada(s) pela RPA — ${ROTULO_BASE['lancamentos-operacao']}`
    case 'operacoes_removidas':       return `${numPt(a.operacoes.length)} operação(ões) removida(s) — ${ROTULO_BASE['lancamentos-operacao']}`
    case 'vendas_api_divergencia':    return `${numPt(a.reais)} venda(s) da API divergem do upload — Vendas`
    case 'contas_api_divergencia':    return `${numPt(a.reais)} título(s) da API divergem do upload — ${ROTULO_BASE[a.base]}`
    case 'sombra_api':
      switch (a.motivo) {
        case 'divergencia': return a.alvo === 'pessoas'
          ? `${numPt(a.reais)} cadastro(s) do Monde divergem do upload — ${ROTULO_BASE_SOMBRA[a.alvo]}`
          : `${numPt(a.reais)} item(ns) da sombra divergem do upload — ${ROTULO_BASE_SOMBRA[a.alvo]}`
        case 'parada':      return a.alvo === 'pessoas'
          ? `Releitura de Pessoas parada — ${ROTULO_REGENERACAO_ALARME[a.alvo]}`
          : `Regeneração da sombra parada — ${ROTULO_REGENERACAO_ALARME[a.alvo]}`
        case 'encolheu':    return `Sombra encolheu — ${ROTULO_REGENERACAO_SOMBRA[a.alvo]}`
        case 'promocao_encolheu': return `Promoção recusada (sombra encolheu) — ${ROTULO_BASE[a.alvo]}`
      }
  }
}

export function templateAlarmeIngestao(alarme: AlarmeIngestao, opts: {
  /** true → MODO TESTE: assunto e corpo dizem isso explicitamente (não é um incidente real). */
  teste: boolean
  /** Link PRONTO para `/admin/ingestao` (já montado pelo chamador via `getAppBaseUrl()`) —
   *  `null` → botão omitido, e-mail segue válido. Template não concatena rota (mesmo padrão
   *  de `templateNotificacaoSolicitacao`/`link`). */
  link: string | null
}): TemplateSenha {
  const corpo  = montarCorpoAlarme(alarme)
  const linha1 = primeiraLinhaAlarme(alarme)
  const link   = opts.link?.trim() || null

  const assunto = `${opts.teste ? '[ALARME DE TESTE] ' : '[ALARME] '}${assuntoBaseAlarme(alarme)} | ${APP_NOME_INTERNO}`

  const linhasHtml = corpo.linhas.map(([r, v]) => linhaDetalheAlarme(r, v))
  const comDivisorias = linhasHtml.flatMap((l, i) => (i === 0 ? [l] : [DIVISORIA_DETALHE_ALARME, l]))

  const extraParagrafo = corpo.extra
    ? `<tr><td class="em-pad" style="padding:16px 40px 0;">
        <p style="margin:0;font-size:13px;line-height:1.6;color:${COR_TEXTO};"><strong>Motivo:</strong> ${escaparHtml(corpo.extra)}</p>
      </td></tr>`
    : ''

  // Um <p> por item, com marcador textual — sem <ul>/<li>, que o Outlook/Word renderiza com
  // recuo próprio; o restante do template já é só tabela + parágrafo inline.
  const listaParagrafo = corpo.lista && corpo.lista.itens.length > 0
    ? `<tr><td class="em-pad" style="padding:16px 40px 0;">
        <p style="margin:0 0 6px;font-size:13px;line-height:1.6;color:${COR_TEXTO};"><strong>${escaparHtml(corpo.lista.rotulo)}:</strong></p>
        ${corpo.lista.itens.map((i) => `<p style="margin:0 0 4px;font-size:13px;line-height:1.55;color:${COR_TEXTO};">&bull;&nbsp;${escaparHtml(i)}</p>`).join('')}
      </td></tr>`
    : ''

  const faixaTeste = opts.teste
    ? `<tr><td class="em-pad" style="padding:22px 40px 0;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${COR_TESTE_BG};border:1px solid ${COR_TESTE_BORDA};border-radius:10px;">
          <tr><td style="padding:12px 16px;">
            <div style="font-size:11px;letter-spacing:1.2px;text-transform:uppercase;color:${COR_TESTE_FG};font-weight:bold;margin-bottom:4px;">Alarme de teste</div>
            <div style="font-size:13px;line-height:1.55;color:${COR_TESTE_FG};">Este alarme é de TESTE — não corresponde a um incidente real.</div>
          </td></tr>
        </table>
      </td></tr>`
    : ''

  const botaoLinha = link
    ? `<tr><td class="em-pad" align="center" style="padding:26px 40px 0;">
        <table role="presentation" cellpadding="0" cellspacing="0" align="center" style="margin:0 auto;">
          <tr><td align="center" bgcolor="${COR_TITULO}" style="border-radius:12px;padding:14px 34px;">
            <a href="${escaparHtml(link)}" style="display:inline-block;font-family:Arial,Helvetica,sans-serif;font-size:15px;font-weight:bold;color:#ffffff;text-decoration:none;">Ver na plataforma</a>
          </td></tr>
        </table>
      </td></tr>`
    : ''

  const text =
    (opts.teste ? '[ALARME DE TESTE — não corresponde a um incidente real]\n\n' : '[ALARME]\n\n') +
    `${linha1}\n\n` +
    corpo.linhas.map(([r, v]) => `${r}: ${v}`).join('\n') + '\n\n' +
    (corpo.extra ? `Motivo: ${corpo.extra}\n\n` : '') +
    (corpo.lista && corpo.lista.itens.length > 0
      ? `${corpo.lista.rotulo}:\n${corpo.lista.itens.map((i) => `- ${i}`).join('\n')}\n\n`
      : '') +
    (link ? `Ver na plataforma: ${link}\n\n` : '') +
    'Você recebe este aviso porque administra a ingestão de dados.\n\n' +
    `— ${APP_NOME_INTERNO}`

  const html =
`<style>
  @media only screen and (max-width:480px) {
    .em-card { width:100% !important; }
    .em-pad  { padding-left:24px !important; padding-right:24px !important; }
  }
</style>
<table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="margin:0;padding:0;background:${COR_FUNDO};font-family:Arial,Helvetica,sans-serif;">
  <tr><td align="center" style="padding:40px 12px;">
    <table role="presentation" class="em-card" width="480" cellpadding="0" cellspacing="0" style="width:100%;max-width:480px;background:#ffffff;border:1px solid ${COR_BORDA};border-radius:14px;">
      <tr><td class="em-pad" align="center" style="padding:38px 40px 0;">
        ${lockupDuploHtml()}
      </td></tr>
      <tr><td class="em-pad" style="padding:26px 40px 0;">
        <div style="border-top:1px solid ${COR_LINHA};font-size:0;line-height:0;">&nbsp;</div>
      </td></tr>
      ${faixaTeste}
      <tr><td class="em-pad" style="padding:24px 40px 0;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${COR_SENHA_BG};border:1px solid ${COR_BORDA};border-left:3px solid ${COR_ALARME};border-radius:12px;">
          <tr><td style="padding:16px 18px;">
            <div style="font-size:11px;letter-spacing:1.2px;text-transform:uppercase;color:${COR_ALARME};font-weight:bold;margin-bottom:7px;">Alarme de ingestão</div>
            <div style="font-size:16px;font-weight:bold;line-height:1.4;color:${COR_TITULO};">${escaparHtml(corpo.titulo)}</div>
          </td></tr>
        </table>
      </td></tr>
      <tr><td class="em-pad" style="padding:18px 40px 0;">
        <p style="margin:0;font-size:14px;line-height:1.65;color:${COR_TEXTO};">${escaparHtml(linha1)}</p>
      </td></tr>
      <tr><td class="em-pad" style="padding:18px 40px 0;">
        <table role="presentation" width="100%" cellpadding="0" cellspacing="0" style="background:${COR_SENHA_BG};border:1px solid ${COR_BORDA};border-radius:10px;">
          <tr><td style="padding:6px 20px;">
            <table role="presentation" width="100%" cellpadding="0" cellspacing="0">
              ${comDivisorias.join('')}
            </table>
          </td></tr>
        </table>
      </td></tr>
      ${extraParagrafo}
      ${listaParagrafo}
      ${botaoLinha}
      <tr><td class="em-pad" style="padding:26px 40px 38px;">
        <p style="margin:0;font-size:12px;line-height:1.6;color:${COR_TENUE};">Você recebe este aviso porque administra a ingestão de dados.</p>
      </td></tr>
    </table>
    <table role="presentation" class="em-card" width="480" cellpadding="0" cellspacing="0" style="width:100%;max-width:480px;">
      <tr><td align="center" style="padding:18px 0 0;font-size:11px;letter-spacing:1px;color:${COR_TENUE};">JANUS&nbsp;&nbsp;·&nbsp;&nbsp;WELCOME&nbsp;GROUP</td></tr>
    </table>
  </td></tr>
</table>`

  return { assunto, html, text }
}
