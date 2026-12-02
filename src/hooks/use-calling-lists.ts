'use client';

import { useEffect, useSyncExternalStore } from 'react';

import { createClient } from '@/lib/supabase/client';
import { useAuth } from '@/hooks/use-auth';
import {
  createCallingListsStore,
  type ListsSnapshot,
} from '@/lib/calling-list/lists-store';
import { fetchCallingLists } from '@/lib/calling-list/queries';
import type { CallingList } from '@/lib/calling-list/types';

/**
 * One store for the browser session, shared by the sidebar and the page, so
 * both see the same answer from one request. It is only ever touched from
 * effects, so nothing is stored while a page renders on the server.
 */
const store = createCallingListsStore({
  load: () => fetchCallingLists(createClient()),
  now: () => Date.now(),
  listen: ({ focus, auth }) => {
    const onFocus = () => focus();
    window.addEventListener('focus', onFocus);
    // The session the requests really run as. SIGNED_IN also arrives each time
    // the tab comes back into view; the store keeps the answer for the same user.
    const {
      data: { subscription },
    } = createClient().auth.onAuthStateChange((event, session) => {
      if (event === 'SIGNED_OUT' || event === 'SIGNED_IN') {
        auth(session?.user?.id ?? null);
      }
    });
    return () => {
      window.removeEventListener('focus', onFocus);
      subscription.unsubscribe();
    };
  },
});

const NOT_KNOWN: ListsSnapshot = { userId: null, status: 'loading', lists: [] };
const NO_LISTS: CallingList[] = [];

export interface CallingListsState {
  lists: CallingList[];
  /** True until the database has answered for the signed-in user. */
  loading: boolean;
  /** The lookup failed. This is not "no list": do not act as if it were. */
  failed: boolean;
  /** Ask again after a failure. */
  retry: () => void;
}

/**
 * KB-CALLLIST: the calling lists the signed-in user may use (`my_calling_lists`,
 * migration 112). Drives both the sidebar item and the page.
 *
 * `lists` is empty unless the database has answered, for this user, with at
 * least one list, so nothing that depends on a list can show early. A failed
 * lookup is reported as `failed`, never as an empty answer. An empty or failed
 * answer is asked for again when the next screen mounts and when the window
 * gets focus (see `lists-store.ts` for the exact rules).
 */
export function useCallingLists(): CallingListsState {
  const { user } = useAuth();
  const userId = user?.id ?? null;
  const snapshot = useSyncExternalStore(
    store.subscribe,
    store.getSnapshot,
    () => NOT_KNOWN
  );

  useEffect(() => {
    store.setUser(userId);
  }, [userId]);

  // After `setUser`, so the first mount asks once, not twice.
  useEffect(() => {
    store.revisit();
  }, []);

  // An answer for another user (the session changed before the auth context
  // caught up) is not an answer.
  const mine = userId !== null && snapshot.userId === userId;
  return {
    lists: mine && snapshot.status === 'ready' ? snapshot.lists : NO_LISTS,
    loading: !mine || snapshot.status === 'loading',
    failed: mine && snapshot.status === 'failed',
    retry: store.retry,
  };
}
