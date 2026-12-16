CREATE OR REPLACE FUNCTION public.sales_stock_trigger()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE _old_pid uuid; _pid uuid; _stock numeric; _cost numeric; _block boolean; _change boolean;
BEGIN
 IF TG_OP='UPDATE' THEN
  IF NOT public.is_active_user(auth.uid()) THEN RAISE EXCEPTION 'Usuário sem acesso ativo'; END IF;
  IF (to_jsonb(NEW) - ARRAY['status','cancel_motivo','canceled_at','updated_at']) IS DISTINCT FROM (to_jsonb(OLD) - ARRAY['status','cancel_motivo','canceled_at','updated_at']) OR (OLD.status='CANCELADA' AND NEW.status='ATIVA') THEN
   IF NOT public.is_admin(auth.uid()) THEN RAISE EXCEPTION 'Apenas administradores podem editar vendas'; END IF;
  END IF;
  _change := OLD.status IS DISTINCT FROM NEW.status OR OLD.barcode IS DISTINCT FROM NEW.barcode OR OLD.quantidade IS DISTINCT FROM NEW.quantidade;
  IF NOT _change THEN RETURN NEW; END IF;
  IF OLD.status='ATIVA' THEN
   SELECT product_id INTO _old_pid FROM public.stock_movements WHERE reference_id=OLD.id AND movement_type='SAIDA_VENDA' ORDER BY created_at DESC,id DESC LIMIT 1;
   IF _old_pid IS NULL THEN _old_pid := public.resolve_product(OLD.barcode); END IF;
  END IF;
 END IF;
 IF NEW.status='ATIVA' AND trim(COALESCE(NEW.barcode,''))<>'' AND NEW.quantidade>0 THEN
  _pid := public.resolve_product(NEW.barcode);
  IF _pid IS NULL THEN _pid := public._create_stock_product(NEW.barcode,COALESCE(NULLIF(trim(NEW.product_name),''),'Produto sem nome'),NEW.valor_unitario,false); END IF;
 END IF;
 -- Lock both products in a stable order for simultaneous corrections.
 PERFORM id FROM public.products WHERE id IN (_old_pid,_pid) ORDER BY id FOR UPDATE;
 IF _old_pid IS NOT NULL THEN
  PERFORM public._apply_stock_movement(_old_pid,'ESTORNO_VENDA',OLD.quantidade,OLD.unit_cost,OLD.id,'sale',CASE WHEN NEW.status='CANCELADA' THEN COALESCE(NEW.cancel_motivo,'') ELSE 'Estorno para edição de venda' END);
 END IF;
 IF _pid IS NOT NULL THEN
  SELECT stock,cost_avg INTO _stock,_cost FROM public.products WHERE id=_pid;
  IF TG_OP='UPDATE' AND OLD.status='ATIVA' AND _old_pid=_pid THEN _cost := OLD.unit_cost; END IF;
  SELECT bloquear_venda_sem_saldo INTO _block FROM public.stock_settings WHERE id=1;
  IF COALESCE(_block,false) AND _stock<NEW.quantidade THEN RAISE EXCEPTION 'SALDO_INSUFICIENTE: % — disponível %, solicitado %',NEW.product_name,_stock,NEW.quantidade; END IF;
  PERFORM public._apply_stock_movement(_pid,'SAIDA_VENDA',-NEW.quantidade,_cost,NEW.id,'sale',CASE WHEN TG_OP='UPDATE' THEN 'Correção de venda' ELSE COALESCE(NEW.observacoes,'') END);
  NEW.unit_cost := _cost; NEW.total_cost := round(_cost*NEW.quantidade,2);
 END IF;
 RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS trg_sales_stock_cancel ON public.sales;
