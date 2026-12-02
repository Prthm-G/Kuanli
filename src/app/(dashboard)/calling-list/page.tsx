'use client';

import { useEffect, useRef, useState } from 'react';
import { useRouter } from 'next/navigation';
import { MessageCircle, Phone, PhoneCall } from 'lucide-react';

import { createClient } from '@/lib/supabase/client';
import { useCallingLists } from '@/hooks/use-calling-lists';
import {
  fetchCallingListRows,
  markCallingListRow,
} from '@/lib/calling-list/queries';
import { telHref, waHref } from '@/lib/calling-list/links';
import {
  isSaveKey,
  startNote,
  storedNoteChanged,
  submitNote,
  typeNote,
} from '@/lib/calling-list/note-field';
import {
  createRowSaver,
  type RowSaver,
  type SaveStatus,
} from '@/lib/calling-list/row-saver';
import {
  CALL_RESULTS,
  isCallResult,
  type CallingList,
  type CallingListRow,
} from '@/lib/calling-list/types';
import { shortDay } from '@/lib/leads/lead-hold';
import { Button, buttonVariants } from '@/components/ui/button';
import { Input } from '@/components/ui/input';

/**
 * Calling list (KB-CALLLIST, migration 112): a work list visible to its caller
 * and the account owner. Leads to phone, in order, with a call result and a
 * note per row. The page renders only a loading line until the database has
 * returned at least one list, and goes to the dashboard when it returns none.
 * A lookup that failed is not "no list": it shows a retry and does not
 * redirect.
 *
 * A row carries everything it shows (name, phone, date, interest, summary) and
 * is addressed by its position on the list. Call and WhatsApp open the phone's
 * own apps.
 */
type Change = RowSaver['change'];

export default function CallingListPage() {
  const router = useRouter();
  const { lists, loading, failed, retry } = useCallingLists();
  // Only a real empty answer counts; a failed lookup proves nothing.
  const none = !loading && !failed && lists.length === 0;

  useEffect(() => {
    if (none) router.replace('/dashboard');
  }, [none, router]);

  if (failed) {
    return (
      <div className="space-y-3 p-6 text-center">
        <p className="text-muted-foreground text-sm">
          Could not load the calling list.
        </p>
        <Button variant="outline" onClick={retry}>
          Retry
        </Button>
      </div>
    );
  }

  // Nothing about the page shows until the database has said there is a list.
  if (loading || none) {
    return (
      <p className="text-muted-foreground p-6 text-center text-sm">Loading…</p>
    );
  }

  return (
    <div className="space-y-6 p-4 md:p-6">
      <div>
        <h1 className="text-foreground text-xl font-semibold">Calling list</h1>
        <p className="text-muted-foreground flex items-center gap-1.5 text-sm">
          <PhoneCall className="h-3.5 w-3.5" />
          Oldest lead first. Mark each call after you make it.
        </p>
      </div>
      {lists.map((list) => (
        <ListSection key={list.id} list={list} />
      ))}
    </div>
  );
}

