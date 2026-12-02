import { createElement as h } from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import { beforeEach, describe, expect, it, vi } from 'vitest';

import type { CallingList } from '@/lib/calling-list/types';

const state = vi.hoisted(() => ({
  role: 'agent' as 'owner' | 'admin' | 'agent' | 'viewer',
  calling: {
    lists: [] as CallingList[],
    loading: true,
    failed: false,
    retry: () => {},
  },
}));

vi.mock('next/navigation', () => ({ usePathname: () => '/dashboard' }));
vi.mock('next/image', () => ({ default: () => null }));
vi.mock('@/hooks/use-auth', () => ({
  useAuth: () => ({
    profile: null,
    profileLoading: false,
    account: null,
    accountRole: state.role,
    signOut: async () => {},
  }),
}));
vi.mock('@/hooks/use-total-unread', () => ({ useTotalUnread: () => 0 }));
vi.mock('@/hooks/use-followup-due-count', () => ({
  useFollowupDueCount: () => 0,
}));
vi.mock('@/hooks/use-calling-lists', () => ({
  useCallingLists: () => state.calling,
}));

import { Sidebar } from './sidebar';

const LIST: CallingList = {
  id: '00000000-0000-4000-8000-0000000000a1',
  name: 'Sample list',
  total: 50,
  marked: 0,
  isCaller: true,
};

const render = () => renderToStaticMarkup(h(Sidebar));
const calling = (over: Partial<typeof state.calling>) => {
  state.calling = {
    lists: [],
    loading: false,
    failed: false,
    retry: () => {},
    ...over,
  };
};

describe('Sidebar calling list item', () => {
  beforeEach(() => {
    state.role = 'agent';
    calling({ loading: true });
  });

  it('does not render while the lists are loading', () => {
    const html = render();
    expect(html).toContain('Work Queue');
    expect(html).not.toContain('Calling List');
    expect(html).not.toContain('/calling-list');
  });

  it('does not render when the hook returns no list, whatever the role', () => {
    for (const role of ['owner', 'admin', 'agent', 'viewer'] as const) {
      state.role = role;
      calling({});
      const html = render();
      expect(html).not.toContain('Calling List');
      expect(html).not.toContain('/calling-list');
    }
  });

  it('does not render when the lookup failed', () => {
    calling({ failed: true });
    const html = render();
    expect(html).not.toContain('Calling List');
    expect(html).not.toContain('/calling-list');
  });

  it('renders after Follow-ups when the hook returns a list', () => {
    calling({ lists: [LIST] });
    const html = render();
    expect(html).toContain('href="/calling-list"');
    expect(html.indexOf('Calling List')).toBeGreaterThan(
      html.indexOf('Follow-ups')
    );
    expect(html.indexOf('Calling List')).toBeLessThan(html.indexOf('Contacts'));
  });
});
