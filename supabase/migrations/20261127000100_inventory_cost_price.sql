-- =====================================================================
-- Inventário: saldo contado valorizado com o custo e o preço de venda do cadastro
--
-- Ao salvar a contagem de um produto (e ao zerar não contados no TOTAL), o item
-- da contagem guarda, a partir do cadastro do produto (products):
--   custo_medio        = products.cost_avg  (custo vigente, não é alterado)
--   preco_venda        = products.price     (preço de venda vigente, não é alterado)
--   saldo_apos         = saldo do produto após o ajuste
--   valor_custo_saldo  = saldo_apos × custo
--   valor_venda_saldo  = saldo_apos × preço de venda
-- =====================================================================

ALTER TABLE public.inventory_count_items
  ADD COLUMN IF NOT EXISTS preco_venda numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS saldo_apos numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS valor_custo_saldo numeric NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS valor_venda_saldo numeric NOT NULL DEFAULT 0;

-- Preenche com o cadastro sempre que o item é gravado (salvar ou zerar no TOTAL;
-- toda gravação define saved_at).
-- Roda depois do ajuste de estoque, então products.stock já é o saldo novo.
CREATE OR REPLACE FUNCTION public.inventory_item_valuation_trigger()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _p public.products%ROWTYPE;
BEGIN
  IF NEW.product_id IS NULL THEN
    RETURN NEW;
  END IF;
  SELECT * INTO _p FROM public.products WHERE id = NEW.product_id;
  IF NOT FOUND THEN
    RETURN NEW;
  END IF;
  NEW.custo_medio := COALESCE(_p.cost_avg, 0);
  NEW.preco_venda := COALESCE(_p.price, 0);
  NEW.saldo_apos := COALESCE(_p.stock, 0);
  NEW.valor_custo_saldo := round(greatest(NEW.saldo_apos, 0) * NEW.custo_medio, 2);
  NEW.valor_venda_saldo := round(greatest(NEW.saldo_apos, 0) * NEW.preco_venda, 2);
  RETURN NEW;
END;
$$;
REVOKE EXECUTE ON FUNCTION public.inventory_item_valuation_trigger() FROM PUBLIC, anon, authenticated;

-- Itens já gravados: saldo após o ajuste e preço atual do cadastro
UPDATE public.inventory_count_items i
SET preco_venda = p.price,
    saldo_apos = i.saldo_sistema_no_fechamento + i.diferenca,
    valor_custo_saldo = round(greatest(i.saldo_sistema_no_fechamento + i.diferenca, 0) * i.custo_medio, 2),
    valor_venda_saldo = round(greatest(i.saldo_sistema_no_fechamento + i.diferenca, 0) * p.price, 2)
FROM public.products p
WHERE p.id = i.product_id;

DROP TRIGGER IF EXISTS trg_inventory_item_valuation ON public.inventory_count_items;
CREATE TRIGGER trg_inventory_item_valuation
  BEFORE INSERT OR UPDATE OF saved_at ON public.inventory_count_items
  FOR EACH ROW EXECUTE FUNCTION public.inventory_item_valuation_trigger();


