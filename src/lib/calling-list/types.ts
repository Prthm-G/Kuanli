/**
 * KB-CALLLIST: a calling list (migration 112), a work list visible to its
 * caller and the account owner. Access is decided in the database; the UI
 * shows what the database returns.
 */

/** Call outcomes, in the order the result picker shows them. */
export const CALL_RESULTS = [
  { value: 'no_answer', label: 'No answer' },
  { value: 'called', label: 'Called' },
  { value: 'interested', label: 'Interested' },
  { value: 'not_interested', label: 'Not interested' },
  { value: 'callback', label: 'Call back' },
] as const;

export type CallResult = (typeof CALL_RESULTS)[number]['value'];

export function isCallResult(value: unknown): value is CallResult {
  return CALL_RESULTS.some((r) => r.value === value);
}

/** One list the signed-in user may use (`my_calling_lists`). */
export interface CallingList {
  id: string;
  name: string;
  total: number;
  marked: number;
  /** True for the list's caller, false for the account owner. */
  isCaller: boolean;
}

/**
 * One row of a list (`calling_list_rows`, `calling_list_mark`). The position
 * identifies the row within its list; the database returns no record id.
 */
export interface CallingListRow {
  /** 1 = call first. Unique within a list. */
  position: number;
  name: string | null;
  phone: string | null;
  leadCreatedAt: string;
  interest: string;
  summary: string;
  /** Null until the caller marks the call. */
  result: CallResult | null;
  note: string;
  resultAt: string | null;
}
