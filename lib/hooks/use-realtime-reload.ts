"use client"

import { useEffect, useRef } from "react"
import { supabase } from "@/lib/supabase/client"

/**
 * Subscribe to Postgres changes on the given tables and invoke `onChange`
 * (debounced) whenever any of them change — so the dashboard updates live as
 * n8n scrapes and enriches, with no manual refresh.
 *
 * Row-Level Security applies to Realtime too, so each user only receives
 * changes to their own rows. The change payload is intentionally ignored:
 * callers re-fetch the `leads_full` view so computed columns (e.g.
 * lead_quality_score) stay correct instead of trying to merge a raw row.
 * Debouncing collapses a burst (a 50-lead scrape) into a single refetch.
 */
export function useRealtimeReload(
  tables: string[],
  onChange: () => void,
  opts: { debounceMs?: number; onStatus?: (live: boolean) => void } = {},
) {
  const { debounceMs = 700, onStatus } = opts
  const onChangeRef = useRef(onChange)
  const onStatusRef = useRef(onStatus)
  onChangeRef.current = onChange
  onStatusRef.current = onStatus

  // Stable dependency: the effect only re-subscribes when the table set changes.
  const key = tables.join(",")

  useEffect(() => {
    let timer: ReturnType<typeof setTimeout> | null = null
    const schedule = () => {
      if (timer) clearTimeout(timer)
      timer = setTimeout(() => onChangeRef.current(), debounceMs)
    }

    let channel = supabase.channel(`realtime-reload:${key}`)
    for (const table of key.split(",")) {
      channel = channel.on(
        "postgres_changes",
        { event: "*", schema: "public", table },
        schedule,
      )
    }
    channel.subscribe((status) => {
      onStatusRef.current?.(status === "SUBSCRIBED")
    })

    return () => {
      if (timer) clearTimeout(timer)
      onStatusRef.current?.(false)
      supabase.removeChannel(channel)
    }
  }, [key, debounceMs])
}
