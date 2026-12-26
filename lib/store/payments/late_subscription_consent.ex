defmodule Store.Payments.LateSubscriptionConsent do
  @moduledoc "Append-only evidence of recurring consent. No allocation or subscription effects."

  alias Store.Payments.Inputs.LateSubscriptionConsentInput
  alias Store.Payments.{LateCheckoutReplacement, LateRefundReservations, LateSubscriptionBinding}
  alias Store.Repo
  alias Store.Subscriptions.BillingTimezone
  alias Store.Support.AshNotifications
  alias Store.Support.Errors.Error

  def record(actor, %LateSubscriptionConsentInput{} = input, context) do
    if Repo.in_transaction?(), do: raise("consent requires an independent commit")

    with :ok <- LateCheckoutReplacement.authorize(actor, context),
         true <- LateSubscriptionConsentInput.valid?(input),
         :ok <- BillingTimezone.validate(input.billing_timezone),
         {:ok, {result, notifications}} <-
           Repo.transaction(fn -> locked(actor, input, context) end),
         :ok <-
           AshNotifications.notify_post_commit(notifications,
             context: %{flow: :late_subscription_consent, consent_id: result.id}
           ) do
      {:ok, result}
    else
      false ->
        {:error,
         Error.new(
           "VALIDATION_ERROR",
           "Confirm the customer, availability, recurring terms and start"
         )}

      {:error, _} = error ->
        error
    end
  end

  defp locked(actor, input, context) do
    with {:ok, charge} <- LateSubscriptionBinding.lock_for_use(input.binding_id, input.user_id),
         :ok <- LateCheckoutReplacement.authorize(actor, context),
         :ok <- match_terms(input, charge.order_id) do
      decide(actor.id, input)
    else
      {:error, error} -> Repo.rollback(error)
    end
  end

  defp terms(input) do
    [
      input.plan_revision_id,
      input.unit_amount_minor,
      input.quantity,
      input.currency,
      Atom.to_string(input.interval_unit),
      input.interval_count,
      input.billing_timezone
    ]
  end

  defp match_terms(input, order_id) do
    rows =
      Repo.query!(
        """
        SELECT r.id::text, r.amount_minor, l.quantity, r.currency, r.interval_unit, r.interval_count, r.billing_timezone
        FROM order_line_items l JOIN plan_revisions r ON r.id=l.subscription_plan_revision_id_snapshot
        WHERE l.id=$1::text::uuid AND l.order_id=$2::text::uuid
          AND r.subscription_plan_id=l.subscription_plan_id_snapshot
          AND (r.term_mode <> 'fixed_end_at' OR r.term_end_at > $3::timestamp)
        """,
        [input.order_line_item_id, order_id, DateTime.to_naive(input.starts_at)]
      ).rows

    if rows == [terms(input)],
      do: :ok,
      else: {:error, Error.new("STALE_RECORD", "Purchased subscription terms do not match")}
  end

  # The original order lock serializes changes across distinct charges. Only
  # the named current agreement can be superseded. Never infer it by date.
  defp decide(actor_id, input) do
    rows =
      Repo.query!(
        """
        SELECT c.id::text, c.request_id::text, c.actor_id::text, c.binding_id::text, c.user_id::text,
               c.plan_revision_id::text, c.unit_amount_minor, c.quantity, c.currency, c.interval_unit,
               c.interval_count, c.billing_timezone, c.starts_at=$2::timestamp, c.supersedes_id::text
        FROM late_subscription_consents c
        WHERE c.order_line_item_id=$1::text::uuid
          AND NOT EXISTS (SELECT 1 FROM late_subscription_consents n WHERE n.supersedes_id=c.id)
        """,
        [input.order_line_item_id, DateTime.to_naive(input.starts_at)]
      ).rows

    fingerprint =
      [input.request_id, actor_id, input.binding_id, input.user_id] ++
        terms(input) ++ [true, input.supersedes_id]

    case rows do
      [[id | ^fingerprint]] -> {%{id: id, replayed?: true}, []}
      [[_, request | _]] when request == input.request_id -> conflict!()
      [] when is_nil(input.supersedes_id) -> insert(actor_id, input)
      [[id | _]] when id == input.supersedes_id -> insert(actor_id, input)
      _ -> Repo.rollback(Error.new("STALE_RECORD", "The current consent has changed"))
    end
  end

  defp insert(actor_id, input) do
    result =
      Repo.query!(
        """
        WITH decision AS (SELECT timezone('utc', clock_timestamp()) AS confirmed_at)
        INSERT INTO late_subscription_consents
          (request_id, actor_id, binding_id, user_id, order_line_item_id, plan_revision_id, supersedes_id,
           unit_amount_minor, quantity, currency, interval_unit, interval_count, billing_timezone,
           starts_at, confirmed_at, customer_confirmed, availability_confirmed, recurring_confirmed, start_confirmed)
        SELECT $1::text::uuid,$2::text::uuid,$3::text::uuid,$4::text::uuid,$5::text::uuid,$6::text::uuid,
               $7::text::uuid,$8,$9,$10,$11,$12,$13,$14::timestamp,confirmed_at,true,true,true,true
        FROM decision WHERE $14::timestamp >= confirmed_at
        ON CONFLICT (request_id) DO NOTHING RETURNING id::text
        """,
        [
          input.request_id,
          actor_id,
          input.binding_id,
          input.user_id,
          input.order_line_item_id,
          input.plan_revision_id,
          input.supersedes_id,
          input.unit_amount_minor,
          input.quantity,
          input.currency,
          Atom.to_string(input.interval_unit),
          input.interval_count,
          input.billing_timezone,
          DateTime.to_naive(input.starts_at)
        ]
      )

    case result.rows do
      [[id]] ->
        notifications =
          LateRefundReservations.audit!(
            id,
            actor_id,
            "LATE_SUBSCRIPTION_CONSENT_RECORDED",
            input.request_id,
            %{
              order_line_item_id: input.order_line_item_id,
              plan_revision_id: input.plan_revision_id
            },
            "late_subscription_consents"
          )

        {%{id: id, replayed?: false}, notifications}

      [] ->
        if Repo.query!(
             "SELECT 1 FROM late_subscription_consents WHERE request_id=$1::text::uuid",
             [input.request_id]
           ).num_rows > 0 do
          conflict!()
        else
          Repo.rollback(Error.new("VALIDATION_ERROR", "The agreed start cannot be in the past"))
        end
    end
  end

  defp conflict! do
    Repo.rollback(Error.new("IDEMPOTENCY_KEY_REUSE_MISMATCH", "Consent request changed"))
  end
end
