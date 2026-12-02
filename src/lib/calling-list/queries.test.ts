import { describe, expect, it, vi } from 'vitest';
import type { SupabaseClient } from '@supabase/supabase-js';

import {
  fetchCallingListRows,
  fetchCallingLists,
  markCallingListRow,
} from './queries';

const LIST = '00000000-0000-4000-8000-0000000000a1';

/** A stand-in for the Supabase client: `rpc` answers from `results`, in order per function. */
function fakeDb(
  results: Record<string, Array<{ data?: unknown; error?: unknown }>>
) {
  const rpc = vi.fn((fn: string, args?: unknown) => {
    void args;
    const next = results[fn]?.shift() ?? { data: null, error: null };
    return Promise.resolve({
      data: next.data ?? null,
      error: next.error ?? null,
    });
  });
  return { db: { rpc } as unknown as SupabaseClient, rpc };
}

const rawRow = {
  position: 1,
  name: 'Test Lead',
  phone: '919999900011',
  lead_created_at: '2026-11-03T05:30:00Z',
  interest: 'Online MBA',
  summary: 'Asked about fees',
  result: 'callback',
  note: 'after 6 pm',
  result_at: '2026-12-02T10:00:00Z',
};

describe('fetchCallingLists', () => {
  it('calls my_calling_lists and maps to camelCase', async () => {
    const { db, rpc } = fakeDb({
      my_calling_lists: [
        {
          data: [
            { id: LIST, name: 'List A', total: 50, marked: 3, is_caller: true },
          ],
        },
      ],
    });
    expect(await fetchCallingLists(db)).toEqual([
      { id: LIST, name: 'List A', total: 50, marked: 3, isCaller: true },
    ]);
    expect(rpc).toHaveBeenCalledWith('my_calling_lists');
  });
  it('gives an empty array when the RPC returns nothing', async () => {
    const { db } = fakeDb({ my_calling_lists: [{ data: null }] });
    expect(await fetchCallingLists(db)).toEqual([]);
  });
  it('throws on an RPC error', async () => {
    const { db } = fakeDb({
      my_calling_lists: [{ error: { message: 'boom' } }],
    });
    await expect(fetchCallingLists(db)).rejects.toThrow(/boom/);
  });
});

describe('fetchCallingListRows', () => {
  it('calls calling_list_rows with the list id and maps each row', async () => {
    const { db, rpc } = fakeDb({ calling_list_rows: [{ data: [rawRow] }] });
    expect(await fetchCallingListRows(db, LIST)).toEqual([
      {
        position: 1,
        name: 'Test Lead',
        phone: '919999900011',
        leadCreatedAt: '2026-11-03T05:30:00Z',
        interest: 'Online MBA',
        summary: 'Asked about fees',
        result: 'callback',
        note: 'after 6 pm',
        resultAt: '2026-12-02T10:00:00Z',
      },
    ]);
    expect(rpc).toHaveBeenCalledWith('calling_list_rows', { p_list: LIST });
  });
  it('reads missing text as empty and an unknown result as not called', async () => {
    const { db } = fakeDb({
      calling_list_rows: [
        {
          data: [
            {
              ...rawRow,
              name: null,
              phone: null,
              interest: null,
              summary: null,
              result: 'something_new',
              note: null,
              result_at: null,
            },
          ],
        },
      ],
    });
    const [row] = await fetchCallingListRows(db, LIST);
    expect(row).toMatchObject({
      name: null,
      phone: null,
      interest: '',
      summary: '',
      result: null,
      note: '',
      resultAt: null,
    });
  });
  it('passes on only the columns the list shows, never a record id', async () => {
    const { db } = fakeDb({
      calling_list_rows: [
        { data: [{ ...rawRow, contact_id: 'x', id: 'y', owner_id: 'z' }] },
      ],
    });
    const [row] = await fetchCallingListRows(db, LIST);
    expect(Object.keys(row).sort()).toEqual([
      'interest',
      'leadCreatedAt',
      'name',
      'note',
      'phone',
      'position',
      'result',
      'resultAt',
      'summary',
    ]);
  });
  it('throws on an RPC error', async () => {
    const { db } = fakeDb({
      calling_list_rows: [{ error: { message: 'denied' } }],
    });
    await expect(fetchCallingListRows(db, LIST)).rejects.toThrow(/denied/);
  });
});

describe('markCallingListRow', () => {
  it('sends the result and note and returns the saved row', async () => {
    const { db, rpc } = fakeDb({
      calling_list_mark: [{ data: [{ ...rawRow, result: 'interested' }] }],
    });
    const saved = await markCallingListRow(
      db,
      LIST,
      1,
      'interested',
      'after 6 pm'
    );
    expect(saved?.result).toBe('interested');
    expect(saved?.position).toBe(1);
    expect(rpc).toHaveBeenCalledWith('calling_list_mark', {
      p_list: LIST,
      p_position: 1,
      p_result: 'interested',
      p_note: 'after 6 pm',
    });
  });
  it('sends null to clear the result', async () => {
    const { db, rpc } = fakeDb({
      calling_list_mark: [{ data: [{ ...rawRow, result: null }] }],
    });
    const saved = await markCallingListRow(db, LIST, 1, null, '');
    expect(saved?.result).toBeNull();
    expect(rpc).toHaveBeenCalledWith('calling_list_mark', {
      p_list: LIST,
      p_position: 1,
      p_result: null,
      p_note: '',
    });
  });
  it('returns null when the database saved nothing', async () => {
    const { db } = fakeDb({ calling_list_mark: [{ data: [] }] });
    expect(await markCallingListRow(db, LIST, 1, 'called', '')).toBeNull();
  });
  it('throws on an RPC error', async () => {
    const { db } = fakeDb({
      calling_list_mark: [{ error: { message: 'bad result' } }],
    });
    await expect(markCallingListRow(db, LIST, 1, 'called', '')).rejects.toThrow(
      /bad result/
    );
  });
});
