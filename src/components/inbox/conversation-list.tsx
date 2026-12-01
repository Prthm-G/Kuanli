"use client";

import { useState, useEffect, useCallback, useMemo, useRef } from "react";
import { createClient } from "@/lib/supabase/client";
import { cn } from "@/lib/utils";
import type { Conversation, ConversationStatus } from "@/types";
import { Search, ChevronDown, Phone, Users } from "lucide-react";
import { formatDistanceToNow } from "date-fns";
import { Input } from "@/components/ui/input";
import {
  DropdownMenu,
  DropdownMenuContent,
  DropdownMenuItem,
  DropdownMenuTrigger,
} from "@/components/ui/dropdown-menu";
import { ScrollArea } from "@/components/ui/scroll-area";
import { sortConversationsByActivity } from "@/lib/inbox/conversation-order";
import {
  ADMIN_ONLY_FILTERS,
  defaultInboxFilter,
  filterConversations,
  ownerMap,
  ownersChanged,
  type InboxFilter,
} from "@/lib/inbox/filter";
import { onFollowUpsChanged } from "@/lib/followups/events";
import { latestOnly } from "@/lib/inbox/latest-only";
import {
  filterByNumber,
  numberFilterOptions,
  type CounsellorNumberRow,
} from "@/lib/inbox/numbers";
import { useAuth } from "@/hooks/use-auth";
import { holdChipLabel, type LeadHold } from "@/lib/leads/lead-hold";
import { toast } from "sonner";

interface ConversationListProps {
  activeConversationId: string | null;
  onSelect: (conversation: Conversation) => void;
  conversations: Conversation[];
  onConversationsLoaded: (conversations: Conversation[]) => void;
  /**
   * Increment to force the fetch effect below to refire. The parent
   * bumps this on realtime reconnect / tab visibility → visible so the
   * list catches up on any events sent while the WS was disconnected
   * or the tab was throttled. Optional so existing callers keep working.
   */
  resyncToken?: number;
  /**
   * Multi-number (034/035): phone_number_id -> human number label. When the
   * account owns more than one number, each conversation row is badged with the
   * business number it belongs to. Omitted/single-entry => no badge.
   */
  numberLabels?: Record<string, string>;
  /**
   * Counsellor numbers (094), passed for the owner and admins only. When one is
   * linked, a second filter picks Bot or a counsellor's number.
   */
  counsellorNumbers?: CounsellorNumberRow[];
}

const STATUS_COLORS: Record<ConversationStatus, string> = {
  open: "bg-primary",
  pending: "bg-amber-500",
  closed: "bg-muted-foreground",
};

const FILTER_OPTIONS: { label: string; value: InboxFilter }[] = [
  { label: "All", value: "all" },
  { label: "My leads", value: "mine" },
  { label: "Unowned", value: "unowned" },
  { label: "Unread", value: "unread" },
  { label: "Open", value: "open" },
  { label: "Pending", value: "pending" },
  { label: "Closed", value: "closed" },
];

