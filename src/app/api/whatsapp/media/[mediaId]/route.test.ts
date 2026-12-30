import { beforeEach, describe, expect, it, vi } from 'vitest';

// The media proxy (094 follow-up): only media of a message the caller can see
// under RLS, and never cached by a shared cache. Made-up ids.

const h = vi.hoisted(() => ({
  user: { id: 'user-1' } as { id: string } | null,
  visible: [] as { id: string; sender_type?: string; created_at?: string }[],
  visibleError: null as unknown,
  messageFilters: [] as [string, unknown][],
  getMediaUrl: vi.fn(),
  downloadMedia: vi.fn(),
  getPrimaryConfig: vi.fn(async () => ({ access_token: 'enc' })),
  saved: null as Blob | null,
  download: vi.fn(async () => ({ data: h.saved, error: null })),
  upload: vi.fn(async () => ({ error: null as { message: string } | null })),
  buckets: [] as string[],
  admin: {
    storage: {
      from: (bucket: string) => {
        h.buckets.push(bucket);
        return { download: h.download, upload: h.upload };
      },
    },
  },
}));

vi.mock('@/lib/supabase/server', () => ({
  createClient: async () => ({
    auth: { getUser: async () => ({ data: { user: h.user }, error: null }) },
    from: (table: string) => {
      if (table === 'profiles') {
        return {
          select: () => ({
            eq: () => ({
              maybeSingle: async () => ({ data: { account_id: 'acc-1' } }),
            }),
          }),
        };
      }
      // messages, read with the caller's own session (RLS applies)
      return {
        select: () => ({
          eq: (c: string, v: unknown) => {
            h.messageFilters.push([c, v]);
            return {
              like: (lc: string, lv: unknown) => {
                h.messageFilters.push([`like ${lc}`, lv]);
                return {
                  limit: async () => ({
                    data: h.visible,
                    error: h.visibleError,
                  }),
                };
              },
            };
          },
        }),
      };
    },
  }),
}));
vi.mock('@/lib/whatsapp/config-resolver', () => ({
  getPrimaryConfig: h.getPrimaryConfig,
}));
vi.mock('@/lib/flows/admin-client', () => ({ supabaseAdmin: () => h.admin }));
vi.mock('@/lib/whatsapp/encryption', () => ({ decrypt: () => 'token' }));
vi.mock('@/lib/whatsapp/meta-api', () => ({
  getMediaUrl: h.getMediaUrl,
  downloadMedia: h.downloadMedia,
}));

import { GET } from './route';

const get = (id: string) =>
  GET(new Request(`http://localhost/api/whatsapp/media/${id}`), {
    params: Promise.resolve({ mediaId: id }),
  });

