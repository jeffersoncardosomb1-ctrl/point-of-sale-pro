ALTER FUNCTION public._count_item_lock(uuid, uuid, text) SET search_path = public;
REVOKE ALL ON FUNCTION public._count_item_lock(uuid, uuid, text) FROM PUBLIC, anon, authenticated;
REVOKE EXECUTE ON FUNCTION public.get_inventory_conference(uuid, public.inventory_type) FROM PUBLIC, anon;
REVOKE EXECUTE ON FUNCTION public.save_count_item(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_inventory_conference(uuid, public.inventory_type) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.save_count_item(uuid, text) TO authenticated, service_role;