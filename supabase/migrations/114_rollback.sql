-- 114_rollback.sql  (KB-VERTICAL-OWNER-114)
-- The three assign functions exactly as they were on prod before 114 (captured 2026-12-29), then the helper and the
-- table go. CREATE OR REPLACE keeps each function's owner and grants. The owner rows are lost: back them up first
-- (devtools/apply-kuanli-114.mjs --rollback-db does).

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
  IF v_cid IS NULL THEN RETURN; END IF;  -- nobody active: no row, the bot is still paused
  SELECT * INTO v_c FROM public.counsellors WHERE id = v_cid;
  PERFORM public.set_lead_branch(v_contact, coalesce(v_branch, v_c.branch_id));

  -- clock_timestamp, not now(): now() is the transaction start, so a call that
  -- waited on the lock would stamp itself earlier than the call before it and
  -- break the alternation order.
  INSERT INTO public.counsellor_assignments (account_id, conversation_id, contact_id, counsellor_id, assigned_at, pool_branch_id)
  VALUES (v_acc, p_conversation_id, v_contact, v_c.id, clock_timestamp(), v_pool)
  ON CONFLICT (conversation_id, counsellor_id) DO NOTHING;

  -- A new assignment hands the chat to the counsellor's Kuanli login; a repeat
  -- only fills an empty owner, so a manual reassignment in Kuanli stays. A
  -- counsellor without a login (no profile) leaves the owner as is.
  UPDATE public.conversations
     SET assigned_agent_id = CASE WHEN v_new THEN COALESCE(v_c.profile_id, assigned_agent_id)
                                  ELSE COALESCE(assigned_agent_id, v_c.profile_id) END,
         updated_at = now()
   WHERE id = p_conversation_id;

  RETURN QUERY SELECT v_c.id, v_c.display_name, v_c.wa_number, v_c.telegram_chat_id, v_new;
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
  IF v_cid IS NULL THEN RETURN; END IF;  -- nobody active: no row; the finder offers it again next run
  SELECT * INTO v_c FROM public.counsellors WHERE id = v_cid;
  PERFORM public.set_lead_branch(v_contact, coalesce(public.lead_ad_branch(p_conversation_id), v_c.branch_id));

  INSERT INTO public.counsellor_assignments (account_id, conversation_id, contact_id, counsellor_id, assigned_at, assigned_via, pool_branch_id)
  VALUES (v_acc, p_conversation_id, v_contact, v_c.id, clock_timestamp(), 'silent', v_pool)
  ON CONFLICT (conversation_id, counsellor_id) DO NOTHING;

  -- No bot_active change and no assigned_agent_id: the bot keeps answering. If the lead later taps
  -- "Talk to a counsellor", assign_counsellor finds this row (sticky) and hands the chat over then.
  RETURN QUERY SELECT v_c.id, v_c.display_name, v_c.wa_number, v_c.telegram_chat_id, v_new;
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
  IF v_cid IS NULL THEN RETURN; END IF;
  SELECT * INTO v_c FROM public.counsellors WHERE id = v_cid;
  PERFORM public.set_lead_branch(v_contact, coalesce(public.lead_ad_branch(p_conversation_id), v_c.branch_id));

  INSERT INTO public.counsellor_assignments (account_id, conversation_id, contact_id, counsellor_id, assigned_at, assigned_via, pool_branch_id)
  VALUES (v_acc, p_conversation_id, v_contact, v_c.id, clock_timestamp(), 'unanswered', v_pool)
  ON CONFLICT (conversation_id, counsellor_id) DO NOTHING;

  RETURN QUERY SELECT v_c.id, v_c.display_name, v_c.wa_number, v_c.telegram_chat_id, v_new;
END $function$;

DROP FUNCTION IF EXISTS public.vertical_owner_for(uuid);
DROP TABLE IF EXISTS public.vertical_owners;
