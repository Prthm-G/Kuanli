import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

import { createServerClient } from '@supabase/ssr';
import { createClient } from '@supabase/supabase-js';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import { serverFetch } from './internal-fetch';

const PUBLIC = 'https://db.example.com';
const INTERNAL = 'http://gateway:8000';

let fetchMock: ReturnType<typeof vi.fn>;
const calledUrl = () => {
  const input = fetchMock.mock.calls[0][0];
  return input instanceof Request ? input.url : String(input);
};

beforeEach(() => {
  fetchMock = vi.fn(async () => new Response('[]', { status: 200 }));
  vi.stubGlobal('fetch', fetchMock);
  vi.stubEnv('NEXT_PUBLIC_SUPABASE_URL', PUBLIC);
  vi.stubEnv('SUPABASE_INTERNAL_URL', INTERNAL);
});
afterEach(() => {
  vi.unstubAllGlobals();
  vi.unstubAllEnvs();
});

describe('serverFetch', () => {
  it('sends string, URL and Request calls to the internal gateway', async () => {
    const path = '/rest/v1/t?select=a%2Cb&x=eq.1';
    for (const input of [
      PUBLIC + path,
      new URL(PUBLIC + path),
      new Request(PUBLIC + path),
    ]) {
      fetchMock.mockClear();
      await serverFetch(input);
      expect(calledUrl()).toBe(INTERNAL + path);
    }
  });

  it('keeps the method, headers and body', async () => {
    const init = { method: 'POST', headers: { apikey: 'k' }, body: '{"a":1}' };
    await serverFetch(`${PUBLIC}/rest/v1/t`, init);
    expect(fetchMock.mock.calls[0][1]).toBe(init);

    fetchMock.mockClear();
    await serverFetch(new Request(`${PUBLIC}/rest/v1/t`, init));
    const sent = fetchMock.mock.calls[0][0] as Request;
    expect(sent.method).toBe('POST');
    expect(sent.headers.get('apikey')).toBe('k');
    expect(await sent.text()).toBe('{"a":1}');
  });

  it('leaves other hosts alone, look-alikes included', async () => {
    for (const url of [
      'https://graph.example.net/x',
      'https://db.example.com.evil.test/rest/v1/t',
    ]) {
      fetchMock.mockClear();
      await serverFetch(url);
      expect(calledUrl()).toBe(url);
    }
  });

  it('uses the public address when no internal one is set', async () => {
    for (const value of [undefined, '']) {
      vi.stubEnv('SUPABASE_INTERNAL_URL', value);
      fetchMock.mockClear();
      await serverFetch(`${PUBLIC}/rest/v1/t`);
      expect(calledUrl()).toBe(`${PUBLIC}/rest/v1/t`);
    }
  });
});

describe('clients built on serverFetch', () => {
  it('query internally but keep handing out public file links', async () => {
    const db = createClient(PUBLIC, 'service-key', {
      global: { fetch: serverFetch },
    });
    await db.from('webhook_inbox').insert({ body: {} });
    expect(calledUrl()).toMatch(
      /^http:\/\/gateway:8000\/rest\/v1\/webhook_inbox/
    );

    expect(db.storage.from('b').getPublicUrl('a.png').data.publicUrl).toBe(
      `${PUBLIC}/storage/v1/object/public/b/a.png`
    );

    fetchMock.mockImplementation(
      async () =>
        new Response('{"signedURL":"/object/sign/b/a.png?token=t"}', {
          status: 200,
          headers: { 'content-type': 'application/json' },
        })
    );
    const { data } = await db.storage.from('b').createSignedUrl('a.png', 60);
    expect(data?.signedUrl).toBe(
      `${PUBLIC}/storage/v1/object/sign/b/a.png?token=t`
    );
  });

  it('still read the session cookie named after the public host', async () => {
    const user = { id: 'u1' };
    fetchMock.mockImplementation(
      async () =>
        new Response(JSON.stringify(user), {
          status: 200,
          headers: { 'content-type': 'application/json' },
        })
    );
    const session = {
      access_token: 'a.b.c',
      refresh_token: 'r',
      expires_at: Math.floor(Date.now() / 1000) + 3600,
      expires_in: 3600,
      token_type: 'bearer',
      user,
    };
    const value =
      'base64-' + Buffer.from(JSON.stringify(session)).toString('base64url');
    const supabase = createServerClient(PUBLIC, 'anon', {
      global: { fetch: serverFetch },
      cookies: {
        getAll: () => [{ name: 'sb-db-auth-token', value }],
        setAll: () => {},
      },
    });
    const { data } = await supabase.auth.getUser();
    expect(data.user?.id).toBe('u1');
    expect(calledUrl()).toBe(`${INTERNAL}/auth/v1/user`);
  });
});

// A server client added later without serverFetch would quietly go back to the
// public route, so every non-browser client is checked at the source.
it('every server-side client uses serverFetch', () => {
  const files = readdirSync('src', { recursive: true, encoding: 'utf8' })
    .filter((f) => /\.tsx?$/.test(f) && !/\.test\.tsx?$/.test(f))
    .map((f) => join('src', f))
    .filter((f) => {
      const code = readFileSync(f, 'utf8');
      return (
        /create\w*Client\(\s*process\.env\.NEXT_PUBLIC_SUPABASE_URL!/.test(
          code
        ) && !code.includes('createBrowserClient(')
      );
    });
  expect(files.length).toBeGreaterThanOrEqual(7);
  const missing = files.filter(
    (f) => !readFileSync(f, 'utf8').includes('global: { fetch: serverFetch }')
  );
  expect(missing).toEqual([]);
});
