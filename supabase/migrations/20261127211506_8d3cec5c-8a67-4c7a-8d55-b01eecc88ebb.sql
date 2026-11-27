DROP FUNCTION IF EXISTS public.register_sale_movement(uuid, text, text, numeric);
CREATE FUNCTION public.register_sale_movement(_sale_id uuid, _barcode text, _product_name text, _quantidade numeric)
RETURNS void LANGUAGE sql SET search_path = public AS $$ SELECT NULL::void $$;

CREATE TYPE public.inventory_status AS ENUM ('ABERTA', 'EM_CONFERENCIA', 'FINALIZADA', 'CANCELADA');
CREATE TYPE public.inventory_type AS ENUM ('TOTAL', 'PARCIAL');

CREATE TABLE public.inventory_counts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  numero serial UNIQUE,
  status public.inventory_status NOT NULL DEFAULT 'ABERTA',
  tipo public.inventory_type,
  observacoes text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now(),
  created_by uuid,
  created_by_nome text NOT NULL DEFAULT '',
  finalized_at timestamptz,
  finalized_by uuid,
  finalized_by_nome text NOT NULL DEFAULT '',
  canceled_at timestamptz,
  canceled_by uuid,
  valor_antes numeric(14,2),
  valor_depois numeric(14,2),
  valor_divergencia numeric(14,2),
  total_itens integer,
  total_divergencias integer
);
GRANT SELECT ON public.inventory_counts TO authenticated;
GRANT ALL ON public.inventory_counts TO service_role;
CREATE INDEX idx_inventory_counts_created ON public.inventory_counts (created_at DESC);

