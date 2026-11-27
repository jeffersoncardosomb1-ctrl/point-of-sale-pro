import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useQuery, useQueryClient } from "@tanstack/react-query";
import { supabase } from "@/integrations/supabase/client";
import { Tables } from "@/integrations/supabase/types";
import { toast } from "@/hooks/use-toast";
import { fetchAllRows, useProductCatalog } from "@/hooks/useProductCatalog";
import { getDeviceId, getDeviceLabel, newId } from "@/lib/device";
import { dbErrorMessage } from "@/lib/stock-utils";

export type CountEntry = Tables<"inventory_count_entries">;
export type InventoryCount = Tables<"inventory_counts">;
export type EntryTipo = "LEITURA" | "AJUSTE" | "EXCLUSAO";

interface PendingEntry {
  id: string;
  count_id: string;
  barcode: string;
  quantidade: number;
  tipo: EntryTipo;
  client_created_at: string;
}

export interface CountedItem {
  key: string;
  barcode: string;
  productId: string | null;
  name: string;
  unknown: boolean;
  pendenteIdentificacao: boolean;
  /** Quantidade da rodada aberta (ainda não salva). */
  total: number;
  /** Há leituras não salvas deste produto. */
  counting: boolean;
  leituras: number;
  lastAt: string;
  lastUser: string;
  pending: number;
  /** Última contagem salva (saldo já atualizado no estoque). */
  saved: { quantidade: number; at: string; by: string } | null;
}

export interface SaveResult {
  product_name: string;
  produto_criado: boolean;
  contado: number;
  movimentos_durante: number;
  saldo_anterior: number;
  saldo_novo: number;
  diferenca: number;
  valor_diferenca: number;
  /** Custo médio do cadastro (não é alterado pela contagem). */
  custo_unitario: number;
  /** Preço de venda do cadastro (não é alterado pela contagem). */
  preco_venda: number;
  /** Saldo novo × custo. */
  valor_custo_saldo: number;
  /** Saldo novo × preço de venda. */
  valor_venda_saldo: number;
}

const queueKey = (countId: string) => `fiorenza_inv_queue_${countId}`;

function loadQueue(countId: string): PendingEntry[] {
  try {
    return JSON.parse(localStorage.getItem(queueKey(countId)) || "[]");
  } catch {
    return [];
  }
}

function saveQueue(countId: string, q: PendingEntry[]) {
  try {
    localStorage.setItem(queueKey(countId), JSON.stringify(q));
  } catch {
    // sem storage: segue só em memória
  }
}

/** Erro de rede (sem código Postgres) => mantém na fila; erro de negócio => descarta. */
function isNetworkError(err: { code?: string; message?: string } | null): boolean {
  if (!err) return false;
  if (!navigator.onLine) return true;
  return !err.code || /fetch|network|timeout/i.test(err.message || "");
}

/**
 * Estado de uma contagem de inventário:
 *  - lançamentos do servidor (com Realtime de outros aparelhos);
 *  - fila offline local (cada lançamento tem UUID próprio; o envio é idempotente);
 *  - itens agregados por produto/código.
 */
