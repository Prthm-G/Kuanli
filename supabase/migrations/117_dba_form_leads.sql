-- 117_dba_form_leads.sql  (KB-DBA-FORM-117)
-- A lead who filled a DBA form and then wrote on WhatsApp was treated as LPU: chat_vertical only knew ads, prefilled
-- messages and partner menu taps. Now the form counts too:
--   chat_vertical_signal       + the lead's latest form, + the form answers in their first message (can beat the form here)
--   owned_chat_partner_signal  the DBA menu also goes out in a chat that has an owner, while nobody has answered; no ping
--   form_menu_due (new)        a DBA form lead who has had no DBA menu and whom nobody is handling
--   claim_form_menus (new)     such leads whose message came before their form did: each form is claimed at most once
-- A later ad click, prefilled message or menu tap still wins (newest signal). Used by the bot changes in
-- devtools/apply-dba-form.mjs (ops repo). Idempotent. Needs 100 and 107. Rollback: 117_rollback.sql.

CREATE OR REPLACE FUNCTION public.chat_vertical_signal(p_conversation_id uuid)
 RETURNS TABLE(vertical text, source text, signal_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER COST 1000 ROWS 1
 SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH s AS (
    SELECT CASE WHEN ad.name LIKE 'DBA-%' THEN 'DBA' WHEN ad.name LIKE 'CU-%' THEN 'CU' ELSE 'LPU' END AS vertical,
           'ad'::text AS source,
           coalesce(cv.ad_referral_msg_at, cv.ad_referral_at, cv.created_at) AS signal_at, 3 AS pri
      FROM public.conversations cv
      JOIN public.ad_catalog ad ON ad.ad_id = cv.ad_source_id AND ad.account_id = cv.account_id
     WHERE cv.id = p_conversation_id
    UNION ALL
    (SELECT p.vertical, 'prefill', m.created_at, 2
       FROM public.messages m
       JOIN public.chat_vertical_prefills p ON p.norm_text = btrim(lower(m.content_text), E' \t\n\r.!')
      WHERE m.conversation_id = p_conversation_id AND m.sender_type = 'customer'
      ORDER BY m.created_at DESC NULLS LAST, m.id DESC LIMIT 1)
    UNION ALL
    (SELECT substring(m.interactive_reply_id from '^pa:(CU|DBA):'), 'partner_tap', m.created_at, 1
       FROM public.messages m
      WHERE m.conversation_id = p_conversation_id AND m.sender_type = 'customer'
        AND m.interactive_reply_id ~ '^pa:(CU|DBA):'
      ORDER BY m.created_at DESC NULLS LAST, m.id DESC LIMIT 1)
    UNION ALL   -- KB-DBA-FORM-117: the form answers Meta puts in the lead's first WhatsApp message (two DBA-only questions)
    (SELECT 'DBA', 'form_text', m.created_at, 4
       FROM public.messages m
      WHERE m.conversation_id = p_conversation_id AND m.sender_type = 'customer'
        AND m.content_text LIKE '%Years of work experience:%' AND m.content_text LIKE '%Your current role:%'
      ORDER BY m.created_at DESC NULLS LAST, m.id DESC LIMIT 1)
    UNION ALL   -- KB-DBA-FORM-117: the lead's latest form; the ad's name or the form's name says which, as for ads
    (SELECT CASE WHEN f.ad_name LIKE 'DBA-%' OR f.form_name LIKE 'DBA-%' THEN 'DBA'
                 WHEN f.ad_name LIKE 'CU-%' OR f.form_name LIKE 'CU-%' THEN 'CU' ELSE 'LPU' END, 'form', f.lead_created_at, 5
       FROM public.conversations cv
       JOIN public.meta_form_leads f ON f.contact_id = cv.contact_id AND f.account_id = cv.account_id
      WHERE cv.id = p_conversation_id
      ORDER BY f.lead_created_at DESC, f.id DESC LIMIT 1)
  )
  SELECT x.vertical, x.source, x.signal_at
    FROM (SELECT s.vertical, s.source, s.signal_at, s.pri FROM s
          UNION ALL SELECT 'LPU', 'default', NULL::timestamptz, 9) x
   ORDER BY x.signal_at DESC NULLS LAST, x.pri
   LIMIT 1;
$function$;

-- Strict on purpose, a wrong menu is worse than none. All of it looks back lead_hold_window() (7 days), not just to the
-- form, because the newest signal moves (blank message, then the form, then the form's answers as text).
-- The DBA menu is recognised by its own words, "Doctor of Business Administration". The apply script checks they are in it.
CREATE OR REPLACE FUNCTION public.form_menu_due(p_conversation_id uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER COST 1000
 SET search_path TO 'public', 'pg_temp'
AS $function$
  SELECT coalesce((
    SELECT s.vertical = 'DBA' AND s.source IN ('form', 'form_text') AND s.signal_at > w.since
           -- no DBA menu in this chat yet
           AND NOT EXISTS (SELECT 1 FROM public.messages b
                            WHERE b.conversation_id = cv.id AND b.sender_type = 'bot' AND b.status IS DISTINCT FROM 'failed'
                              AND b.created_at > w.since AND b.content_text ILIKE '%doctor of business administration%')
           -- no person is on it: nobody wrote to them from any of our numbers, or marked them reached
           AND NOT EXISTS (SELECT 1 FROM public.messages a JOIN public.conversations c2 ON c2.id = a.conversation_id
                            WHERE c2.contact_id = cv.contact_id AND c2.account_id = cv.account_id
                              AND a.sender_type = 'agent' AND a.created_at > w.since)
           AND NOT EXISTS (SELECT 1 FROM public.counsellor_assignments ca
                            WHERE ca.contact_id = cv.contact_id AND ca.account_id = cv.account_id AND ca.reached_at > w.since)
           -- not in admission and not lost: their newest deal is still in an early stage (as bot_nudges_due)
           AND NOT EXISTS (SELECT 1 FROM (SELECT d.status, ps.name FROM public.deals d JOIN public.pipeline_stages ps ON ps.id = d.stage_id
                                           WHERE d.contact_id = cv.contact_id AND d.account_id = cv.account_id
                                           ORDER BY d.created_at DESC NULLS LAST LIMIT 1) n
                            WHERE n.status IN ('won', 'lost') OR n.name NOT IN ('New Lead', 'Engaged', 'Qualified', 'Counselor Active'))
           -- they have not said stop since the form ("Not interested", or the stop wording of bot_nudges_due, word for word)
           AND NOT EXISTS (SELECT 1 FROM public.bot_nudge_stops x WHERE x.conversation_id = cv.id AND x.stopped_at >= s.signal_at)
           AND NOT EXISTS (SELECT 1 FROM public.messages m WHERE m.conversation_id = cv.id AND m.sender_type = 'customer' AND m.created_at >= s.signal_at
                              AND lower(m.content_text) ~ '(\mstop\M|unsubscribe|not interested|don.?t (message|contact|call|text)|do not (message|contact|call|text)|remove me|no need|wrong number|nahi chahiye|nhi chahiye|mat (bhejo|karo|bhej)|band karo|interested nahi|interested nhi|already (admitted|enrolled|done|taken)|not required|\mspam\M)')
      FROM public.conversations cv
      CROSS JOIN LATERAL public.chat_vertical_signal(cv.id) s
      CROSS JOIN LATERAL (SELECT now() - public.lead_hold_window() AS since) w
     WHERE cv.id = p_conversation_id), false)
$function$;
REVOKE ALL ON FUNCTION public.form_menu_due(uuid) FROM PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.owned_chat_partner_signal(p_message_id text, p_conversation_id uuid)
 RETURNS TABLE(vertical text, counsellor_name text, telegram_chat_id bigint, lead_name text, lead_phone text, ad_name text, source text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
DECLARE
  v_vertical text; v_source text; v_msg_at timestamptz; v_name text; v_chat bigint;
BEGIN
  SELECT s.vertical, s.source, m.created_at INTO v_vertical, v_source, v_msg_at
    FROM public.messages m
    JOIN public.conversations cv ON cv.id = m.conversation_id
    CROSS JOIN LATERAL public.chat_vertical_signal(m.conversation_id) s
   WHERE m.message_id = nullif(p_message_id, '') AND m.conversation_id = p_conversation_id AND m.sender_type = 'customer'
     AND s.vertical IN ('CU', 'DBA')
     AND ((s.source IN ('prefill', 'partner_tap') AND s.signal_at = m.created_at)
          OR (s.source = 'ad' AND CASE WHEN cv.ad_referral_msg_at IS NOT NULL
                                       THEN abs(extract(epoch FROM s.signal_at - m.created_at)) <= 2
                                       ELSE s.signal_at >= m.created_at AND s.signal_at <= m.created_at + interval '60 seconds' END)
          -- KB-DBA-FORM-117: a DBA form lead nobody has answered yet
          OR (s.source IN ('form', 'form_text') AND public.form_menu_due(m.conversation_id)))
     AND coalesce(m.interactive_reply_id, '') !~ ':counsellor$';
  IF v_vertical IS NULL THEN
    RETURN QUERY SELECT NULL::text, NULL::text, NULL::bigint, NULL::text, NULL::text, NULL::text, NULL::text;
    RETURN;
  END IF;
  IF v_source IN ('form', 'form_text') THEN   -- KB-DBA-FORM-117: the menu only; the form alert has told the counsellor
    RETURN QUERY SELECT v_vertical, NULL::text, NULL::bigint, NULL::text, NULL::text, NULL::text, v_source;
    RETURN;
  END IF;

  SELECT x.display_name, x.telegram_chat_id INTO v_name, v_chat
    FROM (SELECT co.display_name, co.telegram_chat_id, 1 AS pri, NULL::timestamptz AS made, co.id
            FROM public.counsellors co
           WHERE co.id = (SELECT ca.counsellor_id FROM public.counsellor_assignments ca
                           WHERE ca.conversation_id = p_conversation_id ORDER BY ca.assigned_at DESC, ca.id LIMIT 1)
             AND co.active AND co.telegram_chat_id IS NOT NULL
          UNION ALL
          SELECT c2.display_name, c2.telegram_chat_id, 2, c2.created_at, c2.id
            FROM public.conversations cv2 JOIN public.counsellors c2 ON c2.profile_id = cv2.assigned_agent_id
           WHERE cv2.id = p_conversation_id AND c2.active AND c2.telegram_chat_id IS NOT NULL) x
   ORDER BY x.pri, x.made DESC NULLS LAST, x.id
   LIMIT 1;

  IF v_chat IS NOT NULL THEN
    INSERT INTO public.counsellor_repings AS r (conversation_id, last_message_at, pinged_at)
    VALUES (p_conversation_id, v_msg_at, now())
    ON CONFLICT (conversation_id) DO UPDATE SET last_message_at = EXCLUDED.last_message_at, pinged_at = EXCLUDED.pinged_at
      WHERE r.last_message_at < EXCLUDED.last_message_at AND r.pinged_at < now() - interval '10 minutes';
    IF NOT FOUND THEN   -- lost: the menu still goes out, nobody is pinged again
      RETURN QUERY SELECT v_vertical, NULL::text, NULL::bigint, NULL::text, NULL::text, NULL::text, v_source;
      RETURN;
    END IF;
  ELSE
    v_name := NULL;
  END IF;

  RETURN QUERY
  SELECT v_vertical, v_name, v_chat, ct.name, ct.phone, ad.name, v_source
    FROM public.conversations cv
    LEFT JOIN public.contacts ct ON ct.id = cv.contact_id
    LEFT JOIN public.ad_catalog ad ON ad.ad_id = cv.ad_source_id AND ad.account_id = cv.account_id
   WHERE cv.id = p_conversation_id;
END $function$;

CREATE TABLE IF NOT EXISTS public.form_menu_sends (
  lead_row_id     uuid PRIMARY KEY REFERENCES public.meta_form_leads(id) ON DELETE CASCADE,
  conversation_id uuid NOT NULL REFERENCES public.conversations(id) ON DELETE CASCADE,
  claimed_at      timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.form_menu_sends ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.form_menu_sends FROM PUBLIC, anon, authenticated, service_role;

-- Forms that arrived in the last 30 minutes, whose lead has written since filling it in and is still waiting for the DBA
-- menu. 45 seconds, by Meta's clock and by ours (webhook_inbox): the bot's own answer has gone out by then.
-- counsellor_chat: Telegram of the chat's owner, else of the counsellor who got the form; told when WhatsApp refuses the menu.
CREATE OR REPLACE FUNCTION public.claim_form_menus(p_phone_number_id text, p_now timestamptz DEFAULT now())
 RETURNS TABLE(conversation_id uuid, phone text, lead_name text, counsellor_chat bigint)
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
  WITH due AS (
    SELECT DISTINCT ON (cv.id) f.id AS lead, cv.id AS conv, ct.phone, ct.name,
           (SELECT co.telegram_chat_id FROM public.counsellors co
             WHERE (co.profile_id = cv.assigned_agent_id OR co.id = f.counsellor_id) AND co.account_id = cv.account_id AND co.active
               AND co.telegram_chat_id IS NOT NULL
             ORDER BY (co.profile_id = cv.assigned_agent_id) IS TRUE DESC, co.created_at, co.id LIMIT 1) AS tg
      FROM public.meta_form_leads f
      JOIN public.conversations cv ON cv.contact_id = f.contact_id AND cv.account_id = f.account_id
      JOIN public.contacts ct ON ct.id = cv.contact_id
      CROSS JOIN LATERAL (SELECT m.created_at FROM public.messages m
                           WHERE m.conversation_id = cv.id AND m.sender_type = 'customer'
                           ORDER BY m.created_at DESC, m.id DESC LIMIT 1) l
     WHERE f.created_at > p_now - interval '30 minutes'
       AND cv.phone_number_id = p_phone_number_id
       AND cv.bot_active IS DISTINCT FROM false
       AND l.created_at >= f.lead_created_at - interval '1 minute'
       AND l.created_at < p_now - interval '45 seconds'
       AND NOT EXISTS (SELECT 1 FROM public.webhook_inbox w WHERE w.received_at > p_now - interval '45 seconds'
                          AND strpos(w.body::text, ct.phone_normalized) > 0)
       AND NOT EXISTS (SELECT 1 FROM public.form_menu_sends x WHERE x.lead_row_id = f.id)
       AND public.form_menu_due(cv.id)
     ORDER BY cv.id, f.lead_created_at DESC
     LIMIT 10
  ), claimed AS (
    INSERT INTO public.form_menu_sends AS t (lead_row_id, conversation_id) SELECT lead, conv FROM due
    ON CONFLICT (lead_row_id) DO NOTHING
    RETURNING t.lead_row_id
  )
  SELECT d.conv, d.phone, d.name, d.tg FROM due d JOIN claimed c ON c.lead_row_id = d.lead;
$function$;
REVOKE ALL ON FUNCTION public.claim_form_menus(text, timestamptz) FROM PUBLIC, anon, authenticated, service_role;