CREATE TABLE public.inventory_count_entries (
  id uuid PRIMARY KEY,
  count_id uuid NOT NULL REFERENCES public.inventory_counts(id) ON DELETE CASCADE,
  product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,
  barcode text NOT NULL,
  quantidade numeric NOT NULL,
  tipo text NOT NULL DEFAULT 'LEITURA' CHECK (tipo IN ('LEITURA', 'AJUSTE', 'EXCLUSAO')),
  user_id uuid,
  user_nome text NOT NULL DEFAULT '',
  device_id text NOT NULL DEFAULT '',
  device_label text NOT NULL DEFAULT '',
  client_created_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON public.inventory_count_entries TO authenticated;
GRANT ALL ON public.inventory_count_entries TO service_role;
CREATE INDEX idx_inventory_entries_count ON public.inventory_count_entries (count_id, created_at);
CREATE INDEX idx_inventory_entries_barcode ON public.inventory_count_entries (count_id, barcode);
ALTER TABLE public.inventory_count_entries REPLICA IDENTITY FULL;

CREATE TABLE public.inventory_count_items (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  count_id uuid NOT NULL REFERENCES public.inventory_counts(id) ON DELETE CASCADE,
  product_id uuid REFERENCES public.products(id) ON DELETE SET NULL,
  barcode text NOT NULL,
  product_name text NOT NULL DEFAULT '',
  contado boolean NOT NULL DEFAULT true,
  a_identificar boolean NOT NULL DEFAULT false,
  saldo_sistema_no_fechamento numeric NOT NULL DEFAULT 0,
  quantidade_contada numeric NOT NULL DEFAULT 0,
  diferenca numeric NOT NULL DEFAULT 0,
  custo_medio numeric(14,4) NOT NULL DEFAULT 0,
  valor_diferenca numeric(14,2) NOT NULL DEFAULT 0,
  movement_id uuid,
  created_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT ON public.inventory_count_items TO authenticated;
GRANT ALL ON public.inventory_count_items TO service_role;
CREATE INDEX idx_inventory_items_count ON public.inventory_count_items (count_id);
CREATE INDEX idx_inventory_items_product ON public.inventory_count_items (product_id);

ALTER TABLE public.inventory_counts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_count_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.inventory_count_items ENABLE ROW LEVEL SECURITY;
CREATE POLICY "Active users read inventory_counts" ON public.inventory_counts FOR SELECT TO authenticated USING (public.is_active_user(auth.uid()));
CREATE POLICY "Active users read inventory_count_entries" ON public.inventory_count_entries FOR SELECT TO authenticated USING (public.is_active_user(auth.uid()));
CREATE POLICY "Active users read inventory_count_items" ON public.inventory_count_items FOR SELECT TO authenticated USING (public.is_active_user(auth.uid()));

ALTER PUBLICATION supabase_realtime ADD TABLE public.inventory_count_entries;
ALTER PUBLICATION supabase_realtime ADD TABLE public.inventory_counts;

CREATE OR REPLACE FUNCTION public.create_inventory_count(_observacoes text DEFAULT '')
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _id uuid;
BEGIN
  IF NOT public.is_active_user(auth.uid()) THEN RAISE EXCEPTION 'Usuário sem permissão'; END IF;
  INSERT INTO public.inventory_counts (observacoes, created_by, created_by_nome)
  VALUES (COALESCE(_observacoes, ''), auth.uid(), public.current_user_display_name()) RETURNING id INTO _id;
  RETURN _id;
END; $$;

CREATE OR REPLACE FUNCTION public.set_inventory_status(_count_id uuid, _status public.inventory_status)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _c public.inventory_counts%ROWTYPE;
BEGIN
  IF NOT public.is_active_user(auth.uid()) THEN RAISE EXCEPTION 'Usuário sem permissão'; END IF;
  IF _status NOT IN ('ABERTA', 'EM_CONFERENCIA') THEN RAISE EXCEPTION 'Use as funções de finalizar ou cancelar'; END IF;
  SELECT * INTO _c FROM public.inventory_counts WHERE id = _count_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Contagem não encontrada'; END IF;
  IF _c.status NOT IN ('ABERTA', 'EM_CONFERENCIA') THEN
    RAISE EXCEPTION 'Contagem % está % e não pode ser alterada', _c.numero, _c.status;
  END IF;
  UPDATE public.inventory_counts SET status = _status WHERE id = _count_id;
END; $$;

CREATE OR REPLACE FUNCTION public.register_count_entry(
  _id uuid, _count_id uuid, _barcode text, _quantidade numeric, _tipo text DEFAULT 'LEITURA',
  _device_id text DEFAULT '', _device_label text DEFAULT '', _client_created_at timestamptz DEFAULT NULL
)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _status public.inventory_status;
BEGIN
  IF NOT public.is_active_user(auth.uid()) THEN RAISE EXCEPTION 'Usuário sem permissão'; END IF;
  IF trim(COALESCE(_barcode, '')) = '' THEN RAISE EXCEPTION 'Código de barras vazio'; END IF;
  IF EXISTS (SELECT 1 FROM public.inventory_count_entries WHERE id = _id) THEN RETURN; END IF;
  SELECT status INTO _status FROM public.inventory_counts WHERE id = _count_id FOR SHARE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Contagem não encontrada'; END IF;
  IF _status NOT IN ('ABERTA', 'EM_CONFERENCIA') THEN
    RAISE EXCEPTION 'CONTAGEM_FECHADA: a contagem está % e não aceita lançamentos', _status;
  END IF;
  INSERT INTO public.inventory_count_entries (
    id, count_id, product_id, barcode, quantidade, tipo, user_id, user_nome, device_id, device_label, client_created_at
  ) VALUES (
    _id, _count_id, public.resolve_product(_barcode), trim(_barcode), _quantidade,
    COALESCE(NULLIF(_tipo, ''), 'LEITURA'), auth.uid(), public.current_user_display_name(),
    COALESCE(_device_id, ''), COALESCE(_device_label, ''), _client_created_at
  ) ON CONFLICT (id) DO NOTHING;
END; $$;

CREATE OR REPLACE FUNCTION public.get_inventory_conference(_count_id uuid, _tipo public.inventory_type DEFAULT 'PARCIAL')
RETURNS TABLE (
  product_id uuid, barcode text, product_name text, category text, a_identificar boolean,
  pendente_identificacao boolean, contado boolean, saldo_sistema numeric, quantidade_contada numeric,
  diferenca numeric, custo_medio numeric, valor_diferenca numeric, ajusta boolean, leituras bigint,
  ultimo_lancamento timestamptz
)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  WITH e AS (
    SELECT COALESCE(ce.product_id, public.resolve_product(ce.barcode)) AS pid,
           ce.barcode, ce.quantidade, ce.tipo, ce.created_at
    FROM public.inventory_count_entries ce
    WHERE ce.count_id = _count_id AND public.is_active_user(auth.uid())
  ),
  agg AS (
    SELECT pid, CASE WHEN pid IS NULL THEN barcode END AS unknown_barcode,
           min(barcode) AS any_barcode, sum(quantidade) AS qtd, count(*) AS leituras,
           max(created_at) AS ultimo, (array_agg(tipo ORDER BY created_at DESC))[1] AS ultimo_tipo
    FROM e GROUP BY pid, CASE WHEN pid IS NULL THEN barcode END
  ),
  counted AS (SELECT * FROM agg WHERE ultimo_tipo <> 'EXCLUSAO' OR qtd <> 0)
  SELECT p.id, p.barcode, p.product_name, p.category, false, p.pendente_identificacao,
         (c.pid IS NOT NULL), p.stock, COALESCE(c.qtd, 0),
         CASE WHEN c.pid IS NOT NULL OR _tipo = 'TOTAL' THEN COALESCE(c.qtd, 0) - p.stock ELSE 0 END,
         p.cost_avg,
         round(CASE WHEN c.pid IS NOT NULL OR _tipo = 'TOTAL' THEN (COALESCE(c.qtd, 0) - p.stock) * p.cost_avg ELSE 0 END, 2),
         (c.pid IS NOT NULL OR _tipo = 'TOTAL'), COALESCE(c.leituras, 0), c.ultimo
  FROM public.products p LEFT JOIN counted c ON c.pid = p.id
  WHERE public.is_active_user(auth.uid())
  UNION ALL
  SELECT NULL, c.unknown_barcode, 'PRODUTO A IDENTIFICAR', '', true, true, true,
         0, c.qtd, c.qtd, 0, 0, true, c.leituras, c.ultimo
  FROM counted c WHERE c.pid IS NULL
$$;

CREATE OR REPLACE FUNCTION public.finalize_inventory(_count_id uuid, _tipo public.inventory_type)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  _c public.inventory_counts%ROWTYPE; _r record; _pid uuid; _stock numeric; _cost numeric; _diff numeric;
  _mov_id uuid; _valor_antes numeric; _valor_depois numeric; _valor_div numeric := 0;
  _itens int := 0; _divs int := 0; _criados int := 0;
BEGIN
  IF NOT public.is_manager_or_admin(auth.uid()) THEN
    RAISE EXCEPTION 'Apenas administradores ou gerentes podem finalizar o inventário';
  END IF;
  IF _tipo IS NULL THEN RAISE EXCEPTION 'Informe o tipo de contagem (TOTAL ou PARCIAL)'; END IF;
  SELECT * INTO _c FROM public.inventory_counts WHERE id = _count_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Contagem não encontrada'; END IF;
  IF _c.status NOT IN ('ABERTA', 'EM_CONFERENCIA') THEN
    RAISE EXCEPTION 'CONTAGEM_FECHADA: a contagem % já está %', _c.numero, _c.status;
  END IF;
  IF EXISTS (SELECT 1 FROM public.get_inventory_conference(_count_id, _tipo) g WHERE g.contado AND g.quantidade_contada < 0) THEN
    RAISE EXCEPTION 'Há itens com quantidade contada negativa. Corrija antes de finalizar.';
  END IF;
  SELECT COALESCE(sum(greatest(stock, 0) * cost_avg), 0) INTO _valor_antes FROM public.products;
  FOR _r IN SELECT * FROM public.get_inventory_conference(_count_id, _tipo) g WHERE g.ajusta ORDER BY g.product_id NULLS LAST, g.barcode LOOP
    _pid := _r.product_id;
    IF _r.a_identificar THEN
      IF _r.quantidade_contada = 0 THEN CONTINUE; END IF;
      _pid := public.resolve_product(_r.barcode);
      IF _pid IS NULL THEN
        _pid := public._create_stock_product(_r.barcode, 'A IDENTIFICAR - ' || _r.barcode, 0, true);
        _criados := _criados + 1;
      END IF;
    END IF;
    SELECT stock, cost_avg INTO _stock, _cost FROM public.products WHERE id = _pid FOR UPDATE;
    _diff := _r.quantidade_contada - _stock;
    _mov_id := NULL;
    IF _diff <> 0 THEN
      SELECT (public._apply_stock_movement(_pid, 'AJUSTE_INVENTARIO', _diff, NULL, _count_id, 'inventory_count',
        'Inventário nº ' || _c.numero || ' (' || _tipo || ')')).id INTO _mov_id;
      _divs := _divs + 1;
      _valor_div := _valor_div + round(_diff * _cost, 2);
    END IF;
    INSERT INTO public.inventory_count_items (
      count_id, product_id, barcode, product_name, contado, a_identificar,
      saldo_sistema_no_fechamento, quantidade_contada, diferenca, custo_medio, valor_diferenca, movement_id
    )
    SELECT _count_id, p.id, p.barcode, p.product_name, _r.contado, _r.a_identificar,
           _stock, _r.quantidade_contada, _diff, _cost, round(_diff * _cost, 2), _mov_id
    FROM public.products p WHERE p.id = _pid;
    IF _r.contado THEN _itens := _itens + 1; END IF;
  END LOOP;
  SELECT COALESCE(sum(greatest(stock, 0) * cost_avg), 0) INTO _valor_depois FROM public.products;
  UPDATE public.inventory_counts
  SET status = 'FINALIZADA', tipo = _tipo, finalized_at = now(), finalized_by = auth.uid(),
      finalized_by_nome = public.current_user_display_name(),
      valor_antes = round(_valor_antes, 2), valor_depois = round(_valor_depois, 2),
      valor_divergencia = round(_valor_div, 2), total_itens = _itens, total_divergencias = _divs
  WHERE id = _count_id;
  RETURN jsonb_build_object('itens', _itens, 'divergencias', _divs, 'produtos_criados', _criados,
    'valor_antes', round(_valor_antes, 2), 'valor_depois', round(_valor_depois, 2), 'valor_divergencia', round(_valor_div, 2));
END; $$;

CREATE OR REPLACE FUNCTION public.cancel_inventory(_count_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _c public.inventory_counts%ROWTYPE;
BEGIN
  IF NOT public.is_manager_or_admin(auth.uid()) THEN
    RAISE EXCEPTION 'Apenas administradores ou gerentes podem cancelar o inventário';
  END IF;
  SELECT * INTO _c FROM public.inventory_counts WHERE id = _count_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Contagem não encontrada'; END IF;
  IF _c.status NOT IN ('ABERTA', 'EM_CONFERENCIA') THEN
    RAISE EXCEPTION 'CONTAGEM_FECHADA: a contagem % já está %', _c.numero, _c.status;
  END IF;
  UPDATE public.inventory_counts SET status = 'CANCELADA', canceled_at = now(), canceled_by = auth.uid() WHERE id = _count_id;
END; $$;

CREATE OR REPLACE VIEW public.inventory_counts_summary WITH (security_invoker = true) AS
SELECT c.*, COALESCE(s.itens_contados, 0) AS itens_contados, COALESCE(s.lancamentos, 0) AS lancamentos
FROM public.inventory_counts c
LEFT JOIN (
  SELECT count_id, count(DISTINCT COALESCE(product_id::text, barcode)) AS itens_contados, count(*) AS lancamentos
  FROM public.inventory_count_entries GROUP BY count_id
) s ON s.count_id = c.id;
GRANT SELECT ON public.inventory_counts_summary TO authenticated;
GRANT ALL ON public.inventory_counts_summary TO service_role;

CREATE OR REPLACE FUNCTION public.protect_closed_inventory()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
DECLARE _status public.inventory_status;
BEGIN
  IF TG_TABLE_NAME = 'inventory_counts' THEN
    IF OLD.status IN ('FINALIZADA', 'CANCELADA') THEN
      RAISE EXCEPTION 'Contagem % está % e é somente leitura', OLD.numero, OLD.status;
    END IF;
    RETURN COALESCE(NEW, OLD);
  END IF;
  SELECT status INTO _status FROM public.inventory_counts WHERE id = COALESCE(NEW.count_id, OLD.count_id);
  IF _status IN ('FINALIZADA', 'CANCELADA') THEN RAISE EXCEPTION 'Contagem % é somente leitura', _status; END IF;
  RETURN COALESCE(NEW, OLD);
END; $$;

CREATE TRIGGER trg_inventory_counts_readonly BEFORE UPDATE OR DELETE ON public.inventory_counts
  FOR EACH ROW EXECUTE FUNCTION public.protect_closed_inventory();
CREATE TRIGGER trg_inventory_entries_readonly BEFORE INSERT OR UPDATE OR DELETE ON public.inventory_count_entries
  FOR EACH ROW EXECUTE FUNCTION public.protect_closed_inventory();

CREATE OR REPLACE FUNCTION public.identify_product(_product_id uuid, _product_name text, _category text, _price numeric, _cost numeric)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _p public.products%ROWTYPE;
BEGIN
  IF NOT public.is_manager_or_admin(auth.uid()) THEN
    RAISE EXCEPTION 'Apenas administradores ou gerentes podem identificar produtos';
  END IF;
  IF trim(COALESCE(_product_name, '')) = '' THEN RAISE EXCEPTION 'Informe o nome do produto'; END IF;
  SELECT * INTO _p FROM public.products WHERE id = _product_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Produto não encontrado'; END IF;
  UPDATE public.products
  SET product_name = trim(_product_name), category = COALESCE(trim(_category), ''),
      price = COALESCE(_price, price), cost_avg = round(COALESCE(_cost, cost_avg), 4), pendente_identificacao = false
  WHERE id = _product_id;
  IF round(COALESCE(_cost, _p.cost_avg), 4) <> _p.cost_avg THEN
    INSERT INTO public.stock_movements (
      movement_type, product_id, barcode, product_name, quantidade, custo_unitario,
      saldo_anterior, estoque_apos, custo_medio_anterior, custo_medio_apos,
      reference_id, reference_type, observacoes, usuario_id, usuario_nome
    ) VALUES (
      'AJUSTE_MANUAL', _product_id, _p.barcode, trim(_product_name), 0, round(_cost, 4),
      _p.stock, _p.stock, _p.cost_avg, round(_cost, 4),
      _product_id, 'identify_product', 'Custo informado na identificação do produto',
      auth.uid(), public.current_user_display_name()
    );
  END IF;
END; $$;

CREATE OR REPLACE FUNCTION public.merge_products(_source_id uuid, _target_id uuid)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _s public.products%ROWTYPE; _t public.products%ROWTYPE; _new_cost numeric; _mov_id uuid;
BEGIN
  IF NOT public.is_manager_or_admin(auth.uid()) THEN
    RAISE EXCEPTION 'Apenas administradores ou gerentes podem mesclar produtos';
  END IF;
  IF _source_id = _target_id THEN RAISE EXCEPTION 'Escolha produtos diferentes'; END IF;
  PERFORM 1 FROM public.products WHERE id IN (_source_id, _target_id) ORDER BY id FOR UPDATE;
  SELECT * INTO _s FROM public.products WHERE id = _source_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Produto de origem não encontrado'; END IF;
  SELECT * INTO _t FROM public.products WHERE id = _target_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Produto de destino não encontrado'; END IF;
  UPDATE public.stock_movements SET product_id = _target_id,
    observacoes = trim(observacoes || ' [mesclado de ' || _s.barcode || ']') WHERE product_id = _source_id;
  UPDATE public.purchase_items SET product_id = _target_id WHERE product_id = _source_id;
  UPDATE public.inventory_count_items SET product_id = _target_id WHERE product_id = _source_id;
  UPDATE public.inventory_count_entries e SET product_id = _target_id FROM public.inventory_counts c
  WHERE e.count_id = c.id AND e.product_id = _source_id AND c.status IN ('ABERTA', 'EM_CONFERENCIA');
  UPDATE public.product_barcodes SET product_id = _target_id WHERE product_id = _source_id;
  PERFORM set_config('app.stock_ctx', 'on', true);
  DELETE FROM public.products WHERE id = _source_id;
  PERFORM set_config('app.stock_ctx', 'off', true);
  INSERT INTO public.product_barcodes (product_id, barcode, created_by) VALUES (_target_id, _s.barcode, auth.uid())
  ON CONFLICT (barcode) DO NOTHING;
  IF _s.stock <> 0 THEN
    SELECT (public._apply_stock_movement(_target_id, 'MESCLAGEM', _s.stock, _s.cost_avg, _source_id, 'product_merge',
      'Saldo transferido de ' || _s.barcode || ' (' || _s.product_name || ')')).id INTO _mov_id;
    IF _s.cost_avg > 0 AND _t.stock > 0 AND _s.stock > 0 THEN
      _new_cost := round((_t.stock * _t.cost_avg + _s.stock * _s.cost_avg) / (_t.stock + _s.stock), 4);
    ELSIF _s.cost_avg > 0 AND _t.stock <= 0 AND _t.cost_avg = 0 THEN
      _new_cost := _s.cost_avg;
    END IF;
    IF _new_cost IS NOT NULL AND _new_cost <> _t.cost_avg THEN
      PERFORM set_config('app.stock_ctx', 'on', true);
      UPDATE public.products SET cost_avg = _new_cost WHERE id = _target_id;
      PERFORM set_config('app.stock_ctx', 'off', true);
      UPDATE public.stock_movements SET custo_medio_apos = _new_cost WHERE id = _mov_id;
    END IF;
  END IF;
END; $$;

CREATE OR REPLACE FUNCTION public.preview_initial_avg_cost()
RETURNS TABLE (product_id uuid, barcode text, product_name text, saldo_atual numeric, custo_atual numeric,
  custo_calculado numeric, media_simples numeric, qtd_entradas bigint, qtd_comprada numeric, diferenca numeric)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE _p record; _ev record; _saldo numeric; _custo numeric;
BEGIN
  IF NOT public.is_admin(auth.uid()) THEN
    RAISE EXCEPTION 'Apenas administradores podem calcular o custo médio inicial';
  END IF;
  FOR _p IN
    SELECT pr.id, pr.barcode, pr.product_name, pr.stock, pr.cost_avg, count(pi.id) AS n, sum(pi.quantidade) AS q,
           sum(pi.quantidade * pi.valor_custo) / NULLIF(sum(pi.quantidade), 0) AS media
    FROM public.products pr
    JOIN public.purchase_items pi ON COALESCE(pi.product_id, public.resolve_product(pi.barcode)) = pr.id
    JOIN public.purchase_entries pe ON pe.id = pi.entry_id AND pe.status <> 'ESTORNADA'
    WHERE pi.quantidade > 0 GROUP BY pr.id
  LOOP
    _saldo := 0; _custo := 0;
    FOR _ev IN
      SELECT * FROM (
        SELECT pi.created_at AS dt, pi.quantidade AS qtd, pi.valor_custo AS custo, 1 AS ord
        FROM public.purchase_items pi
        JOIN public.purchase_entries pe ON pe.id = pi.entry_id AND pe.status <> 'ESTORNADA'
        WHERE COALESCE(pi.product_id, public.resolve_product(pi.barcode)) = _p.id AND pi.quantidade > 0
        UNION ALL
        SELECT s.created_at, -s.quantidade, NULL, 2 FROM public.sales s
        WHERE s.status = 'ATIVA' AND public.resolve_product(s.barcode) = _p.id
      ) ev ORDER BY dt, ord
    LOOP
      IF _ev.qtd > 0 THEN
        IF _saldo <= 0 THEN _custo := _ev.custo;
        ELSE _custo := (_saldo * _custo + _ev.qtd * _ev.custo) / (_saldo + _ev.qtd);
        END IF;
      END IF;
      _saldo := _saldo + _ev.qtd;
    END LOOP;
    product_id := _p.id; barcode := _p.barcode; product_name := _p.product_name;
    saldo_atual := _p.stock; custo_atual := _p.cost_avg; custo_calculado := round(_custo, 4);
    media_simples := round(COALESCE(_p.media, 0), 4); qtd_entradas := _p.n; qtd_comprada := _p.q;
    diferenca := round(_custo - _p.cost_avg, 4);
    RETURN NEXT;
  END LOOP;
END; $$;

CREATE OR REPLACE FUNCTION public.apply_initial_avg_cost(_product_ids uuid[])
RETURNS integer LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE _r record; _n integer := 0;
BEGIN
  IF NOT public.is_admin(auth.uid()) THEN
    RAISE EXCEPTION 'Apenas administradores podem gravar o custo médio inicial';
  END IF;
  FOR _r IN SELECT pv.* FROM public.preview_initial_avg_cost() pv
    WHERE pv.product_id = ANY (_product_ids) AND pv.custo_calculado <> pv.custo_atual
  LOOP
    PERFORM 1 FROM public.products WHERE id = _r.product_id FOR UPDATE;
    PERFORM set_config('app.stock_ctx', 'on', true);
    UPDATE public.products SET cost_avg = _r.custo_calculado WHERE id = _r.product_id;
    PERFORM set_config('app.stock_ctx', 'off', true);
    INSERT INTO public.stock_movements (
      movement_type, product_id, barcode, product_name, quantidade, custo_unitario,
      saldo_anterior, estoque_apos, custo_medio_anterior, custo_medio_apos,
      reference_type, observacoes, usuario_id, usuario_nome
    ) VALUES (
      'AJUSTE_MANUAL', _r.product_id, _r.barcode, _r.product_name, 0, _r.custo_calculado,
      _r.saldo_atual, _r.saldo_atual, _r.custo_atual, _r.custo_calculado,
      'initial_avg_cost', 'Custo médio inicial recalculado pelo histórico de notas',
      auth.uid(), public.current_user_display_name()
    );
    _n := _n + 1;
  END LOOP;
  RETURN _n;
END; $$;

REVOKE EXECUTE ON FUNCTION public.create_inventory_count(text) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.set_inventory_status(uuid, public.inventory_status) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.register_count_entry(uuid, uuid, text, numeric, text, text, text, timestamptz) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.get_inventory_conference(uuid, public.inventory_type) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.finalize_inventory(uuid, public.inventory_type) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.cancel_inventory(uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.identify_product(uuid, text, text, numeric, numeric) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.merge_products(uuid, uuid) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.preview_initial_avg_cost() FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.apply_initial_avg_cost(uuid[]) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.protect_closed_inventory() FROM PUBLIC, anon, authenticated;