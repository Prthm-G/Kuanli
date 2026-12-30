-- 118_rollback.sql (KB-ACTIVITY-118): undo 118. Run in one transaction (psql -1).
-- Take the older app live first: 118's app writes messages.sent_via. The two records and the new messages columns stay: they are the evidence.
DROP TRIGGER IF EXISTS zz_log_chat_delete ON public.conversations;
DROP TRIGGER IF EXISTS zz_log_chat_delete ON public.contacts;
DROP TRIGGER IF EXISTS stamp_message_sender ON public.messages;
DROP FUNCTION IF EXISTS public.claim_owner_signin_pings();
DROP FUNCTION IF EXISTS public.mark_owner_signin_pinged(bigint);
DROP FUNCTION IF EXISTS public.record_owner_signins();
DROP FUNCTION IF EXISTS public.watched_owner_logins();
DROP FUNCTION IF EXISTS public.log_chat_delete();
DROP FUNCTION IF EXISTS public.is_app_address(inet);
DROP FUNCTION IF EXISTS public.stamp_message_sender();
GRANT INSERT ON public.profiles TO authenticated;
