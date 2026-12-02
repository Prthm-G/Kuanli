import type { CallingList } from './types';

/**
 * KB-CALLLIST: which calling lists the signed-in user may use, held once for
 * the sidebar and the page. No React here; `useCallingLists` subscribes to it.
 *
 * The rules, each of them a way the tab could otherwise go wrong:
 * - A failed lookup is `failed`, never "no list": only a real empty answer may
 *   send a user away from the page.
 * - An empty answer is not kept: the next screen that mounts asks again, and
 *   so does the window getting focus once the answer is a minute old. A list
 *   loaded while the app is open shows up without a reload.
 * - An answer is stored only if it was asked after the last sign-in or
 *   sign-out and for the user the store holds now. Anything else is dropped.
 */

/** On focus, an answer older than this is asked for again. */
export const STALE_MS = 60_000;

export interface ListsSnapshot {
  /** The user this answer is for; null while signed out or unknown. */
  userId: string | null;
  status: 'loading' | 'ready' | 'failed';
  lists: CallingList[];
}

export interface ListsStoreOptions {
  /** `my_calling_lists()` for whoever is signed in right now. */
  load: () => Promise<CallingList[]>;
  now?: () => number;
  /**
   * Wires the two outside signals while the store has a subscriber: the window
   * getting focus, and a sign-in or sign-out (with the session's user id, null
   * when signed out). Returns the function that unwires them.
   */
  listen?: (on: {
    focus: () => void;
    auth: (userId: string | null) => void;
  }) => () => void;
}

export interface ListsStore {
  subscribe: (listener: () => void) => () => void;
  getSnapshot: () => ListsSnapshot;
  /** The user the app shows as signed in. A change forgets everything. */
  setUser: (userId: string | null) => void;
  /** A screen that uses the lists has mounted. */
  revisit: () => void;
  /** Ask again after a failure. */
  retry: () => void;
}

const NO_LISTS: CallingList[] = [];

export function createCallingListsStore({
  load,
  now = Date.now,
  listen,
}: ListsStoreOptions): ListsStore {
  let userId: string | null = null;
  let snapshot: ListsSnapshot = {
    userId: null,
    status: 'loading',
    lists: NO_LISTS,
  };
  /** When the answer on show arrived. */
  let answeredAt: number | null = null;
  /** Bumped to disown whatever request is in the air. */
  let request = 0;
  let asking = false;
  const listeners = new Set<() => void>();
  let unlisten: (() => void) | null = null;

  function show(next: ListsSnapshot) {
    const same =
      next.userId === snapshot.userId &&
      next.status === snapshot.status &&
      JSON.stringify(next.lists) === JSON.stringify(snapshot.lists);
    if (same) return;
    snapshot = next;
    for (const listener of listeners) listener();
  }

  function ask() {
    if (!userId || asking) return;
    asking = true;
    const mine = ++request;
    const forUser = userId;
    load().then(
      (lists) => {
        if (mine !== request) return;
        asking = false;
        answeredAt = now();
        show({ userId: forUser, status: 'ready', lists });
      },
      () => {
        if (mine !== request) return;
        asking = false;
        // A refresh that fails leaves the last good answer on show.
        if (snapshot.status !== 'ready') {
          show({ userId: forUser, status: 'failed', lists: NO_LISTS });
        }
      }
    );
  }

  /** Nothing asked before this point may be stored. */
  function disown() {
    request += 1;
    asking = false;
  }

  /** Back to "not known yet", then ask. */
  function startOver() {
    answeredAt = null;
    show({ userId, status: 'loading', lists: NO_LISTS });
    ask();
  }

  function refreshIfStale() {
    if (
      snapshot.status === 'ready' &&
      answeredAt !== null &&
      now() - answeredAt > STALE_MS
    ) {
      ask();
    }
  }

  function onFocus() {
    if (snapshot.status === 'failed') startOver();
    else refreshIfStale();
  }

  function onAuth(sessionUserId: string | null) {
    const wasAsking = asking;
    disown();
    if (sessionUserId !== userId) {
      userId = sessionUserId;
      startOver();
    } else if (wasAsking) {
      // Same user (the tab came back into view): the answer on show is theirs
      // and stays; only the request cut off above is asked again.
      ask();
    }
  }

  return {
    subscribe(listener) {
      listeners.add(listener);
      if (listeners.size === 1 && listen) {
        unlisten = listen({ focus: onFocus, auth: onAuth });
      }
      return () => {
        listeners.delete(listener);
        if (listeners.size === 0 && unlisten) {
          unlisten();
          unlisten = null;
        }
      };
    },
    getSnapshot: () => snapshot,
    setUser(next) {
      if (next === userId) return;
      disown();
      userId = next;
      startOver();
    },
    revisit() {
      const empty = snapshot.status === 'ready' && snapshot.lists.length === 0;
      if (snapshot.status === 'failed' || empty) startOver();
      else refreshIfStale();
    },
    retry() {
      if (snapshot.status === 'failed') startOver();
    },
  };
}
