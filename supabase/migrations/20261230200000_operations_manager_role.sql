-- =====================================================================
-- Operations manager role (30 Dec 2026).
-- Runs day-to-day operations: yard, production, procurement, stores, logistics.
--  * module rights: view / create / edit / approve / post / export on the
--    operating modules; view-only on finance (accounting, billing, supplier
--    payments, HR, assets, CRM, leasing); never delete.
--  * approvals: may decide purchase orders, quotes, EIRs and repatriations
--    up to the company's limits (operations_approval_limits; empty limit =
--    no cap). Payments, supplier payments and expenses stay with admin/owner.
--    The self-approval block still applies.
--  * wherever an access rule or function already lets the production
--    manager, supply chain manager or yard operator in, the operations
--    manager is let in too. Billing, invoice and payment functions are left
--    alone, so the role cannot record payments, raise or void invoices.
--  * documents the operations manager raises always go for approval.
-- Requires: ALTER TYPE public.app_role ADD VALUE 'operations_manager' (run first,
-- in its own transaction). Idempotent.
-- =====================================================================

-- 1. approval limits
CREATE TABLE IF NOT EXISTS public.operations_approval_limits (
  organization_id uuid NOT NULL REFERENCES public.organizations(id) ON DELETE CASCADE,
  doc_type text NOT NULL CHECK (doc_type IN ('purchase_order', 'quote', 'eir', 'repatriation')),
  max_amount numeric(14,2),
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (organization_id, doc_type)
);
ALTER TABLE public.operations_approval_limits ENABLE ROW LEVEL SECURITY;
DO $$ BEGIN
  CREATE POLICY ops_limits_read ON public.operations_approval_limits FOR SELECT TO authenticated
    USING (organization_id = public.current_org_id() OR public.is_platform_admin());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY ops_limits_write ON public.operations_approval_limits FOR ALL TO authenticated
    USING (organization_id = public.current_org_id() AND public.is_org_admin())
    WITH CHECK (organization_id = public.current_org_id() AND public.is_org_admin());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.operations_approval_limits TO authenticated;

-- defaults for every company: POs to KES 500k, quotes to KES 1M, EIRs and repatriations uncapped
INSERT INTO public.operations_approval_limits (organization_id, doc_type, max_amount)
SELECT o.id, d.doc_type, d.max_amount
  FROM public.organizations o
 CROSS JOIN (VALUES ('purchase_order', 500000::numeric), ('quote', 1000000::numeric),
                    ('eir', NULL::numeric), ('repatriation', NULL::numeric)) d(doc_type, max_amount)
ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION public.ops_manager_can_approve(_uid uuid, _doc_type text, _amount numeric)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  SELECT public.has_role(_uid, 'operations_manager'::app_role)
     AND EXISTS (SELECT 1 FROM operations_approval_limits l
                  WHERE l.organization_id = public.current_org_id() AND l.doc_type = _doc_type
                    AND (l.max_amount IS NULL OR COALESCE(_amount, 0) <= l.max_amount));
