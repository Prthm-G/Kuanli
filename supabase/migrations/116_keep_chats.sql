-- 116_keep_chats.sql  (KB-KEEP-CHATS-116)
-- Below admin, nobody can delete or alter a stored chat, on any number:
--  1. guard_counsellor_chat_delete (094) now refuses every chat, not only those on a counsellor's own number. Deleting a
--     contact cascades to its chats, so a contact with a chat is refused too. Same SQLSTATE (P0094).
--  2. Logged-in members lose DELETE and UPDATE on messages: the app only reads and inserts them; status updates and the
--     owner's chat delete (a cascade) do not use this grant.
--  3. Files in chat-media: a member can delete or replace only their own upload (a cancelled draft); admins any.
--  4. A private bucket for the media of chats on counsellors' own numbers. No policy: the service role only.
-- Idempotent. Rollback: 116_rollback.sql.

CREATE OR REPLACE FUNCTION public.guard_counsellor_chat_delete()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
BEGIN
  IF current_setting('role', true) = 'authenticated'
     AND NOT is_account_member(OLD.account_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'Only an admin or the owner can delete a chat.' USING ERRCODE = 'P0094';
  END IF;
  RETURN OLD;
END $function$;

REVOKE DELETE, UPDATE ON public.messages FROM authenticated;

DROP POLICY IF EXISTS "Members can delete chat media" ON storage.objects;
CREATE POLICY "Members can delete chat media" ON storage.objects FOR DELETE TO public USING (
  bucket_id = 'chat-media' AND EXISTS (
    SELECT 1 FROM public.profiles p
     WHERE p.user_id = auth.uid() AND ('account-' || p.account_id::text) = split_part(objects.name, '/', 1)
       AND (objects.owner_id = auth.uid()::text OR public.is_account_member(p.account_id, 'admin'::public.account_role_enum))));
DROP POLICY IF EXISTS "Members can update chat media" ON storage.objects;
CREATE POLICY "Members can update chat media" ON storage.objects FOR UPDATE TO public USING (
  bucket_id = 'chat-media' AND EXISTS (
    SELECT 1 FROM public.profiles p
     WHERE p.user_id = auth.uid() AND ('account-' || p.account_id::text) = split_part(objects.name, '/', 1)
       AND (objects.owner_id = auth.uid()::text OR public.is_account_member(p.account_id, 'admin'::public.account_role_enum))));

INSERT INTO storage.buckets (id, name, public) VALUES ('private-chat-media', 'private-chat-media', false)
ON CONFLICT (id) DO UPDATE SET public = false;
