CREATE OR REPLACE FUNCTION public.get_sale_edit(_sale_id uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public AS $$
DECLARE _s public.sales%ROWTYPE; _o public.orders%ROWTYPE; _dup boolean; _total numeric; _prior numeric; _through numeric; _pix numeric; _card numeric; _cash numeric; _bill numeric; _other numeric;
BEGIN
 IF auth.uid() IS NULL OR NOT public.is_active_user(auth.uid()) OR NOT public.is_admin(auth.uid()) THEN RAISE EXCEPTION 'Apenas administradores ativos podem editar vendas'; END IF;
 SELECT * INTO _s FROM public.sales WHERE id=_sale_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Venda não encontrada'; END IF;
 IF _s.order_id IS NULL THEN RETURN to_jsonb(_s); END IF;
 SELECT * INTO _o FROM public.orders WHERE id=_s.order_id;
 SELECT count(*)>1 AND bool_and(pgto_pix=_o.pgto_pix AND pgto_cartao=_o.pgto_cartao AND pgto_dinheiro=_o.pgto_dinheiro AND pgto_boleto=_o.pgto_boleto AND pgto_outros=_o.pgto_outros),sum(total_liquido),COALESCE(sum(total_liquido) FILTER(WHERE id<_s.id),0),COALESCE(sum(total_liquido) FILTER(WHERE id<=_s.id),0) INTO _dup,_total,_prior,_through FROM public.sales WHERE order_id=_s.order_id;
 IF NOT COALESCE(_dup,false) THEN RETURN to_jsonb(_s); END IF;
 IF _total=0 THEN
  SELECT count(*)::numeric,count(*) FILTER(WHERE id<_s.id)::numeric,count(*) FILTER(WHERE id<=_s.id)::numeric INTO _total,_prior,_through FROM public.sales WHERE order_id=_s.order_id;
 END IF;
 _pix:=round(_o.pgto_pix*_through/_total,2)-round(_o.pgto_pix*_prior/_total,2);
 _card:=round(_o.pgto_cartao*_through/_total,2)-round(_o.pgto_cartao*_prior/_total,2);
 _cash:=round(_o.pgto_dinheiro*_through/_total,2)-round(_o.pgto_dinheiro*_prior/_total,2);
 _bill:=round(_o.pgto_boleto*_through/_total,2)-round(_o.pgto_boleto*_prior/_total,2);
 _other:=round(_o.pgto_outros*_through/_total,2)-round(_o.pgto_outros*_prior/_total,2);
 RETURN to_jsonb(_s)||jsonb_build_object('payments_allocated',true,'pgto_pix',_pix,'pgto_cartao',_card,'pgto_dinheiro',_cash,'pgto_boleto',_bill,'pgto_outros',_other,'valor_pago',_pix+_card+_cash+_bill+_other,'troco',greatest(0,_pix+_card+_cash+_bill+_other-_s.total_liquido));
END $$;
REVOKE ALL ON FUNCTION public.get_sale_edit(uuid) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION public.get_sale_edit(uuid) TO authenticated;
DO $$
DECLARE _def text; _old text; _new text;
BEGIN
 SELECT pg_get_functiondef('public.edit_sale(uuid,jsonb)'::regprocedure) INTO _def;
 _def:=replace(_def,'_method text;','_method text; _allocated jsonb; _row jsonb;');
 _old:='SELECT * INTO _old FROM public.sales WHERE id=_sale_id FOR UPDATE;';
 _new:='IF _oid IS NOT NULL THEN
  PERFORM id FROM public.sales WHERE order_id=_oid ORDER BY id FOR UPDATE;
  SELECT jsonb_agg(public.get_sale_edit(id)) INTO _allocated FROM public.sales WHERE order_id=_oid;
  FOR _row IN SELECT value FROM jsonb_array_elements(_allocated) LOOP
   IF COALESCE((_row->>''payments_allocated'')::boolean,false) THEN
    UPDATE public.sales SET pgto_pix=(_row->>''pgto_pix'')::numeric,pgto_cartao=(_row->>''pgto_cartao'')::numeric,pgto_dinheiro=(_row->>''pgto_dinheiro'')::numeric,pgto_boleto=(_row->>''pgto_boleto'')::numeric,pgto_outros=(_row->>''pgto_outros'')::numeric,valor_pago=(_row->>''valor_pago'')::numeric,troco=(_row->>''troco'')::numeric WHERE id=(_row->>''id'')::uuid;
   END IF;
  END LOOP;
 END IF;
 SELECT * INTO _old FROM public.sales WHERE id=_sale_id FOR UPDATE;';
 IF position(_old IN _def)=0 THEN RAISE EXCEPTION 'Edit normalization anchor missing'; END IF;
 _def:=replace(_def,_old,_new);
 _def:=replace(_def,'END,updated_at=now() WHERE id=_sale_id','END WHERE id=_sale_id');
 _old:='_gross := round(_s.quantidade*_s.valor_unitario,2);';
 _new:='_s.valor_unitario:=round(_s.valor_unitario,2); _s.desconto:=round(_s.desconto,2);
 _s.pgto_pix:=round(_s.pgto_pix,2); _s.pgto_cartao:=round(_s.pgto_cartao,2); _s.pgto_dinheiro:=round(_s.pgto_dinheiro,2); _s.pgto_boleto:=round(_s.pgto_boleto,2); _s.pgto_outros:=round(_s.pgto_outros,2);
 _gross := round(_s.quantidade*_s.valor_unitario,2);';
 IF position(_old IN _def)=0 THEN RAISE EXCEPTION 'Edit rounding anchor missing'; END IF;
 _def:=replace(_def,_old,_new);
 EXECUTE _def;
 SELECT pg_get_functiondef('public.sales_stock_trigger()'::regprocedure) INTO _def;
 _old:='IF _pid IS NULL THEN _pid := public._create_stock_product';
 _new:='IF _pid IS NULL AND TG_OP=''UPDATE'' THEN RAISE EXCEPTION ''Código de barras não cadastrado. Cadastre o produto antes de corrigir a venda.''; END IF;
  IF _pid IS NULL THEN _pid := public._create_stock_product';
 IF position(_old IN _def)=0 THEN RAISE EXCEPTION 'Stock update anchor missing'; END IF;
 EXECUTE replace(_def,_old,_new);
END $$;