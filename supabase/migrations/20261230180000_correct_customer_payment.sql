-- =====================================================================
-- Correct a customer payment recorded with the wrong amount (30 Dec 2026).
-- A credit note cannot do this: it lowers what the customer owes, while
-- here the invoice is right and the receipt is wrong.
--
-- Customer payments cannot be negative (payments_amount_positive), so a
-- reversing receipt is not possible. Instead the receipt's amount is
-- corrected in place and the trail is kept:
--  * corrected_from_amount / corrected_at / corrected_by / correction_reason
--    on the payment, a note appended, and a finance_audit_log entry
--  * the payment ledger sync posts the difference (bank and receivable) as
--    adjusting lines, so the books show both the original and the fix
--  * the invoice status follows (payments_reconcile_invoice)
--  * refused once the payment is cleared in a bank reconciliation
--    (trg_payment_lock_reconciled) or while it awaits approval
-- Admin, accountant or platform admin only. Idempotent.
-- =====================================================================
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS corrected_from_amount numeric(14,2);
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS corrected_at timestamptz;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS corrected_by uuid;
ALTER TABLE public.payments ADD COLUMN IF NOT EXISTS correction_reason text;

CREATE OR REPLACE FUNCTION public.correct_customer_payment(_payment_id uuid, _correct_amount numeric,
                                                          _reason text, _reference text DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE _p payments%ROWTYPE; _amt numeric; _ref text;
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'Not authenticated'; END IF;
  IF NOT (public.is_platform_admin() OR has_role(auth.uid(), 'admin') OR has_role(auth.uid(), 'accountant')) THEN
    RAISE EXCEPTION 'Only an admin or accountant can correct a payment' USING ERRCODE = '42501';
  END IF;
  IF NULLIF(btrim(COALESCE(_reason, '')), '') IS NULL THEN RAISE EXCEPTION 'Say why the payment is being corrected'; END IF;

  SELECT * INTO _p FROM payments WHERE id = _payment_id FOR UPDATE;
  IF NOT FOUND OR (_p.organization_id IS DISTINCT FROM public.current_org_id() AND NOT public.is_platform_admin()) THEN
    RAISE EXCEPTION 'Payment not found';
  END IF;
  IF _p.reversed_at IS NOT NULL THEN RAISE EXCEPTION '% has been reversed', _p.payment_number; END IF;
  IF COALESCE(_p.approval_status::text, 'not_required') IN ('pending', 'rejected') THEN
    RAISE EXCEPTION '% is % — approve or reject it instead of correcting it', _p.payment_number,
      CASE WHEN _p.approval_status::text = 'pending' THEN 'awaiting approval' ELSE 'rejected' END;
  END IF;

  _amt := round(COALESCE(_correct_amount, 0), 2);
  IF _amt <= 0 THEN RAISE EXCEPTION 'Enter the amount actually received (more than 0)'; END IF;
  IF _amt = _p.amount THEN RAISE EXCEPTION 'The correct amount is the same as the recorded amount'; END IF;
  _ref := COALESCE(NULLIF(btrim(COALESCE(_reference, '')), ''), _p.reference_number);

  UPDATE payments
     SET amount = _amt,
         reference_number = _ref,
         corrected_from_amount = COALESCE(_p.corrected_from_amount, _p.amount),
         corrected_at = now(), corrected_by = auth.uid(), correction_reason = btrim(_reason),
         notes = concat_ws(E'\n', NULLIF(_p.notes, ''),
                           'Corrected ' || to_char(now() AT TIME ZONE 'Africa/Nairobi', 'DD Mon YYYY HH24:MI') || ': '
                           || _p.amount || ' → ' || _amt || ' — ' || btrim(_reason))
   WHERE id = _p.id;

  BEGIN
    INSERT INTO finance_audit_log (organization_id, entity_type, entity_id, action, actor_user_id, summary, before_data, after_data)
    VALUES (_p.organization_id, 'payment', _p.id, 'correct_amount', auth.uid(),
            jsonb_build_object('reason', btrim(_reason), 'payment_number', _p.payment_number),
            jsonb_build_object('amount', _p.amount, 'reference_number', _p.reference_number),
            jsonb_build_object('amount', _amt, 'reference_number', _ref));
  EXCEPTION WHEN OTHERS THEN NULL;
  END;

  RETURN jsonb_build_object('payment_number', _p.payment_number, 'from', _p.amount, 'to', _amt,
                            'invoice_status', (SELECT status FROM invoices WHERE id = _p.invoice_id));
END $$;
REVOKE ALL ON FUNCTION public.correct_customer_payment(uuid, numeric, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.correct_customer_payment(uuid, numeric, text, text) TO authenticated;
