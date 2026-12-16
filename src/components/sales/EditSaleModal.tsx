import { useState } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Sale } from '@/types/sales';
import { SaleEdit, saleEditTotals, validateSaleEdit } from '@/lib/sale-edit';
import { supabase } from '@/integrations/supabase/client';
import { formatBRL } from '@/lib/sales-utils';
import { Button } from '@/components/ui/button';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Textarea } from '@/components/ui/textarea';
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogDescription, DialogFooter } from '@/components/ui/dialog';

interface Props { sale: Sale; onClose: () => void; onSave: (id: string, edit: SaleEdit) => Promise<boolean>; }

export function EditSaleModal(props: Props) {
  const context = useQuery({ queryKey: ['sale-edit', props.sale.id], staleTime: 0, queryFn: async () => {
    const { data, error } = await supabase.rpc('get_sale_edit', { _sale_id: props.sale.id });
    if (error) throw error;
    const row = data as Record<string, unknown>;
    return { ...props.sale, pgtoPix: Number(row.pgto_pix), pgtoCartao: Number(row.pgto_cartao), pgtoDinheiro: Number(row.pgto_dinheiro), pgtoBoleto: Number(row.pgto_boleto), pgtoOutros: Number(row.pgto_outros) };
  } });
  if (!context.data) return <Dialog open onOpenChange={open => { if (!open) props.onClose(); }}><DialogContent><DialogHeader><DialogTitle>Editar venda</DialogTitle><DialogDescription>{context.isError ? 'Não foi possível carregar a venda para edição.' : 'Conferindo os dados e pagamentos da venda...'}</DialogDescription></DialogHeader>{context.isError && <Button onClick={() => context.refetch()}>Tentar novamente</Button>}</DialogContent></Dialog>;
  return <EditSaleForm {...props} sale={context.data} />;
}

