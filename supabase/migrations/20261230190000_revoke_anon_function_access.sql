-- =====================================================================
-- Security: signed-out callers can no longer run database functions (30 Dec 2026).
-- The public app key could call 455 functions in public, about 50 of which
-- write data without checking the caller (e.g. ledger posting, FX revaluation).
--
-- Keeps signed-out access only for:
--  * the three pre-login calls: get_invitation_preview, confirm_email_verification,
--    request_signup_resend
--  * any function used inside an access rule (RLS / storage policy), e.g.
--    is_platform_admin, current_org_id, has_role. Signed-out reads of public
--    tables (module catalogue, published products) evaluate those rules.
-- Signed-in users and the service role keep every grant they had.
-- Trigger functions and extension functions are untouched.
-- Future functions in public are no longer callable signed-out by default:
-- grant anon explicitly when a new pre-login function is added.
-- Every revoked signature is logged in security_anon_revocations, so a
-- function can be restored with: GRANT EXECUTE ON FUNCTION <signature> TO anon;
-- Idempotent.
-- =====================================================================
CREATE TABLE IF NOT EXISTS public.security_anon_revocations (
  signature text PRIMARY KEY,
  revoked_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.security_anon_revocations ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.security_anon_revocations FROM anon, authenticated;

DO $$
DECLARE _pol text; r record; _n int := 0;
BEGIN
  SELECT string_agg(coalesce(qual, '') || ' ' || coalesce(with_check, ''), ' ') INTO _pol FROM pg_policies;
  FOR r IN
    SELECT p.oid, p.proname, p.oid::regprocedure::text AS sig
      FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.prokind = 'f'
       AND p.prorettype <> 'trigger'::regtype
       AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
       AND has_function_privilege('anon', p.oid, 'EXECUTE')
       AND p.proname NOT IN ('get_invitation_preview', 'confirm_email_verification', 'request_signup_resend')
       AND _pol !~ ('\m' || p.proname || '\(')
  LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', r.sig);
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', r.sig);
    INSERT INTO public.security_anon_revocations (signature) VALUES (r.sig) ON CONFLICT DO NOTHING;
    _n := _n + 1;
  END LOOP;
  RAISE NOTICE 'revoked signed-out access from % functions', _n;
END $$;

-- new functions: not callable signed-out unless granted
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE EXECUTE ON FUNCTIONS FROM PUBLIC, anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT EXECUTE ON FUNCTIONS TO authenticated, service_role;

-- the finance data-health view now runs with the caller's rights, not the owner's
ALTER VIEW public.v_finance_data_health SET (security_invoker = on);

-- trigger functions too: triggers do not check the caller's EXECUTE right when they fire
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT p.oid::regprocedure::text AS sig FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace AND p.prorettype = 'trigger'::regtype
       AND NOT EXISTS (SELECT 1 FROM pg_depend d WHERE d.objid = p.oid AND d.deptype = 'e')
       AND has_function_privilege('anon', p.oid, 'EXECUTE')
  LOOP
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated, service_role', r.sig);
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM PUBLIC, anon', r.sig);
    INSERT INTO public.security_anon_revocations (signature) VALUES (r.sig) ON CONFLICT DO NOTHING;
  END LOOP;
END $$;
