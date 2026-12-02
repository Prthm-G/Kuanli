-- 112 (KB-CALLLIST-112): calling lists.
-- Work lists of contacts in a set call order, each row carrying a call result and a note. A list is visible to the
-- list's caller and to an owner of the list's account, through the functions below only.
--   calling_lists, calling_list_leads   no table privilege for signed-in users; RLS on with no policy as a second
--                                       lock; service_role has ALL (server-side tooling).
--   calling_list_allowed                the access rule (internal).
--   my_calling_lists, calling_list_rows, calling_list_mark   the API for signed-in users (SECURITY DEFINER).
--   lead_hold_on_message                111's body plus one step: messages by a list's caller to a contact on that
--                                       list are excluded from first-contact tracking.
-- Rollback: 112_rollback.sql.
-- The foreign keys take a short SHARE ROW EXCLUSIVE lock on accounts, profiles and contacts. lock_timeout: if a long
-- transaction holds one of them, the apply fails fast instead of queueing writes behind it.
-- Owners: nothing here changes an owner. The tables, the four functions and lead_hold_on_message all belong to the
-- role that applies migrations (as 111's objects do), and RLS is not forced. That is what lets the definer functions
-- and the trigger read tables that have no policy: a table's owner is not subject to its RLS.
SET LOCAL lock_timeout = '2s';

CREATE TABLE IF NOT EXISTS public.calling_lists (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id        uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  name              text NOT NULL CHECK (length(name) BETWEEN 1 AND 60),
  -- CASCADE, not RESTRICT: RESTRICT would raise an error naming this table to whoever removes the member.
  caller_profile_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  created_at        timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS calling_lists_caller ON public.calling_lists (caller_profile_id);

CREATE TABLE IF NOT EXISTS public.calling_list_leads (
  list_id         uuid NOT NULL REFERENCES public.calling_lists(id) ON DELETE CASCADE,
  contact_id      uuid NOT NULL REFERENCES public.contacts(id) ON DELETE CASCADE,
  "position"      int NOT NULL CHECK ("position" >= 1),   -- 1 = call first
  lead_created_at timestamptz NOT NULL,
  interest        text NOT NULL DEFAULT '' CHECK (length(interest) <= 80),
  summary         text NOT NULL DEFAULT '' CHECK (length(summary) <= 200),
  result          text CHECK (result IN ('no_answer', 'called', 'interested', 'not_interested', 'callback')),
  note            text NOT NULL DEFAULT '' CHECK (length(note) <= 500),
  result_at       timestamptz,
  result_by       uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  PRIMARY KEY (list_id, contact_id),
  UNIQUE (list_id, "position")
);
CREATE INDEX IF NOT EXISTS calling_list_leads_contact ON public.calling_list_leads (contact_id);

ALTER TABLE public.calling_lists ENABLE ROW LEVEL SECURITY;        -- no policy: the tables are not read directly
ALTER TABLE public.calling_list_leads ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.calling_lists, public.calling_list_leads FROM PUBLIC, anon, authenticated;
GRANT ALL ON public.calling_lists, public.calling_list_leads TO service_role;

-- The one access rule: the caller named on the list, or an owner of the list's account. Internal: no EXECUTE for
-- signed-in users, the three functions below call it as their owner.
CREATE OR REPLACE FUNCTION public.calling_list_allowed(p_list uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT EXISTS (SELECT 1 FROM public.calling_lists l
                  WHERE l.id = p_list
                    AND (l.caller_profile_id = public.my_profile_id()
                         OR l.account_id = ANY (public.my_account_ids('owner'::public.account_role_enum))))
$$;
REVOKE ALL ON FUNCTION public.calling_list_allowed(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.calling_list_allowed(uuid) TO service_role;

-- The lists the signed-in user may use, oldest first. Empty when there is none.
CREATE OR REPLACE FUNCTION public.my_calling_lists()
RETURNS TABLE (id uuid, name text, total int, marked int, is_caller boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT l.id, l.name,
         (SELECT count(*)::int FROM public.calling_list_leads x WHERE x.list_id = l.id),
         (SELECT count(*)::int FROM public.calling_list_leads x WHERE x.list_id = l.id AND x.result IS NOT NULL),
         l.caller_profile_id IS NOT DISTINCT FROM public.my_profile_id()
    FROM public.calling_lists l
   WHERE public.calling_list_allowed(l.id)
   ORDER BY l.created_at, l.id
$$;

-- An earlier draft of this migration returned contact ids from the next two functions and marked by contact id. A
-- return type cannot be changed by CREATE OR REPLACE, so the old shapes are dropped first (no-ops on a clean database).
DROP FUNCTION IF EXISTS public.calling_list_mark(uuid, uuid, text, text);
DROP FUNCTION IF EXISTS public.calling_list_rows(uuid);

-- The rows of one list in calling order, identified by position: internal contact ids are not returned. Name and
-- phone are read live from contacts. Returns no row (and raises nothing) when the signed-in user may not use the list.
CREATE FUNCTION public.calling_list_rows(p_list uuid)
RETURNS TABLE ("position" int, name text, phone text, lead_created_at timestamptz,
               interest text, summary text, result text, note text, result_at timestamptz)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public, pg_temp AS $$
  SELECT x."position", ct.name, ct.phone, x.lead_created_at, x.interest, x.summary, x.result, x.note, x.result_at
    FROM public.calling_list_leads x JOIN public.contacts ct ON ct.id = x.contact_id
   WHERE x.list_id = p_list AND (SELECT public.calling_list_allowed(p_list))   -- sub-select: the gate runs once, not per row
   ORDER BY x."position"
$$;

-- Mark the row at one position: result (NULL clears it), note (trimmed, cut to 500), when and who. Returns the updated
-- row, or no row when the signed-in user may not use the list or the list has no such position.
-- Every column below is written with its table alias: the OUT columns (result, note, ...) are plpgsql variables of
-- the same names inside this function.
CREATE OR REPLACE FUNCTION public.calling_list_mark(p_list uuid, p_position int, p_result text, p_note text)
RETURNS TABLE ("position" int, name text, phone text, lead_created_at timestamptz,
               interest text, summary text, result text, note text, result_at timestamptz)
LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public, pg_temp AS $$
BEGIN
  IF NOT public.calling_list_allowed(p_list) THEN RETURN; END IF;
  UPDATE public.calling_list_leads x
     SET result = p_result, note = left(btrim(coalesce(p_note, '')), 500), result_at = now(), result_by = public.my_profile_id()
   WHERE x.list_id = p_list AND x."position" = p_position;
  RETURN QUERY SELECT r.* FROM public.calling_list_rows(p_list) r WHERE r."position" = p_position;
END $$;
REVOKE ALL ON FUNCTION public.my_calling_lists(), public.calling_list_rows(uuid), public.calling_list_mark(uuid, int, text, text)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_calling_lists(), public.calling_list_rows(uuid), public.calling_list_mark(uuid, int, text, text)
  TO authenticated, service_role;

-- lead_hold_on_message: 111's body, plus the one step marked KB-CALLLIST-112 in front of lead_hold_note. Everything
-- else about holds and clashes is as in 111.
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
    -- KB-CALLLIST-112: a message by a list's caller to a contact on that list is excluded from first-contact tracking
    IF EXISTS (SELECT 1 FROM public.calling_list_leads x
                 JOIN public.calling_lists l ON l.id = x.list_id
                 JOIN public.counsellors c ON c.profile_id = l.caller_profile_id
                WHERE x.contact_id = v_contact AND c.id = v_c) THEN
      RETURN NULL;
    END IF;
    PERFORM public.lead_hold_note(v_acc, v_contact, v_c, NEW.created_at, NEW.sender_type, NEW.conversation_id,
                                  NEW.created_at > now() - interval '60 minutes');
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'lead_hold_on_message: message % not counted (%: %)', NEW.id, SQLSTATE, SQLERRM;
  END;
  RETURN NULL;
END $$;
REVOKE ALL ON FUNCTION public.lead_hold_on_message() FROM PUBLIC, anon, authenticated;
