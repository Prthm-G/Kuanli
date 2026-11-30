-- 109_sk_chat_brand.sql  (KB-SKGREET-109)
-- WhatsApp chats that come from the SK Institute website get the SK Institute voice in the Auretris bot. Every WhatsApp
-- button on that site pre-fills a first message starting "Hi SK Institute". Owner request 2026-11-30.
--
-- 1. sk_chat_intros: one row per chat that has had its SK Institute introduction (so it is sent once per chat).
-- 2. sk_institute_tag(account): the account's "SK Institute" tag, created once (by the account owner).
-- 3. chat_brand_mark(contact, chat, text): called by the bot (Auretris - Main, "Load Chat Brand") on every message it
--    answers. When this message, or any earlier message the lead sent in this chat, starts with "Hi SK Institute", the
--    contact is tagged "SK Institute" and the chat's introduction is claimed (intro = true exactly once per chat).
--    brand = 'SK' when the contact carries "SK Institute" or "Website lead (SK)" (108's website-form tag), else
--    'default'. Never raises: on any error it says ('default', false), so the bot answers as today.
-- 4. sk_chat_intro_release(chat): the introduction could not be sent; its claim is given back, so the next message in
--    that chat tries again.
-- Chats without that opening and contacts without those tags read 'default': the bot behaves exactly as before.
-- Independent of 108 (works with or without it). Service role only. No ids or names here (public repo).
-- Run with psql -1. Rollback: 109_rollback.sql (tags it put on contacts stay).

SET LOCAL lock_timeout = '5s';

CREATE TABLE IF NOT EXISTS public.sk_chat_intros (
  conversation_id uuid PRIMARY KEY REFERENCES public.conversations(id) ON DELETE CASCADE,
  contact_id      uuid REFERENCES public.contacts(id) ON DELETE CASCADE,
  created_at      timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.sk_chat_intros ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.sk_chat_intros FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.sk_institute_tag(p_account uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_tag uuid;
BEGIN
  SELECT t.id INTO v_tag FROM tags t WHERE t.account_id = p_account AND lower(t.name) = 'sk institute' ORDER BY t.created_at, t.id LIMIT 1;
  IF v_tag IS NOT NULL THEN RETURN v_tag; END IF;
  -- tags has no unique name per account: concurrent first marks take turns, then look again.
  PERFORM pg_advisory_xact_lock(hashtextextended('sk_institute_tag:' || p_account::text, 0));
  SELECT t.id INTO v_tag FROM tags t WHERE t.account_id = p_account AND lower(t.name) = 'sk institute' ORDER BY t.created_at, t.id LIMIT 1;
  IF v_tag IS NULL THEN
    INSERT INTO tags (account_id, user_id, name, color)
    SELECT a.id, a.owner_user_id, 'SK Institute', '#0f766e' FROM accounts a WHERE a.id = p_account
    RETURNING id INTO v_tag;
    IF v_tag IS NULL THEN RAISE EXCEPTION 'sk_institute_tag: account % not found', p_account; END IF;
  END IF;
  RETURN v_tag;
END $$;

CREATE OR REPLACE FUNCTION public.chat_brand_mark(p_contact uuid, p_conversation uuid, p_text text)
RETURNS TABLE (brand text, intro boolean)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp SET lock_timeout = '3s' AS $$
DECLARE
  -- "Hi SK Institute", any case, an optional comma or "!" after "Hi", spaces tolerated.
  v_re      constant text := '^\s*hi[\s,!.]+sk\s+institute\M';
  v_contact uuid := p_contact;
  v_account uuid;
  v_sk_chat boolean := false;
  v_intro   boolean := false;
  v_n       integer;
BEGIN
  BEGIN
    IF p_conversation IS NOT NULL THEN
      SELECT cv.contact_id, cv.account_id INTO v_contact, v_account FROM conversations cv
       WHERE cv.id = p_conversation AND (p_contact IS NULL OR cv.contact_id = p_contact);
    ELSIF p_contact IS NOT NULL THEN
      SELECT c.account_id INTO v_account FROM contacts c WHERE c.id = p_contact;
    END IF;
    IF v_contact IS NULL OR v_account IS NULL THEN
      RETURN QUERY SELECT 'default'::text, false;
      RETURN;
    END IF;

    v_sk_chat := coalesce(p_text, '') ~* v_re
      OR (p_conversation IS NOT NULL AND EXISTS (
            SELECT 1 FROM messages m WHERE m.conversation_id = p_conversation AND m.sender_type = 'customer'
               AND m.content_text ~* v_re));
    IF v_sk_chat THEN
      INSERT INTO contact_tags (contact_id, tag_id) VALUES (v_contact, sk_institute_tag(v_account))
      ON CONFLICT (contact_id, tag_id) DO NOTHING;
      IF p_conversation IS NOT NULL THEN
        INSERT INTO sk_chat_intros (conversation_id, contact_id) VALUES (p_conversation, v_contact)
        ON CONFLICT (conversation_id) DO NOTHING;
        GET DIAGNOSTICS v_n = ROW_COUNT;
        v_intro := v_n > 0;
      END IF;
    END IF;

    RETURN QUERY SELECT CASE WHEN EXISTS (SELECT 1 FROM contact_tags ct JOIN tags t ON t.id = ct.tag_id
                                           WHERE ct.contact_id = v_contact AND t.account_id = v_account
                                             AND lower(t.name) IN ('sk institute', 'website lead (sk)'))
                             THEN 'SK' ELSE 'default' END, v_intro;
  EXCEPTION WHEN others THEN
    -- Undone; the bot answers as it does today.
    RETURN QUERY SELECT 'default'::text, false;
  END;
END $$;

CREATE OR REPLACE FUNCTION public.sk_chat_intro_release(p_conversation uuid)
RETURNS boolean LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS $$
  WITH d AS (DELETE FROM sk_chat_intros WHERE conversation_id = p_conversation RETURNING 1) SELECT EXISTS (SELECT 1 FROM d)
$$;

REVOKE ALL ON FUNCTION public.sk_institute_tag(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.chat_brand_mark(uuid, uuid, text), public.sk_chat_intro_release(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.chat_brand_mark(uuid, uuid, text), public.sk_chat_intro_release(uuid) TO service_role;
