import { describe, expect, it, vi } from 'vitest';

import { createCallingListsStore, STALE_MS } from './lists-store';
import type { CallingList } from './types';

const A = 'user-a';
const B = 'user-b';

function list(name: string): CallingList {
  return {
    id: `00000000-0000-4000-8000-${name.padStart(12, '0')}`,
    name,
    total: 2,
    marked: 0,
    isCaller: true,
  };
}

/** A promise the test settles by hand, to control when an answer lands. */
function deferred<T>() {
  let resolve!: (v: T) => void;
  let reject!: (e: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function setup() {
  const asks: Array<ReturnType<typeof deferred<CallingList[]>>> = [];
  const load = vi.fn(() => {
    const d = deferred<CallingList[]>();
    asks.push(d);
    return d.promise;
  });
  const clock = { now: 1_000_000 };
  const wired: {
    focus?: () => void;
    auth?: (userId: string | null) => void;
  } = {};
  const stop = vi.fn();
  const store = createCallingListsStore({
    load,
    now: () => clock.now,
    listen: (on) => {
      wired.focus = on.focus;
      wired.auth = on.auth;
      return stop;
    },
  });
  const seen = vi.fn();
  const unsubscribe = store.subscribe(seen);
  const flush = () => new Promise<void>((done) => setTimeout(done, 0));
  /** Settle the newest request. */
  const answer = async (lists: CallingList[]) => {
    asks.at(-1)!.resolve(lists);
    await flush();
  };
  const fail = async () => {
    asks.at(-1)!.reject(new Error('offline'));
    await flush();
  };
  return {
    store,
    load,
    asks,
    clock,
    wired,
    stop,
    seen,
    unsubscribe,
    flush,
    answer,
    fail,
  };
}

describe('createCallingListsStore', () => {
  it('is loading, and asks nothing, until it knows the user', () => {
    const t = setup();
    expect(t.store.getSnapshot()).toEqual({
      userId: null,
      status: 'loading',
      lists: [],
    });
    expect(t.load).not.toHaveBeenCalled();
  });

  it('asks once for a user and gives the answer to every subscriber', async () => {
    const t = setup();
    t.store.setUser(A);
    t.store.setUser(A);
    t.store.revisit();
    expect(t.load).toHaveBeenCalledTimes(1);
    expect(t.store.getSnapshot().status).toBe('loading');

    await t.answer([list('1')]);
    expect(t.store.getSnapshot()).toEqual({
      userId: A,
      status: 'ready',
      lists: [list('1')],
    });
    expect(t.seen).toHaveBeenCalled();
  });

  it('keeps a failure apart from an empty answer', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.fail();
    expect(t.store.getSnapshot()).toEqual({
      userId: A,
      status: 'failed',
      lists: [],
    });
  });

  it('retries a failure on Retry', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.fail();
    t.store.retry();
    expect(t.store.getSnapshot().status).toBe('loading');
    expect(t.load).toHaveBeenCalledTimes(2);
    await t.answer([list('1')]);
    expect(t.store.getSnapshot().status).toBe('ready');
    expect(t.store.getSnapshot().lists).toHaveLength(1);
  });

  it('Retry does nothing unless the last answer failed', async () => {
    const t = setup();
    t.store.setUser(A);
    t.store.retry();
    await t.answer([list('1')]);
    t.store.retry();
    expect(t.load).toHaveBeenCalledTimes(1);
    expect(t.store.getSnapshot().status).toBe('ready');
  });

  it('retries a failure when a screen mounts and when the window gets focus', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.fail();
    t.store.revisit();
    expect(t.store.getSnapshot().status).toBe('loading');
    expect(t.load).toHaveBeenCalledTimes(2);
    await t.fail();
    t.wired.focus!();
    expect(t.store.getSnapshot().status).toBe('loading');
    expect(t.load).toHaveBeenCalledTimes(3);
  });

  it('never keeps an empty answer: the next screen asks again', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.answer([]);
    expect(t.store.getSnapshot()).toMatchObject({ status: 'ready', lists: [] });

    t.store.revisit();
    // Loading, not "no list", until the fresh answer is in.
    expect(t.store.getSnapshot().status).toBe('loading');
    expect(t.load).toHaveBeenCalledTimes(2);
    await t.answer([list('1')]);
    expect(t.store.getSnapshot().lists).toHaveLength(1);
  });

  it('keeps an answer with a list for the next screen', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.answer([list('1')]);
    t.store.revisit();
    expect(t.load).toHaveBeenCalledTimes(1);
    expect(t.store.getSnapshot().status).toBe('ready');
  });

  it('asks again on focus only when the answer is older than a minute', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.answer([]);

    t.clock.now += STALE_MS;
    t.wired.focus!();
    expect(t.load).toHaveBeenCalledTimes(1);

    t.clock.now += 1;
    t.wired.focus!();
    t.wired.focus!();
    expect(t.load).toHaveBeenCalledTimes(2);
    // The old answer stays up while the new one is on its way.
    expect(t.store.getSnapshot().status).toBe('ready');

    await t.answer([list('1')]);
    expect(t.store.getSnapshot().lists).toHaveLength(1);

    // The clock restarts with the new answer.
    t.wired.focus!();
    expect(t.load).toHaveBeenCalledTimes(2);
  });

  it('keeps the last good answer when a background refresh fails', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.answer([list('1')]);
    t.clock.now += STALE_MS + 1;
    t.wired.focus!();
    await t.fail();
    expect(t.store.getSnapshot()).toMatchObject({ status: 'ready' });
    expect(t.store.getSnapshot().lists).toHaveLength(1);
    // Still stale, so the next focus tries again.
    t.wired.focus!();
    expect(t.load).toHaveBeenCalledTimes(3);
  });

  it('does not tell subscribers when a refresh brings the same lists', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.answer([list('1')]);
    const before = t.store.getSnapshot();
    t.seen.mockClear();
    t.clock.now += STALE_MS + 1;
    t.wired.focus!();
    await t.answer([list('1')]);
    expect(t.store.getSnapshot()).toBe(before);
    expect(t.seen).not.toHaveBeenCalled();
  });

  it('drops an answer that arrives after the user changed', async () => {
    const t = setup();
    t.store.setUser(A);
    const forA = t.asks[0];
    t.store.setUser(B);
    expect(t.load).toHaveBeenCalledTimes(2);

    forA.resolve([list('1')]);
    await t.flush();
    expect(t.store.getSnapshot()).toEqual({
      userId: B,
      status: 'loading',
      lists: [],
    });

    await t.answer([]);
    expect(t.store.getSnapshot()).toEqual({
      userId: B,
      status: 'ready',
      lists: [],
    });
  });

  it('forgets everything when the user signs out', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.answer([list('1')]);
    t.store.setUser(null);
    expect(t.store.getSnapshot()).toEqual({
      userId: null,
      status: 'loading',
      lists: [],
    });
    expect(t.load).toHaveBeenCalledTimes(1);
  });

  it('clears on a sign-out event, and drops an answer asked before it', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.answer([list('1')]);
    t.clock.now += STALE_MS + 1;
    t.wired.focus!();
    const stale = t.asks.at(-1)!;

    t.wired.auth!(null);
    expect(t.store.getSnapshot()).toEqual({
      userId: null,
      status: 'loading',
      lists: [],
    });
    stale.resolve([list('1')]);
    await t.flush();
    expect(t.store.getSnapshot().lists).toEqual([]);
  });

  it('clears and asks again when another user signs in', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.answer([list('1')]);

    t.wired.auth!(B);
    expect(t.store.getSnapshot()).toEqual({
      userId: B,
      status: 'loading',
      lists: [],
    });
    expect(t.load).toHaveBeenCalledTimes(2);
    await t.answer([]);
    expect(t.store.getSnapshot()).toMatchObject({ userId: B, lists: [] });
  });

  it('never stores an answer that was asked before a sign-in event', async () => {
    const t = setup();
    t.store.setUser(A);
    const before = t.asks[0];

    // Same user id, but the request ran before the session was confirmed.
    t.wired.auth!(A);
    expect(t.load).toHaveBeenCalledTimes(2);
    before.resolve([list('1')]);
    await t.flush();
    expect(t.store.getSnapshot().status).toBe('loading');

    await t.answer([list('2')]);
    expect(t.store.getSnapshot().lists).toEqual([list('2')]);
  });

  it('keeps the answer on a repeat sign-in event for the same user', async () => {
    const t = setup();
    t.store.setUser(A);
    await t.answer([list('1')]);
    const before = t.store.getSnapshot();
    // Supabase sends SIGNED_IN again each time the tab comes back into view.
    t.wired.auth!(A);
    expect(t.store.getSnapshot()).toBe(before);
    expect(t.load).toHaveBeenCalledTimes(1);
  });

  it('listens for focus and sign-in only while someone is subscribed', () => {
    const t = setup();
    const second = t.store.subscribe(() => {});
    expect(t.stop).not.toHaveBeenCalled();
    second();
    expect(t.stop).not.toHaveBeenCalled();
    t.unsubscribe();
    expect(t.stop).toHaveBeenCalledTimes(1);
  });
});
