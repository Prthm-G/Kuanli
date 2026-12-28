/**
 * fetch for server-side Supabase clients.
 *
 * The public Supabase address goes out through the CDN and back to the same
 * host, so a short network blip loses webhook writes. When
 * SUPABASE_INTERNAL_URL is set, calls to the public address go to that one
 * instead; unset, nothing changes.
 *
 * Clients must still be created with the PUBLIC url: the session cookie is
 * named after its host (another host signs everyone out), and getPublicUrl /
 * createSignedUrl build links from it that browsers have to open.
 */
export const serverFetch: typeof fetch = (input, init) => {
  const internal = process.env.SUPABASE_INTERNAL_URL;
  if (!internal) return fetch(input, init);

  const url = new URL(input instanceof Request ? input.url : input);
  if (url.origin !== new URL(process.env.NEXT_PUBLIC_SUPABASE_URL!).origin) {
    return fetch(input, init);
  }
  const target = new URL(internal).origin + url.pathname + url.search;
  return fetch(
    input instanceof Request ? new Request(target, input) : target,
    init
  );
};