-- ---------------------------------------------------------------------
-- Salvar: devolve também custo, preço de venda e o saldo valorizado
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.save_count_item(_count_id uuid, _barcode text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  _c public.inventory_counts%ROWTYPE;
  _pid uuid;
  _created boolean := false;
  _r record;
  _stock numeric;
  _cost numeric;
  _novo numeric;
  _diff numeric;
  _mov_id uuid;
  _nome text;
  _price numeric;
  _saldo numeric;
BEGIN
  IF NOT public.is_active_user(auth.uid()) THEN
    RAISE EXCEPTION 'Usuário sem permissão';
  END IF;
  IF trim(COALESCE(_barcode, '')) = '' THEN
    RAISE EXCEPTION 'Código de barras vazio';
  END IF;

  SELECT * INTO _c FROM public.inventory_counts WHERE id = _count_id FOR SHARE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Contagem não encontrada';
  END IF;
  IF _c.status NOT IN ('ABERTA', 'EM_CONFERENCIA') THEN
    RAISE EXCEPTION 'CONTAGEM_FECHADA: a contagem % já está %', _c.numero, _c.status;
  END IF;

  _pid := public.resolve_product(_barcode);
  PERFORM public._count_item_lock(_count_id, _pid, _barcode);

  SELECT * INTO _r FROM public._inventory_open_rounds(_count_id) o
  WHERE (_pid IS NOT NULL AND o.pid = _pid) OR (_pid IS NULL AND o.pid IS NULL AND o.barcode = trim(_barcode));
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Nenhuma leitura pendente deste produto para salvar';
  END IF;
  IF _r.qtd < 0 THEN
    RAISE EXCEPTION 'Quantidade contada negativa (%). Corrija antes de salvar.', _r.qtd;
  END IF;

  -- Código não cadastrado: cria o produto pendente de identificação
  IF _pid IS NULL THEN
    _pid := public._create_stock_product(trim(_barcode), 'A IDENTIFICAR - ' || trim(_barcode), 0, true);
    _created := true;
  END IF;

  SELECT stock, cost_avg, price, product_name INTO _stock, _cost, _price, _nome
  FROM public.products WHERE id = _pid FOR UPDATE;

  _novo := _r.qtd + _r.movimentos_durante;
  _diff := _novo - _stock;

  IF _diff <> 0 THEN
    SELECT (public._apply_stock_movement(
      _pid, 'AJUSTE_INVENTARIO', _diff, NULL, _count_id, 'inventory_count',
      'Inventário nº ' || _c.numero || ' — contado ' || _r.qtd ||
      CASE WHEN _r.movimentos_durante <> 0 THEN ', movimentado durante a contagem ' || _r.movimentos_durante ELSE '' END
    )).id INTO _mov_id;
  END IF;

  INSERT INTO public.inventory_count_items AS i (
    count_id, product_id, barcode, product_name, contado, a_identificar, status,
    saldo_sistema_no_fechamento, quantidade_contada, diferenca, custo_medio, valor_diferenca,
    movement_id, rodada_inicio, movimentos_durante, saved_at, saved_by, saved_by_nome, updated_at
  )
  SELECT _count_id, p.id, p.barcode, p.product_name, true, _created OR p.pendente_identificacao, 'SALVO',
         _stock, _r.qtd, _diff, _cost, round(_diff * _cost, 2),
         _mov_id, _r.inicio, _r.movimentos_durante, now(), auth.uid(), public.current_user_display_name(), now()
  FROM public.products p WHERE p.id = _pid
  ON CONFLICT (count_id, product_id) WHERE product_id IS NOT NULL DO UPDATE SET
    product_name = EXCLUDED.product_name,
    contado = true,
    status = 'SALVO',
    saldo_sistema_no_fechamento = EXCLUDED.saldo_sistema_no_fechamento,
    quantidade_contada = EXCLUDED.quantidade_contada,
    diferenca = i.diferenca + EXCLUDED.diferenca,
    custo_medio = EXCLUDED.custo_medio,
    valor_diferenca = i.valor_diferenca + EXCLUDED.valor_diferenca,
    movement_id = COALESCE(EXCLUDED.movement_id, i.movement_id),
    rodada_inicio = EXCLUDED.rodada_inicio,
    movimentos_durante = EXCLUDED.movimentos_durante,
    saved_at = EXCLUDED.saved_at,
    saved_by = EXCLUDED.saved_by,
    saved_by_nome = EXCLUDED.saved_by_nome,
    updated_at = now();

  -- Marcador que fecha a rodada (novas leituras = recontagem)
  INSERT INTO public.inventory_count_entries (
    id, count_id, product_id, barcode, quantidade, tipo, user_id, user_nome, created_at
  ) VALUES (
    gen_random_uuid(), _count_id, _pid, trim(_barcode), 0, 'SALVO', auth.uid(),
    public.current_user_display_name(), clock_timestamp()
  );

  SELECT stock INTO _saldo FROM public.products WHERE id = _pid;

  RETURN jsonb_build_object(
    'product_id', _pid,
    'product_name', _nome,
    'produto_criado', _created,
    'contado', _r.qtd,
    'movimentos_durante', _r.movimentos_durante,
    'saldo_anterior', _stock,
    'saldo_novo', _novo,
    'diferenca', _diff,
    'valor_diferenca', round(_diff * _cost, 2),
    'custo_unitario', _cost,
    'preco_venda', _price,
    'valor_custo_saldo', round(greatest(_saldo, 0) * _cost, 2),
    'valor_venda_saldo', round(greatest(_saldo, 0) * _price, 2)
  );
END;
$$;

-- ---------------------------------------------------------------------
-- Conferência: inclui o preço de venda do cadastro
-- ---------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.get_inventory_conference(uuid, public.inventory_type);
CREATE FUNCTION public.get_inventory_conference(_count_id uuid, _tipo public.inventory_type DEFAULT 'PARCIAL')
RETURNS TABLE (
  product_id uuid,
  barcode text,
  product_name text,
  category text,
  a_identificar boolean,
  pendente_identificacao boolean,
  situacao text,             -- SALVO | CONTANDO | NAO_CONTADO
  salvo boolean,
  contando boolean,
  saldo_sistema numeric,
  quantidade_contada numeric, -- rodada aberta (contando) ou última quantidade salva
  quantidade_salva numeric,
  movimentos_durante numeric,
  diferenca numeric,          -- salvo: ajuste já aplicado; contando/encerramento: ajuste previsto
  custo_medio numeric,
  preco_venda numeric,
  valor_diferenca numeric,
  ajusta boolean,             -- ainda vai alterar o estoque (salvar pendente ou zerar no TOTAL)
  leituras bigint,
  ultimo_lancamento timestamptz,
  saved_at timestamptz,
  saved_by_nome text
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  WITH o AS (SELECT * FROM public._inventory_open_rounds(_count_id)),
  i AS (SELECT * FROM public.inventory_count_items WHERE count_id = _count_id AND status = 'SALVO')
  SELECT p.id, p.barcode, p.product_name, p.category, false, p.pendente_identificacao,
         CASE WHEN o.pid IS NOT NULL THEN 'CONTANDO' WHEN i.id IS NOT NULL THEN 'SALVO' ELSE 'NAO_CONTADO' END,
         i.id IS NOT NULL,
         o.pid IS NOT NULL,
         p.stock,
         COALESCE(o.qtd, i.quantidade_contada, 0),
         i.quantidade_contada,
         COALESCE(o.movimentos_durante, i.movimentos_durante, 0),
         CASE
           WHEN o.pid IS NOT NULL THEN o.qtd + o.movimentos_durante - p.stock
           WHEN i.id IS NOT NULL THEN i.diferenca
           WHEN _tipo = 'TOTAL' THEN -p.stock
           ELSE 0
         END,
         p.cost_avg,
         p.price,
         round(CASE
           WHEN o.pid IS NOT NULL THEN (o.qtd + o.movimentos_durante - p.stock) * p.cost_avg
           WHEN i.id IS NOT NULL THEN i.valor_diferenca
           WHEN _tipo = 'TOTAL' THEN -p.stock * p.cost_avg
           ELSE 0
         END, 2),
         (o.pid IS NOT NULL AND o.qtd + o.movimentos_durante <> p.stock)
           OR (o.pid IS NULL AND i.id IS NULL AND _tipo = 'TOTAL' AND p.stock <> 0),
         COALESCE(o.leituras, 0),
         o.ultimo,
         i.saved_at,
         i.saved_by_nome
  FROM public.products p
  LEFT JOIN o ON o.pid = p.id
  LEFT JOIN i ON i.product_id = p.id
  WHERE public.is_active_user(auth.uid())
  UNION ALL
  SELECT NULL, o.barcode, 'PRODUTO A IDENTIFICAR', '', true, true, 'CONTANDO', false, true,
         0, o.qtd, NULL, 0, o.qtd, 0, 0, 0, true, o.leituras, o.ultimo, NULL, NULL
  FROM o
  WHERE o.pid IS NULL AND public.is_active_user(auth.uid())
$$;