export function ConversationList({
  activeConversationId,
  onSelect,
  conversations,
  onConversationsLoaded,
  resyncToken = 0,
  numberLabels,
  counsellorNumbers,
}: ConversationListProps) {
  // Only worth badging when the account actually has more than one number.
  const showNumberBadges = !!numberLabels && Object.keys(numberLabels).length > 1;
  const numberOptions = useMemo(
    () => numberFilterOptions(counsellorNumbers ?? []),
    [counsellorNumbers],
  );
  const counsellorIds = useMemo(
    () =>
      new Set(
        (counsellorNumbers ?? []).flatMap((c) =>
          c.phone_number_id ? [c.phone_number_id] : [],
        ),
      ),
    [counsellorNumbers],
  );
  const [chosenNumber, setNumberFilter] = useState("all");
  // A number that is no longer listed falls back to all.
  const numberFilter = numberOptions.some((o) => o.value === chosenNumber)
    ? chosenNumber
    : "all";
  const { profile, accountRole, canManageMembers } = useAuth();
  const filterOptions = useMemo(
    () =>
      FILTER_OPTIONS.filter(
        (o) => canManageMembers || !ADMIN_ONLY_FILTERS.has(o.value),
      ),
    [canManageMembers],
  );
  const profileId = profile?.id;
  const [search, setSearch] = useState("");
  // Closed conversations are archived. They remain available through
  // the Closed/All filters, but should disappear from the working inbox.
  // Until the agent picks one, the default follows their role.
  const [chosenFilter, setFilter] = useState<InboxFilter | null>(null);
  const filter = chosenFilter ?? defaultInboxFilter(accountRole);
  const [loading, setLoading] = useState(true);
  // "My leads", from the server (migration 093): chats I own plus leads
  // assigned to me as a counsellor, minus Lost and Not Interested.
  const [assignedIds, setAssignedIds] = useState<ReadonlySet<string>>(
    () => new Set<string>(),
  );

  // Keep the latest callback in a ref so the fetch effect below can
  // have a stable, empty-dep identity. Previously the fetch useCallback
  // depended on `onConversationsLoaded`, which depends on the parent's
  // `deepLinkConvId` — so every URL change (including one the parent
  // triggered via router.replace after a click) caused a fresh
  // conversations fetch. That extra refetch was the trigger for the
  // deep-link auto-select running a second time and wiping the active
  // thread's messages.
  // Mutation lives in an effect (not render) per React 19's refs rule;
  // the fetch runs once on mount so it's fine to read the slightly
  // older value — the very next render updates the ref for any
  // subsequent async completion.
  const onConversationsLoadedRef = useRef(onConversationsLoaded);
  useEffect(() => {
    onConversationsLoadedRef.current = onConversationsLoaded;
  });

  // KB-FIRSTCONTACT: every live hold the viewer can see (lead_holds_for(NULL), 111), for the "With X" chip.
  // Asked on load, on resync and every 2 minutes while the tab is visible; only the newest answer is applied,
  // an unchanged answer does not re-render the list, and a failed request keeps the last good map (a hint).
  const [holds, setHolds] = useState<Map<string, LeadHold>>(() => new Map());
  const holdsGate = useRef(latestOnly());
  const holdsJson = useRef("");
  useEffect(() => {
    let cancelled = false;
    const load = () =>
      holdsGate.current.run(
        async () => await createClient().rpc("lead_holds_for", { p_contact_ids: null }),
        ({ data, error }) => {
          if (cancelled) return;
          if (error) {
            console.error("Failed to fetch lead holds:", {
              message: error.message,
              code: error.code,
            });
            return;
          }
          const rows = (data as LeadHold[] | null) ?? [];
          const json = JSON.stringify(rows);
          if (json === holdsJson.current) return;
          holdsJson.current = json;
          setHolds(new Map(rows.map((h) => [h.contact_id, h])));
        },
      );
    void load();
    const timer = setInterval(() => {
      if (!document.hidden) void load();
    }, 120_000);
    return () => {
      cancelled = true;
      clearInterval(timer);
    };
  }, [resyncToken]);

  // Every "My leads" request (this fetch and the quiet refreshes below) takes
  // a number; only the newest answer is applied, so a slow poll cannot bring
  // back a lead that a later answer already dropped.
  const assignedGate = useRef(latestOnly());

  useEffect(() => {
    const supabase = createClient();
    let cancelled = false;

    (async () => {
      const assignedSeq = assignedGate.current.claim();
      const [{ data, error }, assigned] = await Promise.all([
        supabase
          .from("conversations")
          .select("*, contact:contacts(*)")
          .order("last_message_at", { ascending: false, nullsFirst: false }),
        supabase.rpc("my_assigned_conversation_ids"),
      ]);

      if (cancelled) return;

      if (!assignedGate.current.isLatest(assignedSeq)) {
        // A newer "My leads" answer is already in; keep it.
      } else if (assigned.error) {
        // Say so: without this list a counsellor silently sees fewer leads.
        console.error("Failed to fetch assigned leads:", {
          message: assigned.error.message,
          code: assigned.error.code,
        });
        toast.error("Could not load all your leads. Refresh to try again.");
      } else {
        setAssignedIds(new Set((assigned.data as string[]) ?? []));
      }

      if (error) {
        // Supabase errors have non-enumerable properties — log fields explicitly
        console.error("Failed to fetch conversations:", {
          message: error.message,
          details: error.details,
          hint: error.hint,
          code: error.code,
        });
        setLoading(false);
        return;
      }

      onConversationsLoadedRef.current(
        sortConversationsByActivity((data as Conversation[]) ?? []),
      );
      setLoading(false);
    })();

    return () => {
      cancelled = true;
    };
    // `resyncToken` is included so the parent can force a refetch when
    // the realtime channel reconnects or the tab regains focus — catches
    // up on any events sent while the WS was disconnected or throttled.
  }, [resyncToken]);

  // Ask the server for "My leads" again, quietly: on a new chat or a changed
  // owner (realtime), after a follow-up is logged (Not interested drops a
  // lead), and every minute for assignments and stage moves that leave the
  // conversation row alone. A failed refresh keeps the last good set.
  const refreshTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
  const refreshAssigned = useCallback(() => {
    if (refreshTimer.current) clearTimeout(refreshTimer.current);
    refreshTimer.current = setTimeout(() => {
      refreshTimer.current = null;
      void assignedGate.current.run(
        async () => await createClient().rpc("my_assigned_conversation_ids"),
        ({ data, error }) => {
          if (error) {
            console.error("Failed to refresh assigned leads:", {
              message: error.message,
              code: error.code,
            });
            return;
          }
          setAssignedIds(new Set((data as string[]) ?? []));
        },
      );
    }, 800);
  }, []);

  // The minute poll only matters while "My leads" is on screen. Hidden tabs
  // catch up through the parent's resync when they come back; switching to
  // "My leads" asks once straight away.
  const filterRef = useRef(filter);
  useEffect(() => {
    const prev = filterRef.current;
    filterRef.current = filter;
    if (filter === "mine" && prev !== "mine") refreshAssigned();
  }, [filter, refreshAssigned]);

  const ownersRef = useRef<Map<string, string | null> | null>(null);
  useEffect(() => {
    if (loading) return;
    const prev = ownersRef.current;
    ownersRef.current = ownerMap(conversations);
    // The first loaded list came with its own set; only later changes count.
    if (prev && ownersChanged(prev, conversations)) refreshAssigned();
  }, [conversations, loading, refreshAssigned]);

  useEffect(() => {
    const off = onFollowUpsChanged(refreshAssigned);
    const timer = setInterval(() => {
      if (document.hidden || filterRef.current !== "mine") return;
      refreshAssigned();
    }, 60_000);
    return () => {
      off();
      clearInterval(timer);
      if (refreshTimer.current) clearTimeout(refreshTimer.current);
    };
  }, [refreshAssigned]);

  const filtered = useMemo(() => {
    let result = filterByNumber(
      filterConversations(conversations, filter, profileId, assignedIds),
      numberFilter,
      counsellorIds,
    );

    if (search.trim()) {
      const q = search.toLowerCase();
      result = result.filter((c) => {
        const name = c.contact?.name?.toLowerCase() ?? "";
        const phone = c.contact?.phone?.toLowerCase() ?? "";
        const lastMsg = c.last_message_text?.toLowerCase() ?? "";
        return name.includes(q) || phone.includes(q) || lastMsg.includes(q);
      });
    }

    return sortConversationsByActivity(result);
  }, [conversations, filter, search, profileId, assignedIds, numberFilter, counsellorIds]);

  const handleSearchChange = useCallback(
    (e: React.ChangeEvent<HTMLInputElement>) => {
      setSearch(e.target.value);
    },
    []
  );

  const handleSelect = useCallback(
    (conv: Conversation) => {
      onSelect(conv);
    },
    [onSelect]
  );

  const activeFilter = filterOptions.find((o) => o.value === filter);
  const activeNumber = numberOptions.find((o) => o.value === numberFilter);

  return (
    // w-full on mobile so the list occupies the whole viewport when it's
    // the single pane showing; fixed 320px on desktop where it shares the
    // row with the thread + contact sidebar.
    <div className="flex h-full w-full flex-col border-r border-border bg-card lg:w-80">
      {/* Search + Filter */}
      <div className="space-y-2 border-b border-border p-3">
        <div className="relative">
          <Search className="absolute left-3 top-1/2 h-4 w-4 -translate-y-1/2 text-muted-foreground" />
          <Input
            value={search}
            onChange={handleSearchChange}
            placeholder="Search conversations..."
            className="border-border bg-muted pl-9 text-sm text-foreground placeholder-muted-foreground focus:border-primary/50"
          />
        </div>

        <div className="flex items-center gap-1">
          <DropdownMenu>
            <DropdownMenuTrigger className="inline-flex items-center justify-center h-7 gap-1 px-2 text-xs text-muted-foreground hover:text-foreground rounded-md hover:bg-muted">
                {activeFilter?.label ?? "All"}
                <ChevronDown className="h-3 w-3" />
            </DropdownMenuTrigger>
            <DropdownMenuContent
              align="start"
              className="border-border bg-popover"
            >
              {filterOptions.map((opt) => (
                <DropdownMenuItem
                  key={opt.value}
                  onClick={() => setFilter(opt.value)}
                  className={cn(
                    "text-sm",
                    filter === opt.value
                      ? "text-primary"
                      : "text-popover-foreground"
                  )}
                >
                  {opt.label}
                </DropdownMenuItem>
              ))}
            </DropdownMenuContent>
          </DropdownMenu>

          {numberOptions.length > 0 && (
            <DropdownMenu>
              <DropdownMenuTrigger className="inline-flex items-center justify-center h-7 gap-1 px-2 text-xs text-muted-foreground hover:text-foreground rounded-md hover:bg-muted">
                  <Phone className="h-3 w-3" />
                  {activeNumber?.label ?? "All numbers"}
                  <ChevronDown className="h-3 w-3" />
              </DropdownMenuTrigger>
              <DropdownMenuContent
                align="start"
                className="border-border bg-popover"
              >
                {numberOptions.map((opt) => (
                  <DropdownMenuItem
                    key={opt.value}
                    onClick={() => setNumberFilter(opt.value)}
                    className={cn(
                      "text-sm",
                      numberFilter === opt.value
                        ? "text-primary"
                        : "text-popover-foreground"
                    )}
                  >
                    {opt.label}
                  </DropdownMenuItem>
                ))}
              </DropdownMenuContent>
            </DropdownMenu>
          )}
        </div>
      </div>

      {/* Conversation Items.
          `min-h-0` is load-bearing: a flex child defaults to
          min-height:auto, so without it this ScrollArea grows to fit
          every conversation instead of shrinking to the remaining
          space — the list then overflows and gets clipped by the
          parent's overflow-hidden with no scrollbar (issue #229). */}
      <ScrollArea className="min-h-0 flex-1">
        {loading ? (
          <div className="flex items-center justify-center py-12">
            <div className="h-5 w-5 animate-spin rounded-full border-2 border-primary border-t-transparent" />
          </div>
        ) : filtered.length === 0 ? (
          <div className="px-4 py-12 text-center">
            <p className="text-sm text-muted-foreground">No conversations found</p>
          </div>
        ) : (
          <div className="flex flex-col">
            {filtered.map((conv) => (
              <ConversationItem
                key={conv.id}
                conversation={conv}
                isActive={conv.id === activeConversationId}
                onSelect={handleSelect}
                sourceNumber={
                  showNumberBadges && conv.phone_number_id
                    ? numberLabels?.[conv.phone_number_id]
                    : undefined
                }
                holdLabel={holdChipLabel(
                  conv.contact_id ? holds.get(conv.contact_id) : undefined,
                  profile?.id,
                )}
              />
            ))}
          </div>
        )}
      </ScrollArea>
    </div>
  );
}

