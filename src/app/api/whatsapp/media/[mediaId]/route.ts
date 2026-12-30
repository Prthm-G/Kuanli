import { NextResponse } from 'next/server'
import { createClient } from '@/lib/supabase/server'
import {
  isMediaGone,
  isPastMetaRetention,
  loadMedia,
} from '@/lib/whatsapp/private-media'

export async function GET(
  request: Request,
  { params }: { params: Promise<{ mediaId: string }> }
) {
  try {
    const { mediaId } = await params

    if (!mediaId) {
      return NextResponse.json(
        { error: 'Media ID is required' },
        { status: 400 }
      )
    }

    const supabase = await createClient()

    const {
      data: { user },
      error: authError,
    } = await supabase.auth.getUser()

    if (authError || !user) {
      return NextResponse.json(
        { error: 'Unauthorized' },
        { status: 401 }
      )
    }

    // Resolve the caller's account_id — whatsapp_config is one-per-
    // account post-multi-user, so a teammate fetching media for a
    // conversation in the shared inbox needs the account's config,
    // not their personal (non-existent) row.
    const { data: profile } = await supabase
      .from('profiles')
      .select('account_id')
      .eq('user_id', user.id)
      .maybeSingle()
    const accountId = profile?.account_id as string | undefined
    if (!accountId) {
      return NextResponse.json(
        { error: 'Your profile is not linked to an account.' },
        { status: 403 },
      )
    }

    // Only media of a message this person can see (RLS, with their own session):
    // since 094 that leaves out chats on a counsellor's own number for anyone
    // below admin. Every proxied attachment is stored on its message as
    // /api/whatsapp/media/<id>, so an id that no visible message points at is
    // not theirs to fetch.
    const { data: visible, error: visibleError } = await supabase
      .from('messages')
      .select('id, sender_type, created_at')
      .eq('media_url', `/api/whatsapp/media/${mediaId}`)
      // The predicate of the partial index messages_proxied_media_url (094).
      .like('media_url', '/api/whatsapp/media/%')
      .limit(1)
    if (visibleError || !visible || visible.length === 0) {
      return NextResponse.json({ error: 'Media not found' }, { status: 404 })
    }

    // Kuanli's own copy first; Meta only holds the file for 7 days. A file
    // fetched from Meta here is kept for next time.
    const { buffer, contentType } = await loadMedia(
      accountId,
      mediaId,
      !isPastMetaRetention(visible[0])
    )

    return new Response(new Uint8Array(buffer), {
      status: 200,
      headers: {
        'Content-Type': contentType,
        // private: a shared cache must not hand one member's media to another.
        'Cache-Control': 'private, max-age=86400',
      },
    })
  } catch (error) {
    // Meta answers "Unsupported get request. Object with ID '<id>' does not
    // exist ..." for media it no longer holds (past its 7 days, or some
    // coexistence history media). Retrying cannot help, so it is a 410 with
    // one log line; the inbox shows "<type> unavailable" either way.
    // KB-FIXPASS-20261122: 89 such ids filled the log with stacks, 18-21 Nov.
    // Meta's exact wording only: a bad token is a different error (code 190)
    // and still logs in full below.
    if (isMediaGone(error)) {
      const { mediaId } = await params
      console.warn(`[media] ${mediaId} is no longer available on WhatsApp`)
      return NextResponse.json(
        { error: 'Media no longer available on WhatsApp' },
        { status: 410 }
      )
    }
    console.error('Error in WhatsApp media GET:', error)
    return NextResponse.json(
      { error: 'Failed to fetch media' },
      { status: 500 }
    )
  }
}
