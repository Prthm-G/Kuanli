import { createElement as h } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import { createEffectRoot, type EffectRoot } from '@/lib/testing/effect-root';

type Answer = { data: unknown; error: { message: string } | null };

const world = vi.hoisted(() => ({
  userId: null as string | null,
  /** One entry per `my_calling_lists` call; the test settles each by hand. */
  asks: [] as Array<(answer: Answer) => void>,
  authListener: null as
    | null
    | ((event: string, session: { user: { id: string } } | null) => void),
}));

vi.mock('@/hooks/use-auth', () => ({
  useAuth: () => ({ user: world.userId ? { id: world.userId } : null }),
}));
vi.mock('@/lib/supabase/client', () => ({
  createClient: () => ({
    rpc: () =>
      new Promise<Answer>((resolve) => {
        world.asks.push(resolve);
      }),
    auth: {
      onAuthStateChange: (listener: typeof world.authListener) => {
        world.authListener = listener;
        return {
          data: {
            subscription: {
              unsubscribe: () => {
                world.authListener = null;
              },
            },
          },
        };
      },
    },
  }),
}));

import { useCallingLists } from './use-calling-lists';

type Seen = ReturnType<typeof useCallingLists>;

const RAW = [
  {
    id: '00000000-0000-4000-8000-0000000000a1',
    name: 'Sample list',
    total: 2,
    marked: 0,
    is_caller: true,
  },
];

describe('useCallingLists', () => {
  let root: EffectRoot;
  let seen: Seen;
  let clock: number;
  let users = 0;

  function Probe() {
    seen = useCallingLists();
    return null;
  }
  /** A user no earlier test has used, so each test starts with nothing known. */
  const newUser = () => `user-${++users}`;
  const answer = async (data: unknown) => {
    world.asks.at(-1)!({ data, error: null });
    await root.settle();
  };
  const fail = async () => {
    world.asks.at(-1)!({ data: null, error: { message: 'offline' } });
    await root.settle();
  };

  beforeEach(async () => {
    world.asks.length = 0;
    world.userId = newUser();
    clock = 1_000_000;
    vi.spyOn(Date, 'now').mockImplementation(() => clock);
    root = await createEffectRoot();
  });
  afterEach(async () => {
    await root.unmount();
    vi.restoreAllMocks();
  });

  it('is loading until the database answers, then gives the lists', async () => {
    await root.render(h(Probe));
    expect(seen).toMatchObject({ loading: true, failed: false, lists: [] });
    expect(world.asks).toHaveLength(1);

    await answer(RAW);
    expect(seen).toMatchObject({ loading: false, failed: false });
    expect(seen.lists).toEqual([
      {
        id: RAW[0].id,
        name: 'Sample list',
        total: 2,
        marked: 0,
        isCaller: true,
      },
    ]);
  });

  it('stays loading, and asks nothing, with no signed-in user', async () => {
    world.userId = null;
    await root.render(h(Probe));
    expect(seen).toMatchObject({ loading: true, failed: false, lists: [] });
    expect(world.asks).toHaveLength(0);
  });

  it('shares one request between the sidebar and the page', async () => {
    await root.render(h('div', null, h(Probe), h(Probe)));
    expect(world.asks).toHaveLength(1);
  });

  it('reports a failed lookup as failed, not as "no list", and retries on request', async () => {
    await root.render(h(Probe));
    await fail();
    expect(seen).toMatchObject({ loading: false, failed: true, lists: [] });

    seen.retry();
    await root.settle();
    expect(seen).toMatchObject({ loading: true, failed: false });
    expect(world.asks).toHaveLength(2);
    await answer(RAW);
    expect(seen).toMatchObject({ loading: false, failed: false });
    expect(seen.lists).toHaveLength(1);
  });

  it('retries a failed lookup when the next screen mounts', async () => {
    // The sidebar stays mounted; the page mounts later.
    await root.render(h('div', null, h(Probe, { key: 'sidebar' })));
    await fail();
    await root.render(
      h('div', null, h(Probe, { key: 'sidebar' }), h(Probe, { key: 'page' }))
    );
    expect(world.asks).toHaveLength(2);
    expect(seen).toMatchObject({ loading: true, failed: false });
  });

  it('asks again when the next screen mounts after an empty answer', async () => {
    await root.render(h('div', null, h(Probe, { key: 'sidebar' })));
    await answer([]);
    expect(seen).toMatchObject({ loading: false, failed: false, lists: [] });

    await root.render(
      h('div', null, h(Probe, { key: 'sidebar' }), h(Probe, { key: 'page' }))
    );
    expect(world.asks).toHaveLength(2);
    // Not "no list" until the fresh answer is in.
    expect(seen.loading).toBe(true);
    await answer(RAW);
    expect(seen.lists).toHaveLength(1);
  });

  it('asks again on window focus once the answer is a minute old', async () => {
    await root.render(h(Probe));
    await answer([]);

    clock += 30_000;
    await root.fire('focus');
    expect(world.asks).toHaveLength(1);

    clock += 30_001;
    await root.fire('focus');
    expect(world.asks).toHaveLength(2);
    await answer(RAW);
    expect(seen).toMatchObject({ loading: false, failed: false });
    expect(seen.lists).toHaveLength(1);
  });

  it('discards an answer when the user changes while it is on its way', async () => {
    await root.render(h(Probe));
    const first = world.asks[0];

    world.userId = newUser();
    await root.render(h(Probe));
    expect(world.asks).toHaveLength(2);

    first({ data: RAW, error: null });
    await root.settle();
    expect(seen).toMatchObject({ loading: true, lists: [] });

    await answer([]);
    expect(seen).toMatchObject({ loading: false, failed: false, lists: [] });
  });

  it('forgets the lists on sign-out', async () => {
    await root.render(h(Probe));
    await answer(RAW);
    expect(seen.lists).toHaveLength(1);

    world.authListener!('SIGNED_OUT', null);
    await root.settle();
    expect(seen).toMatchObject({ loading: true, lists: [] });
  });

  it('forgets the lists when another user signs in, before the app has caught up', async () => {
    await root.render(h(Probe));
    await answer(RAW);
    const other = newUser();

    // The session changed; the auth context still holds the first user.
    world.authListener!('SIGNED_IN', { user: { id: other } });
    await root.settle();
    expect(seen).toMatchObject({ loading: true, lists: [] });
    expect(world.asks).toHaveLength(2);

    await answer([]);
    // Still not shown: this answer belongs to a user the app has not shown yet.
    expect(seen).toMatchObject({ loading: true, lists: [] });

    world.userId = other;
    await root.render(h(Probe));
    expect(seen).toMatchObject({ loading: false, failed: false, lists: [] });
  });

  it('ignores other auth events and a repeat sign-in for the same user', async () => {
    const user = world.userId!;
    await root.render(h(Probe));
    await answer(RAW);

    world.authListener!('TOKEN_REFRESHED', { user: { id: user } });
    world.authListener!('SIGNED_IN', { user: { id: user } });
    await root.settle();
    expect(seen.lists).toHaveLength(1);
    expect(world.asks).toHaveLength(1);
  });

  it('stops listening when the last screen unmounts', async () => {
    await root.render(h(Probe));
    expect(world.authListener).not.toBeNull();
    await root.render(null);
    expect(world.authListener).toBeNull();
  });
});
