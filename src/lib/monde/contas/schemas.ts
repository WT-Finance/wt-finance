import { z } from 'zod'

// Formas LENIENTES do que a API Monde v3 devolve em /bills, /bills/{id}, /account_movements e /categories
// (v6.6.2, ADR-0187). Só o que o transform LÊ é declarado; chave que a API acrescentar passa (`passthrough`) e
// NÃO entra em lugar nenhum — o `raw` é por ALLOWLIST (`transform.ts`), nunca "o que sobrou".
//
// ⚠️ Enum fechado de leitura derruba o payload inteiro quando a API ganha um valor novo (v6.6.0 → v6.6.1):
// aqui `kind`/`side` são texto livre; só `transaction_kind` e a natureza da categoria são decididos, e a
// validação delas é feita à mão no transform (erro com o NOME do campo, nunca com o valor).

export const RE_UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i

const zUuid = z.string().regex(RE_UUID)
/** Referência `{ id }` (sale, person, company, account…). */
export const zRef = z.object({ id: zUuid }).passthrough().nullable().optional()
/** Número da API: `number` ou texto numérico. */
const zNumero = z.union([z.number(), z.string()]).nullable().optional()
const zTexto = z.string().nullable().optional()
const zBool = z.boolean().nullable().optional()

export const zContaLista = z.object({
  id: zUuid,
  number: z.union([z.string(), z.number()]).nullable().optional(),
  transaction_kind: z.string(),
  kind: z.string(),
  currency: zTexto,
  amount: zNumero,
  final_amount: zNumero,
  issue_date: zTexto,
  due_date: zTexto,
  settlement_date: zTexto,
  created_at: zTexto,
  canceled: zBool,
  checked: zBool,
  invoice_closed: zBool,
  system_generated: zBool,
  description: zTexto,
}).passthrough()
export type ContaListaApi = z.infer<typeof zContaLista>

const zItemCategoria = z.object({ amount: zNumero, category: zRef }).passthrough()
const zRateio = z.object({
  percentage: zNumero, amount: zNumero,
  company: zRef, cost_center: zRef,
}).passthrough()
const zItemConta = z.object({
  id: zUuid, side: zTexto, kind: zTexto, amount: zNumero, sale: zRef, sale_product: zRef,
}).passthrough()
const zCartaoItem = z.object({
  date: zTexto, amount: zNumero, movement: zRef, bill: zRef,
}).passthrough()
const zCampoPersonalizado = z.object({ id: z.union([z.number(), z.string()]), value: z.unknown().optional() }).passthrough()

export const zContaDetalhe = zContaLista.extend({
  sale: zRef, person: zRef, company: zRef, account: zRef, payment_method: zRef, operation: zRef, invoice_rule: zRef,
  movements: z.array(z.object({ id: zUuid }).passthrough()).nullable().optional(),
  apportionments: z.object({
    per_company: z.array(zRateio).nullable().optional(),
    per_cost_center: z.array(zRateio).nullable().optional(),
  }).passthrough().nullable().optional(),
  custom_fields: z.array(zCampoPersonalizado).nullable().optional(),
  categories: z.array(zItemCategoria).nullable().optional(),
  items: z.array(zItemConta).nullable().optional(),
  credit_card_items: z.array(zCartaoItem).nullable().optional(),
  recurrence_status: zTexto,
}).passthrough()
export type ContaDetalheApi = z.infer<typeof zContaDetalhe>

export const zMovimentacao = z.object({
  id: zUuid,
  // O OpenAPI marca `date` do detalhe como anulável: nulo é recusado no transform com DATA_INVALIDA (a coluna é NOT NULL).
  date: z.string().nullable().optional(),
  amount: zNumero,
  transaction_kind: z.string(),
  description: zTexto,
  account: zRef, bill: zRef, credit_card_invoice: zRef, counterpart_account: zRef,
}).passthrough()
export type MovimentacaoApi = z.infer<typeof zMovimentacao>

export const zCategoria = z.object({
  id: zUuid,
  description: zTexto,
  kind: z.string(),
  pass_through: zBool,
}).passthrough()
export type CategoriaApi = z.infer<typeof zCategoria>