function EditSaleForm({ sale, onClose, onSave }: Props) {
  const [edit, setEdit] = useState<SaleEdit>({ ...sale });
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const clients = useQuery({ queryKey: ['sale-edit-clients'], queryFn: async () => {
    const rows: { id: string; nome: string }[] = [];
    for (let offset = 0; ; offset += 1000) {
      const { data, error } = await supabase.from('clients').select('id,nome').order('nome').order('id').range(offset, offset + 999);
      if (error) throw error;
      rows.push(...data);
      if (data.length < 1000) return rows;
    }
  } });
  const totals = saleEditTotals(edit);
  const set = <K extends keyof SaleEdit>(key: K, value: SaleEdit[K]) => setEdit(prev => ({ ...prev, [key]: value }));
  const date = new Date(edit.createdAt);
  const localDate = Number.isFinite(date.getTime()) ? new Date(date.getTime() - date.getTimezoneOffset() * 60000).toISOString().slice(0, 16) : '';

  async function save(event: React.FormEvent) {
    event.preventDefault();
    const issue = validateSaleEdit(edit);
    if (issue) { setError(issue); return; }
    setSaving(true); setError('');
    try {
      if (await onSave(sale.id, edit)) onClose();
      else setError('Não foi possível salvar. Confira o aviso e tente novamente.');
    } catch { setError('Não foi possível salvar. Tente novamente.'); }
    finally { setSaving(false); }
  }

  const numberField = (key: 'quantidade' | 'valorUnitario' | 'desconto' | 'pgtoPix' | 'pgtoCartao' | 'pgtoDinheiro' | 'pgtoBoleto' | 'pgtoOutros', label: string) => (
    <div className="space-y-1" key={key}><Label htmlFor={`edit-${key}`}>{label}</Label><Input id={`edit-${key}`} type="number" min={key === 'quantidade' ? 1 : 0} step={key === 'quantidade' ? 1 : '0.01'} required value={Number.isNaN(edit[key]) ? '' : edit[key]} onChange={e => set(key, e.target.value === '' ? NaN : Number(e.target.value))} /></div>
  );

  return <Dialog open onOpenChange={open => { if (!open && !saving) onClose(); }}>
    <DialogContent className="sm:max-w-2xl max-h-[90vh] overflow-y-auto">
      <DialogHeader><DialogTitle>Editar venda</DialogTitle><DialogDescription>Edite o item selecionado usando um código de produto cadastrado. Totais, custos e estoque serão atualizados ao salvar. Pagamentos de pedidos antigos são distribuídos por item, sem alterar o total recebido.</DialogDescription></DialogHeader>
      <form onSubmit={save} className="space-y-5">
        <fieldset disabled={saving} className="space-y-5">
          <div className="grid grid-cols-1 sm:grid-cols-2 gap-3">
            <div className="space-y-1"><Label htmlFor="edit-date">Data e hora</Label><Input id="edit-date" type="datetime-local" required value={localDate} onChange={e => set('createdAt', e.target.value ? new Date(e.target.value).toISOString() : '')} /></div>
            <div className="space-y-1"><Label htmlFor="edit-vendedor">Vendedor</Label><Input id="edit-vendedor" required value={edit.vendedor} onChange={e => set('vendedor', e.target.value)} /></div>
            <div className="space-y-1"><Label htmlFor="edit-barcode">Código de barras</Label><Input id="edit-barcode" required value={edit.barcode} onChange={e => set('barcode', e.target.value)} /></div>
            <div className="space-y-1"><Label htmlFor="edit-product">Produto</Label><Input id="edit-product" required value={edit.productName} onChange={e => set('productName', e.target.value)} /></div>
            {numberField('quantidade', 'Quantidade')}{numberField('valorUnitario', 'Valor unitário (R$)')}{numberField('desconto', 'Desconto total (R$)')}
            <div className="space-y-1"><Label htmlFor="edit-status">Status</Label><select id="edit-status" className="flex h-10 w-full rounded-md border border-input bg-background px-3 text-sm" value={edit.status} onChange={e => set('status', e.target.value as Sale['status'])}><option value="ATIVA">Ativa</option><option value="CANCELADA">Cancelada</option></select></div>
          </div>
          {edit.status === 'CANCELADA' && <div className="space-y-1"><Label htmlFor="edit-reason">Motivo do cancelamento</Label><Input id="edit-reason" required value={edit.cancelMotivo} onChange={e => set('cancelMotivo', e.target.value)} /></div>}
          <div className="space-y-1"><Label htmlFor="edit-client">Cliente (opcional)</Label><select id="edit-client" disabled={clients.isPending || clients.isError} className="flex h-10 w-full rounded-md border border-input bg-background px-3 text-sm" value={edit.clientId || ''} onChange={e => setEdit(prev => ({ ...prev, clientId: e.target.value || null, clientNome: clients.data?.find(client => client.id === e.target.value)?.nome || '' }))}><option value="">Sem cliente</option>{edit.clientId && !clients.data?.some(client => client.id === edit.clientId) && <option value={edit.clientId}>{edit.clientNome || 'Cliente atual'}</option>}{clients.data?.map(client => <option key={client.id} value={client.id}>{client.nome}</option>)}</select>{clients.isError && <p className="text-sm text-destructive">Não foi possível carregar clientes; a identificação atual será mantida.</p>}</div>
          <div className="space-y-3"><h3 className="font-semibold">Valores por forma de pagamento</h3><div className="grid grid-cols-2 sm:grid-cols-3 gap-3">{numberField('pgtoPix', 'PIX (R$)')}{numberField('pgtoCartao', 'Cartão (R$)')}{numberField('pgtoDinheiro', 'Dinheiro (R$)')}{numberField('pgtoBoleto', 'Boleto (R$)')}{numberField('pgtoOutros', 'Outros (R$)')}</div><p className="text-sm text-muted-foreground">A soma deve cobrir o líquido. Excedentes geram troco somente com pagamento em dinheiro.</p></div>
          <div className="space-y-1"><Label htmlFor="edit-notes">Observações</Label><Textarea id="edit-notes" value={edit.observacoes} onChange={e => set('observacoes', e.target.value)} /></div>
        </fieldset>
        <div className="grid grid-cols-2 sm:grid-cols-4 gap-3 rounded-lg bg-muted p-3 text-sm">{[['Bruto', totals.bruto], ['Líquido', totals.liquido], ['Total pago', totals.pago], ['Troco', totals.troco]].map(([label, value]) => <div key={label}><span className="text-muted-foreground">{label}</span><p className="font-semibold">{formatBRL(Number(value))}</p></div>)}</div>
        {error && <p role="alert" className="text-sm text-destructive">{error}</p>}
        <DialogFooter><Button type="button" variant="outline" disabled={saving} onClick={onClose}>Voltar</Button><Button type="submit" disabled={saving}>{saving ? 'Salvando...' : 'Salvar alterações'}</Button></DialogFooter>
      </form>
    </DialogContent>
  </Dialog>;
}