defmodule Store.Payments.LateSubscriptionStarts do
  @moduledoc "Per-line activation schedule for an allocated subscription replacement."
  alias Store.Payments.Inputs.{ReplaceLateCheckoutInput, ReplaceLateSubscriptionInput}
  alias Store.Repo
  alias Store.Support.Errors.Error

  def replay_matches?(allocation_id, input) do
    rows =
      Repo.query!(
        """
        SELECT c.id::text, c.binding_id::text, c.user_id::text FROM late_subscription_starts s
        JOIN late_subscription_consents c ON c.id=s.consent_id
        WHERE s.allocation_id=$1::text::uuid
        """,
        [allocation_id]
      ).rows

    case input do
      %ReplaceLateCheckoutInput{} ->
        rows == []

      %ReplaceLateSubscriptionInput{} ->
        expected = Enum.map(input.consent_ids, &[&1, input.binding_id, input.user_id])
        MapSet.new(rows) == MapSet.new(expected)
    end
  end

  def record!(_, %ReplaceLateCheckoutInput{}, _), do: :none

  # Check the clock after inventory waits. A partial match rolls the entire
  # allocation back, including the copied lines and the payment application.
  def record!(allocation_id, %ReplaceLateSubscriptionInput{} = input, line_count) do
    result =
      Repo.query!(
        """
        INSERT INTO late_subscription_starts
          (allocation_id,consent_id,original_line_id,replacement_line_id,starts_at)
        SELECT a.id,c.id,l.id,n.id,c.starts_at
        FROM late_checkout_allocations a
        JOIN order_line_items l ON l.order_id=a.order_id
        JOIN order_line_items n ON n.order_id=a.replacement_order_id AND n.line_no=l.line_no
        JOIN plan_revisions r ON r.id=l.subscription_plan_revision_id_snapshot
        JOIN late_subscription_consents c ON c.order_line_item_id=l.id AND c.plan_revision_id=r.id
        WHERE a.id=$1::text::uuid AND c.binding_id=$2::text::uuid AND c.user_id=$3::text::uuid
          AND c.quantity=l.quantity AND c.currency=r.currency AND c.unit_amount_minor=r.amount_minor
          AND c.interval_unit=r.interval_unit AND c.interval_count=r.interval_count
          AND c.billing_timezone=r.billing_timezone
          AND c.starts_at >= timezone('utc',clock_timestamp())
          AND NOT EXISTS (SELECT 1 FROM late_subscription_consents newer WHERE newer.supersedes_id=c.id)
        RETURNING consent_id::text
        """,
        [allocation_id, input.binding_id, input.user_id]
      )

    if result.num_rows != line_count or
         MapSet.new(result.rows, &hd/1) != MapSet.new(input.consent_ids) do
      Repo.rollback(
        Error.new(
          "STALE_RECORD",
          "Every subscription line needs its current consent and a future start"
        )
      )
    end

    :scheduled_replacement
  end
end
