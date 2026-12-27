defmodule Store.Payments.ReplacementRefund do
  @moduledoc "Resolves a linked replacement's exact payment without moving the checkout intent."

  alias Store.Payments.LateRefundReservations
  alias Store.Repo
  alias Store.Support.Errors.Error

  # A missing allocation must never fall back to another success on the reference.
  def route(%{provider: :paystack, order_id: order_id, payment_intent_id: intent_id}) do
    case Repo.query!(
           "SELECT order_id::text FROM payment_intents WHERE id=$1::text::uuid",
           [intent_id]
         ).rows do
      [[^order_id]] -> {:ok, :ordinary}
      [[_]] -> capture(order_id, intent_id)
      [] -> denied()
    end
  end

  def route(_), do: {:ok, :ordinary}

  # Provider lookup and settlement retain physical-only authority.
  def capture(order_id, intent_id), do: capture(order_id, intent_id, :provider)
  def capture_for_request(order_id, intent_id), do: capture(order_id, intent_id, :request)

  defp capture(order_id, intent_id, purpose) do
    result =
      Repo.query!(
        """
        SELECT l.order_id::text, l.payment_attempt_id::text, l.provider_transaction_id,
               l.amount_minor, i.provider_request_reference
        FROM late_checkout_allocations l
        JOIN payment_intents i ON i.id=l.payment_intent_id AND i.order_id=l.order_id
        JOIN orders original ON original.id=l.order_id
        JOIN orders replacement ON replacement.id=l.replacement_order_id
          AND replacement.user_id=original.user_id AND replacement.state IN ('paid','refunded')
          AND replacement.totals_finalized_at IS NOT NULL
          AND replacement.currency_code=l.currency AND replacement.grand_total_minor=l.amount_minor
        JOIN payment_applications a ON a.id=l.payment_application_id
          AND a.order_id=replacement.id AND a.payment_intent_id=i.id
          AND a.application_key='paid_apply:order:' || replacement.id::text
        WHERE l.replacement_order_id=$1::text::uuid AND l.payment_intent_id=$2::text::uuid
          AND l.currency='ZAR' AND (
            SELECT bool_and(line.subscription_plan_id_snapshot IS NULL)
              OR ($3::boolean AND bool_and(
                line.subscription_plan_id_snapshot IS NOT NULL AND b.id IS NOT NULL
              ))
            FROM order_line_items line
            LEFT JOIN late_subscription_starts s ON s.replacement_line_id=line.id
              AND s.allocation_id=l.id
            LEFT JOIN late_subscription_consents c ON c.id=s.consent_id
              AND c.order_line_item_id=s.original_line_id AND c.user_id=replacement.user_id
            LEFT JOIN late_subscription_bindings b ON b.id=c.binding_id
              AND b.payment_intent_id=i.id AND b.user_id=c.user_id
              AND b.transaction_id=l.provider_transaction_id
            WHERE line.order_id=replacement.id
          )
        """,
        [order_id, intent_id, purpose == :request]
      )

    with [[original, attempt, transaction, gross, reference]] <- result.rows,
         {:ok, %{order_id: ^original, transaction: ^transaction, gross: ^gross, available: 0}} <-
           LateRefundReservations.verified_charge(intent_id, attempt) do
      {:ok,
       %{
         original_id: original,
         transaction_id: String.to_integer(transaction),
         reference: reference,
         gross: gross
       }}
    else
      _ -> denied()
    end
  end

  defp denied,
    do: {:error, Error.new("REFUND_NOT_ALLOWED", "Verified replacement allocation required")}
end