interface ConversationItemProps {
  conversation: Conversation;
  isActive: boolean;
  onSelect: (conversation: Conversation) => void;
  /** Human label of the business number this thread belongs to (multi-number). */
  sourceNumber?: string;
  /** "With Jay": another counsellor is in contact with this lead (KB-FIRSTCONTACT). */
  holdLabel?: string | null;
}

function ConversationItem({
  conversation,
  isActive,
  onSelect,
  sourceNumber,
  holdLabel,
}: ConversationItemProps) {
  const contact = conversation.contact;
  const displayName = contact?.name || contact?.phone || "Unknown";
  const initials = displayName.charAt(0).toUpperCase();

  const handleClick = useCallback(() => {
    onSelect(conversation);
  }, [onSelect, conversation]);

  const timeAgo = conversation.last_message_at
    ? formatDistanceToNow(new Date(conversation.last_message_at), {
        addSuffix: false,
      })
    : "";

  return (
    <button
      onClick={handleClick}
      className={cn(
        "flex w-full items-start gap-3 px-3 py-3 text-left transition-colors hover:bg-muted/50",
        isActive && "border-l-2 border-primary bg-muted/70"
      )}
    >
      {/* Avatar */}
      <div className="flex h-10 w-10 shrink-0 items-center justify-center rounded-full bg-muted text-sm font-medium text-foreground">
        {contact?.avatar_url ? (
          // Arbitrary user-supplied avatar URL — see contact-sidebar.
          // eslint-disable-next-line @next/next/no-img-element
          <img
            src={contact.avatar_url}
            alt={displayName}
            className="h-10 w-10 rounded-full object-cover"
          />
        ) : (
          initials
        )}
      </div>

      {/* Content */}
      <div className="min-w-0 flex-1">
        <div className="flex items-center justify-between gap-2">
          <span className="truncate text-sm font-medium text-foreground">
            {displayName}
          </span>
          <span className="shrink-0 text-[10px] text-muted-foreground">{timeAgo}</span>
        </div>
        <div className="mt-0.5 flex items-center justify-between gap-2">
          <p className="truncate text-xs text-muted-foreground">
            {conversation.last_message_text || "No messages yet"}
          </p>
          <div className="flex shrink-0 items-center gap-1.5">
            {conversation.unread_count > 0 && (
              <span className="flex h-4 min-w-4 items-center justify-center rounded-full bg-primary px-1 text-[10px] font-bold text-primary-foreground">
                {conversation.unread_count}
              </span>
            )}
            <span
              className={cn(
                "h-2 w-2 rounded-full",
                STATUS_COLORS[conversation.status]
              )}
              title={conversation.status}
            />
          </div>
        </div>
        {sourceNumber && (
          <span
            className="mt-1 inline-flex max-w-full items-center gap-1 rounded bg-muted px-1.5 py-0.5 text-[10px] font-medium text-muted-foreground"
            title={`Incoming WhatsApp number: ${sourceNumber}`}
          >
            <Phone className="h-2.5 w-2.5 shrink-0" />
            <span className="truncate">{sourceNumber}</span>
          </span>
        )}
        {holdLabel && (
          <span
            className={cn(
              "mt-1 inline-flex max-w-full items-center gap-1 rounded bg-amber-500/15 px-1.5 py-0.5 text-[10px] font-medium text-amber-800 dark:text-amber-200",
              sourceNumber && "ml-1",
            )}
          >
            <Users className="h-2.5 w-2.5 shrink-0" />
            <span className="truncate">{holdLabel}</span>
          </span>
        )}
      </div>
    </button>
  );
}
