'use client';

import { useCallback, useEffect, useState } from 'react';
import { format } from 'date-fns';
import { Loader2 } from 'lucide-react';

import { Button } from '@/components/ui/button';
import { Card } from '@/components/ui/card';
import { useAuth } from '@/hooks/use-auth';
import { browserLabel, loginLabel } from '@/lib/inbox/sender-label';
import { createClient } from '@/lib/supabase/client';

import { SettingsPanelHead } from './settings-panel-head';

const PAGE = 100;

interface DeletedChat {
  id: number;
  deleted_at: string;
  via: 'chat' | 'contact' | 'server';
  deleted_by_name: string | null;
  deleted_by_login: string | null;
  signed_in_at: string | null;
  signed_in_ip: string | null;
  signed_in_browser: string | null;
  contact_name: string | null;
  phone: string | null;
  message_count: number;
}

interface OwnerSignin {
  id: number;
  signed_in_at: string;
  ip: string | null;
  browser: string | null;
}

const when = (iso: string) => format(new Date(iso), 'd MMM yyyy, h:mm a');

function place(ip: string | null, browser: string | null): string {
  const parts = [browserLabel(browser), ip].filter(Boolean);
  return parts.length ? parts.join(', ') : 'device not known';
}

/**
 * Owner only (row level security in migration 118): which login deleted which
 * chat, and every sign-in of the owner's login. Read-only by design.
 */
export function ActivityPanel() {
  const { isOwner } = useAuth();
  const [chats, setChats] = useState<DeletedChat[] | null>(null);
  const [signins, setSignins] = useState<OwnerSignin[] | null>(null);
  const [failed, setFailed] = useState(false);

  const load = useCallback(async () => {
    const supabase = createClient();
    const [c, s] = await Promise.all([
      supabase
        .from('chat_delete_log')
        .select(
          'id, deleted_at, via, deleted_by_name, deleted_by_login, signed_in_at, signed_in_ip, signed_in_browser, contact_name, phone, message_count'
        )
        .order('deleted_at', { ascending: false })
        .limit(PAGE),
      supabase
        .from('owner_signin_log')
        .select('id, signed_in_at, ip, browser')
        .order('signed_in_at', { ascending: false })
        .limit(PAGE),
    ]);
    if (c.error || s.error) {
      console.error('Failed to load the activity record:', c.error ?? s.error);
      setFailed(true);
      return;
    }
    setFailed(false);
    setChats(c.data as DeletedChat[]);
    setSignins(s.data as OwnerSignin[]);
  }, []);

  useEffect(() => {
    if (!isOwner) return;
    // eslint-disable-next-line react-hooks/set-state-in-effect
    void load();
  }, [isOwner, load]);

  if (!isOwner) return null;

  return (
    <section>
      <SettingsPanelHead
        title="Deleted chats & sign-ins"
        description="Only you can see this, and nobody can change or clear it. It shows which login was used, not which person."
      />
      {failed ? (
        <Card className="items-start gap-3 p-4 text-sm">
          The record could not be loaded.
          <Button size="sm" variant="outline" onClick={() => void load()}>
            Try again
          </Button>
        </Card>
      ) : !chats || !signins ? (
        <p className="flex items-center gap-2 text-sm text-muted-foreground">
          <Loader2 className="size-4 animate-spin" /> Loading…
        </p>
      ) : (
        <div className="space-y-6">
          <div>
            <h3 className="mb-2 text-sm font-semibold text-foreground">
              Deleted chats
            </h3>
            {chats.length === 0 ? (
              <p className="text-sm text-muted-foreground">
                No chat has been deleted since this record began.
              </p>
            ) : (
              <ul className="divide-y divide-border rounded-xl border border-border bg-card">
                {chats.map((c) => (
                  <li key={c.id} className="p-4 text-sm">
                    <p className="font-medium text-foreground">
                      {c.contact_name || 'No name'}
                      {c.phone ? ` · +${c.phone.replace(/\D/g, '')}` : ''}
                    </p>
                    <p className="mt-0.5 text-muted-foreground">
                      {c.via === 'server'
                        ? 'Deleted on the server, not by a login'
                        : `Deleted by ${loginLabel(c.deleted_by_name, c.deleted_by_login) ?? 'a removed login'}`}
                      {`, ${when(c.deleted_at)}`}
                      {c.via === 'contact' ? ', with the contact' : ''}
                      {` · ${c.message_count} ${c.message_count === 1 ? 'message' : 'messages'}`}
                    </p>
                    {c.via !== 'server' ? (
                      <p className="mt-0.5 text-xs text-muted-foreground">
                        {c.signed_in_at
                          ? `Signed in ${when(c.signed_in_at)} from ${place(c.signed_in_ip, c.signed_in_browser)}`
                          : 'Sign-in not known'}
                      </p>
                    ) : null}
                  </li>
                ))}
              </ul>
            )}
          </div>
          <div>
            <h3 className="mb-2 text-sm font-semibold text-foreground">
              Sign-ins to your login
            </h3>
            {signins.length === 0 ? (
              <p className="text-sm text-muted-foreground">
                No sign-in recorded yet.
              </p>
            ) : (
              <ul className="divide-y divide-border rounded-xl border border-border bg-card">
                {signins.map((s) => (
                  <li
                    key={s.id}
                    className="flex flex-wrap justify-between gap-x-4 gap-y-0.5 px-4 py-3 text-sm"
                  >
                    <span className="text-foreground">{when(s.signed_in_at)}</span>
                    <span className="text-muted-foreground">
                      {place(s.ip, s.browser)}
                    </span>
                  </li>
                ))}
              </ul>
            )}
          </div>
          <p className="text-xs text-muted-foreground">
            Each list shows the latest {PAGE}.
          </p>
        </div>
      )}
    </section>
  );
}
