defmodule Store.Subscriptions.ReplacementStarts do
  @moduledoc "Activation and renewal evidence for allocated late subscription lines."
  alias Store.Payments.{LateRefundReservations, LateSubscriptionBinding, PaymentIntent}
  alias Store.Payments.Providers.Paystack
  alias Store.Repo
  alias Store.Subscriptions.MembershipAdmission
  alias Store.Support.Errors.Error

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
         [[order, line, owner, binding, start]] <- evidence(id, charge, :activation),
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

  def renewals_enabled? do
    Application.get_env(:store, :paystack_replacement_renewal_test_mode, false) == true and
      LateSubscriptionBinding.enabled?() and Paystack.renewal_dispatch_enabled?()
  end

  # A disabled gate must still let an already submitted occurrence verify and
  # reconcile. Filter the scanned page in one query without moving its cursor.
  def eligible_renewals(subscriptions, worker?) do
    ids = for %{provider: :paystack, id: id} <- subscriptions, do: Ecto.UUID.dump!(id)

    if ids == [] or (worker? and renewals_enabled?()) do
      subscriptions
    else
      blocked =
        Repo.query!(
          """
          SELECT u.id::text FROM subscriptions u
          JOIN late_checkout_allocations a ON a.replacement_order_id=u.source_order_id
          WHERE u.id=ANY($1::uuid[]) AND NOT EXISTS (
            SELECT 1 FROM renewal_attempts r
            JOIN renewal_collection_attempts k ON k.renewal_attempt_id=r.id
            JOIN late_renewal_claims l ON l.collection_id=k.id
            WHERE r.subscription_id=u.id AND r.period_start_at=u.current_period_end_at
              AND k.financial_outcome IN ('unresolved','verified_success')
          )
          """,
          [ids]
        ).rows
        |> MapSet.new(fn [id] -> id end)

      Enum.reject(subscriptions, &MapSet.member?(blocked, &1.id))
    end
  end

  # The collection and subscription are already locked. Bind the paid line
  # independently of the card selected for this particular collection.
  def freeze_renewal!(subscription, collection_id) do
    %{source_order_id: order, source_order_line_item_id: line, user_id: owner} = subscription

    with true <- renewals_enabled?(),
         [[id, attempt, intent, start]] <- activated_source(subscription.id, collection_id),
         {:ok, %{available: 0} = charge} <-
           LateRefundReservations.verified_charge(intent, attempt),
         [[^order, ^line, ^owner, binding, ^start]] <- evidence(id, charge, :renewal),
         {:ok, _} <- LateSubscriptionBinding.authorization_locked(owner, charge, binding),
         %{num_rows: 1} <-
           Repo.query!(
             """
             INSERT INTO late_renewal_claims (collection_id,start_id,binding_id,transaction_id)
             SELECT k.id,$2::text::uuid,$3::text::uuid,$4
             FROM renewal_collection_attempts k JOIN renewal_attempts r ON r.id=k.renewal_attempt_id
             WHERE k.id=$1::text::uuid AND r.period_start_at<=timezone('utc',clock_timestamp())
               AND r.period_end_at>timezone('utc',clock_timestamp())
             """,
             [collection_id, id, binding, charge.transaction]
           ) do
      :ok
    else
      _ ->
        Repo.rollback(
          Error.new(
            "PAYMENT_EVENT_UNVERIFIED",
            "Replacement renewal evidence unavailable"
          )
        )
    end
  end

  defp activated_source(subscription_id, collection_id) do
    Repo.query!(
      """
      SELECT s.id::text,a.payment_attempt_id::text,a.payment_intent_id::text,s.starts_at
      FROM subscriptions u
      JOIN composition_snapshots x ON x.subscription_id=u.id AND x.source_version=1
        AND x.user_id=u.user_id AND x.order_id=u.source_order_id
        AND x.variant_id=u.variant_id
        AND x.source_order_line_item_id=u.source_order_line_item_id AND x.period_start_at=u.started_at
      JOIN late_subscription_starts s ON s.replacement_line_id=x.source_order_line_item_id
        AND s.starts_at=x.period_start_at AND s.activated_at IS NOT NULL AND s.review_reason IS NULL
      JOIN late_checkout_allocations a ON a.id=s.allocation_id AND a.replacement_order_id=x.order_id
        AND a.payment_application_id=x.payment_application_id AND a.payment_intent_id=x.payment_intent_id
        AND a.amount_minor=x.payment_amount_minor
      JOIN late_subscription_consents c ON c.id=s.consent_id AND c.plan_revision_id=x.plan_revision_id
        AND c.quantity=x.quantity AND c.unit_amount_minor=x.renewal_amount_minor AND c.currency=x.currency
      JOIN plan_revisions p ON p.id=c.plan_revision_id AND p.term_mode='until_canceled'
      JOIN renewal_attempts r ON r.subscription_id=u.id AND r.plan_revision_id=c.plan_revision_id
        AND r.contract_change_id IS NULL AND r.variant_id=x.variant_id
        AND r.quantity=c.quantity AND r.amount_minor=c.unit_amount_minor AND r.currency=c.currency
      JOIN renewal_collection_attempts k ON k.renewal_attempt_id=r.id
        AND k.paystack_purchase_intent_id=COALESCE(u.paystack_purchase_intent_id,a.payment_intent_id)
      WHERE u.id=$1::text::uuid AND k.id=$2::text::uuid AND u.current_plan_revision_id=c.plan_revision_id
        AND u.billing_mode='merchant_managed' AND u.provider='paystack'
        AND u.quantity=c.quantity AND u.renewal_amount_minor=c.unit_amount_minor AND u.renewal_currency=c.currency
      """,
      [subscription_id, collection_id]
    ).rows
  end

  # Activation takes the order lock before method authority. A claim already
  # owns the method lock, so read the historical sale without reversing that order.
  defp evidence(id, charge, purpose) do
    lock = if purpose == :activation, do: "FOR UPDATE OF o", else: ""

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
      #{lock}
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
