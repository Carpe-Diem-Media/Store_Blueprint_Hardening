defmodule Store.Payments.Inputs.ReplaceLateCheckoutInput do
  @moduledoc "Explicit staff confirmations for one physical replacement."

  defstruct [:payment_attempt_id, :request_id, :customer_confirmed?, :availability_confirmed?]

  @type t :: %__MODULE__{
          payment_attempt_id: Ecto.UUID.t(),
          request_id: Ecto.UUID.t(),
          customer_confirmed?: boolean(),
          availability_confirmed?: boolean()
        }

  def valid?(%__MODULE__{
        payment_attempt_id: attempt,
        request_id: request,
        customer_confirmed?: true,
        availability_confirmed?: true
      }) do
    is_binary(attempt) and is_binary(request) and
      match?({:ok, ^attempt}, Ecto.UUID.cast(attempt)) and
      match?({:ok, ^request}, Ecto.UUID.cast(request))
  end

  def valid?(_), do: false
end
