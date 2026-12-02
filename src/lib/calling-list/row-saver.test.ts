import { describe, expect, it, vi } from 'vitest';

import { createRowSaver, type SaveStatus } from './row-saver';
import type { CallingListRow, CallResult } from './types';

function row(overrides: Partial<CallingListRow> = {}): CallingListRow {
  return {
    position: 1,
    name: 'Test Lead',
    phone: '919999900011',
    leadCreatedAt: '2026-11-03T05:30:00Z',
    interest: 'Online MBA',
    summary: '',
    result: null,
    note: '',
    resultAt: null,
    ...overrides,
  };
}

/** A promise the test settles by hand, to control the order of saves. */
function deferred<T>() {
  let resolve!: (v: T) => void;
  let reject!: (e: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function setup(initial: CallingListRow[] = [row()]) {
  const pending: Array<ReturnType<typeof deferred<CallingListRow | null>>> = [];
  const mark = vi.fn(
    (position: number, result: CallResult | null, note: string) => {
      void position;
      void result;
      void note;
      const d = deferred<CallingListRow | null>();
      pending.push(d);
      return d.promise;
    }
  );
  const shown: CallingListRow[] = [];
  const statuses: SaveStatus[] = [];
  const saver = createRowSaver(initial, {
    mark,
    onRow: (r) => shown.push(r),
    onStatus: (_id, s) => statuses.push(s),
  });
  // Let the queued save start and its result land.
  const flush = () => new Promise<void>((done) => setTimeout(done, 0));
  return { saver, mark, pending, shown, statuses, flush };
}

describe('createRowSaver', () => {
  it('shows the change at once, then the row the database saved', async () => {
    const t = setup();
    t.saver.change(1, { result: 'interested' });
    expect(t.shown.at(-1)).toMatchObject({ result: 'interested', note: '' });
    expect(t.statuses).toEqual(['saving']);

    await t.flush();
    expect(t.mark).toHaveBeenCalledWith(1, 'interested', '');
    t.pending[0].resolve(
      row({ result: 'interested', resultAt: '2026-12-02T10:00:00Z' })
    );
    await t.flush();
    expect(t.shown.at(-1)).toMatchObject({
      result: 'interested',
      resultAt: '2026-12-02T10:00:00Z',
    });
    expect(t.statuses).toEqual(['saving', 'saved']);
  });

  it('trims the note and cuts it to 500 characters', async () => {
    const t = setup();
    t.saver.change(1, { note: `  ${'x'.repeat(600)}  ` });
    expect(t.shown.at(-1)?.note).toBe('x'.repeat(500));
    await t.flush();
    expect(t.mark).toHaveBeenCalledWith(1, null, 'x'.repeat(500));
  });

  it('does nothing when the value did not change', async () => {
    const t = setup([row({ result: 'called', note: 'busy' })]);
    t.saver.change(1, { note: ' busy ' });
    t.saver.change(1, { result: 'called' });
    await t.flush();
    expect(t.mark).not.toHaveBeenCalled();
    expect(t.shown).toEqual([]);
    expect(t.statuses).toEqual([]);
  });

  it('keys each row by its position on the list', async () => {
    const t = setup([row({ position: 1 }), row({ position: 2 })]);
    const marked: number[] = [];
    const saver = createRowSaver([row({ position: 1 }), row({ position: 2 })], {
      mark: t.mark,
      onRow: () => {},
      onStatus: (position) => marked.push(position),
    });
    saver.change(2, { result: 'called' });
    await t.flush();
    expect(t.mark).toHaveBeenCalledTimes(1);
    expect(t.mark).toHaveBeenCalledWith(2, 'called', '');
    expect(marked).toEqual([2]);

    // A save for row 1 does not wait behind the unfinished save for row 2.
    saver.change(1, { result: 'no_answer' });
    await t.flush();
    expect(t.mark).toHaveBeenCalledTimes(2);
    expect(t.mark).toHaveBeenLastCalledWith(1, 'no_answer', '');
  });

  it('keeps a saved row at the position that was asked for', async () => {
    const t = setup([row({ position: 1 }), row({ position: 2 })]);
    t.saver.change(2, { result: 'called' });
    await t.flush();
    // An answer that names another position must not replace that other row.
    t.pending[0].resolve(row({ position: 1, result: 'called' }));
    await t.flush();
    expect(t.shown.at(-1)).toMatchObject({ position: 2, result: 'called' });
  });

  it('does nothing for a position that is not on the list', async () => {
    const t = setup();
    t.saver.change(99, { result: 'called' });
    await t.flush();
    expect(t.mark).not.toHaveBeenCalled();
  });

  it('restores the old value when the save fails', async () => {
    const t = setup([row({ result: 'no_answer', note: 'first try' })]);
    t.saver.change(1, { result: 'interested' });
    await t.flush();
    t.pending[0].reject(new Error('offline'));
    await t.flush();
    expect(t.shown.at(-1)).toMatchObject({
      result: 'no_answer',
      note: 'first try',
    });
    expect(t.statuses).toEqual(['saving', 'failed']);
  });

  it('treats "nothing saved" as a failure', async () => {
    const t = setup();
    t.saver.change(1, { result: 'called' });
    await t.flush();
    t.pending[0].resolve(null);
    await t.flush();
    expect(t.shown.at(-1)).toMatchObject({ result: null });
    expect(t.statuses).toEqual(['saving', 'failed']);
  });

  it('can save again after a failure', async () => {
    const t = setup();
    t.saver.change(1, { result: 'called' });
    await t.flush();
    t.pending[0].reject(new Error('offline'));
    await t.flush();
    t.saver.change(1, { result: 'called' });
    await t.flush();
    expect(t.mark).toHaveBeenCalledTimes(2);
    t.pending[1].resolve(row({ result: 'called' }));
    await t.flush();
    expect(t.statuses.at(-1)).toBe('saved');
  });

  it('saves two quick changes one after the other, the second carrying both', async () => {
    const t = setup();
    t.saver.change(1, { note: 'after 6 pm' });
    t.saver.change(1, { result: 'callback' });
    expect(t.shown.at(-1)).toMatchObject({
      result: 'callback',
      note: 'after 6 pm',
    });

    await t.flush();
    // The second save waits for the first to finish.
    expect(t.mark).toHaveBeenCalledTimes(1);
    expect(t.mark).toHaveBeenLastCalledWith(1, null, 'after 6 pm');

    const shownBefore = t.shown.length;
    t.pending[0].resolve(row({ note: 'after 6 pm' }));
    await t.flush();
    // The first answer is already out of date: it must not undo the newer pick.
    expect(t.shown).toHaveLength(shownBefore);
    expect(t.mark).toHaveBeenCalledTimes(2);
    expect(t.mark).toHaveBeenLastCalledWith(1, 'callback', 'after 6 pm');

    t.pending[1].resolve(row({ result: 'callback', note: 'after 6 pm' }));
    await t.flush();
    expect(t.shown.at(-1)).toMatchObject({
      result: 'callback',
      note: 'after 6 pm',
    });
    expect(t.statuses.at(-1)).toBe('saved');
    expect(t.statuses).not.toContain('failed');
  });

  it('falls back to the last saved row when a later save fails', async () => {
    const t = setup();
    t.saver.change(1, { note: 'after 6 pm' });
    t.saver.change(1, { result: 'callback' });
    await t.flush();
    t.pending[0].resolve(row({ note: 'after 6 pm' }));
    await t.flush();
    t.pending[1].reject(new Error('offline'));
    await t.flush();
    // The note was saved; only the result is rolled back.
    expect(t.shown.at(-1)).toMatchObject({ result: null, note: 'after 6 pm' });
    expect(t.statuses.at(-1)).toBe('failed');
  });

  it('keeps going when an earlier save fails and a later one succeeds', async () => {
    const t = setup();
    t.saver.change(1, { note: 'after 6 pm' });
    t.saver.change(1, { result: 'callback' });
    await t.flush();
    t.pending[0].reject(new Error('offline'));
    await t.flush();
    t.pending[1].resolve(row({ result: 'callback', note: 'after 6 pm' }));
    await t.flush();
    expect(t.shown.at(-1)).toMatchObject({
      result: 'callback',
      note: 'after 6 pm',
    });
    expect(t.statuses.at(-1)).toBe('saved');
    expect(t.statuses).not.toContain('failed');
  });
});
