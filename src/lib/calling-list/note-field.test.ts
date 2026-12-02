import { describe, expect, it } from 'vitest';

import {
  isSaveKey,
  startNote,
  storedNoteChanged,
  submitNote,
  typeNote,
} from './note-field';

describe('note field', () => {
  it('starts on the stored note', () => {
    expect(startNote('busy').draft).toBe('busy');
  });

  it('submits the typed note trimmed and cut to 500 characters', () => {
    const typed = typeNote(startNote(''), `  ${'x'.repeat(600)}  `);
    expect(submitNote(typed).draft).toBe('x'.repeat(500));
  });

  it('follows the stored note while the user has typed nothing new', () => {
    // Saved as "b", then the save fails and the row goes back to "a".
    let f = submitNote(typeNote(startNote('a'), 'b'));
    f = storedNoteChanged(f, 'b');
    expect(f.draft).toBe('b');
    f = storedNoteChanged(f, 'a');
    expect(f.draft).toBe('a');
  });

  it('keeps newer typing when a failed save puts the old note back', () => {
    let f = submitNote(typeNote(startNote('a'), 'b'));
    f = storedNoteChanged(f, 'b');
    f = typeNote(f, 'bc');
    f = storedNoteChanged(f, 'a');
    expect(f.draft).toBe('bc');
    // The kept text is what the next save sends.
    expect(submitNote(f).draft).toBe('bc');
  });

  it('keeps newer typing when the saved note comes back changed', () => {
    let f = typeNote(startNote(''), 'call after six');
    f = storedNoteChanged(f, 'something else');
    expect(f.draft).toBe('call after six');
  });

  it('follows the stored note again after the kept text is submitted', () => {
    let f = typeNote(startNote('a'), 'bc');
    f = storedNoteChanged(f, 'z');
    f = submitNote(f);
    f = storedNoteChanged(f, 'bc');
    f = storedNoteChanged(f, 'a');
    expect(f.draft).toBe('a');
  });

  it('returns the same state when the stored note did not change', () => {
    const f = typeNote(startNote('a'), 'ab');
    expect(storedNoteChanged(f, 'a')).toBe(f);
  });
});

describe('isSaveKey', () => {
  it('is Enter', () => {
    expect(isSaveKey('Enter', false)).toBe(true);
    expect(isSaveKey('a', false)).toBe(false);
    expect(isSaveKey('Tab', false)).toBe(false);
  });
  it('is not Enter while an input method is composing', () => {
    expect(isSaveKey('Enter', true)).toBe(false);
  });
});
