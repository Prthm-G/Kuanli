-- 108_web_enquiries.sql  (KB-WEBLEADS-108)
-- SK Institute website enquiries into Kuanli. The site's form writes to its own database (Cloudflare D1), never to
-- Kuanli, so a lead survives while this box is offline. An n8n workflow polls D1 every 2 minutes, calls
-- ingest_web_enquiry for each new row and marks the row synced (or failed after retries) in D1.
-- 100's ingest_form_lead cannot take these: it accepts only Meta's numeric lead ids and its ledger feeds the Facebook
-- alerts, the "Form lead" tag and the Growth page's form stats. So website leads get their own ledger and function,
-- with the same contact / deal / hand-off rules as a form lead (100), and the same visibility as one (101).
--
-- 1. web_enquiry_leads: one row per enquiry, keyed 'web:sk:<the D1 row uuid>' (the dedupe key), with what was asked,
--    the contact and deal it landed on, the counsellor it went to and when, the owner it took over from, and the alert.
--    Deleting the contact scrubs the row's personal data (the key stays, so the enquiry is never ingested again).
--    web_enquiry_sync: per-site poll state (last good poll, failures in a row, last error, last ops alert).
-- 2. ingest_web_enquiry(account, counsellor, intake pipeline, enquiry): atomic, idempotent per key, never raises (an
--    error comes back as {status: 'error', message}). As 100 does for a form lead: find the contact by phone or create
--    it (source 'organic'). A student in an active admission (newest deal won, or open at Application Started or later)
--    stays with its counsellor, and so does (owner decision 30 Nov: the form is public) a lead someone else already
--    owns unless its newest deal is Lost / Not Interested; the alert then goes to that owner's counsellor. Otherwise the
--    website counsellor takes over: owner, the
--    ordinary-number chats, the newest deal (a lost one is reopened) or a new deal on the intake board's New Lead,
--    snoozed 30 days from the Lost sweep, branch Patiala (PTA) when the lead has none. One note with the enquiry.
--    As 101 does: tag "Website lead (SK)", open to the team (not a student in admission), and a chat on the primary
--    number when it has none on a main number, previewing "Enquired on the SK Institute website".
--    Known key: {status: 'duplicate', contact_id} (the workflow then marks the D1 row synced).
-- 3. Alerts: web_enquiry_pending_alerts is the outbox (unalerted rows of the last 7 days, 5-minute lease per send);
--    web_enquiry_alerted marks one sent. Poll bookkeeping: web_enquiry_poll_ok / _failed (an ops alert is due from the
--    3rd failure in a row until web_enquiry_ops_alerted acknowledges it, then every 2 hours), tokens redacted.
-- 4. A website hand-off counts like a form one: pick_counsellor (sticky step), contact_owner_from_assignment (no
--    re-own by the same counsellor) and form_lead_counsellor (rotation turn) also read web_enquiry_leads. Each is the
--    live body (100, 102) with one more arm; for contacts without a website enquiry nothing changes.
-- Service role only: RLS on with no policies, nothing granted to anon or authenticated. No ids or names here (this repo
-- is public): the workflow passes them. Run with psql -1. Rollback: 108_rollback.sql.

SET LOCAL lock_timeout = '5s';

