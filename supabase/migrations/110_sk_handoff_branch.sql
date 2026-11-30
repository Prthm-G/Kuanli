-- 110_sk_handoff_branch.sql  (KB-SKGREET-110)
-- Owner decision 2026-11-30: when an SK Institute lead asks for a counsellor, they go to a Patiala counsellor (SK
-- Institute is the Patiala office). An SK lead is a contact tagged "SK Institute" (109, the bot tags it when the lead
-- writes "Hi SK Institute") or "Website lead (SK)" (108, the website form).
-- 1. contact_is_sk(contact): that test, internal.
-- 2. assign_counsellor: the live body (081/097 as on prod 30 Nov) with one change: for an SK lead the branch pool is
--    Patiala, whatever ad the chat came from. Sticky assignments still win (a lead already with a counsellor stays), and
--    with nobody on in Patiala it falls back to the all-branch pool as before. For every other lead nothing changes.
--    CREATE OR REPLACE keeps its owner and grants. Every caller (Auretris - Main, the error workflow, silent leads)
--    gets the same rule.
-- Independent of 108 and 109 (it reads tags only). No ids or names here (public repo). Run with psql -1.
-- Rollback: 110_rollback.sql (puts back the 30 Nov body exactly).

SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.contact_is_sk(p_contact uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT EXISTS (SELECT 1 FROM contact_tags ct JOIN tags t ON t.id = ct.tag_id JOIN contacts c ON c.id = ct.contact_id
                  WHERE ct.contact_id = p_contact AND t.account_id = c.account_id AND lower(t.name) IN ('sk institute', 'website lead (sk)'))
$$;
REVOKE ALL ON FUNCTION public.contact_is_sk(uuid) FROM PUBLIC, anon, authenticated, service_role;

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