export function useInventoryCount(countId: string) {
  const queryClient = useQueryClient();
  const catalog = useProductCatalog();
  const { byId, findByBarcode } = catalog;
  const [queue, setQueue] = useState<PendingEntry[]>(() => loadQueue(countId));
  const [online, setOnline] = useState(() => navigator.onLine);
  const flushing = useRef<Promise<void> | null>(null);
  const queueRef = useRef(queue);
  queueRef.current = queue;

  const countQuery = useQuery({
    queryKey: ["inventory-count", countId],
    queryFn: async () => {
      const { data, error } = await supabase.from("inventory_counts").select("*").eq("id", countId).single();
      if (error) throw error;
      return data;
    },
  });

  const entriesKey = useMemo(() => ["inventory-entries", countId], [countId]);
  const entriesQuery = useQuery({
    queryKey: entriesKey,
    queryFn: () =>
      fetchAllRows<CountEntry>((from, to) =>
        supabase
          .from("inventory_count_entries")
          .select("*")
          .eq("count_id", countId)
          .order("created_at")
          .range(from, to)
      ),
  });

  // Realtime: lançamentos de outros aparelhos e mudança de status
  useEffect(() => {
    const channel = supabase
      .channel(`inventory-${countId}`)
      .on(
        "postgres_changes",
        { event: "INSERT", schema: "public", table: "inventory_count_entries", filter: `count_id=eq.${countId}` },
        (payload) => {
          const row = payload.new as CountEntry;
          queryClient.setQueryData<CountEntry[]>(entriesKey, (prev) =>
            !prev ? [row] : prev.some((e) => e.id === row.id) ? prev : [...prev, row]
          );
        }
      )
      .on(
        "postgres_changes",
        { event: "UPDATE", schema: "public", table: "inventory_counts", filter: `id=eq.${countId}` },
        (payload) => queryClient.setQueryData(["inventory-count", countId], payload.new)
      )
      .subscribe((status) => {
        // Ao (re)conectar, recarrega para não perder nada que chegou enquanto estava fora
        if (status === "SUBSCRIBED") queryClient.invalidateQueries({ queryKey: entriesKey });
      });
    return () => {
      supabase.removeChannel(channel);
    };
  }, [countId, entriesKey, queryClient]);

  const updateQueue = useCallback(
    (fn: (q: PendingEntry[]) => PendingEntry[]) => {
      const next = fn(queueRef.current);
      queueRef.current = next;
      saveQueue(countId, next);
      setQueue(next);
    },
    [countId]
  );

  const flush = useCallback((): Promise<void> => {
    // Um envio por vez; quem chamar durante o envio aguarda o mesmo
    if (flushing.current) return flushing.current;
    if (queueRef.current.length === 0) return Promise.resolve();
    const deviceId = getDeviceId();
    const deviceLabel = getDeviceLabel();
    const run = (async () => {
      try {
        while (queueRef.current.length > 0) {
          const e = queueRef.current[0];
          const { error } = await supabase.rpc("register_count_entry", {
            _id: e.id,
            _count_id: e.count_id,
            _barcode: e.barcode,
            _quantidade: e.quantidade,
            _tipo: e.tipo,
            _device_id: deviceId,
            _device_label: deviceLabel,
            _client_created_at: e.client_created_at,
          });
          if (error && isNetworkError(error)) break;
          if (error) {
            toast({ title: "Lançamento recusado", description: dbErrorMessage(error), variant: "destructive" });
            if (/CONTAGEM_FECHADA/.test(error.message)) {
              updateQueue(() => []);
              queryClient.invalidateQueries({ queryKey: ["inventory-count", countId] });
              break;
            }
          }
          updateQueue((q) => q.filter((x) => x.id !== e.id));
        }
      } finally {
        flushing.current = null;
      }
      await queryClient.invalidateQueries({ queryKey: entriesKey });
    })();
    flushing.current = run;
    return run;
  }, [countId, entriesKey, queryClient, updateQueue]);

  // Sincroniza quando a conexão volta e periodicamente
  useEffect(() => {
    const goOnline = () => {
      setOnline(true);
      flush();
    };
    const goOffline = () => setOnline(false);
    window.addEventListener("online", goOnline);
    window.addEventListener("offline", goOffline);
    const timer = window.setInterval(flush, 10_000);
    flush();
    return () => {
      window.removeEventListener("online", goOnline);
      window.removeEventListener("offline", goOffline);
      window.clearInterval(timer);
    };
  }, [flush]);

  const addEntry = useCallback(
    (barcode: string, quantidade: number, tipo: EntryTipo = "LEITURA") => {
      const code = barcode.trim();
      if (!code || !quantidade) return;
      updateQueue((q) => [
        ...q,
        { id: newId(), count_id: countId, barcode: code, quantidade, tipo, client_created_at: new Date().toISOString() },
      ]);
      // envio imediato (se offline, fica na fila)
      setTimeout(flush, 0);
    },
    [countId, flush, updateQueue]
  );

  const items = useMemo<CountedItem[]>(() => {
    const serverIds = new Set((entriesQuery.data || []).map((e) => e.id));
    type Row = { barcode: string; product_id: string | null; quantidade: number; tipo: string; at: string; user: string; pending: boolean };
    const rows: Row[] = [
      ...[...(entriesQuery.data || [])]
        .sort((a, b) => (a.created_at < b.created_at ? -1 : a.created_at > b.created_at ? 1 : 0))
        .map((e) => ({
          barcode: e.barcode,
          product_id: e.product_id,
          quantidade: Number(e.quantidade),
          tipo: e.tipo,
          at: e.created_at,
          user: e.user_nome,
          pending: false,
        })),
      // Fila offline: sempre depois do que já está no servidor (rodada aberta)
      ...queue
        .filter((q) => !serverIds.has(q.id))
        .map((q) => ({
          barcode: q.barcode,
          product_id: null,
          quantidade: q.quantidade,
          tipo: q.tipo,
          at: q.client_created_at,
          user: "Este aparelho",
          pending: true,
        })),
    ];

    type Acc = CountedItem & { lastTipo: string };
    const map = new Map<string, Acc>();
    for (const r of rows) {
      const product = (r.product_id && byId.get(r.product_id)) || findByBarcode(r.barcode);
      const key = product?.id ?? `code:${r.barcode}`;
      let cur = map.get(key);
      if (!cur) {
        cur = {
          key,
          barcode: product?.barcode ?? r.barcode,
          productId: product?.id ?? null,
          name: product?.product_name ?? "PRODUTO A IDENTIFICAR",
          unknown: !product,
          pendenteIdentificacao: product?.pendente_identificacao ?? true,
          total: 0,
          counting: false,
          leituras: 0,
          lastAt: r.at,
          lastUser: r.user,
          pending: 0,
          saved: null,
          lastTipo: "",
        };
        map.set(key, cur);
      }
      if (r.tipo === "SALVO") {
        // Fecha a rodada: o que foi contado até aqui já está no estoque
        cur.saved = { quantidade: cur.total, at: r.at, by: r.user };
        cur.total = 0;
        cur.leituras = 0;
        cur.pending = 0;
        cur.lastTipo = "SALVO";
      } else {
        cur.total += r.quantidade;
        cur.leituras += 1;
        if (r.pending) cur.pending += 1;
        cur.lastTipo = r.tipo;
      }
      if (r.at >= cur.lastAt) {
        cur.lastAt = r.at;
        cur.lastUser = r.user;
      }
    }
    return Array.from(map.values())
      .map((i) => ({ ...i, counting: i.leituras > 0 && (i.lastTipo !== "EXCLUSAO" || i.total !== 0) }))
      .filter((i) => i.counting || i.saved)
      .sort((a, b) => (a.lastAt < b.lastAt ? 1 : -1));
  }, [entriesQuery.data, queue, byId, findByBarcode]);

  /** Salva a contagem do produto: o saldo é atualizado no estoque na hora. */
  const saveItem = useCallback(
    async (item: CountedItem): Promise<SaveResult> => {
      await flush();
      if (queueRef.current.some((q) => q.barcode === item.barcode || (item.productId && findByBarcode(q.barcode)?.id === item.productId))) {
        throw new Error("Sem conexão: as leituras deste produto ainda não foram enviadas. Conecte para salvar.");
      }
      const { data, error } = await supabase.rpc("save_count_item", { _count_id: countId, _barcode: item.barcode });
      if (error) throw error;
      queryClient.invalidateQueries({ queryKey: entriesKey });
      queryClient.invalidateQueries({ queryKey: ["stock-products"] });
      return data as unknown as SaveResult;
    },
    [countId, entriesKey, findByBarcode, flush, queryClient]
  );

  const setItemTotal = useCallback(
    (item: CountedItem, newTotal: number) => {
      const delta = newTotal - item.total;
      if (delta !== 0) addEntry(item.barcode, delta, "AJUSTE");
    },
    [addEntry]
  );

  const removeItem = useCallback(
    (item: CountedItem) => addEntry(item.barcode, -item.total, "EXCLUSAO"),
    [addEntry]
  );

  const count = countQuery.data;
  const editable = count?.status === "ABERTA" || count?.status === "EM_CONFERENCIA";

  return {
    count,
    editable,
    isLoading: countQuery.isLoading || entriesQuery.isLoading,
    error: countQuery.error,
    items,
    pendingCount: queue.length,
    online,
    addEntry,
    saveItem,
    setItemTotal,
    removeItem,
    flush,
    catalog,
    refetchCount: countQuery.refetch,
  };
}