-- 1. ledger -----------------------------------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.web_enquiry_leads (
  id                        uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id                uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  lead_key                  text NOT NULL UNIQUE
                            CHECK (lead_key ~ '^web:sk:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'),
  enquiry_created_at        timestamptz NOT NULL,
  name                      text,
  phone                     text NOT NULL DEFAULT '',
  program                   text,
  mode                      text,
  city                      text,
  landing_page              text,
  contact_id                uuid REFERENCES public.contacts(id) ON DELETE SET NULL,
  deal_id                   uuid REFERENCES public.deals(id) ON DELETE SET NULL,
  counsellor_id             uuid REFERENCES public.counsellors(id) ON DELETE SET NULL,   -- NULL: not handed over (admission)
  assigned_at               timestamptz NOT NULL DEFAULT clock_timestamp(),
  contact_was_new           boolean NOT NULL,
  previous_owner_profile_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  alert                     jsonb NOT NULL,
  alert_claimed_at          timestamptz,
  alerted_at                timestamptz,
  created_at                timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS web_enquiry_leads_contact ON public.web_enquiry_leads (contact_id, assigned_at DESC);
CREATE INDEX IF NOT EXISTS web_enquiry_leads_counsellor ON public.web_enquiry_leads (counsellor_id, assigned_at DESC);
CREATE INDEX IF NOT EXISTS web_enquiry_leads_unalerted ON public.web_enquiry_leads (account_id, created_at) WHERE alerted_at IS NULL;

CREATE TABLE IF NOT EXISTS public.web_enquiry_sync (
  site          text PRIMARY KEY CHECK (site IN ('sk')),
  last_ok_at    timestamptz,
  failures      integer NOT NULL DEFAULT 0,
  last_error    text,
  last_error_at timestamptz,
  last_alert_at timestamptz
);

ALTER TABLE public.web_enquiry_leads ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.web_enquiry_sync ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.web_enquiry_leads, public.web_enquiry_sync FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.web_enquiry_leads, public.web_enquiry_sync TO service_role;

-- The contact went (a delete, or a merge into another contact): its personal data leaves the ledger too.
CREATE OR REPLACE FUNCTION public.web_enquiry_leads_scrub()
RETURNS trigger LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF OLD.contact_id IS NOT NULL AND NEW.contact_id IS NULL THEN
    NEW.name := NULL; NEW.phone := ''; NEW.city := NULL; NEW.landing_page := NULL; NEW.alert := '{}'::jsonb;
    NEW.alerted_at := coalesce(NEW.alerted_at, now());
  END IF;
  RETURN NEW;
END $$;
DROP TRIGGER IF EXISTS web_enquiry_leads_scrub ON public.web_enquiry_leads;
CREATE TRIGGER web_enquiry_leads_scrub BEFORE UPDATE OF contact_id ON public.web_enquiry_leads
  FOR EACH ROW EXECUTE FUNCTION public.web_enquiry_leads_scrub();

-- The account's "Website lead (SK)" tag, created once (by the account owner, sky blue).
CREATE OR REPLACE FUNCTION public.web_enquiry_tag(p_account uuid)
RETURNS uuid LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_tag uuid;
BEGIN
  -- tags has no unique name per account: concurrent polls take turns here.
  PERFORM pg_advisory_xact_lock(hashtextextended('web_enquiry_tag:' || p_account::text, 0));
  SELECT t.id INTO v_tag FROM tags t WHERE t.account_id = p_account AND lower(t.name) = 'website lead (sk)' ORDER BY t.created_at, t.id LIMIT 1;
  IF v_tag IS NULL THEN
    INSERT INTO tags (account_id, user_id, name, color)
    SELECT a.id, a.owner_user_id, 'Website lead (SK)', '#0ea5e9' FROM accounts a WHERE a.id = p_account
    RETURNING id INTO v_tag;
    IF v_tag IS NULL THEN RAISE EXCEPTION 'web_enquiry_tag: account % not found', p_account; END IF;
  END IF;
  RETURN v_tag;
END $$;

-- 2. ingest -----------------------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.ingest_web_enquiry(p_account uuid, p_counsellor uuid, p_pipeline uuid, p_enquiry jsonb)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp SET lock_timeout = '10s' AS $$
DECLARE
  v_uuid      text := lower(btrim(coalesce(p_enquiry->>'id', '')));
  v_key       text;
  v_created   timestamptz;
  v_c         public.counsellors%ROWTYPE;
  v_branch    uuid;
  v_name      text := left(nullif(btrim(regexp_replace(coalesce(p_enquiry->>'name', ''), '\s+', ' ', 'g')), ''), 100);
  v_raw_phone text := left(btrim(coalesce(p_enquiry->>'phone', '')), 30);
  v_phone     text;
  v_program   text := left(nullif(upper(btrim(coalesce(p_enquiry->>'program', ''))), ''), 20);
  v_mode      text := CASE lower(btrim(coalesce(p_enquiry->>'mode', ''))) WHEN 'distance' THEN 'distance' WHEN 'online' THEN 'online'
                           WHEN 'unsure' THEN 'unsure' END;
  v_city      text := left(nullif(btrim(coalesce(p_enquiry->>'city', '')), ''), 80);
  v_page      text := left(nullif(btrim(coalesce(p_enquiry->>'landing_page', '')), ''), 300);
  v_contact   public.contacts%ROWTYPE;
  v_new       boolean := false;
  v_prev      uuid;
  v_prev_name text;
  v_deal      public.deals%ROWTYPE;
  v_stage     text;
  v_stage_pos integer;
  v_app_pos   integer;
  v_protected boolean := false;
  v_kept      boolean := false;
  v_to        public.counsellors%ROWTYPE;
  v_first_st  uuid;
  v_reopened  boolean := false;
  v_conv      uuid;
  v_number    text;
  v_wa_user   uuid;
  v_note      text;
  v_alert     jsonb;
  v_lead_row  uuid := gen_random_uuid();
  v_state     text;
  v_msg       text;
BEGIN
  BEGIN
    IF v_uuid !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION 'enquiry id must be the website row''s uuid' USING ERRCODE = '22023';
    END IF;
    v_key := 'web:sk:' || v_uuid;
    SELECT * INTO v_c FROM public.counsellors WHERE id = p_counsellor AND account_id = p_account;
    IF NOT FOUND THEN RAISE EXCEPTION 'counsellor is not in this account' USING ERRCODE = '22023'; END IF;
    IF v_c.profile_id IS NULL THEN RAISE EXCEPTION 'counsellor has no Kuanli login, so the lead would have no owner' USING ERRCODE = '22023'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.pipelines p JOIN public.pipeline_stages s ON s.pipeline_id = p.id
                    WHERE p.id = p_pipeline AND p.account_id = p_account AND s.name NOT IN ('Lost', 'Not Interested')) THEN
      RAISE EXCEPTION 'pipeline is not in this account or has no open stage' USING ERRCODE = '22023';
    END IF;
    -- SK Institute is the Patiala office.
    SELECT b.id INTO v_branch FROM public.branches b WHERE b.account_id = p_account AND b.code = 'PTA';
    IF v_branch IS NULL THEN RAISE EXCEPTION 'the account has no Patiala (PTA) branch' USING ERRCODE = '22023'; END IF;
    -- The site's time; a missing or unreadable one means "just now", a future one too (it would pin the chat on top).
    BEGIN
      v_created := (p_enquiry->>'created_at')::timestamptz;
    EXCEPTION WHEN others THEN v_created := NULL;
    END;
    v_created := least(coalesce(v_created, now()), now());

    -- Two overlapping polls must not both take the same enquiry.
    PERFORM pg_advisory_xact_lock(hashtextextended('web_enquiry:' || v_key, 0));
    SELECT jsonb_build_object('status', 'duplicate', 'lead_key', v_key, 'contact_id', l.contact_id) INTO v_alert
      FROM public.web_enquiry_leads l WHERE l.lead_key = v_key;
    IF v_alert IS NOT NULL THEN RETURN v_alert; END IF;

    v_phone := public.form_lead_phone(v_raw_phone);

    -- Contact: the account's lead with this phone, else a new one. A WhatsApp webhook inserting the same phone at the
    -- same moment wins the unique index; then this joins its row.
    IF v_phone <> '' THEN
      SELECT * INTO v_contact FROM public.contacts
       WHERE account_id = p_account AND phone_normalized = v_phone FOR UPDATE;
    END IF;
    IF v_contact.id IS NULL THEN
      INSERT INTO public.contacts (account_id, user_id, phone, name, source, source_detail)
      SELECT p_account, a.owner_user_id, v_phone, coalesce(v_name, nullif(v_phone, ''), 'Website lead'), 'organic',
             left('SK Institute website: ' || coalesce(v_page, '/'), 200)
        FROM public.accounts a WHERE a.id = p_account
      ON CONFLICT (account_id, phone_normalized) WHERE (phone_normalized <> '') DO NOTHING
      RETURNING * INTO v_contact;
      v_new := v_contact.id IS NOT NULL;
      IF NOT v_new THEN
        SELECT * INTO v_contact FROM public.contacts
         WHERE account_id = p_account AND phone_normalized = v_phone FOR UPDATE;
      END IF;
    END IF;
    IF NOT v_new THEN
      v_prev := v_contact.owner_profile_id;
      UPDATE public.contacts
         SET name = CASE WHEN v_name IS NOT NULL AND (name IS NULL OR btrim(name) = '' OR regexp_replace(name, '\D', '', 'g') = phone_normalized)
                         THEN v_name ELSE name END
       WHERE id = v_contact.id;
    END IF;

    -- The newest deal decides: an active admission stays with its counsellor.
    SELECT * INTO v_deal FROM public.deals WHERE contact_id = v_contact.id AND account_id = p_account
     ORDER BY created_at DESC NULLS LAST LIMIT 1 FOR UPDATE;
    IF v_deal.id IS NOT NULL THEN
      SELECT s.name, s.position INTO v_stage, v_stage_pos FROM public.pipeline_stages s WHERE s.id = v_deal.stage_id;
      v_app_pos := public.stage_position(v_deal.pipeline_id, 'Application Started');
      v_protected := v_deal.status = 'won'
        OR (coalesce(v_deal.status, 'open') <> 'lost' AND v_stage NOT IN ('Lost', 'Not Interested') AND v_app_pos IS NOT NULL AND v_stage_pos >= v_app_pos);
    END IF;
    -- Owner decision 30 Nov: the website form is public, so a lead someone else already has stays with them. Only a new
    -- lead, an unowned one, one already the website counsellor's, or one whose newest deal is Lost / Not Interested moves.
    -- A kept lead's alert goes to its owner's counsellor (when the owner is one).
    v_kept := NOT v_protected AND NOT v_new AND v_contact.owner_profile_id IS NOT NULL
      AND v_contact.owner_profile_id IS DISTINCT FROM v_c.profile_id
      AND NOT coalesce(v_deal.status = 'lost' OR v_stage IN ('Lost', 'Not Interested'), false);

    IF v_protected OR v_kept THEN
      SELECT full_name INTO v_prev_name FROM public.profiles WHERE id = v_contact.owner_profile_id;
      IF v_kept THEN
        SELECT * INTO v_to FROM public.counsellors WHERE account_id = p_account AND profile_id = v_contact.owner_profile_id
         ORDER BY active DESC, created_at, id LIMIT 1;
      END IF;
    ELSE
      -- Takeover, as an admin's reassignment in Kuanli does it (098 set_contact_owner): owner and ordinary-number chats.
      PERFORM public.set_owner_trusted(v_contact.id, v_c.profile_id, 'web_enquiry', false);
      UPDATE public.conversations cv SET assigned_agent_id = v_c.profile_id, updated_at = now()
       WHERE cv.contact_id = v_contact.id AND cv.assigned_agent_id IS DISTINCT FROM v_c.profile_id
         AND NOT coalesce(cv.phone_number_id = ANY (public.counsellor_phone_number_ids()), false);
      IF v_prev IS NOT NULL AND v_prev IS DISTINCT FROM v_c.profile_id THEN
        SELECT full_name INTO v_prev_name FROM public.profiles WHERE id = v_prev;
      END IF;
      IF v_deal.id IS NULL THEN
        SELECT id INTO v_first_st FROM public.pipeline_stages WHERE pipeline_id = p_pipeline AND name NOT IN ('Lost', 'Not Interested')
         ORDER BY (name = 'New Lead') DESC, position LIMIT 1;
        -- 094: a chat on a counsellor number stays private; never point a deal at one.
        SELECT cv.id INTO v_conv FROM public.conversations cv
         WHERE cv.contact_id = v_contact.id AND NOT coalesce(cv.phone_number_id = ANY (public.counsellor_phone_number_ids()), false)
         ORDER BY cv.last_message_at DESC NULLS LAST LIMIT 1;
        INSERT INTO public.deals (account_id, user_id, pipeline_id, stage_id, contact_id, conversation_id, title, value, currency,
                                  notes, assigned_to, lost_snooze_until)
        SELECT p_account, a.owner_user_id, p_pipeline, v_first_st, v_contact.id, v_conv,
               'Lead - ' || coalesce(nullif(v_phone, ''), v_name, 'website'), 0, 'INR', 'Source: SK Institute website', v_c.profile_id,
               now() + interval '30 days'
          FROM public.accounts a WHERE a.id = p_account
        RETURNING * INTO v_deal;
      ELSE
        IF v_deal.status = 'lost' OR v_stage IN ('Lost', 'Not Interested') THEN
          SELECT id INTO v_first_st FROM public.pipeline_stages
           WHERE pipeline_id = v_deal.pipeline_id AND name NOT IN ('Lost', 'Not Interested')
           ORDER BY (name = 'New Lead') DESC, position LIMIT 1;
          v_reopened := v_first_st IS NOT NULL;
        END IF;
        UPDATE public.deals
           SET assigned_to = v_c.profile_id,
               stage_id = CASE WHEN v_reopened AND v_stage IN ('Lost', 'Not Interested') THEN v_first_st ELSE stage_id END,
               status = CASE WHEN v_reopened THEN 'open' ELSE status END,
               lost_snooze_until = greatest(coalesce(lost_snooze_until, now()), now() + interval '30 days')
         WHERE id = v_deal.id;
      END IF;
      -- After the deal exists, so a new deal takes the branch too. Not for a student in admission (not moved).
      PERFORM public.set_lead_branch(v_contact.id, v_branch);
    END IF;

    v_note := left('SK Institute website enquiry (added automatically), submitted '
      || to_char(v_created AT TIME ZONE 'Asia/Kolkata', 'DD Mon YYYY HH24:MI') || ' IST'
      || CASE WHEN v_protected THEN E'\nNot moved: in admission (' || coalesce(v_stage, '?') || ')'
              WHEN v_kept THEN E'\nNot moved: already with ' || coalesce(v_prev_name, 'another login') ELSE '' END
      || coalesce(E'\nName: ' || v_name, '') || coalesce(E'\nPhone: ' || nullif(v_raw_phone, ''), '')
      || coalesce(E'\nProgramme: ' || CASE WHEN v_program = 'UNSURE' THEN 'Not sure yet' ELSE v_program END, '')
      || coalesce(E'\nMode: ' || CASE v_mode WHEN 'distance' THEN 'Distance' WHEN 'online' THEN 'Online' WHEN 'unsure' THEN 'Not sure yet' END, '')
      || coalesce(E'\nCity: ' || v_city, '') || coalesce(E'\nPage: ' || v_page, ''), 2000);
    INSERT INTO public.contact_notes (contact_id, account_id, user_id, note_text)
    SELECT v_contact.id, p_account, a.owner_user_id, v_note FROM public.accounts a WHERE a.id = p_account;

    -- Visible as a form lead is (101): tagged, open to the team when it moved, and in the inbox.
    INSERT INTO public.contact_tags (contact_id, tag_id) VALUES (v_contact.id, public.web_enquiry_tag(p_account))
    ON CONFLICT (contact_id, tag_id) DO NOTHING;
    IF NOT v_protected AND NOT v_kept THEN
      UPDATE public.contacts SET open_to_team = true WHERE id = v_contact.id AND NOT open_to_team;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.conversations cv WHERE cv.account_id = p_account AND cv.contact_id = v_contact.id
                    AND NOT coalesce(cv.phone_number_id = ANY (public.counsellor_phone_number_ids()), false)) THEN
      SELECT w.phone_number_id, w.user_id INTO v_number, v_wa_user FROM public.whatsapp_config w
       WHERE w.account_id = p_account AND w.is_primary AND w.status = 'connected'
         AND NOT coalesce(w.phone_number_id = ANY (public.counsellor_phone_number_ids()), false)
       ORDER BY w.created_at, w.id LIMIT 1;
      IF v_number IS NOT NULL THEN
        INSERT INTO public.conversations (account_id, user_id, contact_id, phone_number_id, status, assigned_agent_id, last_message_text, last_message_at)
        SELECT p_account, v_wa_user, v_contact.id, v_number, 'open', c.owner_profile_id, 'Enquired on the SK Institute website', v_created
          FROM public.contacts c WHERE c.id = v_contact.id
        ON CONFLICT (account_id, contact_id, phone_number_id) DO NOTHING;
      END IF;
    END IF;

    v_alert := jsonb_build_object(
      'status', 'new', 'lead_row_id', v_lead_row, 'lead_key', v_key, 'contact_id', v_contact.id, 'contact_was_new', v_new,
      'deal_id', v_deal.id, 'deal_reopened', v_reopened, 'protected', v_protected, 'stage', CASE WHEN v_protected THEN v_stage END,
      'kept', v_kept, 'to_owner', v_to.id IS NOT NULL,
      'current_owner', CASE WHEN v_protected OR v_kept THEN v_prev_name END, 'previous_owner', CASE WHEN NOT v_protected AND NOT v_kept THEN v_prev_name END,
      'was_theirs', NOT v_new AND v_prev IS NOT DISTINCT FROM v_c.profile_id,
      'name', v_name, 'phone', v_phone, 'raw_phone', v_raw_phone, 'program', v_program, 'mode', v_mode, 'city', v_city,
      'landing_page', v_page, 'counsellor', coalesce(v_to.display_name, v_c.display_name),
      'topic', 'leads-' || lower(regexp_replace(coalesce(v_to.display_name, v_c.display_name), '[^A-Za-z0-9]', '', 'g')), 'enquiry_created_at', v_created);
    INSERT INTO public.web_enquiry_leads (id, account_id, lead_key, enquiry_created_at, name, phone, program, mode, city, landing_page,
      contact_id, deal_id, counsellor_id, contact_was_new, previous_owner_profile_id, alert, alert_claimed_at)
    VALUES (v_lead_row, p_account, v_key, v_created, v_name, v_phone, v_program, v_mode, v_city, v_page, v_contact.id, v_deal.id,
      CASE WHEN NOT v_protected AND NOT v_kept THEN v_c.id END, v_new,
      CASE WHEN NOT v_protected AND NOT v_kept AND v_prev IS DISTINCT FROM v_c.profile_id THEN v_prev END,
      v_alert, clock_timestamp());
    RETURN v_alert;
  EXCEPTION WHEN others THEN
    -- Everything above is undone; the workflow counts an attempt on the D1 row and tries it again next poll.
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
    RETURN jsonb_build_object('status', 'error', 'lead_key', coalesce(v_key, 'web:sk:' || left(v_uuid, 40)),
                              'message', left(v_state || ' ' || public.form_lead_redact(v_msg), 300));
  END;
