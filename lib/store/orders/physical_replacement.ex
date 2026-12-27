defmodule Store.Orders.PhysicalReplacement do
  @moduledoc "Copies finalized commercial terms inside the locked late checkout transaction."

  alias Store.Repo
  alias Store.Support.Errors.Error
  alias Store.Support.ID.OrderRef

  # Copy commercial evidence verbatim. Identity, lifecycle, checkout and stock
  # belong to the new order. Never rerun pricing against today's catalog.
  @terms """
  user_id, shipping_rate_id, shipping_rate_code, shipping_quote_hash,
  shipping_quote_currency_code, shipping_quote_amount_minor, shipping_weight_grams,
  shipping_method_code, shipping_rule_id, shipping_zone_id, shipping_effective_from,
  shipping_effective_to, currency_code, items_subtotal_minor, shipping_total_minor,
  grand_total_minor, totals_finalized_at, shipping_cost_minor_original,
  shipping_cost_minor_effective, free_shipping_applied, free_shipping_reason,
  shipping_tax_minor, tax_total_minor, billing_country_code, billing_region_code,
  shipping_country_code, shipping_region_code, shipping_postal_code, shipping_recipient_name,
  shipping_address_line1, shipping_address_line2, shipping_city, shipping_phone, tax_as_of
  """
  @lines """
  line_no, currency, quantity, unit_price_minor, line_total_minor, sku_snapshot,
  product_title_snapshot, variant_title_snapshot, digital_only_snapshot, variant_id_snapshot,
  subscription_plan_id_snapshot, subscription_plan_revision_id_snapshot, subscription_plan_key_snapshot,
  subscription_interval_unit_snapshot, subscription_interval_count_snapshot,
  discount_allocated_minor, net_line_total_minor, tax_category_snapshot, tax_rate_id_snapshot,
  tax_rate_code_snapshot, tax_rate_bps_snapshot, tax_minor
  """
  @adjustments """
  sequence_no, currency, kind, amount_minor, reason, source_kind, source_code, source_id, precedence_rank
  """

  # Shared by the bounded staff projection and the locked copy. Caller aliases orders as original.
  @eligible """
  original.state='cancelled'
  AND original.user_id IS NOT NULL AND original.totals_finalized_at IS NOT NULL
  AND original.billing_country_code IS NULL AND original.shipping_country_code IS NOT NULL
  AND NOT EXISTS (
    SELECT 1 FROM order_line_items WHERE order_id=original.id AND
      (digital_only_snapshot OR variant_id_snapshot IS NULL OR quantity <= 0
       OR subscription_plan_id_snapshot IS NOT NULL OR subscription_plan_revision_id_snapshot IS NOT NULL
       OR subscription_plan_key_snapshot IS NOT NULL OR subscription_interval_unit_snapshot IS NOT NULL
       OR subscription_interval_count_snapshot IS NOT NULL OR membership_occurrence_key_snapshot IS NOT NULL
       OR membership_offer_revision_id_snapshot IS NOT NULL)
  )
  AND EXISTS (SELECT 1 FROM order_line_items WHERE order_id=original.id)
  """

  @digital """
  original.state='cancelled' AND original.user_id IS NOT NULL
  AND original.totals_finalized_at IS NOT NULL AND original.tax_as_of IS NOT NULL
  AND original.billing_country_code IS NOT NULL AND original.billing_region_code IS NOT NULL
  AND original.shipping_country_code IS NULL AND original.shipping_rate_id IS NULL
  AND original.shipping_total_minor=0 AND original.shipping_tax_minor=0
  AND EXISTS (SELECT 1 FROM order_line_items WHERE order_id=original.id)
  AND NOT EXISTS (SELECT 1 FROM order_adjustments WHERE order_id=original.id AND kind='shipping')
  AND NOT EXISTS (
    SELECT 1 FROM order_line_items WHERE order_id=original.id AND
      (digital_only_snapshot IS NOT TRUE OR variant_id_snapshot IS NULL OR quantity <= 0
       OR subscription_plan_id_snapshot IS NOT NULL OR subscription_plan_revision_id_snapshot IS NOT NULL
       OR subscription_plan_key_snapshot IS NOT NULL OR subscription_interval_unit_snapshot IS NOT NULL
       OR subscription_interval_count_snapshot IS NOT NULL OR membership_occurrence_key_snapshot IS NOT NULL
       OR membership_offer_revision_id_snapshot IS NOT NULL)
  )
  """

  # Subscription-only checkout does not require a shipping quote. All lines
  # must carry purchased terms and remain ineligible for direct digital access.
  @subscription """
  original.state='cancelled' AND original.user_id IS NOT NULL
  AND original.totals_finalized_at IS NOT NULL AND original.billing_country_code IS NULL
  AND NOT EXISTS (SELECT 1 FROM order_adjustments WHERE order_id=original.id AND kind='shipping')
  AND NOT EXISTS (
    SELECT 1 FROM order_line_items WHERE order_id=original.id AND
      (digital_only_snapshot OR variant_id_snapshot IS NULL OR quantity <= 0
       OR subscription_plan_id_snapshot IS NULL OR subscription_plan_revision_id_snapshot IS NULL
       OR membership_occurrence_key_snapshot IS NOT NULL OR membership_offer_revision_id_snapshot IS NOT NULL)
  )
  """

  @doc false
  def eligibility_sql, do: @eligible

  @doc false
  def digital_eligibility_sql, do: @digital

  @doc false
  def subscription_eligibility_sql, do: @subscription

  @doc false
  def copy_locked!(original_id), do: copy_locked!(original_id, @eligible)

  @doc false
  def digital_reference(original_id) do
    case Repo.query!(
           "SELECT order_ref FROM orders original WHERE id=$1::text::uuid AND #{@digital}
      AND NOT EXISTS (SELECT 1 FROM late_checkout_allocations WHERE order_id=original.id)",
           [original_id]
         ).rows do
      [[reference]] -> reference
      [] -> unsupported!()
    end
  end

  @doc false
  def copy_digital_locked!(original_id), do: copy_locked!(original_id, @digital)

  @doc false
  def copy_subscription_locked!(original_id), do: copy_locked!(original_id, @subscription)

  defp copy_locked!(original_id, eligibility) do
    result =
      Repo.query!(
        """
        INSERT INTO orders (id, order_ref, state, version, inserted_at, updated_at, #{@terms})
        SELECT uuid_generate_v7(), $2, 'pending_payment', 1, timezone('utc',now()), timezone('utc',now()), #{@terms}
        FROM orders original WHERE id=$1::text::uuid AND #{eligibility}
        RETURNING id::text
        """,
        [original_id, OrderRef.generate()]
      )

    case result.rows do
      [[id]] -> copy_items!(original_id, id)
      [] -> unsupported!()
    end
  end

  defp copy_items!(original_id, id) do
    %{rows: rows} =
      Repo.query!(
        """
        INSERT INTO order_line_items (id, order_id, inserted_at, updated_at, #{@lines})
        SELECT uuid_generate_v7(), $2::text::uuid, timezone('utc',now()), timezone('utc',now()), #{@lines}
        FROM order_line_items WHERE order_id=$1::text::uuid
        RETURNING variant_id_snapshot::text, quantity
        """,
        [original_id, id]
      )

    if rows == [], do: unsupported!()

    %{num_rows: _} =
      Repo.query!(
        """
        INSERT INTO order_adjustments (id, order_id, inserted_at, updated_at, #{@adjustments})
        SELECT uuid_generate_v7(), $2::text::uuid, timezone('utc',now()), timezone('utc',now()), #{@adjustments}
        FROM order_adjustments WHERE order_id=$1::text::uuid
        """,
        [original_id, id]
      )

    items = for [variant, quantity] <- rows, do: %{variant_id: variant, quantity: quantity}
    {id, items}
  end

  defp unsupported! do
    Repo.rollback(
      Error.new(
        "VALIDATION_ERROR",
        "Order lines do not match the requested replacement type"
      )
    )
  end
end
