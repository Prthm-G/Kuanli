-- 110_rollback.sql  (KB-SKGREET-110)
-- Undo 110: assign_counsellor back to its live body of 30 Nov, byte for byte (CREATE OR REPLACE keeps owner and grants),
-- then contact_is_sk goes. Run with psql -1.

SET LOCAL lock_timeout = '5s';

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

  -- Sticky, then the ad's branch pool, then the all-branch pool (097).
  SELECT p.counsellor_id, p.is_new, p.pool_branch_id INTO v_cid, v_new, v_pool
    FROM public.pick_counsellor(v_acc, v_contact, public.lead_ad_branch(p_conversation_id)) p;
  IF v_cid IS NULL THEN RETURN; END IF;  -- nobody active: no row, the bot is still paused
  SELECT * INTO v_c FROM public.counsellors WHERE id = v_cid;
  PERFORM public.set_lead_branch(v_contact, coalesce(public.lead_ad_branch(p_conversation_id), v_c.branch_id));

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

DROP FUNCTION IF EXISTS public.contact_is_sk(uuid);
