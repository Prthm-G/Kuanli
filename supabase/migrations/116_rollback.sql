-- 116_rollback.sql (KB-KEEP-CHATS-116): undo 116. Run in one transaction (psql -1).
-- The private-chat-media bucket and its files stay: they may be the only copy left. An older app ignores them.
CREATE OR REPLACE FUNCTION public.guard_counsellor_chat_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF current_setting('role', true) = 'authenticated'
     AND coalesce(OLD.phone_number_id = ANY (counsellor_phone_number_ids()), false)
     AND NOT can_see_counsellor_chats(OLD.account_id) THEN
    RAISE EXCEPTION 'This contact has chats on a counsellor''s own number. Only an admin or the owner can delete it.'
      USING ERRCODE = 'P0094';
  END IF;
  RETURN OLD;
END $function$;

GRANT DELETE, UPDATE ON public.messages TO authenticated;

-- Skipped in the schema-only test copies (sql-tests/copy-before.sh), which have no storage schema.
DO $do$
BEGIN
  IF to_regprocedure('storage.foldername(text)') IS NULL THEN RETURN; END IF;
  EXECUTE $sql$
DROP POLICY IF EXISTS "Members can delete chat media" ON storage.objects;
CREATE POLICY "Members can delete chat media" ON storage.objects FOR DELETE TO public USING (((bucket_id = 'chat-media'::text) AND (EXISTS ( SELECT 1
   FROM public.profiles p
  WHERE ((p.user_id = auth.uid()) AND (('account-'::text || (p.account_id)::text) = (storage.foldername(objects.name))[1]))))));
DROP POLICY IF EXISTS "Members can update chat media" ON storage.objects;
CREATE POLICY "Members can update chat media" ON storage.objects FOR UPDATE TO public USING (((bucket_id = 'chat-media'::text) AND (EXISTS ( SELECT 1
   FROM public.profiles p
  WHERE ((p.user_id = auth.uid()) AND (('account-'::text || (p.account_id)::text) = (storage.foldername(objects.name))[1]))))));
  $sql$;
END $do$;