$$;
REVOKE ALL ON FUNCTION public.ops_manager_can_approve(uuid, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ops_manager_can_approve(uuid, text, numeric) TO authenticated, service_role;

-- 2. decide_approval_request: the operations manager may decide within limits
DO $$
DECLARE _def text;
        _old text := 'IF NOT (has_role(uid,''admin''::app_role) OR COALESCE(req.assigned_to = uid, false) OR public.is_platform_admin()) THEN';
        _new text := 'IF NOT (has_role(uid,''admin''::app_role) OR COALESCE(req.assigned_to = uid, false) OR public.is_platform_admin() OR public.ops_manager_can_approve(uid, req.doc_type, req.amount)) THEN';
BEGIN
  SELECT pg_get_functiondef('public.decide_approval_request(uuid, text, text)'::regprocedure) INTO _def;
  IF position('ops_manager_can_approve' IN _def) = 0 THEN
    IF position(_old IN _def) = 0 THEN RAISE EXCEPTION 'decide_approval_request: anchor not found'; END IF;
    EXECUTE replace(_def, _old, _new);
  END IF;
END $$;

-- 3. the approvals queue: the operations manager sees the requests it may decide
DO $$
DECLARE _q text;
BEGIN
  SELECT qual INTO _q FROM pg_policies WHERE schemaname = 'public' AND tablename = 'approval_requests' AND policyname = 'org read ar';
  IF _q IS NOT NULL AND position('operations_manager' IN _q) = 0 THEN
    EXECUTE format('ALTER POLICY "org read ar" ON public.approval_requests USING (%s)',
      '(' || _q || ') OR ((organization_id = current_org_id()) AND has_role(auth.uid(), ''operations_manager''::app_role) AND doc_type IN (''purchase_order'', ''quote'', ''eir'', ''repatriation''))');
  END IF;
END $$;

-- 4. module rights
INSERT INTO public.role_permission_defaults (role, module, action, allowed)
SELECT 'operations_manager'::app_role, m.module, m.action,
       CASE
         WHEN m.action::text = 'delete' THEN false
         WHEN m.module IN ('gate', 'inventory', 'logistics', 'manufacturing', 'mr', 'procurement', 'repatriation', 'release_instructions')
           THEN m.action::text IN ('view', 'create', 'edit', 'approve', 'post', 'export')
         WHEN m.module IN ('accounting', 'billing', 'vendor_payments', 'hrm', 'assets', 'crm', 'leasing', 'sale_automation', 'sync_audit')
           THEN m.action::text IN ('view', 'export')
         ELSE false
       END
  FROM (SELECT DISTINCT module, action FROM public.role_permission_defaults WHERE role = 'admin') m
 WHERE NOT EXISTS (SELECT 1 FROM public.role_permission_defaults d
                    WHERE d.role = 'operations_manager' AND d.module = m.module AND d.action = m.action);

-- 5. documents the operations manager raises always need approval
UPDATE public.approval_policies
   SET limited_roles = array_append(limited_roles, 'operations_manager'), updated_at = now()
 WHERE NOT ('operations_manager' = ANY (COALESCE(limited_roles, '{}')));

-- 6. access rules: wherever production / supply chain / yard roles are let in, so is the operations manager
DO $$
DECLARE p record; _re text := '(public\.)?has_role\(([^,()]+(\(\))?),\s*''(production_manager|supply_chain_manager|yard_operator)''(::(public\.)?app_role)?\)';
        _rep text := '(\1has_role(\2, ''\4''\5) OR \1has_role(\2, ''operations_manager''::app_role))';
        _sql text; _n int := 0;
BEGIN
  FOR p IN
    SELECT tablename, policyname, qual, with_check FROM pg_policies
     WHERE schemaname = 'public'
       AND (coalesce(qual, '') || coalesce(with_check, '')) ~ '''(production_manager|supply_chain_manager|yard_operator)'''
       AND (coalesce(qual, '') || coalesce(with_check, '')) !~ 'operations_manager'
  LOOP
    _sql := format('ALTER POLICY %I ON public.%I', p.policyname, p.tablename);
    IF p.qual IS NOT NULL THEN _sql := _sql || ' USING (' || regexp_replace(p.qual, _re, _rep, 'g') || ')'; END IF;
    IF p.with_check IS NOT NULL THEN _sql := _sql || ' WITH CHECK (' || regexp_replace(p.with_check, _re, _rep, 'g') || ')'; END IF;
    EXECUTE _sql;
    _n := _n + 1;
  END LOOP;
  RAISE NOTICE 'access rules updated: %', _n;
END $$;

-- 7. operational functions (not billing, invoices or payments)
DO $$
DECLARE f record; _def text; _new text; _n int := 0;
        _re text := '(public\.)?has_role\(([^,()]+(\(\))?),\s*''(production_manager|supply_chain_manager|yard_operator)''(::(public\.)?app_role)?\)';
        _rep text := '(\1has_role(\2, ''\4''\5) OR \1has_role(\2, ''operations_manager''::app_role))';
BEGIN
  FOR f IN
    SELECT p.oid FROM pg_proc p
     WHERE p.pronamespace = 'public'::regnamespace
       AND p.proname IN ('adjust_stock', 'allocate_receipt_line_to_conversion', 'apply_repat_rate_card',
                         'can_manage_container_po', 'can_receive_container_po', 'cancel_conversion',
                         'create_project_from_conversion', 'gate_in_imported_container', 'gate_out_imported_container',
                         'link_receipt_item_to_material', 'mark_edi_downloaded', 'reconcile_material_stock',
                         'set_repatriation_execution', 'trg_notify_conversion_job')
       AND p.prosrc !~ 'operations_manager'
  LOOP
    _def := pg_get_functiondef(f.oid);
    _new := regexp_replace(_def, _re, _rep, 'g');
    -- role lists: ('admin','production_manager',...) gain 'operations_manager'
    _new := regexp_replace(_new, '(IN \([^)]*)''(production_manager|supply_chain_manager|yard_operator)''', '\1''\2'',''operations_manager''', 'g');
    IF _new <> _def THEN EXECUTE _new; _n := _n + 1; END IF;
  END LOOP;
  RAISE NOTICE 'functions updated: %', _n;
END $$;

-- 8. the role can be assigned
DO $$
DECLARE _def text;
BEGIN
  SELECT pg_get_functiondef(p.oid) INTO _def FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'set_user_staff_roles' LIMIT 1;
  IF _def IS NOT NULL AND position('operations_manager' IN _def) = 0 THEN
    IF position('''production_manager'',' IN _def) = 0 THEN RAISE EXCEPTION 'set_user_staff_roles: anchor not found'; END IF;
    EXECUTE replace(_def, '''production_manager'',', '''production_manager'',''operations_manager'',');
  END IF;
END $$;
