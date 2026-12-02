import { cleanNote } from './note-field';
import type { CallingListRow, CallResult } from './types';

/**
 * KB-CALLLIST: saving a call result or note for one row of a calling list.
 * The change shows at once; when the save fails, the row goes back to what the
 * database last confirmed. Saves for the same row run one after another, so
 * a note and a result changed in quick succession cannot overwrite each other.
 * Rows are identified by their position on the list. No React here: the page
 * passes callbacks and this stays unit-testable.
 */

export type SaveStatus = 'saving' | 'saved' | 'failed';

export interface RowSaverOptions {
  /** Saves one row; resolves with the stored row, or null when nothing was saved. */
  mark: (
    position: number,
    result: CallResult | null,
    note: string
  ) => Promise<CallingListRow | null>;
  /** The row to show now: the pending change, the saved row, or the restored one. */
  onRow: (row: CallingListRow) => void;
  onStatus: (position: number, status: SaveStatus) => void;
}

export interface RowSaver {
  /** Change the result, the note, or both. A value equal to the current one is ignored. */
  change: (
    position: number,
    patch: { result?: CallResult | null; note?: string }
  ) => void;
}

export function createRowSaver(
  rows: CallingListRow[],
  { mark, onRow, onStatus }: RowSaverOptions
): RowSaver {
  /** What the database last confirmed, by position. */
  const confirmed = new Map(rows.map((r) => [r.position, r]));
  /** What the screen shows, pending changes included. */
  const shown = new Map(confirmed);
  /** The newest change per row; an older save must not touch the screen. */
  const latest = new Map<number, number>();
  /** The tail of each row's save queue. */
  const queue = new Map<number, Promise<void>>();

  async function save(row: CallingListRow, seq: number): Promise<void> {
    const position = row.position;
    try {
      const saved = await mark(position, row.result, row.note);
      if (!saved) throw new Error('Nothing was saved');
      // Keyed by the position that was asked for, whatever the answer says.
      const stored = { ...saved, position };
      confirmed.set(position, stored);
      if (latest.get(position) !== seq) return;
      shown.set(position, stored);
      onRow(stored);
      onStatus(position, 'saved');
    } catch {
      // A newer change is queued behind this one and will settle the row.
      if (latest.get(position) !== seq) return;
      const restored = confirmed.get(position);
      if (restored) {
        shown.set(position, restored);
        onRow(restored);
      }
      onStatus(position, 'failed');
    }
  }

  return {
    change(position, patch) {
      const current = shown.get(position);
      if (!current) return;

      const next: CallingListRow = {
        ...current,
        result: patch.result !== undefined ? patch.result : current.result,
        note: patch.note !== undefined ? cleanNote(patch.note) : current.note,
      };
      if (next.result === current.result && next.note === current.note) return;

      const seq = (latest.get(position) ?? 0) + 1;
      latest.set(position, seq);
      shown.set(position, next);
      onRow(next);
      onStatus(position, 'saving');

      const previous = queue.get(position) ?? Promise.resolve();
      queue.set(
        position,
        previous.then(() => save(next, seq))
      );
    },
  };
}
