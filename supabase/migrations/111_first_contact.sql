-- 111 (KB-FIRSTCONTACT): who holds a lead, clash alerts, routing to the holder.
-- Owner ask 1 Dec 2026: leads were talking with more than one counsellor (79 in 60 days). Kuanli keeps, per lead, the
-- first counsellor ever and the current holder: the counsellor in contact, held for 7 days after their last message.
-- A different counsellor messaging a held lead, or the student writing to a different counsellor's own number, is a
-- clash: recorded once per pair per hold, pinged on Telegram by the n8n workflow "Kuanli Lead Clash Ping", shown in
-- the inbox. A held lead asking for a counsellor on 9019 goes to the holder when the holder is active.
-- Spec: automation_stack docs/superpowers/specs/2026-12-01-kuanli-first-contact-design.md. Rollback: 111_rollback.sql.
-- Takes a SHARE ROW EXCLUSIVE lock on messages (CREATE TRIGGER) for the backfill: inserts wait a few seconds (90k
-- synthetic messages: 4 s). lock_timeout: if a long transaction holds messages, the apply fails fast instead of queueing
-- every webhook insert behind it.
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.lead_hold_window() RETURNS interval
LANGUAGE sql IMMUTABLE AS $$ SELECT interval '7 days' $$;

CREATE TABLE IF NOT EXISTS public.lead_holds (
  contact_id           uuid PRIMARY KEY REFERENCES public.contacts(id) ON DELETE CASCADE,
  account_id           uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  first_counsellor_id  uuid NOT NULL REFERENCES public.counsellors(id) ON DELETE CASCADE,
  first_contact_at     timestamptz NOT NULL,
  holder_counsellor_id uuid NOT NULL REFERENCES public.counsellors(id) ON DELETE CASCADE,
  hold_since           timestamptz NOT NULL,
  holder_last_at       timestamptz NOT NULL,
  updated_at           timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.lead_clashes (
  id                   uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id           uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  contact_id           uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  conversation_id      uuid REFERENCES public.conversations(id) ON DELETE SET NULL,
  holder_counsellor_id uuid NOT NULL REFERENCES public.counsellors(id) ON DELETE CASCADE,
  other_counsellor_id  uuid NOT NULL REFERENCES public.counsellors(id) ON DELETE CASCADE,
  hold_since           timestamptz NOT NULL,
  kind                 text NOT NULL CHECK (kind IN ('counsellor_wrote', 'student_wrote')),
  message_at           timestamptz NOT NULL,
  notify               boolean NOT NULL DEFAULT false,
  pinged_at            timestamptz,
  created_at           timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT lead_clashes_once UNIQUE (contact_id, holder_counsellor_id, other_counsellor_id, hold_since)
);
CREATE INDEX IF NOT EXISTS lead_clashes_due ON public.lead_clashes (message_at) WHERE notify AND pinged_at IS NULL;

ALTER TABLE public.lead_holds ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.lead_clashes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.lead_holds, public.lead_clashes FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.lead_holds, public.lead_clashes TO authenticated;
GRANT ALL ON public.lead_holds, public.lead_clashes TO service_role;
-- A member reads a hold or clash only for a contact they can see (contacts_select, 098, decides).
DROP POLICY IF EXISTS lead_holds_visible ON public.lead_holds;
CREATE POLICY lead_holds_visible ON public.lead_holds FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.contacts ct WHERE ct.id = lead_holds.contact_id));
DROP POLICY IF EXISTS lead_clashes_visible ON public.lead_clashes;
CREATE POLICY lead_clashes_visible ON public.lead_clashes FOR SELECT TO authenticated
  USING (EXISTS (SELECT 1 FROM public.contacts ct WHERE ct.id = lead_clashes.contact_id));

-- One lane event. p_kind 'agent' = counsellor p_counsellor wrote to the lead; 'customer' = the lead wrote to
-- p_counsellor's own number. p_notify false = history or backfill: holds still move, a clash is kept but never pinged.
CREATE OR REPLACE FUNCTION public.lead_hold_note(p_account uuid, p_contact uuid, p_counsellor uuid, p_at timestamptz,
                                                 p_kind text, p_conversation uuid, p_notify boolean)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  h public.lead_holds%ROWTYPE;
