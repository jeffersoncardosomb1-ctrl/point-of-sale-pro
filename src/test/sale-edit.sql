-- Integration checks run in a subtransaction; all fixture writes are rolled back.
DO $$
DECLARE _admin uuid; _p1 uuid; _p2 uuid; _sale uuid; _order uuid; _result jsonb; _stock numeric; _before bigint;
BEGIN
 SELECT p.id INTO _admin FROM public.profiles p JOIN public.user_roles r ON r.user_id=p.id WHERE r.role='admin' AND p.is_active=true LIMIT 1;
 IF _admin IS NULL THEN RAISE EXCEPTION 'Active admin required for integration checks'; END IF;
 BEGIN
  PERFORM set_config('request.jwt.claim.sub',_admin::text,true);
  INSERT INTO public.products(barcode,product_name,price) VALUES('TEST-EDIT-'||gen_random_uuid(),'Teste edição A',10) RETURNING id INTO _p1;
  INSERT INTO public.products(barcode,product_name,price) VALUES('TEST-EDIT-'||gen_random_uuid(),'Teste edição B',10) RETURNING id INTO _p2;
  PERFORM public._apply_stock_movement(_p1,'ENTRADA_NOTA',10,2,NULL,'test','Teste reversível');
  PERFORM public._apply_stock_movement(_p2,'ENTRADA_NOTA',10,4,NULL,'test','Teste reversível');
  SELECT public.create_order(jsonb_build_object('vendedor','Teste','forma_pagamento','PIX','total_bruto',30,'total_liquido',30,'valor_pago',30,'pgto_pix',30),jsonb_build_array(jsonb_build_object('barcode',(SELECT barcode FROM public.products WHERE id=_p1),'product_name','Teste edição A','quantidade',2,'valor_unitario',10,'total_bruto',20,'total_liquido',20,'valor_pago',20),jsonb_build_object('barcode',(SELECT barcode FROM public.products WHERE id=_p1),'product_name','Teste edição A','quantidade',1,'valor_unitario',10,'total_bruto',10,'total_liquido',10,'valor_pago',10))) INTO _result;
  _order:=(_result->'order'->>'id')::uuid; _sale:=(_result->'items'->0->>'id')::uuid;
  PERFORM public.edit_sale(_sale,'{"quantidade":3,"valor_unitario":10,"desconto":5,"pgto_pix":10,"pgto_cartao":0,"pgto_dinheiro":15,"pgto_boleto":0,"pgto_outros":0}'::jsonb);
  IF (SELECT stock FROM public.products WHERE id=_p1)<>6 THEN RAISE EXCEPTION 'Quantity correction stock failed'; END IF;
  IF (SELECT total_cost FROM public.sales WHERE id=_sale)<>6 THEN RAISE EXCEPTION 'Cost correction failed'; END IF;
  IF (SELECT total_liquido FROM public.orders WHERE id=_order)<>35 THEN RAISE EXCEPTION 'Order total correction failed'; END IF;
  IF (SELECT pgto_pix FROM public.orders WHERE id=_order)<>20 OR (SELECT pgto_dinheiro FROM public.orders WHERE id=_order)<>15 THEN RAISE EXCEPTION 'Duplicated payment normalization failed'; END IF;
  BEGIN
   PERFORM public.edit_sale(_sale,'{"barcode":"UNKNOWN-EDIT-TEST"}'::jsonb);
   RAISE EXCEPTION 'Expected unknown barcode rejection';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE 'Código de barras não cadastrado%' THEN RAISE; END IF; END;
  PERFORM public.edit_sale(_sale,jsonb_build_object('barcode',(SELECT barcode FROM public.products WHERE id=_p2),'product_name','Teste edição B'));
  IF (SELECT stock FROM public.products WHERE id=_p1)<>9 OR (SELECT stock FROM public.products WHERE id=_p2)<>7 THEN RAISE EXCEPTION 'Product correction stock failed'; END IF;
  IF (SELECT total_cost FROM public.sales WHERE id=_sale)<>12 THEN RAISE EXCEPTION 'New product cost failed'; END IF;
  SELECT count(*) INTO _before FROM public.stock_movements WHERE reference_id=_sale;
  PERFORM public.edit_sale(_sale,'{"observacoes":"Correção sem movimento"}'::jsonb);
  IF (SELECT count(*) FROM public.stock_movements WHERE reference_id=_sale)<>_before THEN RAISE EXCEPTION 'Financial-only correction moved stock'; END IF;
  PERFORM public.edit_sale(_sale,'{"status":"CANCELADA","cancel_motivo":"Teste"}'::jsonb);
  IF (SELECT stock FROM public.products WHERE id=_p2)<>10 THEN RAISE EXCEPTION 'Cancellation failed'; END IF;
  PERFORM public.edit_sale(_sale,'{"status":"ATIVA"}'::jsonb);
  IF (SELECT stock FROM public.products WHERE id=_p2)<>7 THEN RAISE EXCEPTION 'Reactivation failed'; END IF;
  PERFORM public.edit_sale(_sale,'{"status":"CANCELADA","cancel_motivo":"Teste novamente"}'::jsonb);
  IF (SELECT stock FROM public.products WHERE id=_p2)<>10 THEN RAISE EXCEPTION 'Repeated cancellation failed'; END IF;
  BEGIN
   PERFORM public.edit_sale(_sale,'{"pgto_pix":0,"pgto_dinheiro":0}'::jsonb);
   RAISE EXCEPTION 'Expected underpayment rejection';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE 'A soma dos pagamentos%' THEN RAISE; END IF; END;
  PERFORM set_config('request.jwt.claim.sub','00000000-0000-0000-0000-000000000000',true);
  BEGIN
   PERFORM public.edit_sale(_sale,'{"observacoes":"Não permitido"}'::jsonb);
   RAISE EXCEPTION 'Expected non-admin rejection';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM NOT LIKE 'Apenas administradores ativos%' THEN RAISE; END IF; END;
  RAISE EXCEPTION USING ERRCODE='ZX001',MESSAGE='Rollback successful test fixtures';
 EXCEPTION WHEN SQLSTATE 'ZX001' THEN NULL;
 END;
END $$;