describe('GET /api/whatsapp/media/[mediaId]', () => {
  beforeEach(() => {
    h.user = { id: 'user-1' };
    h.visible = [];
    h.visibleError = null;
    h.messageFilters = [];
    h.saved = null;
    h.buckets = [];
    vi.clearAllMocks();
    h.getMediaUrl.mockResolvedValue({
      url: 'https://cdn.example.invalid/x',
      mimeType: 'image/jpeg',
    });
    h.downloadMedia.mockResolvedValue({
      buffer: Buffer.from('abc'),
      contentType: 'image/jpeg',
    });
  });

  it('401 without a session', async () => {
    h.user = null;
    expect((await get('9000000000001')).status).toBe(401);
    expect(h.getMediaUrl).not.toHaveBeenCalled();
  });

  it('404, and no Meta call, when no message the caller can see points at that media', async () => {
    const res = await get('9000000000001');
    expect(res.status).toBe(404);
    expect(h.messageFilters).toEqual([
      ['media_url', '/api/whatsapp/media/9000000000001'],
      ['like media_url', '/api/whatsapp/media/%'],
    ]);
    expect(h.getMediaUrl).not.toHaveBeenCalled();
  });

  it('404 when the lookup fails (fail closed)', async () => {
    h.visible = [{ id: 'm1' }];
    h.visibleError = { message: 'timeout' };
    expect((await get('9000000000001')).status).toBe(404);
    expect(h.getMediaUrl).not.toHaveBeenCalled();
  });

  it('proxies media of a visible message, with a private cache header', async () => {
    h.visible = [{ id: 'm1' }];
    const res = await get('9000000000001');
    expect(res.status).toBe(200);
    expect(res.headers.get('Cache-Control')).toBe('private, max-age=86400');
    expect(h.getMediaUrl).toHaveBeenCalledWith({
      mediaId: '9000000000001',
      accessToken: 'token',
    });
  });

  it('reads the token with the service client, for the caller\'s own account (099)', async () => {
    h.visible = [{ id: 'm1' }];
    await get('9000000000001');
    expect(h.getPrimaryConfig).toHaveBeenCalledWith(h.admin, 'acc-1');
  });

  // KB-FIXPASS-20261122: media Meta no longer holds is gone for good.
  it('410 with one warning line when Meta no longer has the media', async () => {
    h.visible = [{ id: 'm1' }];
    h.getMediaUrl.mockRejectedValueOnce(
      new Error(
        "Unsupported get request. Object with ID '9000000000001' does not exist, cannot be loaded due to missing permissions, or does not support this operation."
      )
    );
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    const error = vi.spyOn(console, 'error').mockImplementation(() => {});
    const res = await get('9000000000001');
    expect(res.status).toBe(410);
    expect(await res.json()).toEqual({
      error: 'Media no longer available on WhatsApp',
    });
    expect(warn).toHaveBeenCalledTimes(1);
    expect(error).not.toHaveBeenCalled();
    warn.mockRestore();
    error.mockRestore();
  });

  it('500 and the full error for any other failure', async () => {
    h.visible = [{ id: 'm1' }];
    const error = vi.spyOn(console, 'error').mockImplementation(() => {});
    for (const failure of [
      new TypeError('fetch failed'),
      new Error('relation "whatever" does not exist'),
      new Error('Error validating access token: Session has expired'),
    ]) {
      h.getMediaUrl.mockRejectedValueOnce(failure);
      expect((await get('9000000000001')).status).toBe(500);
    }
    expect(error).toHaveBeenCalledTimes(3);
    error.mockRestore();
  });

  // KB-KEEP-CHATS-116
  it('serves our own copy without asking Meta', async () => {
    h.visible = [{ id: 'm1' }];
    h.saved = new Blob(['kept'], { type: 'image/png' });
    const res = await get('9000000000001');
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Type')).toBe('image/png');
    expect(await res.text()).toBe('kept');
    expect(h.download).toHaveBeenCalledWith('account-acc-1/9000000000001');
    expect(h.getMediaUrl).not.toHaveBeenCalled();
  });

  it('never reads our copy for a message the caller cannot see', async () => {
    h.saved = new Blob(['kept'], { type: 'image/png' });
    expect((await get('9000000000001')).status).toBe(404);
    expect(h.download).not.toHaveBeenCalled();
  });

  it('keeps a private copy of what Meta returns, and still answers when that fails', async () => {
    h.visible = [{ id: 'm1' }];
    expect((await get('9000000000001')).status).toBe(200);
    expect(h.upload).toHaveBeenCalledWith(
      'account-acc-1/9000000000001',
      Buffer.from('abc'),
      { contentType: 'image/jpeg', upsert: true }
    );
    expect(new Set(h.buckets)).toEqual(new Set(['private-chat-media']));
    const error = vi.spyOn(console, 'error').mockImplementation(() => {});
    h.upload.mockResolvedValueOnce({ error: { message: 'disk full' } });
    expect((await get('9000000000001')).status).toBe(200);
    expect(error).toHaveBeenCalledTimes(1);
    error.mockRestore();
  });

  it.each([
    ['customer', 9, 410, 0],
    ['agent', 9, 410, 0],
    ['customer', 7, 200, 1],
    ['bot', 20, 200, 1],
    ['bot', 32, 410, 0],
  ])(
    'a %s file %i days old with no copy: %i, Meta asked %i time(s)',
    async (sender_type, days, status, asked) => {
      const created_at = new Date(Date.now() - days * 86_400_000).toISOString();
      h.visible = [{ id: 'm1', sender_type, created_at }];
      const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
      expect((await get('9000000000001')).status).toBe(status);
      expect(h.getMediaUrl).toHaveBeenCalledTimes(asked);
      warn.mockRestore();
    }
  );

  it('an old file with our own copy still opens', async () => {
    h.visible = [
      { id: 'm1', sender_type: 'customer', created_at: '2026-01-01T00:00:00Z' },
    ];
    h.saved = new Blob(['kept'], { type: 'image/png' });
    expect((await get('9000000000001')).status).toBe(200);
  });
});
