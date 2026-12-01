import { describe, expect, it } from 'vitest';
import { holdBannerText, holdChipLabel, shortDay, type LeadHold } from './lead-hold';

const base: LeadHold = {
  contact_id: 'c1',
  holder_name: 'Jay',
  holder_profile_id: 'p-jay',
  hold_since: '2026-11-12T06:00:00Z',
  holder_last_at: '2026-11-28T06:00:00Z',
  hold_live: true,
  first_name: 'Jay',
  first_contact_at: '2026-11-12T06:00:00Z',
  others: [],
};

describe('shortDay', () => {
  it('formats in India time (late UTC evening is the next day in IST)', () => {
    expect(shortDay('2026-11-12T20:00:00Z')).toBe('13 Nov');
  });
});

describe('holdBannerText', () => {
  it('is null without a hold', () => {
    expect(holdBannerText(null)).toBeNull();
    expect(holdBannerText(undefined)).toBeNull();
  });

  it('states the holder, the dates and the first contact', () => {
    expect(holdBannerText(base)).toBe(
      'With Jay since 12 Nov, last message 28 Nov. First contact: Jay, 12 Nov.',
    );
  });

  it('lists others who messaged in this hold, and when the student wrote', () => {
    const text = holdBannerText({
      ...base,
      others: [
        { name: 'Mo', at: '2026-11-30T06:00:00Z', kind: 'counsellor_wrote' },
        { name: 'Nav', at: '2026-12-01T06:00:00Z', kind: 'student_wrote' },
      ],
    });
    expect(text).toBe(
      'With Jay since 12 Nov, last message 28 Nov. First contact: Jay, 12 Nov. Also messaged: Mo (30 Nov), Nav (student wrote, 1 Dec).',
    );
  });

  it('after the hold ran out shows only the first contact', () => {
    expect(
      holdBannerText({ ...base, hold_live: false, others: [{ name: 'Mo', at: '2026-11-30T06:00:00Z', kind: 'counsellor_wrote' }] }),
    ).toBe('First contact: Jay, 12 Nov.');
  });

  it('copes with missing names (counsellor removed)', () => {
    expect(holdBannerText({ ...base, holder_name: null, first_name: null, others: null })).toBeNull();
  });
});

describe('holdChipLabel', () => {
  it('names the holder for other viewers', () => {
    expect(holdChipLabel(base, 'p-mo')).toBe('With Jay');
  });

  it('is hidden for the holder themself, for a hold that ran out, and without a hold', () => {
    expect(holdChipLabel(base, 'p-jay')).toBeNull();
    expect(holdChipLabel({ ...base, hold_live: false }, 'p-mo')).toBeNull();
    expect(holdChipLabel(undefined, 'p-mo')).toBeNull();
    expect(holdChipLabel(base, null)).toBeNull();
  });
});