END $$;

-- 3. alerts and poll bookkeeping --------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.web_enquiry_pending_alerts(p_account uuid)
RETURNS SETOF jsonb LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp SET lock_timeout = '10s' AS $$
  UPDATE public.web_enquiry_leads l SET alert_claimed_at = clock_timestamp()
   WHERE l.id IN (SELECT x.id FROM public.web_enquiry_leads x
                   WHERE x.account_id = p_account AND x.alerted_at IS NULL AND x.created_at > now() - interval '7 days'
                     AND (x.alert_claimed_at IS NULL OR x.alert_claimed_at < clock_timestamp() - interval '5 minutes')
                   ORDER BY x.created_at LIMIT 50 FOR UPDATE SKIP LOCKED)
  RETURNING l.alert || jsonb_build_object('status', 'retry_alert')
$$;

CREATE OR REPLACE FUNCTION public.web_enquiry_alerted(p_lead_row uuid)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS $$
  UPDATE public.web_enquiry_leads SET alerted_at = now() WHERE id = p_lead_row AND alerted_at IS NULL
$$;

CREATE OR REPLACE FUNCTION public.web_enquiry_poll_ok(p_site text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE v_failures integer; v_alerted timestamptz;
BEGIN
  SELECT failures, last_alert_at INTO v_failures, v_alerted FROM public.web_enquiry_sync WHERE site = p_site FOR UPDATE;
  INSERT INTO public.web_enquiry_sync (site, last_ok_at, failures) VALUES (p_site, now(), 0)
  ON CONFLICT (site) DO UPDATE SET last_ok_at = now(), failures = 0, last_alert_at = NULL;
  -- "Recovered" only after an outage someone was told about.
  RETURN jsonb_build_object('recovered', coalesce(v_failures, 0) >= 3 AND v_alerted IS NOT NULL, 'failures', coalesce(v_failures, 0));
END $$;

CREATE OR REPLACE FUNCTION public.web_enquiry_poll_failed(p_site text, p_error text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE s public.web_enquiry_sync%ROWTYPE;
BEGIN
  INSERT INTO public.web_enquiry_sync (site, failures, last_error, last_error_at)
  VALUES (p_site, 1, left(public.form_lead_redact(p_error), 500), now())
  ON CONFLICT (site) DO UPDATE SET failures = web_enquiry_sync.failures + 1, last_error = EXCLUDED.last_error, last_error_at = now()
  RETURNING * INTO s;
  RETURN jsonb_build_object('alert', s.failures >= 3 AND (s.last_alert_at IS NULL OR s.last_alert_at <= now() - interval '2 hours'),
                            'failures', s.failures, 'error', s.last_error, 'last_ok_at', s.last_ok_at);
END $$;

CREATE OR REPLACE FUNCTION public.web_enquiry_ops_alerted(p_site text)
RETURNS void LANGUAGE sql SECURITY DEFINER SET search_path = public, pg_temp AS $$
  UPDATE public.web_enquiry_sync SET last_alert_at = now() WHERE site = p_site
$$;

REVOKE ALL ON FUNCTION public.web_enquiry_leads_scrub(), public.web_enquiry_tag(uuid) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.ingest_web_enquiry(uuid, uuid, uuid, jsonb), public.web_enquiry_pending_alerts(uuid),
  public.web_enquiry_alerted(uuid), public.web_enquiry_poll_ok(text), public.web_enquiry_poll_failed(text, text),
  public.web_enquiry_ops_alerted(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.ingest_web_enquiry(uuid, uuid, uuid, jsonb), public.web_enquiry_pending_alerts(uuid),
  public.web_enquiry_alerted(uuid), public.web_enquiry_poll_ok(text), public.web_enquiry_poll_failed(text, text),
  public.web_enquiry_ops_alerted(text) TO service_role;

-- 4. a website hand-off counts like a form one -------------------------------------------------------------------------
-- CREATE OR REPLACE keeps each function's live grants. Bodies: the live ones (100, 102) plus the web_enquiry_leads arm.

-- pick_counsellor (100): the sticky step also counts website hand-offs; the latest hand-off wins.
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
           WHERE f.contact_id = p_contact AND c.account_id = p_account
          UNION ALL
          SELECT c.id, c.active, w.assigned_at
            FROM public.web_enquiry_leads w JOIN public.counsellors c ON c.id = w.counsellor_id
           WHERE w.contact_id = p_contact AND c.account_id = p_account) x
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

-- contact_owner_from_assignment (100): a counsellor who already got the student through the website does not re-own
-- the lead either, so an admin's reassignment made in between stands.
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
     OR EXISTS (SELECT 1 FROM public.meta_form_leads f WHERE f.contact_id = NEW.contact_id AND f.counsellor_id = NEW.counsellor_id)
     OR EXISTS (SELECT 1 FROM public.web_enquiry_leads w WHERE w.contact_id = NEW.contact_id AND w.counsellor_id = NEW.counsellor_id) THEN
    RETURN NULL;
  END IF;
  PERFORM public.set_owner_trusted(NEW.contact_id, v_profile, 'assignment:' || NEW.assigned_via, false);
  RETURN NULL;
END $$;

-- form_lead_counsellor (102): website hand-offs count towards a counsellor's turn too.
CREATE OR REPLACE FUNCTION public.form_lead_counsellor(p_account uuid, p_default uuid)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_c    public.counsellors%ROWTYPE;
  v_pick uuid;
BEGIN
  SELECT * INTO v_c FROM public.counsellors WHERE id = p_default AND account_id = p_account;
  IF NOT FOUND OR v_c.active THEN RETURN p_default; END IF;
  -- Whoever in her branch is on, has a login and got a lead longest ago (WhatsApp assignment in the branch pool, form
  -- lead or website lead): form and website leads write no counsellor_assignments row, so they are counted here or they
  -- would all go to one person. Nobody like that: the configured one keeps it (never another branch, never nobody).
  SELECT c.id INTO v_pick FROM public.counsellors c
   WHERE c.account_id = p_account AND c.branch_id = v_c.branch_id AND c.active AND c.profile_id IS NOT NULL AND c.id <> v_c.id
   ORDER BY greatest((SELECT max(a.assigned_at) FROM public.counsellor_assignments a WHERE a.counsellor_id = c.id AND a.pool_branch_id = v_c.branch_id),
                     (SELECT max(f.assigned_at) FROM public.meta_form_leads f WHERE f.counsellor_id = c.id),
                     (SELECT max(w.assigned_at) FROM public.web_enquiry_leads w WHERE w.counsellor_id = c.id)) ASC NULLS FIRST, c.created_at, c.id
   LIMIT 1;
  RETURN coalesce(v_pick, p_default);
END $$;