function ListSection({ list }: { list: CallingList }) {
  const [rows, setRows] = useState<CallingListRow[] | null>(null);
  const [status, setStatus] = useState<Record<number, SaveStatus>>({});
  const [failed, setFailed] = useState(false);
  const saverRef = useRef<RowSaver | null>(null);

  // Every setter runs in a promise callback, so the effect sets no state
  // synchronously.
  useEffect(() => {
    let cancelled = false;
    const supabase = createClient();
    void fetchCallingListRows(supabase, list.id)
      .then((loaded) => {
        if (cancelled) return;
        saverRef.current = createRowSaver(loaded, {
          mark: (position, result, note) =>
            markCallingListRow(supabase, list.id, position, result, note),
          onRow: (row) =>
            setRows(
              (prev) =>
                prev?.map((r) => (r.position === row.position ? row : r)) ??
                prev
            ),
          onStatus: (position, s) =>
            setStatus((prev) => ({ ...prev, [position]: s })),
        });
        setRows(loaded);
      })
      .catch(() => {
        if (!cancelled) setFailed(true);
      });
    return () => {
      cancelled = true;
    };
  }, [list.id]);

  const change: Change = (position, patch) =>
    saverRef.current?.change(position, patch);

  // Counted from the rows on screen, so a saved mark moves the count at once
  // and no older count is ever shown.
  const marked = rows?.filter((r) => r.result !== null).length ?? 0;
  const loading = rows === null && !failed;
  const message = loading
    ? 'Loading…'
    : failed
      ? 'Could not load the list. Reload the page to try again.'
      : rows?.length === 0
        ? 'No leads on this list.'
        : null;

  return (
    <section className="space-y-3" aria-label={list.name}>
      <div className="flex flex-wrap items-baseline justify-between gap-2">
        <h2 className="text-foreground text-base font-semibold">{list.name}</h2>
        {rows && (
          <p className="text-muted-foreground text-sm">
            {marked} of {rows.length} marked
          </p>
        )}
      </div>

      {/* Phones get one card per lead; the table needs a wide screen. */}
      <div className="border-border divide-border divide-y rounded-lg border md:hidden">
        {message && (
          <p
            className={
              'p-6 text-center text-sm ' +
              (failed ? 'text-red-400' : 'text-muted-foreground')
            }
          >
            {message}
          </p>
        )}
        {rows?.map((r) => (
          <LeadCard
            key={r.position}
            row={r}
            status={status[r.position]}
            onChange={change}
          />
        ))}
      </div>

      <div className="border-border hidden overflow-x-auto rounded-lg border md:block">
        <table className="w-full min-w-[1100px] text-sm">
          <thead className="bg-muted/50 text-muted-foreground text-left text-xs tracking-wider uppercase">
            <tr>
              <Th>No.</Th>
              <Th>Lead</Th>
              <Th>Lead date</Th>
              <Th>Interest</Th>
              <Th>Summary</Th>
              <Th>Contact</Th>
              <Th>Result</Th>
              <Th>Note</Th>
            </tr>
          </thead>
          <tbody className="divide-border divide-y">
            {message && (
              <tr>
                <td
                  colSpan={8}
                  className={
                    'p-6 text-center ' +
                    (failed ? 'text-red-400' : 'text-muted-foreground')
                  }
                >
                  {message}
                </td>
              </tr>
            )}
            {rows?.map((r) => (
              <tr key={r.position} className="hover:bg-muted/30 align-top">
                <Td className="text-muted-foreground">{r.position}</Td>
                <Td>
                  <div className="text-foreground">{leadName(r)}</div>
                  <div className="text-muted-foreground font-mono text-xs">
                    {r.phone || 'No phone'}
                  </div>
                </Td>
                <Td className="whitespace-nowrap">
                  {shortDay(r.leadCreatedAt)}
                </Td>
                <Td>{r.interest}</Td>
                <Td className="text-muted-foreground max-w-xs text-xs">
                  {r.summary}
                </Td>
                <Td>
                  <ContactButtons row={r} />
                </Td>
                <Td className="w-40">
                  <ResultSelect row={r} onChange={change} />
                </Td>
                <Td className="w-64">
                  <NoteInput row={r} onChange={change} />
                  <SaveState status={status[r.position]} />
                </Td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}

/** One row on a phone: details, the Call and WhatsApp buttons, then the mark. */
function LeadCard({
  row: r,
  status,
  onChange,
}: {
  row: CallingListRow;
  status: SaveStatus | undefined;
  onChange: Change;
}) {
  return (
    <div className="space-y-2 p-3 text-sm">
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0">
          <div className="text-foreground font-medium">
            {r.position}. {leadName(r)}
          </div>
          <div className="text-muted-foreground font-mono text-xs">
            {r.phone || 'No phone'}
          </div>
        </div>
        <span className="text-muted-foreground shrink-0 text-xs">
          {shortDay(r.leadCreatedAt)}
        </span>
      </div>
      {r.interest && (
        <div className="text-foreground text-xs">{r.interest}</div>
      )}
      {r.summary && (
        <p className="text-muted-foreground text-xs">{r.summary}</p>
      )}
      <ContactButtons row={r} large />
      <ResultSelect row={r} onChange={onChange} />
      <NoteInput row={r} onChange={onChange} />
      <SaveState status={status} />
    </div>
  );
}

function leadName(r: CallingListRow): string {
  return r.name?.trim() || 'No name';
}

/** Call and WhatsApp. Either is left out when the stored phone is not a usable number. */
function ContactButtons({
  row: r,
  large = false,
}: {
  row: CallingListRow;
  /** Finger-sized, full-width buttons for the phone card. */
  large?: boolean;
}) {
  const tel = telHref(r.phone);
  const wa = waHref(r.phone);
  const className = buttonVariants({
    variant: 'outline',
    size: large ? 'lg' : 'sm',
    className: large ? 'h-11 flex-1' : undefined,
  });
  return (
    <div className="flex gap-2">
      {tel && (
        <a href={tel} aria-label={`Call ${leadName(r)}`} className={className}>
          <Phone aria-hidden />
          Call
        </a>
      )}
      {wa && (
        <a
          href={wa}
          target="_blank"
          rel="noopener noreferrer"
          aria-label={`WhatsApp ${leadName(r)}`}
          className={className}
        >
          <MessageCircle aria-hidden />
          WhatsApp
        </a>
      )}
    </div>
  );
}

function ResultSelect({
  row: r,
  onChange,
}: {
  row: CallingListRow;
  onChange: Change;
}) {
  return (
    <select
      aria-label={`Call result for ${leadName(r)}`}
      className="border-input bg-background text-foreground h-9 w-full rounded-lg border px-2 text-base md:h-8 md:text-sm"
      value={r.result ?? ''}
      onChange={(e) =>
        onChange(r.position, {
          result: isCallResult(e.target.value) ? e.target.value : null,
        })
      }
    >
      <option value="">Not called yet</option>
      {CALL_RESULTS.map((c) => (
        <option key={c.value} value={c.value}>
          {c.label}
        </option>
      ))}
    </select>
  );
}

/**
 * The note, saved when the field loses focus or on Enter. The field follows
 * the stored note (a save that failed puts the old text back) unless the user
 * has typed since: their newer text is never thrown away.
 */
function NoteInput({
  row: r,
  onChange,
}: {
  row: CallingListRow;
  onChange: Change;
}) {
  const [state, setState] = useState(() => startNote(r.note));
  // Adjusted while rendering, like the account reset on the queue page.
  const field = storedNoteChanged(state, r.note);
  if (field !== state) setState(field);

  return (
    <Input
      aria-label={`Note for ${leadName(r)}`}
      placeholder="Add a note"
      value={field.draft}
      maxLength={500}
      className="h-9 md:h-8"
      onChange={(e) => setState(typeNote(field, e.target.value))}
      onBlur={() => {
        const next = submitNote(field);
        setState(next);
        onChange(r.position, { note: next.draft });
      }}
      onKeyDown={(e) => {
        if (isSaveKey(e.key, e.nativeEvent.isComposing)) {
          e.currentTarget.blur();
        }
      }}
    />
  );
}

function SaveState({ status }: { status: SaveStatus | undefined }) {
  return (
    <span
      role="status"
      className={
        'mt-1 block min-h-4 text-xs ' +
        (status === 'failed' ? 'text-red-400' : 'text-muted-foreground')
      }
    >
      {status === 'saving' && 'Saving…'}
      {status === 'saved' && 'Saved'}
      {status === 'failed' && 'Could not save'}
    </span>
  );
}

function Th({ children }: { children?: React.ReactNode }) {
  return <th className="px-3 py-2 font-medium">{children}</th>;
}

function Td({
  children,
  className = '',
}: {
  children?: React.ReactNode;
  className?: string;
}) {
  return (
    <td className={`text-foreground px-3 py-2 ${className}`}>{children}</td>
  );
}
