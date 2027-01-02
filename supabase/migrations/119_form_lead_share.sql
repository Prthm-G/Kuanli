-- 119_form_lead_share.sql  (KB-FORM-SHARE-119)
-- Form leads whose ad or form name starts with a chosen prefix are shared: the lead keeps its one owner, and the other
-- chosen counsellors get the alert too and can open the lead. Only adds; no existing function or policy changes.
--   form_lead_share_targets   who gets which prefix, from which lead on (filled by the apply script, not here)
--   form_lead_shares          one row per lead and counsellor: what the contact was before, and whether the alert went out
--   claim_form_lead_shares    run every minute by the workflow: adds missing rows, keeps shared leads open, hands out alerts
--   form_lead_share_sent      the alert was accepted
-- Opening a lead = contacts.open_to_team with no branch, so EVERY counsellor of the account can open it (098's rule);
-- only the targets are alerted. Assignment puts a branch back (set_lead_branch): the next run clears it again.
-- Leads already in admission are never shared. Idempotent. Needs 100 and 101. Rollback: 119_rollback.sql.

CREATE TABLE IF NOT EXISTS public.form_lead_share_targets (
  account_id    uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  name_prefix   text NOT NULL CHECK (name_prefix ~ '^[A-Z]{2,10}-$'),
  counsellor_id uuid NOT NULL REFERENCES public.counsellors(id) ON DELETE CASCADE,
  since         timestamptz NOT NULL,
  created_at    timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (account_id, name_prefix, counsellor_id)
);
CREATE TABLE IF NOT EXISTS public.form_lead_shares (
  lead_row_id    uuid NOT NULL REFERENCES public.meta_form_leads(id) ON DELETE CASCADE,
  counsellor_id  uuid NOT NULL REFERENCES public.counsellors(id) ON DELETE CASCADE,
  contact_id     uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  prev_branch_id uuid REFERENCES public.branches(id) ON DELETE SET NULL,
  prev_open      boolean NOT NULL,
  created_at     timestamptz NOT NULL DEFAULT clock_timestamp(),
  claimed_at     timestamptz,
  tries          integer NOT NULL DEFAULT 0,
  sent_at        timestamptz,
  PRIMARY KEY (lead_row_id, counsellor_id)
);
CREATE INDEX IF NOT EXISTS form_lead_shares_contact ON public.form_lead_shares (contact_id);
ALTER TABLE public.form_lead_share_targets ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.form_lead_shares ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.form_lead_share_targets, public.form_lead_shares FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.claim_form_lead_shares()
 RETURNS TABLE(lead_row_id uuid, counsellor_id uuid, telegram_chat_id bigint, topic text, tries integer, info jsonb)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
BEGIN
  IF NOT pg_try_advisory_xact_lock(hashtextextended('form_lead_shares', 0)) THEN RETURN; END IF;

  -- 1. a row for every lead and target still missing one (also after a target was off, up to 14 days back)
  INSERT INTO public.form_lead_shares (lead_row_id, counsellor_id, contact_id, prev_branch_id, prev_open)
  SELECT DISTINCT l.id, c.id, ct.id, ct.branch_id, ct.open_to_team
    FROM public.form_lead_share_targets t
    JOIN public.counsellors c ON c.id = t.counsellor_id AND c.account_id = t.account_id AND c.active AND c.profile_id IS NOT NULL
    JOIN public.meta_form_leads l ON l.account_id = t.account_id AND l.lead_created_at >= t.since
     AND l.created_at > now() - interval '14 days'
     AND (starts_with(l.ad_name, t.name_prefix) OR starts_with(l.form_name, t.name_prefix))
     AND NOT coalesce((l.alert->>'protected')::boolean, false)
    JOIN public.contacts ct ON ct.id = l.contact_id
   WHERE ct.owner_profile_id IS DISTINCT FROM c.profile_id
  ON CONFLICT (lead_row_id, counsellor_id) DO NOTHING;

  -- 2. shared leads stay open to every counsellor
  UPDATE public.contacts ct SET open_to_team = true, branch_id = NULL
   WHERE (NOT ct.open_to_team OR ct.branch_id IS NOT NULL)
     AND EXISTS (SELECT 1 FROM public.form_lead_shares s WHERE s.contact_id = ct.id);

  -- 3. alerts not accepted yet, leased for 90 seconds
  RETURN QUERY
  WITH due AS (
    SELECT s.lead_row_id AS lead, s.counsellor_id AS who
      FROM public.form_lead_shares s
      JOIN public.counsellors c ON c.id = s.counsellor_id AND c.active
      JOIN public.meta_form_leads l ON l.id = s.lead_row_id
     WHERE s.sent_at IS NULL AND s.created_at > now() - interval '7 days'
       AND (s.claimed_at IS NULL OR s.claimed_at < clock_timestamp() - interval '90 seconds')
     ORDER BY l.lead_created_at, c.created_at
     LIMIT 20
  ), claimed AS (
    UPDATE public.form_lead_shares s SET claimed_at = clock_timestamp(), tries = s.tries + 1
      FROM due WHERE s.lead_row_id = due.lead AND s.counsellor_id = due.who
    RETURNING s.lead_row_id AS lead, s.counsellor_id AS who, s.contact_id AS contact, s.tries AS n
  )
  SELECT k.lead, k.who, c.telegram_chat_id, 'leads-' || lower(regexp_replace(c.display_name, '[^A-Za-z0-9]', '', 'g')), k.n,
         l.alert || jsonb_build_object(
           'name', ct.name, 'phone', ct.phone_normalized, 'contact_id', ct.id, 'to', c.display_name, 'lead_created_at', l.lead_created_at,
           'owner', coalesce((SELECT o.display_name FROM public.counsellors o WHERE o.profile_id = ct.owner_profile_id AND o.account_id = l.account_id
                               ORDER BY o.active DESC, o.created_at LIMIT 1),
                             (SELECT p.full_name FROM public.profiles p WHERE p.id = ct.owner_profile_id)),
           'shared_with', (SELECT jsonb_agg(c2.display_name ORDER BY c2.display_name) FROM public.form_lead_shares s2
                             JOIN public.counsellors c2 ON c2.id = s2.counsellor_id WHERE s2.lead_row_id = k.lead),
           'followups', (SELECT count(*) FROM public.follow_up_entries f WHERE f.contact_id = ct.id AND f.created_at >= l.lead_created_at),
           'last_followup_at', (SELECT max(f.created_at) FROM public.follow_up_entries f WHERE f.contact_id = ct.id AND f.created_at >= l.lead_created_at))
    FROM claimed k
    JOIN public.counsellors c ON c.id = k.who
    JOIN public.meta_form_leads l ON l.id = k.lead
    JOIN public.contacts ct ON ct.id = k.contact
   ORDER BY l.lead_created_at, c.created_at;
END $function$;

CREATE OR REPLACE FUNCTION public.form_lead_share_sent(p_lead_row uuid, p_counsellor uuid)
 RETURNS void
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  UPDATE public.form_lead_shares SET sent_at = clock_timestamp()
   WHERE lead_row_id = p_lead_row AND counsellor_id = p_counsellor AND sent_at IS NULL;
$function$;
REVOKE ALL ON FUNCTION public.claim_form_lead_shares(), public.form_lead_share_sent(uuid, uuid) FROM PUBLIC, anon, authenticated, service_role;
