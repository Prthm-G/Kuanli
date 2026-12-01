-- 109_rollback.sql  (KB-SKGREET-109)
-- Undo 109. Roll the bot back first (apply-sk-greeting.mjs --rollback does both, in that order): until then
-- "Load Chat Brand" fails quietly and the bot answers as before 109. The "SK Institute" tag and the contacts it is on
-- stay (ordinary tags now). Run with psql -1.

SET LOCAL lock_timeout = '5s';

DROP FUNCTION IF EXISTS public.chat_brand_mark(uuid, uuid, text);
DROP FUNCTION IF EXISTS public.sk_chat_intro_release(uuid);
DROP FUNCTION IF EXISTS public.sk_institute_tag(uuid);
DROP TABLE IF EXISTS public.sk_chat_intros;
