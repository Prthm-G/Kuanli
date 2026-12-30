-- 118_activity_log.sql  (KB-ACTIVITY-118)
-- Which login sent each message, which login deleted each chat, and every sign-in of the owner's login.
--  1. The database stamps anything a logged-in member stores in messages: sender_id (unused until now), and the name and
--     username of that login at that moment, always as an outgoing message sent now. Members can change their own display
--     name, never their username, so the username is what cannot be faked. The copy outlives a rename or a removed member.
--     messages.sent_via: 'kuanli' (sent in Kuanli) or 'phone' (typed on a counsellor's own phone).
--  2. chat_delete_log: one row per deleted chat. A contact delete cascades to its chats after the contact is gone, so those
--     are recorded from the contact.
--  3. owner_signin_log + claim_owner_signin_pings(): polled by the n8n workflow "Kuanli Owner Sign-in Alert". It reads
--     GoTrue's own tables instead of adding a trigger there: a fault here can never stop a login.
--  4. Members lose INSERT on profiles. The role guard covers only updates, so a removed member whose token still worked
--     could add themselves back as owner. The app creates members with the service role only.
-- Both records: the owner reads, nobody writes through the API. Idempotent. Rollback: 118_rollback.sql.
SET LOCAL lock_timeout = '10s';

ALTER TABLE public.messages ADD COLUMN IF NOT EXISTS sent_via text
  CONSTRAINT messages_sent_via_check CHECK (sent_via IN ('kuanli', 'phone'));
ALTER TABLE public.messages ADD COLUMN IF NOT EXISTS sender_name text, ADD COLUMN IF NOT EXISTS sender_login text;

CREATE OR REPLACE FUNCTION public.stamp_message_sender() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp' AS $function$
BEGIN
  IF current_setting('role', true) = 'authenticated' THEN
    NEW.sender_type := 'agent';
    NEW.created_at := now();
    NEW.sent_via := 'kuanli';
    NEW.sender_id := auth.uid();
    NEW.sender_name := (SELECT left(p.full_name, 80) FROM profiles p WHERE p.user_id = NEW.sender_id LIMIT 1);
    NEW.sender_login := (SELECT split_part(u.email, '@', 1) FROM auth.users u WHERE u.id = NEW.sender_id);
  END IF;
  RETURN NEW;
END $function$;
DROP TRIGGER IF EXISTS stamp_message_sender ON public.messages;
CREATE TRIGGER stamp_message_sender BEFORE INSERT ON public.messages
  FOR EACH ROW EXECUTE FUNCTION public.stamp_message_sender();

REVOKE INSERT ON public.profiles FROM authenticated, anon;

-- No foreign keys: a record outlives the chat, the contact and the login.
CREATE TABLE IF NOT EXISTS public.chat_delete_log (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  account_id uuid NOT NULL,
  deleted_at timestamptz NOT NULL DEFAULT now(),
  via text NOT NULL,                 -- 'chat', 'contact' (its contact was deleted) or 'server' (no login)
  deleted_by uuid,
  deleted_by_name text,
  deleted_by_login text,             -- the username: unlike the name, a member cannot change it
  session_id uuid,
  signed_in_at timestamptz,
  signed_in_ip inet,
  signed_in_browser text,
  conversation_id uuid NOT NULL,
  contact_id uuid,
  contact_name text,
  phone text,
  phone_number_id text,
  message_count integer NOT NULL,
  last_message_at timestamptz
);
CREATE INDEX IF NOT EXISTS chat_delete_log_account ON public.chat_delete_log (account_id, deleted_at DESC);

CREATE TABLE IF NOT EXISTS public.owner_signin_log (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  account_id uuid NOT NULL,
  user_id uuid NOT NULL,
  session_id uuid UNIQUE,
  signed_in_at timestamptz NOT NULL,
  ip inet,
  browser text,
  claimed_at timestamptz,
  pinged_at timestamptz
);
CREATE INDEX IF NOT EXISTS owner_signin_log_user ON public.owner_signin_log (user_id, signed_in_at DESC);

ALTER TABLE public.chat_delete_log ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.owner_signin_log ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.chat_delete_log, public.owner_signin_log FROM PUBLIC, anon, authenticated, service_role;
GRANT SELECT ON public.chat_delete_log, public.owner_signin_log TO authenticated;
DROP POLICY IF EXISTS chat_delete_log_owner_read ON public.chat_delete_log;
CREATE POLICY chat_delete_log_owner_read ON public.chat_delete_log FOR SELECT TO authenticated
  USING (public.is_account_member(account_id, 'owner'::public.account_role_enum));
DROP POLICY IF EXISTS owner_signin_log_owner_read ON public.owner_signin_log;
CREATE POLICY owner_signin_log_owner_read ON public.owner_signin_log FOR SELECT TO authenticated
  USING (public.is_account_member(account_id, 'owner'::public.account_role_enum));

-- Kuanli's own server refreshes a login from inside docker and overwrites its address and browser: never a person's address.
CREATE OR REPLACE FUNCTION public.is_app_address(p_ip inet) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path TO 'public', 'pg_temp' AS $function$
  SELECT coalesce(p_ip <<= '172.16.0.0/12'::inet OR p_ip <<= '127.0.0.0/8'::inet OR p_ip = '::1'::inet, true)
$function$;

CREATE OR REPLACE FUNCTION public.log_chat_delete() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp' AS $function$
DECLARE
  v_contact public.contacts%ROWTYPE;
  v_user uuid;
  v_session uuid;
  v_at timestamptz; v_ip inet; v_browser text;
BEGIN
  IF TG_TABLE_NAME = 'contacts' THEN
    v_contact := OLD;
  ELSE
    SELECT * INTO v_contact FROM contacts WHERE id = OLD.contact_id;
    IF NOT FOUND THEN RETURN OLD; END IF;   -- its contact is being deleted: recorded there
  END IF;
  IF current_setting('role', true) = 'authenticated' THEN
    v_user := auth.uid();
    v_session := nullif(auth.jwt() ->> 'session_id', '')::uuid;
    SELECT s.signed_in_at, s.ip, s.browser INTO v_at, v_ip, v_browser FROM owner_signin_log s WHERE s.session_id = v_session;
    IF NOT FOUND THEN
      SELECT s.created_at, CASE WHEN NOT is_app_address(s.ip) THEN s.ip END, CASE WHEN NOT is_app_address(s.ip) THEN s.user_agent END
        INTO v_at, v_ip, v_browser FROM auth.sessions s WHERE s.id = v_session;
    END IF;
  END IF;
  INSERT INTO chat_delete_log (account_id, via, deleted_by, deleted_by_name, deleted_by_login, session_id, signed_in_at, signed_in_ip, signed_in_browser,
                               conversation_id, contact_id, contact_name, phone, phone_number_id, message_count, last_message_at)
  SELECT v.account_id, CASE WHEN v_user IS NULL THEN 'server' WHEN TG_TABLE_NAME = 'contacts' THEN 'contact' ELSE 'chat' END,
         v_user, (SELECT p.full_name FROM profiles p WHERE p.user_id = v_user LIMIT 1),
         (SELECT split_part(u.email, '@', 1) FROM auth.users u WHERE u.id = v_user), v_session, v_at, v_ip, v_browser,
         v.id, v_contact.id, v_contact.name, v_contact.phone, v.phone_number_id,
         (SELECT count(*) FROM messages m WHERE m.conversation_id = v.id), v.last_message_at
    FROM conversations v
   WHERE CASE WHEN TG_TABLE_NAME = 'contacts' THEN v.contact_id = OLD.id ELSE v.id = OLD.id END;
  RETURN OLD;
END $function$;
-- "zz": after the guards, which refuse with an error or skip the row.
DROP TRIGGER IF EXISTS zz_log_chat_delete ON public.conversations;
CREATE TRIGGER zz_log_chat_delete BEFORE DELETE ON public.conversations FOR EACH ROW EXECUTE FUNCTION public.log_chat_delete();
DROP TRIGGER IF EXISTS zz_log_chat_delete ON public.contacts;
CREATE TRIGGER zz_log_chat_delete BEFORE DELETE ON public.contacts FOR EACH ROW EXECUTE FUNCTION public.log_chat_delete();

-- The logins to watch: today's owner, and any login recorded as owner before (handing ownership over must not hide a sign-in).
CREATE OR REPLACE FUNCTION public.watched_owner_logins() RETURNS TABLE(account_id uuid, user_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public', 'pg_temp' AS $function$
  SELECT p.account_id, p.user_id FROM profiles p WHERE p.account_role = 'owner'
  UNION ALL
  (SELECT DISTINCT ON (l.user_id) l.account_id, l.user_id FROM owner_signin_log l
    WHERE NOT EXISTS (SELECT 1 FROM profiles p WHERE p.user_id = l.user_id AND p.account_role = 'owner')
    ORDER BY l.user_id, EXISTS (SELECT 1 FROM ops_bot_owner o WHERE o.account_id = l.account_id AND o.chat_id IS NOT NULL) DESC, l.id)
$function$;

-- Records new owner sign-ins. From the live logins, plus GoTrue's audit entries for one that signed out before we looked.
CREATE OR REPLACE FUNCTION public.record_owner_signins() RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path TO 'public', 'pg_temp' AS $function$
  INSERT INTO owner_signin_log (account_id, user_id, session_id, signed_in_at, ip, browser)
  SELECT p.account_id, s.user_id, s.id, s.created_at,
         CASE WHEN NOT is_app_address(s.ip) THEN s.ip END, CASE WHEN NOT is_app_address(s.ip) THEN s.user_agent END
    FROM auth.sessions s JOIN watched_owner_logins() p ON p.user_id = s.user_id
   WHERE NOT EXISTS (SELECT 1 FROM owner_signin_log l WHERE l.session_id = s.id)
  ON CONFLICT (session_id) DO NOTHING;
  INSERT INTO owner_signin_log (account_id, user_id, signed_in_at)
  SELECT p.account_id, p.user_id, a.created_at
    FROM auth.audit_log_entries a JOIN watched_owner_logins() p ON p.user_id::text = a.payload ->> 'actor_id'
   WHERE a.payload ->> 'action' = 'login' AND a.created_at BETWEEN now() - interval '7 days' AND now() - interval '10 seconds'
     AND NOT EXISTS (SELECT 1 FROM owner_signin_log l WHERE l.user_id = p.user_id
                      AND l.signed_in_at BETWEEN a.created_at - interval '2 seconds' AND a.created_at + interval '2 seconds');
$function$;

-- A claim lasts 2 minutes: an alert Telegram did not take is given out again until mark_owner_signin_pinged, for a week.
CREATE OR REPLACE FUNCTION public.claim_owner_signin_pings()
RETURNS TABLE(id bigint, signed_in_at timestamptz, ip text, browser text, left_at_once boolean, owner_chat_id bigint)
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public', 'pg_temp' AS $function$
#variable_conflict use_column
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('owner_signin_log'));
  PERFORM record_owner_signins();
  RETURN QUERY
  WITH claimed AS (
    UPDATE owner_signin_log l SET claimed_at = now()
     WHERE l.pinged_at IS NULL AND l.signed_in_at > now() - interval '7 days'
       AND (l.claimed_at IS NULL OR l.claimed_at < now() - interval '2 minutes')
    RETURNING l.*
  )
  SELECT c.id, c.signed_in_at, host(c.ip), c.browser, c.session_id IS NULL, o.chat_id
    FROM claimed c JOIN ops_bot_owner o ON o.account_id = c.account_id AND o.chat_id IS NOT NULL
   ORDER BY c.signed_in_at, c.id;
END $function$;

CREATE OR REPLACE FUNCTION public.mark_owner_signin_pinged(p_id bigint) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path TO 'public', 'pg_temp' AS $function$
  UPDATE owner_signin_log SET pinged_at = now() WHERE id = p_id AND pinged_at IS NULL
$function$;

REVOKE ALL ON FUNCTION public.stamp_message_sender(), public.log_chat_delete(), public.is_app_address(inet), public.watched_owner_logins(), public.record_owner_signins(),
  public.claim_owner_signin_pings(), public.mark_owner_signin_pinged(bigint) FROM PUBLIC, anon, authenticated;

-- Sign-ins from before the first run are listed but not alerted.
DO $do$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.owner_signin_log) THEN
    PERFORM public.record_owner_signins();
    UPDATE public.owner_signin_log SET pinged_at = now();
  END IF;
END $do$;
