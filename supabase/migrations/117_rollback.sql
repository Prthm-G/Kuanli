-- 117_rollback.sql  (KB-DBA-FORM-117)
-- chat_vertical_signal and owned_chat_partner_signal as 107 left them. Take the bot changes out first: they call
-- form_menu_due and claim_form_menus (devtools/apply-dba-form.mjs --rollback does it in that order).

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
                                       ELSE s.signal_at >= m.created_at AND s.signal_at <= m.created_at + interval '60 seconds' END))
     AND coalesce(m.interactive_reply_id, '') !~ ':counsellor$';
  IF v_vertical IS NULL THEN
    RETURN QUERY SELECT NULL::text, NULL::text, NULL::bigint, NULL::text, NULL::text, NULL::text, NULL::text;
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
  )
  SELECT x.vertical, x.source, x.signal_at
    FROM (SELECT s.vertical, s.source, s.signal_at, s.pri FROM s
          UNION ALL SELECT 'LPU', 'default', NULL::timestamptz, 9) x
   ORDER BY x.signal_at DESC NULLS LAST, x.pri
   LIMIT 1;
$function$;

DROP FUNCTION IF EXISTS public.claim_form_menus(text, timestamptz);
DROP FUNCTION IF EXISTS public.form_menu_due(uuid);
DROP TABLE IF EXISTS public.form_menu_sends;