BEGIN
  IF p_kind = 'agent' THEN
    INSERT INTO public.lead_holds (contact_id, account_id, first_counsellor_id, first_contact_at,
                                   holder_counsellor_id, hold_since, holder_last_at)
    VALUES (p_contact, p_account, p_counsellor, p_at, p_counsellor, p_at, p_at)
    ON CONFLICT (contact_id) DO NOTHING;
    IF FOUND THEN RETURN; END IF;
  END IF;

  SELECT * INTO h FROM public.lead_holds WHERE contact_id = p_contact FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;   -- the lead wrote, but no counsellor has written yet

  IF p_kind = 'agent' THEN
    IF p_at < h.first_contact_at THEN   -- history arriving late
      UPDATE public.lead_holds SET first_counsellor_id = p_counsellor, first_contact_at = p_at, updated_at = now()
       WHERE contact_id = p_contact;
    END IF;
    IF p_counsellor = h.holder_counsellor_id THEN
      IF p_at >= h.holder_last_at + public.lead_hold_window() THEN   -- back after the hold ran out: a new hold
        UPDATE public.lead_holds SET hold_since = p_at, holder_last_at = p_at, updated_at = now() WHERE contact_id = p_contact;
      ELSIF p_at > h.holder_last_at THEN
        UPDATE public.lead_holds SET holder_last_at = p_at, updated_at = now() WHERE contact_id = p_contact;
      END IF;
      RETURN;
    END IF;
    IF p_at >= h.holder_last_at + public.lead_hold_window() THEN   -- the hold ran out: they take over
      UPDATE public.lead_holds SET holder_counsellor_id = p_counsellor, hold_since = p_at, holder_last_at = p_at,
                                   updated_at = now()
       WHERE contact_id = p_contact;
      RETURN;
    END IF;
    IF p_at < h.hold_since THEN RETURN; END IF;   -- before this hold: history
  ELSE
    IF p_counsellor = h.holder_counsellor_id OR p_at < h.hold_since
       OR p_at >= h.holder_last_at + public.lead_hold_window() THEN
      RETURN;
    END IF;
  END IF;

  INSERT INTO public.lead_clashes AS x (account_id, contact_id, conversation_id, holder_counsellor_id, other_counsellor_id,
                                        hold_since, kind, message_at, notify)
  VALUES (p_account, p_contact, p_conversation, h.holder_counsellor_id, p_counsellor, h.hold_since,
          CASE WHEN p_kind = 'agent' THEN 'counsellor_wrote' ELSE 'student_wrote' END, p_at, p_notify)
  ON CONFLICT (contact_id, holder_counsellor_id, other_counsellor_id, hold_since) DO UPDATE
     SET notify = true, kind = EXCLUDED.kind, message_at = EXCLUDED.message_at, conversation_id = EXCLUDED.conversation_id
   -- a clash known only from history pings once, on the first live message of that pair in this hold
   WHERE EXCLUDED.notify AND NOT x.notify AND x.pinged_at IS NULL;
