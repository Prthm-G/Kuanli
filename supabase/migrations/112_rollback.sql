-- 112_rollback.sql (KB-CALLLIST-112): undo 112. Run in one transaction (psql -1).
-- Refuses while calling_lists or calling_list_leads hold rows (dropping them loses the call results and notes kept
-- on them), unless the session first runs: SET k112.drop_values = 'yes';
-- lead_hold_on_message goes back to 111's body, byte for byte (pg_get_functiondef text). It is restored first, so the
-- trigger stops reading the tables before they go. Its grants and owner are not touched.
-- Lock both tables first so the count below cannot miss a row inserted while this runs (skipped when a table is gone).
SET LOCAL lock_timeout = '2s';
DO $lock$
BEGIN
  IF to_regclass('public.calling_lists') IS NOT NULL THEN LOCK TABLE public.calling_lists IN SHARE MODE; END IF;
  IF to_regclass('public.calling_list_leads') IS NOT NULL THEN LOCK TABLE public.calling_list_leads IN SHARE MODE; END IF;
END $lock$;
DO $$
DECLARE v_lists bigint := 0; v_rows bigint := 0;
BEGIN
  IF to_regclass('public.calling_lists') IS NOT NULL THEN
    EXECUTE 'SELECT count(*) FROM public.calling_lists' INTO v_lists;
  END IF;
  IF to_regclass('public.calling_list_leads') IS NOT NULL THEN
    EXECUTE 'SELECT count(*) FROM public.calling_list_leads' INTO v_rows;
  END IF;
  IF v_lists + v_rows > 0 AND coalesce(current_setting('k112.drop_values', true), '') <> 'yes' THEN
    RAISE EXCEPTION '112 rollback: % list(s) with % row(s) exist; remove or back them up, then SET k112.drop_values = ''yes''', v_lists, v_rows;
  END IF;
END $$;
CREATE OR REPLACE FUNCTION public.lead_hold_on_message()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
 SET lock_timeout TO '1s'
AS $function$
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
END $function$
;
DROP FUNCTION IF EXISTS public.calling_list_mark(uuid, int, text, text);
DROP FUNCTION IF EXISTS public.calling_list_mark(uuid, uuid, text, text);   -- an earlier draft's signature
DROP FUNCTION IF EXISTS public.calling_list_rows(uuid);
DROP FUNCTION IF EXISTS public.my_calling_lists();
DROP FUNCTION IF EXISTS public.calling_list_allowed(uuid);
DROP TABLE IF EXISTS public.calling_list_leads;
DROP TABLE IF EXISTS public.calling_lists;
