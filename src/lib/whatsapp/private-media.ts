import type { SupabaseClient } from '@supabase/supabase-js';
import { MEDIA_MAX_BYTES } from '@/lib/storage/upload-media';
import { decrypt } from './encryption';
import { supabaseAdmin } from '@/lib/flows/admin-client';
import { getPrimaryConfig } from './config-resolver';
import { downloadMedia, getMediaUrl } from './meta-api';

/**
 * Kuanli's own copy of WhatsApp media that must not sit in the public
 * `chat-media` bucket: chats on a counsellor's own number (KB-KEEP-CHATS-116).
 *
 * Meta drops media of an incoming or echoed message after 7 days, and
 * sooner when it is deleted on the phone. The message keeps its
 * /api/whatsapp/media/<id> link, whose route checks that the caller can see
 * the message; only then are the bytes read from here. The bucket is private
 * and has no storage policy, so only the service role reaches it.
 */
export const PRIVATE_MEDIA_BUCKET = 'private-chat-media';

type Storage = Pick<SupabaseClient, 'storage'>['storage'];
export interface MediaFile {
  buffer: Buffer;
  contentType: string;
}

export const privateMediaPath = (accountId: string, mediaId: string) =>
  `account-${accountId}/${mediaId}`;

class MediaExpiredError extends Error {}

const DAY_MS = 24 * 60 * 60 * 1000;

/**
 * Past the time Meta keeps a file: 7 days for media of a webhook (a customer's
 * message, or an echo of the counsellor's phone), 30 for media the bot sent by
 * id. One day of slack each. Asking anyway only uses up the app's request
 * limit, and a new photo cannot be saved while that limit is reached.
 */
export const isPastMetaRetention = (
  message: { sender_type: string; created_at: string },
  now = Date.now()
) =>
  now - Date.parse(message.created_at) >
  (message.sender_type === 'bot' ? 31 : 8) * DAY_MS;

/** True when Meta says it no longer holds the media, so a retry cannot help. */
export const isMediaGone = (error: unknown) =>
  error instanceof MediaExpiredError ||
  /Unsupported get request\. Object with ID '[^']*' does not exist/.test(
    error instanceof Error ? error.message : String(error)
  );

/** Best effort: never throws, because its callers must still answer. */
export async function savePrivateMedia(
  storage: Storage,
  accountId: string,
  mediaId: string,
  file: MediaFile
): Promise<boolean> {
  try {
    if (file.buffer.byteLength > MEDIA_MAX_BYTES) throw new Error('too large');
    const { error } = await storage
      .from(PRIVATE_MEDIA_BUCKET)
      .upload(privateMediaPath(accountId, mediaId), file.buffer, {
        contentType: file.contentType,
        upsert: true,
      });
    if (error) throw error;
    return true;
  } catch (error) {
    console.error(
      `[private-media] ${mediaId} not saved:`,
      error instanceof Error ? error.message : error
    );
    return false;
  }
}

/** Fetch from Meta and keep a copy. Throws when Meta does not give the file. */
export async function fetchAndSaveMedia(
  storage: Storage,
  accountId: string,
  mediaId: string,
  accessToken: string,
  mimeType?: string | null
): Promise<MediaFile> {
  const info = await getMediaUrl({ mediaId, accessToken });
  const { buffer, contentType } = await downloadMedia({
    downloadUrl: info.url,
    accessToken,
  });
  const file = {
    buffer,
    contentType:
      mimeType || contentType || info.mimeType || 'application/octet-stream',
  };
  await savePrivateMedia(storage, accountId, mediaId, file);
  return file;
}

/** Our copy if there is one, else Meta's (which is then kept). */
export async function loadMedia(
  accountId: string,
  mediaId: string,
  askMeta = true
): Promise<MediaFile> {
  const { storage } = supabaseAdmin();
  const { data } = await storage
    .from(PRIVATE_MEDIA_BUCKET)
    .download(privateMediaPath(accountId, mediaId));
  if (data) {
    return {
      buffer: Buffer.from(await data.arrayBuffer()),
      contentType: data.type || 'application/octet-stream',
    };
  }
  if (!askMeta) throw new MediaExpiredError(`${mediaId} is past Meta's window`);
  const config = await getPrimaryConfig(supabaseAdmin(), accountId);
  return fetchAndSaveMedia(
    storage,
    accountId,
    mediaId,
    decrypt(config.access_token)
  );
}
