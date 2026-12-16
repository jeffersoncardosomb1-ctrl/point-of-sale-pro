import { describe, expect, it } from 'vitest';
import { SaleEdit, saleEditTotals, validateSaleEdit, saleEditChanges } from './sale-edit';

const edit: SaleEdit = { createdAt: '2026-12-16T20:00:00Z', vendedor: 'Administrador', barcode: '123', productName: 'Produto', quantidade: 2, valorUnitario: 20, desconto: 5, pgtoPix: 10, pgtoCartao: 10, pgtoDinheiro: 15, pgtoBoleto: 0, pgtoOutros: 0, observacoes: '', status: 'ATIVA', cancelMotivo: '', clientId: null, clientNome: '' };
describe('Edição de vendas', () => {
  it('recalcula valores com quantidade, preço e desconto editados', () => { expect(saleEditTotals(edit)).toEqual({ bruto: 40, liquido: 35, pago: 35, troco: 0 }); });
  it('aceita valores separados por forma de pagamento', () => { expect(validateSaleEdit(edit)).toBeNull(); expect(saleEditChanges(edit)).toMatchObject({ pgto_pix: 10, pgto_cartao: 10, pgto_dinheiro: 15 }); });
  it('rejeita pagamentos insuficientes', () => { expect(validateSaleEdit({ ...edit, pgtoDinheiro: 0 })).toContain('cobrir'); });
  it('aceita troco coberto por dinheiro', () => { expect(validateSaleEdit({ ...edit, pgtoDinheiro: 20 })).toBeNull(); expect(saleEditTotals({ ...edit, pgtoDinheiro: 20 }).troco).toBe(5); });
  it('rejeita troco sem dinheiro', () => { expect(validateSaleEdit({ ...edit, pgtoPix: 30, pgtoDinheiro: 0 })).toContain('troco'); });
  it('rejeita desconto superior ao bruto', () => { expect(validateSaleEdit({ ...edit, desconto: 41 })).toContain('desconto'); });
  it('rejeita quantidade fracionária ou zero', () => { expect(validateSaleEdit({ ...edit, quantidade: 1.5 })).toContain('quantidade'); expect(validateSaleEdit({ ...edit, quantidade: 0 })).toContain('quantidade'); });
  it('exige motivo para cancelar', () => { expect(validateSaleEdit({ ...edit, status: 'CANCELADA' })).toContain('motivo'); });
  it('não altera o vínculo do pedido nem permite enviar totais calculados', () => { expect(saleEditChanges(edit)).not.toHaveProperty('order_id'); expect(saleEditChanges(edit)).not.toHaveProperty('total_liquido'); });
  it('mantém cliente opcional', () => { expect(saleEditChanges(edit).client_id).toBeNull(); });
});