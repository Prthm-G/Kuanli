-- 119_rollback.sql  (KB-FORM-SHARE-119)
-- Shared leads go back to the branch and openness they had before the first share, unless someone gave them a branch
-- since (then only openness is restored), and everything 119 added is dropped. Switch the workflow off first.
DO $$
BEGIN
  IF to_regclass('public.form_lead_shares') IS NULL THEN RETURN; END IF;
  UPDATE public.contacts ct SET branch_id = coalesce(ct.branch_id, f.prev_branch_id), open_to_team = f.prev_open
    FROM (SELECT DISTINCT ON (contact_id) contact_id, prev_branch_id, prev_open FROM public.form_lead_shares
           ORDER BY contact_id, (prev_branch_id IS NULL), created_at) f
   WHERE ct.id = f.contact_id;
END $$;
DROP FUNCTION IF EXISTS public.claim_form_lead_shares();
DROP FUNCTION IF EXISTS public.form_lead_share_sent(uuid, uuid);
DROP TABLE IF EXISTS public.form_lead_shares;
DROP TABLE IF EXISTS public.form_lead_share_targets;