END $$;
REVOKE ALL ON FUNCTION public.lead_hold_note(uuid, uuid, uuid, timestamptz, text, uuid, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.lead_hold_note(uuid, uuid, uuid, timestamptz, text, uuid, boolean) TO service_role;

-- Which counsellor a message belongs to: the counsellor whose own number the chat is on; else, for an agent message,
-- the counsellor signed in to Kuanli who sent it (auth.uid()), or the counsellor profile in sender_id (service paths).
-- Never blocks the insert: a failure here is a WARNING in the Postgres log and the message is kept.
-- lock_timeout: a held lead_holds row (another ingest, a manual update) turns into a caught WARNING after 1 s, not a
-- hanging insert.
CREATE OR REPLACE FUNCTION public.lead_hold_on_message()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp SET lock_timeout = '1s' AS $$
DECLARE
  v_acc     uuid;
  v_contact uuid;
  v_pn      text;
  v_c       uuid;
  v_uid     uuid;
BEGIN
  BEGIN
    SELECT cv.account_id, cv.contact_id, cv.phone_number_id INTO v_acc, v_contact, v_pn
      FROM public.conversations cv WHERE cv.id = NEW.conversation_id;
    IF v_contact IS NULL THEN RETURN NULL; END IF;
    SELECT c.id INTO v_c FROM public.counsellors c
     WHERE c.account_id = v_acc AND c.phone_number_id = v_pn ORDER BY c.created_at LIMIT 1;
    IF v_c IS NULL THEN
      IF NEW.sender_type <> 'agent' THEN RETURN NULL; END IF;
      v_uid := auth.uid();
      SELECT c.id INTO v_c FROM public.counsellors c JOIN public.profiles p ON p.id = c.profile_id
       WHERE c.account_id = v_acc
         AND CASE WHEN v_uid IS NOT NULL THEN p.user_id = v_uid ELSE p.id = NEW.sender_id END
       ORDER BY c.created_at LIMIT 1;
      IF v_c IS NULL THEN RETURN NULL; END IF;
    END IF;
    PERFORM public.lead_hold_note(v_acc, v_contact, v_c, NEW.created_at, NEW.sender_type, NEW.conversation_id,
                                  NEW.created_at > now() - interval '60 minutes');
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'lead_hold_on_message: message % not counted (%: %)', NEW.id, SQLSTATE, SQLERRM;
  END;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.lead_hold_on_message() FROM PUBLIC, anon, authenticated;

-- Counsellor names for the caller's accounts only (counsellors itself stays admin-only, 094).
CREATE OR REPLACE FUNCTION public.counsellor_names()
RETURNS TABLE (id uuid, display_name text, profile_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT c.id, c.display_name, c.profile_id FROM public.counsellors c
   WHERE c.account_id = ANY (public.my_account_ids('viewer'::public.account_role_enum))
$$;
REVOKE ALL ON FUNCTION public.counsellor_names() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.counsellor_names() TO authenticated, service_role;

-- The inbox: holds of the given contacts the caller can see (NULL = every live hold the caller can see, for the list
-- chip). Names and dates only, never message content.
-- others = the counsellors who clashed with the current holder in this hold, oldest first.
CREATE OR REPLACE FUNCTION public.lead_holds_for(p_contact_ids uuid[])
RETURNS TABLE (contact_id uuid, holder_name text, holder_profile_id uuid, hold_since timestamptz, holder_last_at timestamptz,
               hold_live boolean, first_name text, first_contact_at timestamptz, others jsonb)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public, pg_temp AS $$
  WITH n AS (SELECT * FROM public.counsellor_names())
  SELECT h.contact_id, hn.display_name, hn.profile_id, h.hold_since, h.holder_last_at,
         h.holder_last_at > now() - public.lead_hold_window(),
         fn.display_name, h.first_contact_at,
         coalesce((SELECT jsonb_agg(jsonb_build_object('name', o.display_name, 'at', x.message_at, 'kind', x.kind)
                                    ORDER BY x.message_at)
                     FROM public.lead_clashes x JOIN n o ON o.id = x.other_counsellor_id
                    WHERE x.contact_id = h.contact_id AND x.holder_counsellor_id = h.holder_counsellor_id
                      AND x.hold_since = h.hold_since), '[]'::jsonb)
    FROM public.lead_holds h
    JOIN public.contacts ct ON ct.id = h.contact_id
    LEFT JOIN n hn ON hn.id = h.holder_counsellor_id
    LEFT JOIN n fn ON fn.id = h.first_counsellor_id
   WHERE CASE WHEN p_contact_ids IS NULL THEN h.holder_last_at > now() - public.lead_hold_window()
              ELSE h.contact_id = ANY (p_contact_ids[1:2000]) END
$$;
REVOKE ALL ON FUNCTION public.lead_holds_for(uuid[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.lead_holds_for(uuid[]) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.lead_hold_window() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.lead_hold_window() TO authenticated, service_role;

-- n8n "Kuanli Lead Clash Ping": claims up to p_limit live clashes from the last 6 hours, once each (an overlapping run
-- skips locked rows and gets nothing twice). inbox_conversation_id = the lead's chat on a business number (9019) for a
-- Kuanli link a counsellor can open; conversation_id = where the clash happened (owner link).
CREATE OR REPLACE FUNCTION public.claim_lead_clash_pings(p_limit int DEFAULT 20)
RETURNS TABLE (clash_id uuid, kind text, message_at timestamptz, contact_name text, phone text,
               conversation_id uuid, inbox_conversation_id uuid,
               holder_name text, holder_chat_id bigint, hold_since timestamptz, holder_last_at timestamptz,
               first_name text, first_contact_at timestamptz,
               other_name text, other_chat_id bigint, owner_chat_id bigint)
LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  WITH due AS (
    SELECT x.id FROM public.lead_clashes x
     WHERE x.notify AND x.pinged_at IS NULL AND x.message_at > now() - interval '6 hours'
     ORDER BY x.message_at
     LIMIT least(greatest(coalesce(p_limit, 20), 1), 50)
       FOR UPDATE SKIP LOCKED
  ), claimed AS (
    UPDATE public.lead_clashes x SET pinged_at = now() FROM due WHERE x.id = due.id RETURNING x.*
  )
  SELECT cl.id, cl.kind, cl.message_at, ct.name, ct.phone, cl.conversation_id, ib.id,
         hc.display_name, hc.telegram_chat_id, h.hold_since, h.holder_last_at,
         fc.display_name, h.first_contact_at,
         oc.display_name, oc.telegram_chat_id,
         (SELECT o.chat_id FROM public.ops_bot_owner o WHERE o.account_id = cl.account_id AND o.chat_id IS NOT NULL LIMIT 1)
    FROM claimed cl
    JOIN public.contacts ct ON ct.id = cl.contact_id
    JOIN public.counsellors hc ON hc.id = cl.holder_counsellor_id
    JOIN public.counsellors oc ON oc.id = cl.other_counsellor_id
    LEFT JOIN public.lead_holds h ON h.contact_id = cl.contact_id
    LEFT JOIN public.counsellors fc ON fc.id = h.first_counsellor_id
    LEFT JOIN LATERAL (SELECT v.id FROM public.conversations v
                        WHERE v.contact_id = cl.contact_id
                          AND NOT coalesce(v.phone_number_id = ANY (public.counsellor_phone_number_ids()), false)
                        ORDER BY v.last_message_at DESC NULLS LAST LIMIT 1) ib ON true
   ORDER BY cl.message_at
$$;
REVOKE ALL ON FUNCTION public.claim_lead_clash_pings(int) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_lead_clash_pings(int) TO service_role;

-- pick_counsellor: as live (097 body, 100 sticky) plus one first step: a live hold wins when its holder is active.
-- is_new follows the sticky rule: false when the holder is already the latest assignment, true otherwise.
CREATE OR REPLACE FUNCTION public.pick_counsellor(p_account uuid, p_contact uuid, p_branch uuid)
RETURNS TABLE (counsellor_id uuid, is_new boolean, pool_branch_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $function$
#variable_conflict use_column
DECLARE
  v_id     uuid;
  v_active boolean;
  v_hold   uuid;
BEGIN
  SELECT x.id, x.active INTO v_id, v_active
    FROM (SELECT c.id, c.active, a.assigned_at AS at
            FROM public.counsellor_assignments a JOIN public.counsellors c ON c.id = a.counsellor_id
           WHERE a.contact_id = p_contact AND c.account_id = p_account
          UNION ALL
          SELECT c.id, c.active, f.assigned_at
            FROM public.meta_form_leads f JOIN public.counsellors c ON c.id = f.counsellor_id
           WHERE f.contact_id = p_contact AND c.account_id = p_account) x
   ORDER BY x.at DESC LIMIT 1;

  -- KB-FIRSTCONTACT-111: the counsellor in contact (held in the last 7 days) keeps the lead, across branches.
  SELECT h.holder_counsellor_id INTO v_hold
    FROM public.lead_holds h
    JOIN public.counsellors c ON c.id = h.holder_counsellor_id AND c.account_id = p_account AND c.active
   WHERE h.contact_id = p_contact AND h.holder_last_at > now() - public.lead_hold_window();
  IF v_hold IS NOT NULL THEN
    RETURN QUERY SELECT v_hold, v_hold IS DISTINCT FROM v_id, p_branch;
    RETURN;
  END IF;

  IF v_id IS NOT NULL AND v_active THEN
    RETURN QUERY SELECT v_id, false, p_branch;
    RETURN;
  END IF;

  IF p_branch IS NOT NULL THEN
    SELECT c.id INTO v_id
      FROM public.counsellors c
      LEFT JOIN LATERAL (SELECT max(a.assigned_at) AS last FROM public.counsellor_assignments a
                          WHERE a.counsellor_id = c.id AND a.pool_branch_id = p_branch) l ON true
     WHERE c.account_id = p_account AND c.active AND c.branch_id = p_branch
     ORDER BY l.last NULLS FIRST, c.created_at, c.id
     LIMIT 1;
    IF FOUND THEN
      RETURN QUERY SELECT v_id, true, p_branch;
      RETURN;
    END IF;
  END IF;

  SELECT c.id INTO v_id
    FROM public.counsellors c
    LEFT JOIN LATERAL (SELECT max(a.assigned_at) AS last FROM public.counsellor_assignments a
                        WHERE a.counsellor_id = c.id AND a.pool_branch_id IS NULL) l ON true
   WHERE c.account_id = p_account AND c.active
   ORDER BY l.last NULLS FIRST, c.created_at, c.id
   LIMIT 1;
  IF FOUND THEN
    RETURN QUERY SELECT v_id, true, NULL::uuid;
  END IF;
END $function$;

-- Trigger last, then the backfill under its lock: no message can slip between the two.
CREATE OR REPLACE TRIGGER lead_hold_on_message AFTER INSERT ON public.messages
  FOR EACH ROW WHEN (NEW.sender_type IN ('agent', 'customer')) EXECUTE FUNCTION public.lead_hold_on_message();

-- Backfill (only into empty tables): every past lane event in time order, nothing pinged.
DO $backfill$
DECLARE r record;
BEGIN
  IF EXISTS (SELECT 1 FROM public.lead_holds) OR EXISTS (SELECT 1 FROM public.lead_clashes) THEN RETURN; END IF;
  FOR r IN
    SELECT cv.account_id, cv.contact_id, coalesce(cn.id, cp.id) AS counsellor_id, m.created_at, m.sender_type, m.conversation_id
      FROM public.messages m
      JOIN public.conversations cv ON cv.id = m.conversation_id AND cv.contact_id IS NOT NULL
      LEFT JOIN LATERAL (SELECT c.id FROM public.counsellors c
                          WHERE c.account_id = cv.account_id AND c.phone_number_id = cv.phone_number_id
                          ORDER BY c.created_at LIMIT 1) cn ON true
      LEFT JOIN LATERAL (SELECT c.id FROM public.counsellors c
                          WHERE cn.id IS NULL AND m.sender_type = 'agent' AND m.sender_id IS NOT NULL
                            AND c.account_id = cv.account_id AND c.profile_id = m.sender_id
                          ORDER BY c.created_at LIMIT 1) cp ON true
     WHERE m.sender_type IN ('agent', 'customer') AND coalesce(cn.id, cp.id) IS NOT NULL
     ORDER BY m.created_at, m.id
  LOOP
    PERFORM public.lead_hold_note(r.account_id, r.contact_id, r.counsellor_id, r.created_at, r.sender_type,
                                  r.conversation_id, false);
  END LOOP;
END $backfill$;
