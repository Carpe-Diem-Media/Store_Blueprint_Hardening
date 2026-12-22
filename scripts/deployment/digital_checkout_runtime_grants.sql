-- Apply with explicit owner approval after migration 20261125182533.
\set ON_ERROR_STOP on
BEGIN;
GRANT UPDATE (billing_country_code, billing_region_code)
  ON public.orders TO :"repo_role", :"direct_repo_role";
GRANT INSERT (digital_only_snapshot)
  ON public.order_line_items TO :"repo_role", :"direct_repo_role";
COMMIT;
