CREATE OR REPLACE FUNCTION public.get_sale_edit(_sale_id uuid) RETURNS jsonb LANGUAGE plpgsql SECURITY INVOKER SET search_path=public AS $$
DECLARE _s public.sales%ROWTYPE; _o public.orders%ROWTYPE; _dup boolean; _total numeric; _prior numeric; _through numeric; _pix numeric; _card numeric; _cash numeric; _bill numeric; _other numeric; _edge numeric;
BEGIN
 IF auth.uid() IS NULL OR NOT public.is_active_user(auth.uid()) OR NOT public.is_admin(auth.uid()) THEN RAISE EXCEPTION 'Apenas administradores ativos podem editar vendas'; END IF;
 SELECT * INTO _s FROM public.sales WHERE id=_sale_id;
 IF NOT FOUND THEN RAISE EXCEPTION 'Venda não encontrada'; END IF;
 IF _s.order_id IS NULL THEN RETURN to_jsonb(_s); END IF;
 SELECT * INTO _o FROM public.orders WHERE id=_s.order_id;
 SELECT count(*)>1 AND bool_and(pgto_pix=_o.pgto_pix AND pgto_cartao=_o.pgto_cartao AND pgto_dinheiro=_o.pgto_dinheiro AND pgto_boleto=_o.pgto_boleto AND pgto_outros=_o.pgto_outros),sum(total_liquido),COALESCE(sum(total_liquido) FILTER(WHERE id<_s.id),0),COALESCE(sum(total_liquido) FILTER(WHERE id<=_s.id),0) INTO _dup,_total,_prior,_through FROM public.sales WHERE order_id=_s.order_id;
 IF NOT COALESCE(_dup,false) THEN RETURN to_jsonb(_s); END IF;
 -- Partition the receipt into item intervals, with cash last so any change is cash-backed.
 IF NOT EXISTS(SELECT 1 FROM public.sales WHERE order_id=_s.order_id AND id>_s.id) THEN _through:=greatest(_through,_o.pgto_pix+_o.pgto_cartao+_o.pgto_boleto+_o.pgto_outros+_o.pgto_dinheiro); END IF;
 _pix:=greatest(0,least(_through,_o.pgto_pix)-_prior);
 _edge:=_o.pgto_pix;
 _card:=greatest(0,least(_through,_edge+_o.pgto_cartao)-greatest(_prior,_edge));
 _edge:=_edge+_o.pgto_cartao;
 _bill:=greatest(0,least(_through,_edge+_o.pgto_boleto)-greatest(_prior,_edge));
 _edge:=_edge+_o.pgto_boleto;
 _other:=greatest(0,least(_through,_edge+_o.pgto_outros)-greatest(_prior,_edge));
 _edge:=_edge+_o.pgto_outros;
 _cash:=greatest(0,least(_through,_edge+_o.pgto_dinheiro)-greatest(_prior,_edge));
 RETURN to_jsonb(_s)||jsonb_build_object('payments_allocated',true,'pgto_pix',_pix,'pgto_cartao',_card,'pgto_dinheiro',_cash,'pgto_boleto',_bill,'pgto_outros',_other,'valor_pago',_pix+_card+_cash+_bill+_other,'troco',greatest(0,_pix+_card+cash+_bill+_other-_s.total_liquido));
END $$;