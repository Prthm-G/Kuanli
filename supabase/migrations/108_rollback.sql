-- 108_rollback.sql  (KB-WEBLEADS-108)
-- Undo 108: the three routing functions go back to their live bodies (pick_counsellor and contact_owner_from_assignment
-- as 100 wrote them, form_lead_counsellor as 102 wrote them; CREATE OR REPLACE keeps their grants), then the website
-- functions and tables go. Contacts, deals, notes, tags and chats it made stay (they are leads now); the apply script
-- saves both tables to CSV first. The functions go first: until then they read web_enquiry_leads. Run with psql -1.

SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.pick_counsellor(p_account uuid, p_contact uuid, p_branch uuid)
RETURNS TABLE (counsellor_id uuid, is_new boolean, pool_branch_id uuid)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
#variable_conflict use_column
DECLARE
  v_id     uuid;
  v_active boolean;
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
END $$;

CREATE OR REPLACE FUNCTION public.contact_owner_from_assignment()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_profile uuid;
BEGIN
  SELECT c.profile_id INTO v_profile FROM public.counsellors c
    JOIN public.profiles p ON p.id = c.profile_id AND p.account_id = NEW.account_id   -- never abort the bot's handover
   WHERE c.id = NEW.counsellor_id;
  IF v_profile IS NULL OR EXISTS (SELECT 1 FROM public.counsellor_assignments a
                                   WHERE a.contact_id = NEW.contact_id AND a.counsellor_id = NEW.counsellor_id AND a.id <> NEW.id)
     OR EXISTS (SELECT 1 FROM public.meta_form_leads f WHERE f.contact_id = NEW.contact_id AND f.counsellor_id = NEW.counsellor_id) THEN
    RETURN NULL;
  END IF;
  PERFORM public.set_owner_trusted(NEW.contact_id, v_profile, 'assignment:' || NEW.assigned_via, false);
  RETURN NULL;
END $$;

CREATE OR REPLACE FUNCTION public.form_lead_counsellor(p_account uuid, p_default uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_c    public.counsellors%ROWTYPE;
  v_pick uuid;
BEGIN
  SELECT * INTO v_c FROM public.counsellors WHERE id = p_default AND account_id = p_account;
  IF NOT FOUND OR v_c.active THEN RETURN p_default; END IF;
  -- Whoever in her branch is on, has a login and got a lead longest ago (WhatsApp assignment in the branch pool or form
  -- lead): form leads write no counsellor_assignments row, so they are counted here or they would all go to one person.
  -- Nobody like that: the configured one keeps it (a form lead never goes to another branch or to nobody).
  SELECT c.id INTO v_pick FROM public.counsellors c
   WHERE c.account_id = p_account AND c.branch_id = v_c.branch_id AND c.active AND c.profile_id IS NOT NULL AND c.id <> v_c.id
   ORDER BY greatest((SELECT max(a.assigned_at) FROM public.counsellor_assignments a WHERE a.counsellor_id = c.id AND a.pool_branch_id = v_c.branch_id),
                     (SELECT max(f.assigned_at) FROM public.meta_form_leads f WHERE f.counsellor_id = c.id)) ASC NULLS FIRST, c.created_at, c.id
   LIMIT 1;
  RETURN coalesce(v_pick, p_default);
END $$;

DROP FUNCTION IF EXISTS public.ingest_web_enquiry(uuid, uuid, uuid, jsonb);
DROP FUNCTION IF EXISTS public.web_enquiry_pending_alerts(uuid);
DROP FUNCTION IF EXISTS public.web_enquiry_alerted(uuid);
DROP FUNCTION IF EXISTS public.web_enquiry_poll_ok(text);
DROP FUNCTION IF EXISTS public.web_enquiry_poll_failed(text, text);
DROP FUNCTION IF EXISTS public.web_enquiry_ops_alerted(text);
DROP FUNCTION IF EXISTS public.web_enquiry_tag(uuid);
DROP TABLE IF EXISTS public.web_enquiry_leads;
DROP TABLE IF EXISTS public.web_enquiry_sync;
DROP FUNCTION IF EXISTS public.web_enquiry_leads_scrub();
