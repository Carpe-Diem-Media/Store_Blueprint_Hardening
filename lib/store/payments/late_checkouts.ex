defmodule Store.Payments.LateCheckouts do
  @moduledoc "Review-only evidence for verified, unapplied Paystack checkout charges."
  import Ecto.Query, only: [from: 2]
  alias Store.Admin.Authorization
  alias Store.Orders.PhysicalReplacement
  alias Store.Payments.{LateRefundDispatch, LateSubscriptionBinding}
  alias Store.Payments.Queries.LateCheckoutQuery
  alias Store.Repo
  alias Store.Support.Errors.Error

  def list_for_staff(actor, %LateCheckoutQuery{} = query) do
    if Authorization.has_any_role?(actor, [:admin, :super_admin, :support]) do
      page(query)
    else
      {:error, Error.new("FORBIDDEN", "staff access required")}
    end
  end

  @doc false
  def no_digital_assets_sql do
    """
    NOT EXISTS (
      SELECT 1 FROM order_line_items li
      JOIN variants v ON v.id=li.variant_id_snapshot
      JOIN product_digital_links link ON link.variant_id=v.id OR link.product_id=v.product_id
      JOIN digital_assets asset ON asset.id=link.digital_asset_id AND asset.status='active'
      WHERE li.order_id=original.id
    )
    """
  end

  defp page(%{order_ref: ref, before_id: before_id, limit: limit})
       when limit in 1..50 and (is_nil(ref) or is_binary(ref)) do
    if is_nil(before_id) or
         (is_binary(before_id) and match?({:ok, ^before_id}, Ecto.UUID.cast(before_id))) do
      result =
        Repo.query!(
          """
          SELECT page.*, replacement.order_ref AS replacement_ref,
                 (page.provenance='setup_expired' AND allocation.order_id IS NULL
                   AND settled_minor=0 AND reserved_minor=0
                   AND (#{PhysicalReplacement.eligibility_sql()})
                   AND #{no_digital_assets_sql()}) AS replacement_eligible,
                 (page.provenance='setup_expired' AND allocation.order_id IS NULL
                   AND settled_minor=0 AND reserved_minor=0
                   AND (#{PhysicalReplacement.digital_eligibility_sql()})) AS digital_eligible,
                 ($4::boolean AND page.provenance='setup_expired' AND allocation.order_id IS NULL
                   AND settled_minor=0 AND reserved_minor=0
                   AND (#{PhysicalReplacement.subscription_eligibility_sql()})
                   AND #{no_digital_assets_sql()}) AS subscription_eligible,
                 page.amount_minor - settled_minor - applied_minor AS outstanding_minor,
                 applied_minor AS allocated_minor,
                 reserved_minor, settled_minor, manual_review, local_minor, failed_minor,
                 page.amount_minor - settled_minor - reserved_minor - applied_minor AS available_minor
          FROM (
          SELECT order_ref, order_id::text, payment_intent_id::text, payment_attempt_id::text,
                 provider_reference, provider_transaction_id, amount_minor, currency, observed_at,
                 provenance, setup_started_at, expired_at, released_count, deadline_at
          FROM paystack_late_checkouts
          WHERE ($1::text IS NULL OR order_ref = $1)
            AND ($2::text IS NULL OR payment_attempt_id < $2::text::uuid)
          ORDER BY paystack_late_checkouts.payment_attempt_id DESC LIMIT $3
          ) page
          JOIN orders original ON original.id=page.order_id::uuid
          LEFT JOIN late_checkout_allocations allocation ON allocation.order_id=original.id
          LEFT JOIN orders replacement ON replacement.id=allocation.replacement_order_id
            AND allocation.payment_intent_id=page.payment_intent_id::uuid
            AND allocation.provider_transaction_id=page.provider_transaction_id
          CROSS JOIN LATERAL (
            SELECT CASE WHEN replacement.id IS NOT NULL THEN allocation.amount_minor ELSE 0 END AS applied_minor
          ) funding
          CROSS JOIN LATERAL (
            SELECT COALESCE(SUM(r.amount_minor) FILTER (WHERE d.status IS NULL OR d.status = 'pending'), 0)::bigint AS reserved_minor,
                   COALESCE(SUM(r.amount_minor) FILTER (WHERE d.status IS NULL), 0)::bigint AS local_minor,
                   COALESCE(SUM(r.amount_minor) FILTER (WHERE d.status = 'processed'), 0)::bigint AS settled_minor,
                   COALESCE(SUM(r.amount_minor) FILTER (WHERE d.status = 'failed'), 0)::bigint AS failed_minor,
                   COALESCE(bool_or(d.status = 'pending' AND d.attempts >= 10), false) AS manual_review
            FROM late_refund_reservations r
            LEFT JOIN late_refund_dispatches d ON d.reservation_id = r.id
            WHERE r.payment_intent_id = page.payment_intent_id::uuid
              AND r.provider_transaction_id = page.provider_transaction_id
          ) balance
          ORDER BY page.payment_attempt_id::uuid DESC
          """,
          [ref, before_id, limit, LateSubscriptionBinding.enabled?()]
        )

      integration = LateRefundDispatch.integration()

      {:ok,
       Enum.map(result.rows, fn values ->
         result.columns
         |> Enum.zip(values)
         |> Map.new()
         |> Map.put("submission_integration_id", integration)
       end)}
    else
      invalid_query()
    end
  end

  defp page(_), do: invalid_query()
  defp invalid_query, do: {:error, Error.new("VALIDATION_ERROR", "invalid late checkout page")}

  # Only the verified observation path supplies a certified attempt here.
  # Commit the hold without entering the paid handoff or its post-commit work.
  def check_application(
        order,
        %{
          provider: :paystack,
          purpose: :order_checkout,
          provider_request_reference: "checkout-" <> _
        } = intent,
        nil,
        true,
        attempt_id
      )
      when is_binary(attempt_id) do
    cond do
      order.state == :cancelled or held?(order.id) ->
        confirm_review(intent.id, attempt_id, order.state)

      order.state == :pending_provider_setup and
          is_struct(order.provider_setup_started_at, DateTime) ->
        deadline =
          DateTime.add(
            order.provider_setup_started_at,
            Store.Orders.pending_provider_setup_ttl_seconds(),
            :second
          )

        if DateTime.before?(DateTime.utc_now(), deadline) do
          :ok
        else
          hold(order.id, attempt_id, deadline)
          confirm_review(intent.id, attempt_id, order.state)
        end

      true ->
        :ok
    end
  end

  def check_application(%{state: :pending_provider_setup, id: id}, _, nil, _, _) do
    if held?(id),
      do: {:error, Error.new("PAYMENT_OUTCOME_UNRESOLVED", "payment requires staff review")},
      else: :ok
  end

  def check_application(_, _, _, _, _), do: :ok

  defp confirm_review(intent_id, attempt_id, state) do
    case Repo.query!(
           """
           SELECT 1 FROM paystack_late_checkouts r
           JOIN payment_attempts a ON a.payment_intent_id = r.payment_intent_id
             AND a.provider_transaction_id = r.provider_transaction_id
           WHERE r.payment_intent_id = $1::text::uuid AND a.id = $2::text::uuid
           """,
           [intent_id, attempt_id]
         ).rows do
      [[1]] ->
        {:late_checkout_review, state}

      _ ->
        {:error, Error.new("PAYMENT_EVENT_UNVERIFIED", "late checkout evidence does not match")}
    end
  end

  # The caller holds the order and intent locks. A refresh cannot erase an
  # already observed cutoff, even if cancellation has not yet run.
  def held?(order_id) do
    Repo.exists?(
      from(h in "paystack_checkout_review_holds", where: h.order_id == type(^order_id, Ecto.UUID))
    )
  end

  defp hold(order_id, attempt_id, deadline) do
    case Repo.query!(
           """
           INSERT INTO paystack_checkout_review_holds (order_id, payment_attempt_id, deadline_at)
           VALUES ($1::text::uuid, $2::text::uuid, $3)
           ON CONFLICT (order_id) DO NOTHING
           """,
           [order_id, attempt_id, DateTime.to_naive(deadline)]
         ) do
      %{num_rows: count} when count in [0, 1] -> :ok
    end
  end
end
