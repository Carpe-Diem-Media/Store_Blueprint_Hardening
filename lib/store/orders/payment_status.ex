defmodule Store.Orders.PaymentStatus do
  @moduledoc "Customer payment notice for an order already authorized by Orders or Checkout."

  alias Store.Orders.Order
  alias Store.Repo

  @enforce_keys [:order_ref, :state, :notice]
  defstruct @enforce_keys ++ [:linked_order_ref, :replacement_refund, :other_payments]

  @type late_notice :: :review | :late_partial_refund | :late_full_refund
  @type t :: %__MODULE__{
          order_ref: String.t(),
          state: atom(),
          notice:
            late_notice() | :expired | :cancelled | :replaced | :replacement | :received | nil,
          linked_order_ref: String.t() | nil,
          replacement_refund: :partial | :full | nil,
          other_payments: late_notice() | nil
        }

  @doc false
  def from_order(%Order{} = order, actor \\ nil) do
    status = %__MODULE__{order_ref: order.order_ref, state: order.state, notice: nil}

    case owner_link(order, actor) do
      [original_id, original_ref, replacement_ref, state, partial?] ->
        original? = original_id == order.id

        %{
          status
          | notice: if(original?, do: :replaced, else: :replacement),
            linked_order_ref: if(original?, do: replacement_ref, else: original_ref),
            replacement_refund: refund_status(state, partial?),
            other_payments: late_notice(original_id, :linked)
        }

      nil when order.state in [:pending_provider_setup, :cancelled] ->
        %{status | notice: late_notice(order.id, order.state)}

      nil ->
        status
    end
  end

  # Reading a checkout by cart token or an order by staff role does not grant
  # access to another order. Verify both owners in the same statement.
  defp owner_link(%Order{id: id, user_id: owner, state: state}, %{id: owner})
       when is_binary(owner) and state in [:cancelled, :paid, :refunded] do
    Repo.query!(
      """
      SELECT original.id::text, original.order_ref, replacement.order_ref, replacement.state,
             EXISTS (SELECT 1 FROM refunds r JOIN refund_adjustments x ON x.refund_id=r.id
                     WHERE r.order_id=replacement.id AND r.payment_intent_id=l.payment_intent_id
                       AND r.state='succeeded' AND x.order_id=replacement.id)
      FROM late_checkout_allocations l
      JOIN orders original ON original.id=l.order_id AND original.state='cancelled'
      JOIN orders replacement ON replacement.id=l.replacement_order_id AND replacement.state IN ('paid','refunded')
      WHERE (l.order_id=$1::text::uuid OR l.replacement_order_id=$1::text::uuid)
        AND original.user_id=$2::text::uuid AND replacement.user_id=original.user_id
      """,
      [id, owner]
    ).rows
    |> List.first()
  end

  defp owner_link(_, _), do: nil

  defp refund_status("refunded", _), do: :full
  defp refund_status(_, true), do: :partial
  defp refund_status(_, false), do: nil

  defp late_notice(id, state) do
    # The register deduplicates certifications by intent and transaction.
    # Compare each charge separately so one refund cannot cover another charge.
    case Repo.query!(
           """
           SELECT bool_and(refunds.settled = charge.amount_minor) FILTER (WHERE l.id IS NULL),
                  bool_or(refunds.settled > 0) FILTER (WHERE l.id IS NULL),
                  bool_or(l.id IS NOT NULL),
                  EXISTS (SELECT 1 FROM provider_setup_expiries WHERE order_id = $1::text::uuid)
           FROM payment_intents i
           CROSS JOIN LATERAL (
             SELECT provider_transaction_id, amount_minor FROM paystack_late_checkouts
             WHERE payment_intent_id = i.id
           ) charge
           LEFT JOIN late_checkout_allocations l ON l.payment_intent_id=i.id
             AND l.provider_transaction_id=charge.provider_transaction_id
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
      [[_, _, true, _]] when state != :linked -> :received
      [[true, true, _, _]] -> :late_full_refund
      [[false, true, _, _]] -> :late_partial_refund
      [[false, false, _, _]] -> :review
      [[nil, nil, _, _]] when state == :linked -> nil
      [[nil, nil, _, true]] -> :expired
      [[nil, nil, _, false]] when state == :cancelled -> :cancelled
      [[nil, nil, _, false]] -> nil
    end
  end
end
