defmodule Store.Orders.PaymentStatus do
  @moduledoc "Customer payment notice for an order already authorized by Orders or Checkout."

  alias Store.Orders.Order
  alias Store.Repo

  @enforce_keys [:order_ref, :state, :notice]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          order_ref: String.t(),
          state: atom(),
          notice: :review | :late_partial_refund | :late_full_refund | :expired | :cancelled | nil
        }

  @doc false
  def from_order(%Order{} = order) do
    %__MODULE__{order_ref: order.order_ref, state: order.state, notice: notice(order)}
  end

  defp notice(%Order{state: state, id: id}) when state in [:pending_provider_setup, :cancelled] do
    # The register deduplicates certifications by intent and transaction.
    # Compare each charge separately so one refund cannot cover another charge.
    case Repo.query!(
           """
           SELECT bool_and(refunds.settled = charge.amount_minor),
                  bool_or(refunds.settled > 0),
                  EXISTS (SELECT 1 FROM provider_setup_expiries WHERE order_id = $1::text::uuid)
           FROM payment_intents i
           CROSS JOIN LATERAL (
             SELECT provider_transaction_id, amount_minor FROM paystack_late_checkouts
             WHERE payment_intent_id = i.id
           ) charge
           CROSS JOIN LATERAL (
             SELECT COALESCE(SUM(d.amount_minor), 0) AS settled
             FROM late_refund_reservations r
             JOIN late_refund_dispatches d ON d.reservation_id = r.id
               AND d.transaction_id = r.provider_transaction_id AND d.amount_minor = r.amount_minor
             WHERE r.payment_intent_id = i.id AND r.order_id = i.order_id
               AND r.provider_transaction_id = charge.provider_transaction_id
               AND d.status = 'processed'
           ) refunds
           WHERE i.order_id = $1::text::uuid
           """,
           [id]
         ).rows do
      [[true, true, _]] -> :late_full_refund
      [[false, true, _]] -> :late_partial_refund
      [[false, false, _]] -> :review
      [[nil, nil, true]] -> :expired
      [[nil, nil, false]] when state == :cancelled -> :cancelled
      [[nil, nil, false]] -> nil
    end
  end

  defp notice(_order), do: nil
end
