import { createElement as h } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import { createEffectRoot, type EffectRoot } from '@/lib/testing/effect-root';
import type { CallingList, CallingListRow } from '@/lib/calling-list/types';

const world = vi.hoisted(() => ({
  hook: {
    lists: [] as CallingList[],
    loading: true,
    failed: false,
    retry: () => {},
  },
  replace: (() => {}) as (path: string) => void,
  rows: [] as CallingListRow[],
}));

vi.mock('@/hooks/use-calling-lists', () => ({
  useCallingLists: () => world.hook,
}));
vi.mock('next/navigation', () => ({
  useRouter: () => ({ replace: (path: string) => world.replace(path) }),
}));
vi.mock('@/lib/supabase/client', () => ({ createClient: () => ({}) }));
vi.mock('@/lib/calling-list/queries', () => ({
  fetchCallingListRows: async () => world.rows,
  markCallingListRow: async () => null,
}));

import CallingListPage from './page';

// The counts on the list are deliberately not the counts of the rows below.
const LIST: CallingList = {
  id: '00000000-0000-4000-8000-0000000000a1',
  name: 'Sample list',
  total: 50,
  marked: 7,
  isCaller: true,
};

function row(position: number, result: CallingListRow['result']) {
  return {
    position,
    name: `Lead ${position}`,
    phone: `91999990001${position}`,
    leadCreatedAt: '2026-11-03T05:30:00Z',
    interest: 'Online MBA',
    summary: '',
    result,
    note: '',
    resultAt: null,
  } satisfies CallingListRow;
}

const state = (over: Partial<typeof world.hook>) => {
  world.hook = {
    lists: [],
    loading: false,
    failed: false,
    retry: () => {},
    ...over,
  };
};

beforeEach(() => {
  state({ loading: true });
  world.rows = [];
});

describe('CallingListPage, first paint', () => {
  const html = () => renderToStaticMarkup(h(CallingListPage));

  it('shows only a loading line until the lists are known', () => {
    expect(html()).toContain('Loading');
    expect(html()).not.toMatch(/calling list/i);
    expect(html()).not.toContain('<h1');
  });

  it('renders only the loading line when the answer is empty', () => {
    state({});
    expect(html()).not.toMatch(/calling list/i);
    expect(html()).not.toContain('<h1');
    expect(html()).not.toContain('<table');
  });

  it('shows a plain line and a Retry button when the lookup failed', () => {
    state({ failed: true });
    expect(html()).toContain('Could not load the calling list.');
    expect(html()).toMatch(/<button[^>]*>Retry<\/button>/);
    expect(html()).not.toContain('<h1');
    expect(html()).not.toContain('<table');
    expect(html()).not.toContain('Loading');
  });

  it('shows each list, with no counts before its rows arrive and no in-app links', () => {
    state({ lists: [LIST] });
    expect(html()).toContain('Calling list');
    expect(html()).toContain('Sample list');
    expect(html()).not.toContain('marked');
    expect(html()).not.toContain('/inbox');
    expect(html()).not.toContain('/contacts');
  });
});

describe('CallingListPage, once effects run', () => {
  let root: EffectRoot;
  let replace: ReturnType<typeof vi.fn<(path: string) => void>>;

  beforeEach(async () => {
    replace = vi.fn<(path: string) => void>();
    world.replace = replace;
    root = await createEffectRoot();
  });
  afterEach(async () => {
    await root.unmount();
  });

  it('does not redirect while the lists are loading', async () => {
    await root.render(h(CallingListPage));
    expect(replace).not.toHaveBeenCalled();
    expect(root.text()).toBe('Loading…');
  });

  it('redirects to the dashboard on a successful empty answer, and only then', async () => {
    await root.render(h(CallingListPage));
    expect(replace).not.toHaveBeenCalled();

    state({});
    await root.render(h(CallingListPage));
    expect(replace).toHaveBeenCalledTimes(1);
    expect(replace).toHaveBeenCalledWith('/dashboard');
    expect(root.text()).toBe('Loading…');
  });

  it('does not redirect when the lookup failed, and Retry asks again', async () => {
    const retry = vi.fn();
    state({ failed: true, retry });
    await root.render(h(CallingListPage));
    expect(replace).not.toHaveBeenCalled();
    expect(root.text()).toBe('Could not load the calling list.Retry');

    await root.click('Retry');
    expect(retry).toHaveBeenCalledTimes(1);
    expect(replace).not.toHaveBeenCalled();

    // Loading again after Retry, then a real empty answer: now it redirects.
    state({ loading: true });
    await root.render(h(CallingListPage));
    expect(replace).not.toHaveBeenCalled();
    state({});
    await root.render(h(CallingListPage));
    expect(replace).toHaveBeenCalledTimes(1);
  });

  it('does not redirect a user with a list, and counts marks from the rows', async () => {
    world.rows = [row(1, 'interested'), row(2, null), row(3, null)];
    state({ lists: [LIST] });
    await root.render(h(CallingListPage));
    expect(replace).not.toHaveBeenCalled();
    expect(root.text()).toContain('Sample list');
    expect(root.text()).toContain('1 of 3 marked');
    expect(root.text()).not.toContain('of 50 marked');
    expect(root.text()).toContain('Lead 2');
  });
});
