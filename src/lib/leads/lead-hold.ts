/**
 * KB-FIRSTCONTACT: who is in contact with a lead, from the `lead_holds_for` RPC (migration 111).
 * A counsellor holds a lead for 7 days after their last message; others who messaged in that hold are listed.
 * Pure helpers only: the inbox banner text and the list chip label. Facts only, no instructions (owner, 1 Dec).
 */

export interface LeadHoldOther {
  name: string;
  at: string;
  kind: 'counsellor_wrote' | 'student_wrote';
}

export interface LeadHold {
  contact_id: string;
  holder_name: string | null;
  holder_profile_id: string | null;
  hold_since: string;
  holder_last_at: string;
  hold_live: boolean;
  first_name: string | null;
  first_contact_at: string;
  others: LeadHoldOther[] | null;
}

const DAY = new Intl.DateTimeFormat('en-IN', { day: 'numeric', month: 'short', timeZone: 'Asia/Kolkata' });

/** "12 Nov" in India time. */
export function shortDay(iso: string): string {
  return DAY.format(new Date(iso));
}

/**
 * The thread banner, or null when there is nothing to say. Shown for a live hold (who, since when, last message,
 * others who messaged) and, after a hold ran out, just the first contact.
 */
export function holdBannerText(hold: LeadHold | null | undefined): string | null {
  if (!hold) return null;
  const parts: string[] = [];
  if (hold.hold_live && hold.holder_name) {
    parts.push(
      `With ${hold.holder_name} since ${shortDay(hold.hold_since)}, last message ${shortDay(hold.holder_last_at)}.`,
    );
  }
  if (hold.first_name) {
    parts.push(`First contact: ${hold.first_name}, ${shortDay(hold.first_contact_at)}.`);
  }
  const others = hold.hold_live ? (hold.others ?? []) : [];
  if (others.length > 0) {
    const list = others
      .map((o) =>
        o.kind === 'student_wrote'
          ? `${o.name} (student wrote, ${shortDay(o.at)})`
          : `${o.name} (${shortDay(o.at)})`,
      )
      .join(', ');
    parts.push(`Also messaged: ${list}.`);
  }
  return parts.length > 0 ? parts.join(' ') : null;
}

/** The list chip ("With Jay"), only for a live hold held by someone other than the viewer. */
export function holdChipLabel(hold: LeadHold | null | undefined, viewerProfileId: string | null | undefined): string | null {
  // No profile yet (still loading): show nothing rather than "With <you>" on the viewer's own leads.
  if (!viewerProfileId || !hold || !hold.hold_live || !hold.holder_name) return null;
  if (hold.holder_profile_id === viewerProfileId) return null;
  return `With ${hold.holder_name}`;
}
