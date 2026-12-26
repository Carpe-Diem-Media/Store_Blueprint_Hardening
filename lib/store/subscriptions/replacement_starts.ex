defmodule Store.Subscriptions.ReplacementStarts do
  @moduledoc "Durable first-period activation for allocated late subscription lines."
  alias Store.Payments.{LateRefundReservations, LateSubscriptionBinding, PaymentIntent}
  alias Store.Repo
  alias Store.Subscriptions.MembershipAdmission

  # An interrupted batch becomes eligible again. Moving its sort key also
  # prevents a repeatedly failing line from monopolizing the first page.
  def claim_due do
    if LateSubscriptionBinding.enabled?() do
      Repo.query!("""
      WITH due AS (
        SELECT id FROM late_subscription_starts
        WHERE activated_at IS NULL AND review_reason IS NULL
          AND COALESCE(retry_at,starts_at) <= timezone('utc',statement_timestamp())
        ORDER BY COALESCE(retry_at,starts_at),id LIMIT 25 FOR UPDATE SKIP LOCKED
      )
      UPDATE late_subscription_starts s SET retry_at=timezone('utc',statement_timestamp())+interval '5 minutes'
      FROM due WHERE s.id=due.id RETURNING s.id::text
      """).rows
      |> List.flatten()
    else
      []
    end
  end

  def lock(id) do
    if LateSubscriptionBinding.enabled?(), do: lock_due(id), else: :noop
  end

  defp lock_due(id) do
    case Repo.query!(
           """
           SELECT a.payment_attempt_id::text FROM late_subscription_starts s
           JOIN late_checkout_allocations a ON a.id=s.allocation_id
           WHERE s.id=$1::text::uuid AND s.activated_at IS NULL AND s.review_reason IS NULL
             AND s.starts_at<=timezone('utc',clock_timestamp()) FOR UPDATE OF s
           """,
           [id]
         ).rows do
      [] -> :noop
      [[attempt]] -> verify(id, attempt)
    end
  end

  defp verify(id, attempt) do
    with {:ok, intent_id} <- LateRefundReservations.lock_charge(attempt),
         {:ok, %{available: 0} = charge} <-
           LateRefundReservations.verified_charge(intent_id, attempt),
         [[order, line, owner, binding, start]] <- evidence(id, charge),
         :ok <- MembershipAdmission.lock_owner(owner),
         {:ok, customer, method} <-
           LateSubscriptionBinding.activation_method_locked(owner, charge, binding),
         %PaymentIntent{} = intent <- Repo.get(PaymentIntent, intent_id) do
      payment = %{intent | provider_customer_ref: customer, provider_payment_method_ref: method}
      {:ok, order, line, payment, DateTime.from_naive!(start, "Etc/UTC")}
    else
      _ -> :unavailable
    end
  end

  defp evidence(id, charge) do
    Repo.query!(
      """
      SELECT o.id::text,n.id::text,o.user_id::text,c.binding_id::text,s.starts_at
      FROM late_subscription_starts s
      JOIN late_checkout_allocations a ON a.id=s.allocation_id
      JOIN orders original ON original.id=a.order_id
      JOIN orders o ON o.id=a.replacement_order_id AND o.user_id=original.user_id
        AND o.state='paid' AND o.totals_finalized_at IS NOT NULL
        AND o.grand_total_minor=a.amount_minor AND o.currency_code=a.currency
      JOIN payment_applications p ON p.id=a.payment_application_id AND p.order_id=o.id
        AND p.payment_intent_id=a.payment_intent_id AND p.application_key='paid_apply:order:' || o.id::text
      JOIN order_line_items l ON l.id=s.original_line_id AND l.order_id=original.id
      JOIN order_line_items n ON n.id=s.replacement_line_id AND n.order_id=o.id AND n.line_no=l.line_no
      JOIN late_subscription_consents c ON c.id=s.consent_id AND c.order_line_item_id=l.id
        AND c.user_id=o.user_id AND c.starts_at=s.starts_at
      JOIN plan_revisions r ON r.id=c.plan_revision_id AND r.status IN ('effective','retired')
      WHERE s.id=$1::text::uuid AND a.order_id=$2::text::uuid AND a.payment_intent_id=$3::text::uuid
        AND a.provider_transaction_id=$4 AND a.amount_minor=$5 AND a.currency='ZAR'
        AND NOT EXISTS (SELECT 1 FROM late_subscription_consents newer WHERE newer.supersedes_id=c.id)
        AND n.variant_id_snapshot=l.variant_id_snapshot AND n.subscription_plan_key_snapshot=l.subscription_plan_key_snapshot
        AND n.quantity=c.quantity AND l.quantity=c.quantity
        AND n.subscription_plan_id_snapshot=r.subscription_plan_id AND l.subscription_plan_id_snapshot=r.subscription_plan_id
        AND n.subscription_plan_revision_id_snapshot=r.id AND l.subscription_plan_revision_id_snapshot=r.id
        AND n.unit_price_minor=c.unit_amount_minor AND l.unit_price_minor=c.unit_amount_minor AND r.amount_minor=c.unit_amount_minor
        AND n.currency=c.currency AND l.currency=c.currency AND r.currency=c.currency
        AND n.subscription_interval_unit_snapshot=c.interval_unit AND l.subscription_interval_unit_snapshot=c.interval_unit
        AND n.subscription_interval_count_snapshot=c.interval_count AND l.subscription_interval_count_snapshot=c.interval_count
        AND r.interval_unit=c.interval_unit AND r.interval_count=c.interval_count AND r.billing_timezone=c.billing_timezone
      FOR UPDATE OF o
      """,
      [id, charge.order_id, charge.intent_id, charge.transaction, charge.gross]
    ).rows
  end

  def fixed_end?(
        %{cancel_at_period_end_at: boundary, source_order_line_item_id: line},
        %{term_mode: :fixed_end_at, term_end_at: boundary}
      )
      when is_binary(line) do
    Repo.query!(
      "SELECT 1 FROM late_subscription_starts WHERE replacement_line_id=$1::text::uuid AND activated_at IS NOT NULL",
      [line]
    ).num_rows == 1
  end

  def fixed_end?(_, _), do: false

  def review(id, reason) do
    %{num_rows: 1} =
      Repo.query!(
        "UPDATE late_subscription_starts SET review_reason=$2,retry_at=NULL WHERE id=$1::text::uuid",
        [id, reason]
      )

    :review
  end

  def finish!(id, period_end) do
    case Repo.query!(
           """
           UPDATE late_subscription_starts SET activated_at=timezone('utc',clock_timestamp()),retry_at=NULL
           WHERE id=$1::text::uuid AND timezone('utc',clock_timestamp())<$2::timestamp
           """,
           [id, DateTime.to_naive(period_end)]
         ).num_rows do
      1 -> :ok
      0 -> Repo.rollback(:expired)
    end
  end
end
