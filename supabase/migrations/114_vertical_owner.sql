-- 114_vertical_owner.sql  (KB-VERTICAL-OWNER-114)
-- A vertical (a university line such as DBA) can have an owner: every chat about it that a counsellor is assigned to
-- goes to that counsellor, unless another active counsellor holds the lead (111's 7-day hold). The owner can carry a
-- shown number: the assign functions return it in place of the counsellor's own wa_number, so the WhatsApp hand-off
-- ("Our counsellor <name> ... call now at <number>", button wa.me/<number>) shows it. Who owns a vertical and the
-- number live only in the vertical_owners row (written by devtools/apply-kuanli-114.mjs --set-owner), never here.
-- No row = exactly the behaviour before 114. Idempotent. Rollback: 114_rollback.sql.

CREATE TABLE IF NOT EXISTS public.vertical_owners (
  account_id    uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  vertical      text NOT NULL CHECK (vertical IN ('DBA', 'CU')),
  counsellor_id uuid NOT NULL REFERENCES public.counsellors(id) ON DELETE CASCADE,
  shown_number  text CHECK (shown_number ~ '^91[0-9]{10}$'),
  updated_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, vertical)
);
ALTER TABLE public.vertical_owners ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.vertical_owners FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.vertical_owners TO service_role;

-- The owner of this chat's vertical, if it applies now: the row exists, the counsellor is active and in the chat's
-- account, and no other active counsellor holds the lead.
CREATE OR REPLACE FUNCTION public.vertical_owner_for(p_conversation_id uuid)
RETURNS TABLE (counsellor_id uuid, shown_number text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT o.counsellor_id, o.shown_number
    FROM public.conversations cv
    JOIN public.vertical_owners o ON o.account_id = cv.account_id AND o.vertical = public.chat_vertical(cv.id)
    JOIN public.counsellors c ON c.id = o.counsellor_id AND c.account_id = cv.account_id AND c.active
   WHERE cv.id = p_conversation_id
     AND NOT EXISTS (SELECT 1 FROM public.lead_holds h
                       JOIN public.counsellors hc ON hc.id = h.holder_counsellor_id AND hc.account_id = cv.account_id AND hc.active
                      WHERE h.contact_id = cv.contact_id AND h.holder_counsellor_id <> o.counsellor_id
                        AND h.holder_last_at > now() - public.lead_hold_window())
$$;
REVOKE ALL ON FUNCTION public.vertical_owner_for(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.vertical_owner_for(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.assign_counsellor(p_conversation_id uuid)
 RETURNS TABLE(counsellor_id uuid, display_name text, wa_number text, telegram_chat_id bigint, is_new boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
DECLARE
  v_acc     uuid;
  v_contact uuid;
  v_c       public.counsellors%ROWTYPE;
  v_new     boolean := true;
  v_cid     uuid;
  v_pool    uuid;
  v_owner   uuid;                  -- KB-VERTICAL-OWNER-114
  v_shown   text;                  -- KB-VERTICAL-OWNER-114
  v_bump    boolean := false;      -- KB-VERTICAL-OWNER-114
  v_branch  uuid;
BEGIN
  SELECT cv.account_id, cv.contact_id INTO v_acc, v_contact
    FROM public.conversations cv WHERE cv.id = p_conversation_id;
  IF v_acc IS NULL THEN RETURN; END IF;
  -- One assignment at a time per account, so two leads tapping at once never
  -- both land on the same "next" counsellor.
  PERFORM pg_advisory_xact_lock(hashtext('assign_counsellor:' || v_acc::text));

  -- The lead asked for a human: the bot pauses on this chat whatever happens next.
  UPDATE public.conversations SET bot_active = false, updated_at = now()
   WHERE id = p_conversation_id AND bot_active IS DISTINCT FROM false;

  -- KB-SKGREET-110 (owner decision 2026-11-30): an SK Institute lead (tag "SK Institute" or "Website lead (SK)") goes to
  -- the Patiala pool, whatever ad it came from. Everyone else: the ad's branch, as before.
  v_branch := CASE WHEN public.contact_is_sk(v_contact) THEN (SELECT b.id FROM public.branches b WHERE b.account_id = v_acc AND b.code = 'PTA') END;
  v_branch := coalesce(v_branch, public.lead_ad_branch(p_conversation_id));

  -- Sticky, then the branch pool, then the all-branch pool (097).
  SELECT p.counsellor_id, p.is_new, p.pool_branch_id INTO v_cid, v_new, v_pool
    FROM public.pick_counsellor(v_acc, v_contact, v_branch) p;
  -- KB-VERTICAL-OWNER-114: a chat about a vertical that has an owner (vertical_owners, e.g. DBA) goes to that
  -- counsellor, unless another active counsellor holds the lead (111). The owner's shown number is returned in
  -- place of their own, so the hand-off message and its button carry it.
  SELECT o.counsellor_id, o.shown_number INTO v_owner, v_shown FROM public.vertical_owner_for(p_conversation_id) o;
  IF v_owner IS NOT NULL AND v_owner IS DISTINCT FROM v_cid THEN
    v_cid := v_owner;
    v_new := true;
    v_bump := true;
  END IF;
  IF v_cid IS NULL THEN RETURN; END IF;  -- nobody active: no row, the bot is still paused
  SELECT * INTO v_c FROM public.counsellors WHERE id = v_cid;
  PERFORM public.set_lead_branch(v_contact, coalesce(v_branch, v_c.branch_id));

  -- clock_timestamp, not now(): now() is the transaction start, so a call that
  -- waited on the lock would stamp itself earlier than the call before it and
  -- break the alternation order.
  INSERT INTO public.counsellor_assignments (account_id, conversation_id, contact_id, counsellor_id, assigned_at, pool_branch_id)
  VALUES (v_acc, p_conversation_id, v_contact, v_c.id, clock_timestamp(), v_pool)
  ON CONFLICT (conversation_id, counsellor_id) DO NOTHING;

  -- KB-VERTICAL-OWNER-114: the owner replaced another counsellor's pick. Her row becomes the latest (the next tap is
  -- sticky to her, not a new lead again) and the lead becomes hers in Kuanli, even when she held it before.
  IF v_bump THEN
    UPDATE public.counsellor_assignments SET assigned_at = clock_timestamp()
     WHERE conversation_id = p_conversation_id AND counsellor_id = v_c.id;
    IF v_c.profile_id IS NOT NULL THEN
      PERFORM public.set_owner_trusted(v_contact, v_c.profile_id, 'assignment:vertical_owner', false);
    END IF;
  END IF;

  -- A new assignment hands the chat to the counsellor's Kuanli login; a repeat
  -- only fills an empty owner, so a manual reassignment in Kuanli stays. A
  -- counsellor without a login (no profile) leaves the owner as is.
  UPDATE public.conversations
     SET assigned_agent_id = CASE WHEN v_new THEN COALESCE(v_c.profile_id, assigned_agent_id)
                                  ELSE COALESCE(assigned_agent_id, v_c.profile_id) END,
         updated_at = now()
   WHERE id = p_conversation_id;

  RETURN QUERY SELECT v_c.id, v_c.display_name,
    CASE WHEN v_c.id = v_owner AND v_shown IS NOT NULL THEN v_shown ELSE v_c.wa_number END,  -- KB-VERTICAL-OWNER-114
    v_c.telegram_chat_id, v_new;
END $function$;

CREATE OR REPLACE FUNCTION public.assign_counsellor_silent(p_conversation_id uuid)
 RETURNS TABLE(counsellor_id uuid, display_name text, wa_number text, telegram_chat_id bigint, is_new boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
DECLARE
  v_acc     uuid;
  v_contact uuid;
  v_c       public.counsellors%ROWTYPE;
  v_new     boolean := true;
  v_cid     uuid;
  v_pool    uuid;
  v_owner   uuid;                  -- KB-VERTICAL-OWNER-114
  v_shown   text;                  -- KB-VERTICAL-OWNER-114
  v_bump    boolean := false;      -- KB-VERTICAL-OWNER-114
BEGIN
  SELECT cv.account_id, cv.contact_id INTO v_acc, v_contact
    FROM public.conversations cv WHERE cv.id = p_conversation_id;
  IF v_acc IS NULL THEN RETURN; END IF;
  -- The same lock as assign_counsellor, so a tap and a silent pick never race to the same "next".
  PERFORM pg_advisory_xact_lock(hashtext('assign_counsellor:' || v_acc::text));

  -- Re-checked under the lock (the finder's snapshot is older): since it ran, the lead may have
  -- tapped or written again, someone may have taken or answered the chat in Kuanli, or the bot
  -- may have been paused. Still quiet = the latest message is the bot's.
  IF EXISTS (SELECT 1 FROM public.counsellor_assignments a WHERE a.conversation_id = p_conversation_id)
     OR EXISTS (SELECT 1 FROM public.conversations cv WHERE cv.id = p_conversation_id
                  AND (cv.assigned_agent_id IS NOT NULL OR cv.bot_active = false))
     OR EXISTS (SELECT 1 FROM public.messages m WHERE m.conversation_id = p_conversation_id AND m.sender_type = 'agent')
     OR (SELECT m.sender_type FROM public.messages m WHERE m.conversation_id = p_conversation_id
            AND NOT (m.sender_type <> 'customer' AND m.status = 'failed')
          ORDER BY m.created_at DESC LIMIT 1) IS DISTINCT FROM 'bot' THEN
    RETURN;
  END IF;

  -- Sticky, then the ad's branch pool, then the all-branch pool (097).
  SELECT p.counsellor_id, p.is_new, p.pool_branch_id INTO v_cid, v_new, v_pool
    FROM public.pick_counsellor(v_acc, v_contact, public.lead_ad_branch(p_conversation_id)) p;
  -- KB-VERTICAL-OWNER-114: a chat about a vertical that has an owner (vertical_owners, e.g. DBA) goes to that
  -- counsellor, unless another active counsellor holds the lead (111). The owner's shown number is returned in
  -- place of their own, so the hand-off message and its button carry it.
  SELECT o.counsellor_id, o.shown_number INTO v_owner, v_shown FROM public.vertical_owner_for(p_conversation_id) o;
  IF v_owner IS NOT NULL AND v_owner IS DISTINCT FROM v_cid THEN
    v_cid := v_owner;
    v_new := true;
    v_bump := true;
  END IF;
  IF v_cid IS NULL THEN RETURN; END IF;  -- nobody active: no row; the finder offers it again next run
  SELECT * INTO v_c FROM public.counsellors WHERE id = v_cid;
  PERFORM public.set_lead_branch(v_contact, coalesce(public.lead_ad_branch(p_conversation_id), v_c.branch_id));

  INSERT INTO public.counsellor_assignments (account_id, conversation_id, contact_id, counsellor_id, assigned_at, assigned_via, pool_branch_id)
  VALUES (v_acc, p_conversation_id, v_contact, v_c.id, clock_timestamp(), 'silent', v_pool)
  ON CONFLICT (conversation_id, counsellor_id) DO NOTHING;

  -- KB-VERTICAL-OWNER-114: the owner replaced another counsellor's pick. Her row becomes the latest (the next tap is
  -- sticky to her, not a new lead again) and the lead becomes hers in Kuanli, even when she held it before.
  IF v_bump THEN
    UPDATE public.counsellor_assignments SET assigned_at = clock_timestamp()
     WHERE conversation_id = p_conversation_id AND counsellor_id = v_c.id;
    IF v_c.profile_id IS NOT NULL THEN
      PERFORM public.set_owner_trusted(v_contact, v_c.profile_id, 'assignment:vertical_owner', false);
    END IF;
  END IF;

  -- No bot_active change and no assigned_agent_id: the bot keeps answering. If the lead later taps
  -- "Talk to a counsellor", assign_counsellor finds this row (sticky) and hands the chat over then.
  RETURN QUERY SELECT v_c.id, v_c.display_name,
    CASE WHEN v_c.id = v_owner AND v_shown IS NOT NULL THEN v_shown ELSE v_c.wa_number END,  -- KB-VERTICAL-OWNER-114
    v_c.telegram_chat_id, v_new;
END $function$;

CREATE OR REPLACE FUNCTION public.assign_counsellor_unanswered(p_conversation_id uuid)
 RETURNS TABLE(counsellor_id uuid, display_name text, wa_number text, telegram_chat_id bigint, is_new boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
DECLARE
  v_acc     uuid;
  v_contact uuid;
  v_c       public.counsellors%ROWTYPE;
  v_new     boolean := true;
  v_cid     uuid;
  v_pool    uuid;
  v_owner   uuid;                  -- KB-VERTICAL-OWNER-114
  v_shown   text;                  -- KB-VERTICAL-OWNER-114
  v_bump    boolean := false;      -- KB-VERTICAL-OWNER-114
BEGIN
  SELECT cv.account_id, cv.contact_id INTO v_acc, v_contact
    FROM public.conversations cv WHERE cv.id = p_conversation_id;
  IF v_acc IS NULL THEN RETURN; END IF;
  PERFORM pg_advisory_xact_lock(hashtext('assign_counsellor:' || v_acc::text));

  -- Re-checked under the lock: still unowned, bot not paused, nobody human replied, and the latest
  -- message is still the lead's (a late bot reply since the finder ran means the bot recovered).
  IF EXISTS (SELECT 1 FROM public.counsellor_assignments a WHERE a.conversation_id = p_conversation_id)
     OR EXISTS (SELECT 1 FROM public.conversations cv WHERE cv.id = p_conversation_id
                  AND (cv.assigned_agent_id IS NOT NULL OR cv.bot_active = false))
     OR EXISTS (SELECT 1 FROM public.messages m WHERE m.conversation_id = p_conversation_id AND m.sender_type = 'agent')
     OR (SELECT m.sender_type FROM public.messages m WHERE m.conversation_id = p_conversation_id
            AND NOT (m.sender_type <> 'customer' AND m.status = 'failed')
          ORDER BY m.created_at DESC LIMIT 1) IS DISTINCT FROM 'customer' THEN
    RETURN;
  END IF;

  -- Sticky, then the ad's branch pool, then the all-branch pool (097).
  SELECT p.counsellor_id, p.is_new, p.pool_branch_id INTO v_cid, v_new, v_pool
    FROM public.pick_counsellor(v_acc, v_contact, public.lead_ad_branch(p_conversation_id)) p;
  -- KB-VERTICAL-OWNER-114: a chat about a vertical that has an owner (vertical_owners, e.g. DBA) goes to that
  -- counsellor, unless another active counsellor holds the lead (111). The owner's shown number is returned in
  -- place of their own, so the hand-off message and its button carry it.
  SELECT o.counsellor_id, o.shown_number INTO v_owner, v_shown FROM public.vertical_owner_for(p_conversation_id) o;
  IF v_owner IS NOT NULL AND v_owner IS DISTINCT FROM v_cid THEN
    v_cid := v_owner;
    v_new := true;
    v_bump := true;
  END IF;
  IF v_cid IS NULL THEN RETURN; END IF;
  SELECT * INTO v_c FROM public.counsellors WHERE id = v_cid;
  PERFORM public.set_lead_branch(v_contact, coalesce(public.lead_ad_branch(p_conversation_id), v_c.branch_id));

  INSERT INTO public.counsellor_assignments (account_id, conversation_id, contact_id, counsellor_id, assigned_at, assigned_via, pool_branch_id)
  VALUES (v_acc, p_conversation_id, v_contact, v_c.id, clock_timestamp(), 'unanswered', v_pool)
  ON CONFLICT (conversation_id, counsellor_id) DO NOTHING;

  -- KB-VERTICAL-OWNER-114: the owner replaced another counsellor's pick. Her row becomes the latest (the next tap is
  -- sticky to her, not a new lead again) and the lead becomes hers in Kuanli, even when she held it before.
  IF v_bump THEN
    UPDATE public.counsellor_assignments SET assigned_at = clock_timestamp()
     WHERE conversation_id = p_conversation_id AND counsellor_id = v_c.id;
    IF v_c.profile_id IS NOT NULL THEN
      PERFORM public.set_owner_trusted(v_contact, v_c.profile_id, 'assignment:vertical_owner', false);
    END IF;
  END IF;

  RETURN QUERY SELECT v_c.id, v_c.display_name,
    CASE WHEN v_c.id = v_owner AND v_shown IS NOT NULL THEN v_shown ELSE v_c.wa_number END,  -- KB-VERTICAL-OWNER-114
    v_c.telegram_chat_id, v_new;
END $function$;
