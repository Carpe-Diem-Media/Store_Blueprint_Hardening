defmodule Store.Orders.PaymentStatus do
  @moduledoc "Customer payment notice for an order already authorized by Orders or Checkout."

  alias Store.Orders.Order
  alias Store.Repo

  @enforce_keys [:order_ref, :state, :notice]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          order_ref: String.t(),
          state: atom(),
          notice: :review | :expired | :cancelled | nil
        }

  @doc false
  def from_order(%Order{} = order) do
    %__MODULE__{order_ref: order.order_ref, state: order.state, notice: notice(order)}
  end

  defp notice(%Order{state: state, id: id}) when state in [:pending_provider_setup, :cancelled] do
    # Restrict the register's DISTINCT ON to this order's indexed intent IDs.
    case Repo.query!(
           """
           SELECT EXISTS (
             SELECT 1 FROM payment_intents i
             CROSS JOIN LATERAL (
               SELECT 1 FROM paystack_late_checkouts WHERE payment_intent_id = i.id LIMIT 1
             ) reviewed
             WHERE i.order_id = $1::text::uuid
           ),
                  EXISTS (SELECT 1 FROM provider_setup_expiries WHERE order_id = $1::text::uuid)
           """,
           [id]
         ).rows do
      [[true, _]] -> :review
      [[false, true]] -> :expired
      [[false, false]] when state == :cancelled -> :cancelled
      [[false, false]] -> nil
    end
  end

  defp notice(_order), do: nil
end
