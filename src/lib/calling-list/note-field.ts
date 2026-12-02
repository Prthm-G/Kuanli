/**
 * KB-CALLLIST: the note field of one lead on a calling list. The field follows
 * the stored note (a save that failed puts the old note back) until the user
 * types; from then on their text wins, so an answer that arrives while they
 * are typing never wipes it. Pure state, so the rule is unit-tested.
 */

/** The note as the database stores it: trimmed, at most 500 characters. */
export const NOTE_MAX = 500;

export function cleanNote(note: string): string {
  return note.trim().slice(0, NOTE_MAX);
}

export interface NoteField {
  /** What the field shows. */
  draft: string;
  /** The text the field last agreed with; `draft !== base` means unsaved typing. */
  base: string;
  /** The stored note this state last saw. */
  stored: string;
}

export function startNote(stored: string): NoteField {
  return { draft: stored, base: stored, stored };
}

export function typeNote(field: NoteField, draft: string): NoteField {
  return { ...field, draft };
}

/** The field lost focus (or Enter): `draft` is now the text to save. */
export function submitNote(field: NoteField): NoteField {
  const clean = cleanNote(field.draft);
  return { ...field, draft: clean, base: clean };
}

/** The row's stored note changed (pending save, saved, or restored after a failure). */
export function storedNoteChanged(field: NoteField, stored: string): NoteField {
  if (stored === field.stored) return field;
  return field.draft === field.base ? startNote(stored) : { ...field, stored };
}

/** Enter saves the note, except the Enter that confirms an input-method composition. */
export function isSaveKey(key: string, isComposing: boolean): boolean {
  return key === 'Enter' && !isComposing;
}
