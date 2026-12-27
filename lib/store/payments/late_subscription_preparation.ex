defmodule Store.Payments.LateSubscriptionPreparation do
  @moduledoc "Explicit staff preparation of one intact subscription-only payment. Never allocates it."

  alias Store.Orders.PhysicalReplacement
  alias Store.Payments.Inputs.LateSubscriptionConsentInput
  alias Store.Payments.{LateCheckoutReplacement, LateCheckouts, LateSubscriptionBinding}
  alias Store.Repo
  alias Store.Support.Errors.Error

  defstruct [:payment_attempt_id]

  defmodule Line do
    @moduledoc false
    defstruct [
      :number,
      :title,
      :variant,
      :version,
      :anchor,
      :term,
      :current_start,
      :other_charge?,
      :input
    ]
  end

  def prepare(actor, %__MODULE__{payment_attempt_id: attempt}, context) do
    with :ok <- LateCheckoutReplacement.authorize(actor, context),
         true <- is_binary(attempt) and match?({:ok, ^attempt}, Ecto.UUID.cast(attempt)),
         [[owner, intent, order]] <- subscription_order(attempt),
         binding = %LateSubscriptionBinding{
           payment_attempt_id: attempt,
           user_id: owner,
           payment_intent_id: intent
         },
         {:ok, id} <-
           LateSubscriptionBinding.prepare(binding, fn ->
             reauthorize(actor, context, attempt, [owner, intent, order])
           end),
         [_ | _] = lines <- lines(order, owner, id) do
      {:ok, lines}
    else
      {:error, _} = error -> error
      _ -> {:error, Error.new("STALE_RECORD", "Subscription preparation unavailable")}
    end
  end

  defp reauthorize(actor, context, attempt, expected) do
    with [^expected] <- subscription_order(attempt) do
      LateCheckoutReplacement.authorize(actor, context)
    end
  end

  defp subscription_order(attempt) do
    Repo.query!(
      """
      SELECT original.user_id::text, i.id::text, original.id::text
      FROM payment_attempts a JOIN payment_intents i ON i.id=a.payment_intent_id
      JOIN orders original ON original.id=i.order_id
      WHERE a.id=$1::text::uuid AND (#{PhysicalReplacement.subscription_eligibility_sql()})
        AND #{LateCheckouts.no_digital_assets_sql()}
      """,
      [attempt]
    ).rows
  end

  defp lines(order, owner, binding) do
    result =
      Repo.query!(
        """
        SELECT l.id::text AS line_id, l.line_no, l.product_title_snapshot, l.variant_title_snapshot,
               l.quantity, r.id::text AS revision_id, r.version, r.amount_minor, r.currency,
               r.interval_unit, r.interval_count, r.billing_timezone, r.term_mode, r.term_cycles,
               r.term_end_at, r.anchor_mode, r.anchor_day_of_month, c.id::text AS current_id,
               c.starts_at, c.binding_id <> $2::text::uuid AS other_charge
        FROM order_line_items l JOIN plan_revisions r ON r.id=l.subscription_plan_revision_id_snapshot
        LEFT JOIN late_subscription_consents c ON c.order_line_item_id=l.id AND NOT EXISTS
          (SELECT 1 FROM late_subscription_consents n WHERE n.supersedes_id=c.id)
        WHERE l.order_id=$1::text::uuid ORDER BY l.line_no
        """,
        [order, binding]
      )

    Enum.map(result.rows, fn values ->
      row = Map.new(Enum.zip(result.columns, values))

      %Line{
        number: row["line_no"],
        title: row["product_title_snapshot"],
        variant: row["variant_title_snapshot"],
        version: row["version"],
        anchor: {row["anchor_mode"], row["anchor_day_of_month"]},
        term: {row["term_mode"], row["term_cycles"], row["term_end_at"]},
        current_start: row["starts_at"],
        other_charge?: row["other_charge"],
        input: %LateSubscriptionConsentInput{
          request_id: Ash.UUIDv7.generate(),
          user_id: owner,
          binding_id: binding,
          order_line_item_id: row["line_id"],
          plan_revision_id: row["revision_id"],
          supersedes_id: row["current_id"],
          quantity: row["quantity"],
          unit_amount_minor: row["amount_minor"],
          currency: row["currency"],
          interval_unit: String.to_existing_atom(row["interval_unit"]),
          interval_count: row["interval_count"],
          billing_timezone: row["billing_timezone"]
        }
      }
    end)
  end
end
