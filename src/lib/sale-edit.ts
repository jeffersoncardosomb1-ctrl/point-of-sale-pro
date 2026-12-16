import { Sale } from '@/types/sales';

export type SaleEdit = Pick<Sale, 'createdAt' | 'vendedor' | 'barcode' | 'productName' | 'quantidade' | 'valorUnitario' | 'desconto' | 'pgtoPix' | 'pgtoCartao' | 'pgtoDinheiro' | 'pgtoBoleto' | 'pgtoOutros' | 'observacoes' | 'status' | 'cancelMotivo' | 'clientId' | 'clientNome'>;
export const paymentFields = ['pgtoPix', 'pgtoCartao', 'pgtoDinheiro', 'pgtoBoleto', 'pgtoOutros'] as const;
export const money = (value: number) => Math.round((value + Number.EPSILON) * 100) / 100;

export function saleEditTotals(edit: SaleEdit) {
  const bruto = money(edit.quantidade * edit.valorUnitario);
  const liquido = money(bruto - edit.desconto);
  const pago = money(paymentFields.reduce((sum, field) => sum + edit[field], 0));
  return { bruto, liquido, pago, troco: money(pago - liquido) };
}

export function validateSaleEdit(edit: SaleEdit): string | null {
  if (!edit.createdAt || !Number.isFinite(Date.parse(edit.createdAt)) || !edit.vendedor.trim() || !edit.barcode.trim() || !edit.productName.trim()) return 'Preencha data, vendedor, código e produto.';
  if (!Number.isInteger(edit.quantidade) || edit.quantidade <= 0) return 'A quantidade deve ser um número inteiro maior que zero.';
  if (![edit.valorUnitario, edit.desconto, ...paymentFields.map(field => edit[field])].every(value => Number.isFinite(value) && value >= 0)) return 'Os valores não podem ser negativos ou inválidos.';
  const totals = saleEditTotals(edit);
  if (edit.desconto > totals.bruto) return 'O desconto não pode superar o valor bruto.';
  if (totals.pago < totals.liquido) return 'A soma dos pagamentos deve cobrir o valor líquido.';
  if (totals.troco > edit.pgtoDinheiro) return 'O troco deve ser coberto pelo pagamento em dinheiro.';
  if (edit.status === 'CANCELADA' && !edit.cancelMotivo.trim()) return 'Informe o motivo do cancelamento.';
  return null;
}

export function saleEditChanges(edit: SaleEdit) {
  return {
    created_at: edit.createdAt, vendedor: edit.vendedor, barcode: edit.barcode,
    product_name: edit.productName, quantidade: edit.quantidade, valor_unitario: edit.valorUnitario,
    desconto: edit.desconto, pgto_pix: edit.pgtoPix, pgto_cartao: edit.pgtoCartao,
    pgto_dinheiro: edit.pgtoDinheiro, pgto_boleto: edit.pgtoBoleto, pgto_outros: edit.pgtoOutros,
    observacoes: edit.observacoes, status: edit.status, cancel_motivo: edit.cancelMotivo,
    client_id: edit.clientId || null, client_nome: edit.clientNome || '',
  };
}