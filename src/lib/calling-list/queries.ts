import type { SupabaseClient } from '@supabase/supabase-js';

import {
  isCallResult,
  type CallingList,
  type CallingListRow,
  type CallResult,
} from './types';

/**
 * KB-CALLLIST: the three calling-list RPCs (migration 112). A list is a work
 * list visible to its caller and the account owner. The functions return no
 * rows, not an error, when the signed-in user may not use a list. A row is
 * addressed by its position on the list.
 */

// PostgREST results are typed loosely by the client; the codebase's
// convention (see lib/queue/queries.ts) is to assert the shape once.
type RawList = {
  id: string;
  name: string;
  total: number;
  marked: number;
  is_caller: boolean;
};

type RawRow = {
  position: number;
  name: string | null;
  phone: string | null;
  lead_created_at: string;
  interest: string | null;
  summary: string | null;
  result: string | null;
  note: string | null;
  result_at: string | null;
};

function toRow(r: RawRow): CallingListRow {
  return {
    position: Number(r.position),
    name: r.name ?? null,
    phone: r.phone ?? null,
    leadCreatedAt: r.lead_created_at,
    interest: r.interest ?? '',
    summary: r.summary ?? '',
    result: isCallResult(r.result) ? r.result : null,
    note: r.note ?? '',
    resultAt: r.result_at ?? null,
  };
}

/** The lists the signed-in user may use; empty when there is none. */
export async function fetchCallingLists(
  supabase: SupabaseClient
): Promise<CallingList[]> {
  const { data, error } = await supabase.rpc('my_calling_lists');
  if (error) throw new Error(`Calling lists query failed: ${error.message}`);

  return ((data ?? []) as unknown as RawList[]).map((l) => ({
    id: l.id,
    name: l.name,
    total: Number(l.total ?? 0),
    marked: Number(l.marked ?? 0),
    isCaller: l.is_caller === true,
  }));
}

/** The rows of one list, in calling order. */
export async function fetchCallingListRows(
  supabase: SupabaseClient,
  listId: string
): Promise<CallingListRow[]> {
  const { data, error } = await supabase.rpc('calling_list_rows', {
    p_list: listId,
  });
  if (error) throw new Error(`Calling list query failed: ${error.message}`);

  return ((data ?? []) as unknown as RawRow[]).map(toRow);
}

/**
 * Save the call result and note for the row at `position`. Returns the row as
 * the database now holds it, or null when nothing was saved (no such position,
 * or the user may not use the list). A null result clears the mark.
 */
export async function markCallingListRow(
  supabase: SupabaseClient,
  listId: string,
  position: number,
  result: CallResult | null,
  note: string
): Promise<CallingListRow | null> {
  const { data, error } = await supabase.rpc('calling_list_mark', {
    p_list: listId,
    p_position: position,
    p_result: result,
    p_note: note,
  });
  if (error) throw new Error(`Calling list save failed: ${error.message}`);

  const saved = ((data ?? []) as unknown as RawRow[])[0];
  return saved ? toRow(saved) : null;
}
