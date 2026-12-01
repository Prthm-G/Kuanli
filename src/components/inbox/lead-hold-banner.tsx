'use client';

import { useEffect, useState } from 'react';
import { Users } from 'lucide-react';
import { createClient } from '@/lib/supabase/client';
import { holdBannerText, type LeadHold } from '@/lib/leads/lead-hold';

interface LeadHoldBannerProps {
  contactId: string | null | undefined;
  /** Refetch when the thread moves (a new message can change the holder). */
  lastMessageAt?: string | null;
}

/**
 * KB-FIRSTCONTACT: "With Jay since 12 Nov ..." above the messages. Names and dates only (lead_holds_for, 111);
 * the database shows a hold only for a contact the viewer can see. Hidden while loading, on error and with no hold.
 */
export function LeadHoldBanner({ contactId, lastMessageAt }: LeadHoldBannerProps) {
  const [hold, setHold] = useState<{ contactId: string; hold: LeadHold | null } | null>(null);

  useEffect(() => {
    if (!contactId) return;
    let cancelled = false;
    void createClient()
      .rpc('lead_holds_for', { p_contact_ids: [contactId] })
      .then(({ data, error }) => {
        if (cancelled) return;
        if (error) {
          // The banner is a hint: log it and keep the thread usable.
          console.error('Failed to load lead hold:', { message: error.message, code: error.code });
          return;
        }
        setHold({ contactId, hold: ((data as LeadHold[] | null) ?? [])[0] ?? null });
      });
    return () => {
      cancelled = true;
    };
  }, [contactId, lastMessageAt]);

  const text = hold && hold.contactId === contactId ? holdBannerText(hold.hold) : null;
  if (!text) return null;
  return (
    <div
      className="flex shrink-0 items-start gap-2 border-b border-amber-500/30 bg-amber-500/10 px-4 py-2 text-xs text-amber-900 dark:text-amber-200"
    >
      <Users className="mt-0.5 h-3.5 w-3.5 shrink-0" aria-hidden />
      <span>{text}</span>
    </div>
  );
}
