defmodule Store.Payments.Queries.LateCheckoutQuery do
  @moduledoc "Read a page of late Paystack checkouts, optionally for one order reference."
  defstruct [:order_ref, :before_id, limit: 25]

  @type t :: %__MODULE__{
          order_ref: String.t() | nil,
          before_id: Ecto.UUID.t() | nil,
          limit: 1..50
        }
end
