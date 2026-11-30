-- =====================================================================
-- Reopen a completed conversion job (30 Nov 2026).
-- Admin / company owner only. Undoes what complete_conversion created:
--  * product jobs: deletes the finished products and their cost records,
--    container 'converted' -> 'in_conversion'. Refused if any finished
--    product has been sold, leased, reserved, gated out or quoted.
--  * sub-assembly jobs: removes the produced lot, its movement and the qty
--    from stock. Refused if that stock has since been used.
--  * split jobs: refused (child containers exist).
-- The job-costing triggers re-sync WIP / cost of sales on the status change.
-- =====================================================================

-- one-off: cost record left behind when CNV-HFCB-0001 was reopened by hand
DELETE FROM public.conversion_output_costs o
 WHERE o.output_kind = 'finished_product'
   AND NOT EXISTS (SELECT 1 FROM public.finished_products f WHERE f.id = o.output_id);

CREATE OR REPLACE FUNCTION public.reopen_conversion_job(_id uuid, _reason text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $$
DECLARE
  _job container_conversions%ROWTYPE;
  _fp record; _lot record; _st record;
  _fp_ids uuid[] := ARRAY[]::uuid[]; _fp_nums text[] := ARRAY[]::text[];
  _new_on_hand numeric; _new_avg numeric; _lots int := 0;
BEGIN
  IF NOT (public.is_org_admin() OR public.is_platform_admin()) THEN
    RAISE EXCEPTION 'Only an admin can reopen a completed job';
  END IF;
  IF NULLIF(btrim(COALESCE(_reason, '')), '') IS NULL THEN
    RAISE EXCEPTION 'Say why the job is being reopened';
  END IF;
  SELECT * INTO _job FROM container_conversions WHERE id = _id FOR UPDATE;
  IF NOT FOUND OR (_job.organization_id <> public.current_org_id() AND NOT public.is_platform_admin()) THEN
    RAISE EXCEPTION 'Job not found';
  END IF;
  IF _job.status::text <> 'completed' THEN
    RAISE EXCEPTION '% is not completed', _job.conversion_number;
  END IF;

  IF _job.job_kind = 'split' THEN
    RAISE EXCEPTION '% is a split job — its new containers already exist, so it cannot be reopened here', _job.conversion_number;

  ELSIF _job.job_kind = 'product' THEN
    FOR _fp IN SELECT * FROM finished_products WHERE source_conversion_id = _id FOR UPDATE LOOP
      IF _fp.status::text <> 'in_stock' OR _fp.sales_order_id IS NOT NULL OR _fp.lease_id IS NOT NULL
         OR _fp.customer_id IS NOT NULL OR _fp.gated_out_at IS NOT NULL
         OR EXISTS (SELECT 1 FROM lease_units lu WHERE lu.finished_product_id = _fp.id)
         OR EXISTS (SELECT 1 FROM quote_items qi WHERE qi.ref_table = 'finished_products' AND qi.ref_id = _fp.id) THEN
        RAISE EXCEPTION 'Finished product % has already been sold, leased, reserved, gated out or quoted — it cannot be undone', _fp.product_number;
      END IF;
      _fp_ids := _fp_ids || _fp.id; _fp_nums := _fp_nums || _fp.product_number;
    END LOOP;
    DELETE FROM conversion_output_costs WHERE conversion_id = _id AND output_kind = 'finished_product';
    DELETE FROM finished_products WHERE id = ANY(_fp_ids);
    IF _job.container_id IS NOT NULL THEN
      UPDATE containers SET status = 'in_conversion', updated_at = now()
       WHERE id = _job.container_id AND status = 'converted';
    END IF;

  ELSIF _job.job_kind = 'sub_assembly' THEN
    FOR _lot IN SELECT * FROM sub_assembly_lots WHERE conversion_id = _id FOR UPDATE LOOP
      SELECT * INTO _st FROM sub_assembly_stock WHERE id = _lot.assembly_stock_id FOR UPDATE;
      IF COALESCE(_st.on_hand_qty, 0) < _lot.qty
         OR EXISTS (SELECT 1 FROM sub_assembly_movements m WHERE m.assembly_stock_id = _lot.assembly_stock_id
                     AND m.created_at > _lot.created_at AND m.movement_type <> 'produce') THEN
        RAISE EXCEPTION 'Stock of "%" made by this job has since been used — it cannot be undone', _st.name;
      END IF;
      _new_on_hand := _st.on_hand_qty - _lot.qty;
      _new_avg := CASE WHEN _new_on_hand > 0
                       THEN (_st.on_hand_qty * COALESCE(_st.avg_unit_cost, 0) - _lot.qty * COALESCE(_lot.unit_cost, 0)) / _new_on_hand
                       ELSE _st.avg_unit_cost END;
      UPDATE sub_assembly_stock SET on_hand_qty = _new_on_hand, avg_unit_cost = greatest(_new_avg, 0), updated_at = now()
       WHERE id = _st.id;
      DELETE FROM sub_assembly_movements WHERE conversion_id = _id AND assembly_stock_id = _st.id AND movement_type = 'produce';
      DELETE FROM conversion_output_costs WHERE conversion_id = _id AND output_kind = 'sub_assembly_lot' AND output_id = _lot.id;
      DELETE FROM sub_assembly_lots WHERE id = _lot.id;
      _lots := _lots + 1;
    END LOOP;
  END IF;

  UPDATE container_conversions
     SET status = 'in_progress', completed_at = NULL, actual_cost = 0, unit_cost = 0, updated_at = now()
   WHERE id = _id;

  PERFORM public.log_org_event(_job.organization_id, 'conversion_reopened',
    jsonb_build_object('conversion_id', _id, 'conversion_number', _job.conversion_number,
                       'reason', btrim(_reason), 'completed_at', _job.completed_at,
                       'finished_products_removed', to_jsonb(_fp_nums), 'lots_removed', _lots),
    auth.uid());

  RETURN jsonb_build_object('conversion_number', _job.conversion_number,
                            'finished_products_removed', to_jsonb(_fp_nums), 'lots_removed', _lots);
END $$;
REVOKE ALL ON FUNCTION public.reopen_conversion_job(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reopen_conversion_job(uuid, text) TO authenticated;
