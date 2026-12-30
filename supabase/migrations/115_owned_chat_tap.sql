-- 115_owned_chat_tap.sql  (KB-OWNED-TAP-115)
-- "Talk to a counsellor" in a chat that already has an owner while the bot is still on (a form lead, a lead handed out by
-- hand). The bot now runs the hand-off there too (devtools/apply-owned-tap.mjs in the ops repo), so assign_counsellor must
-- know the chat's owner: without this it would give an owned lead to the next counsellor in the rotation.
-- Only assign_counsellor changes. Chats without an owner: exactly as before. Idempotent. Needs 114. Rollback: 115_rollback.sql.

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
  v_agent   uuid;                  -- KB-OWNED-TAP-115
  v_keep    uuid;                  -- KB-OWNED-TAP-115
  v_keep_p  uuid;                  -- KB-OWNED-TAP-115
  v_kept    boolean := false;      -- KB-OWNED-TAP-115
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
  -- KB-OWNED-TAP-115: a chat that already has an owner in Kuanli stays with them (then with the lead's owner, when the
  -- chat's is inactive) instead of taking the next turn in the rotation. A counsellor in contact in the last 7 days
  -- (111) still comes first: pick_counsellor has returned them. Read under the lock. No owner on the chat: as before.
  SELECT cv.assigned_agent_id INTO v_agent FROM public.conversations cv WHERE cv.id = p_conversation_id;
  IF v_agent IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.lead_holds h
         JOIN public.counsellors hc ON hc.id = h.holder_counsellor_id AND hc.account_id = v_acc AND hc.active
        WHERE h.contact_id = v_contact AND h.holder_last_at > now() - public.lead_hold_window()) THEN
    SELECT c.id, c.profile_id INTO v_keep, v_keep_p
      FROM public.counsellors c
     WHERE c.account_id = v_acc AND c.active
       AND (c.profile_id = v_agent OR c.profile_id = (SELECT ct.owner_profile_id FROM public.contacts ct WHERE ct.id = v_contact))
     ORDER BY (c.profile_id = v_agent) DESC, c.created_at, c.id
     LIMIT 1;
    IF v_keep IS NOT NULL THEN
      v_kept := v_keep IS DISTINCT FROM v_cid;
      v_cid := v_keep;
      v_new := v_keep_p IS DISTINCT FROM v_agent;
      v_pool := v_branch;
    END IF;
  END IF;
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

  -- KB-OWNED-TAP-115: the kept owner's row becomes the latest one, so later reads of "who has this chat" agree.
  IF v_kept AND NOT v_bump THEN
    UPDATE public.counsellor_assignments SET assigned_at = clock_timestamp()
     WHERE conversation_id = p_conversation_id AND counsellor_id = v_c.id;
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