CREATE TRIGGER trg_sales_stock_cancel BEFORE UPDATE ON public.sales FOR EACH ROW EXECUTE FUNCTION public.sales_stock_trigger();
CREATE OR REPLACE FUNCTION public.edit_sale(_sale_id uuid,_changes jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE _old public.sales%ROWTYPE; _s public.sales%ROWTYPE; _oid uuid; _gross numeric; _net numeric; _paid numeric; _method text;
BEGIN
 IF auth.uid() IS NULL OR NOT public.is_active_user(auth.uid()) OR NOT public.is_admin(auth.uid()) THEN RAISE EXCEPTION 'Apenas administradores ativos podem editar vendas'; END IF;
 SELECT order_id INTO _oid FROM public.sales WHERE id=_sale_id;
 IF _oid IS NOT NULL THEN PERFORM id FROM public.orders WHERE id=_oid FOR UPDATE; END IF;
 SELECT * INTO _old FROM public.sales WHERE id=_sale_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'Venda não encontrada'; END IF;
 _s := jsonb_populate_record(_old,_changes - ARRAY['id','order_id','unit_cost','total_cost','total_bruto','total_liquido','valor_pago','troco','forma_pagamento','desconto_percentual','updated_at']);
 IF NULLIF(trim(_s.barcode),'') IS NULL OR NULLIF(trim(_s.product_name),'') IS NULL OR NULLIF(trim(_s.vendedor),'') IS NULL OR _s.created_at IS NULL OR _s.status IS NULL THEN RAISE EXCEPTION 'Preencha data, vendedor, código, produto e status'; END IF;
 IF _s.quantidade IS NULL OR _s.quantidade<=0 OR _s.valor_unitario IS NULL OR _s.valor_unitario<0 OR _s.desconto IS NULL OR _s.desconto<0 THEN RAISE EXCEPTION 'Quantidade, valor e desconto inválidos'; END IF;
 _gross := round(_s.quantidade*_s.valor_unitario,2);
 IF _s.desconto>_gross THEN RAISE EXCEPTION 'Desconto maior que o valor bruto'; END IF;
 _net := round(_gross-_s.desconto,2);
 IF _s.pgto_pix IS NULL OR _s.pgto_cartao IS NULL OR _s.pgto_dinheiro IS NULL OR _s.pgto_boleto IS NULL OR _s.pgto_outros IS NULL OR LEAST(_s.pgto_pix,_s.pgto_cartao,_s.pgto_dinheiro,_s.pgto_boleto,_s.pgto_outros)<0 THEN RAISE EXCEPTION 'Pagamentos inválidos'; END IF;
 _paid := round(_s.pgto_pix+_s.pgto_cartao+_s.pgto_dinheiro+_s.pgto_boleto+_s.pgto_outros,2);
 IF _paid<_net THEN RAISE EXCEPTION 'A soma dos pagamentos deve cobrir o valor líquido'; END IF;
 IF _paid-_net>_s.pgto_dinheiro THEN RAISE EXCEPTION 'Troco deve ser coberto pelo pagamento em dinheiro'; END IF;
 IF _s.status='CANCELADA' AND NULLIF(trim(_s.cancel_motivo),'') IS NULL THEN RAISE EXCEPTION 'Informe o motivo do cancelamento'; END IF;
 IF _s.client_id IS NOT NULL THEN SELECT nome INTO _s.client_nome FROM public.clients WHERE id=_s.client_id; IF NOT FOUND THEN RAISE EXCEPTION 'Cliente não encontrado'; END IF; END IF;
 _method := concat_ws(' + ',CASE WHEN _s.pgto_pix>0 THEN 'PIX' END,CASE WHEN _s.pgto_cartao>0 THEN 'CARTAO' END,CASE WHEN _s.pgto_dinheiro>0 THEN 'DINHEIRO' END,CASE WHEN _s.pgto_boleto>0 THEN 'BOLETO' END,CASE WHEN _s.pgto_outros>0 THEN 'OUTROS' END);
 UPDATE public.sales SET created_at=_s.created_at,vendedor=trim(_s.vendedor),barcode=trim(_s.barcode),product_name=trim(_s.product_name),quantidade=_s.quantidade,valor_unitario=round(_s.valor_unitario,2),desconto=round(_s.desconto,2),desconto_percentual=CASE WHEN _gross>0 THEN round(_s.desconto/_gross*100,4) ELSE 0 END,total_bruto=_gross,total_liquido=_net,valor_pago=_paid,troco=_paid-_net,pgto_pix=round(_s.pgto_pix,2),pgto_cartao=round(_s.pgto_cartao,2),pgto_dinheiro=round(_s.pgto_dinheiro,2),pgto_boleto=round(_s.pgto_boleto,2),pgto_outros=round(_s.pgto_outros,2),forma_pagamento=_method,observacoes=COALESCE(_s.observacoes,''),client_id=_s.client_id,client_nome=COALESCE(_s.client_nome,''),status=_s.status,cancel_motivo=CASE WHEN _s.status='CANCELADA' THEN _s.cancel_motivo ELSE NULL END,canceled_at=CASE WHEN _s.status='CANCELADA' THEN COALESCE(_old.canceled_at,now()) ELSE NULL END,updated_at=now() WHERE id=_sale_id RETURNING * INTO _s;
 IF _oid IS NOT NULL THEN
  UPDATE public.orders o SET total_bruto=t.bruto,total_desconto=t.desconto,total_liquido=t.liquido,valor_pago=t.pago,troco=t.troco,pgto_pix=t.pix,pgto_cartao=t.cartao,pgto_dinheiro=t.dinheiro,pgto_boleto=t.boleto,pgto_outros=t.outros,forma_pagamento=concat_ws(' + ',CASE WHEN t.pix>0 THEN 'PIX' END,CASE WHEN t.cartao>0 THEN 'CARTAO' END,CASE WHEN t.dinheiro>0 THEN 'DINHEIRO' END,CASE WHEN t.boleto>0 THEN 'BOLETO' END,CASE WHEN t.outros>0 THEN 'OUTROS' END),status=CASE WHEN t.ativa THEN 'ATIVA'::public.sale_status ELSE 'CANCELADA'::public.sale_status END,canceled_at=CASE WHEN t.ativa THEN NULL ELSE COALESCE(o.canceled_at,now()) END,cancel_motivo=CASE WHEN t.ativa THEN NULL ELSE _s.cancel_motivo END,updated_at=now()
  FROM (SELECT sum(total_bruto) bruto,sum(desconto) desconto,sum(total_liquido) liquido,sum(valor_pago) pago,sum(troco) troco,sum(pgto_pix) pix,sum(pgto_cartao) cartao,sum(pgto_dinheiro) dinheiro,sum(pgto_boleto) boleto,sum(pgto_outros) outros,bool_or(status='ATIVA') ativa FROM public.sales WHERE order_id=_oid) t WHERE o.id=_oid;
 END IF;
 RETURN to_jsonb(_s);
END $$;
REVOKE ALL ON FUNCTION public.edit_sale(uuid,jsonb) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.edit_sale(uuid,jsonb) TO authenticated;
