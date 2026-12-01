-- 111_rollback.sql (KB-FIRSTCONTACT): undo 111. Run in one transaction (psql -1).
-- lead_holds and lead_clashes hold only derived data (rebuilt from messages by re-applying 111), so no guard.
-- pick_counsellor goes back to the live body before 111 (pg_get_functiondef of prod on 1 Dec 2026, byte for byte).
DROP TRIGGER IF EXISTS lead_hold_on_message ON public.messages;
CREATE OR REPLACE FUNCTION public.pick_counsellor(p_account uuid, p_contact uuid, p_branch uuid)
 RETURNS TABLE(counsellor_id uuid, is_new boolean, pool_branch_id uuid)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'pg_temp'
AS $function$
#variable_conflict use_column
DECLARE
  v_id     uuid;
  v_active boolean;
BEGIN
  SELECT x.id, x.active INTO v_id, v_active
    FROM (SELECT c.id, c.active, a.assigned_at AS at
            FROM public.counsellor_assignments a JOIN public.counsellors c ON c.id = a.counsellor_id
           WHERE a.contact_id = p_contact AND c.account_id = p_account
          UNION ALL
          SELECT c.id, c.active, f.assigned_at
            FROM public.meta_form_leads f JOIN public.counsellors c ON c.id = f.counsellor_id
           WHERE f.contact_id = p_contact AND c.account_id = p_account) x
   ORDER BY x.at DESC LIMIT 1;
  IF v_id IS NOT NULL AND v_active THEN
    RETURN QUERY SELECT v_id, false, p_branch;
    RETURN;
  END IF;

  IF p_branch IS NOT NULL THEN
    SELECT c.id INTO v_id
      FROM public.counsellors c
      LEFT JOIN LATERAL (SELECT max(a.assigned_at) AS last FROM public.counsellor_assignments a
                          WHERE a.counsellor_id = c.id AND a.pool_branch_id = p_branch) l ON true
     WHERE c.account_id = p_account AND c.active AND c.branch_id = p_branch
     ORDER BY l.last NULLS FIRST, c.created_at, c.id
     LIMIT 1;
    IF FOUND THEN
      RETURN QUERY SELECT v_id, true, p_branch;
      RETURN;
    END IF;
  END IF;

  SELECT c.id INTO v_id
    FROM public.counsellors c
    LEFT JOIN LATERAL (SELECT max(a.assigned_at) AS last FROM public.counsellor_assignments a
                        WHERE a.counsellor_id = c.id AND a.pool_branch_id IS NULL) l ON true
   WHERE c.account_id = p_account AND c.active
   ORDER BY l.last NULLS FIRST, c.created_at, c.id
   LIMIT 1;
  IF FOUND THEN
    RETURN QUERY SELECT v_id, true, NULL::uuid;
  END IF;
END $function$
;
DROP FUNCTION IF EXISTS public.claim_lead_clash_pings(int);
DROP FUNCTION IF EXISTS public.lead_holds_for(uuid[]);
DROP FUNCTION IF EXISTS public.counsellor_names();
DROP FUNCTION IF EXISTS public.lead_hold_on_message();
DROP FUNCTION IF EXISTS public.lead_hold_note(uuid, uuid, uuid, timestamptz, text, uuid, boolean);
DROP TABLE IF EXISTS public.lead_clashes;
DROP TABLE IF EXISTS public.lead_holds;
DROP FUNCTION IF EXISTS public.lead_hold_window();
