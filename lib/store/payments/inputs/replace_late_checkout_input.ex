defmodule Store.Payments.Inputs.ReplaceLateCheckoutInput do
  @moduledoc "Explicit staff confirmations for one physical or digital-only replacement."

  defstruct [
    :payment_attempt_id,
    :request_id,
    :digital_approval,
    :customer_confirmed?,
    :availability_confirmed?,
    delivery: :physical
  ]

  @type t :: %__MODULE__{
          payment_attempt_id: Ecto.UUID.t(),
          request_id: Ecto.UUID.t(),
          digital_approval: map() | nil,
          delivery: :physical | :digital,
          customer_confirmed?: boolean(),
          availability_confirmed?: boolean()
        }

  def valid?(%__MODULE__{customer_confirmed?: true, availability_confirmed?: true} = input) do
    valid_ids?(input) and
      case input.delivery do
        :physical -> is_nil(input.digital_approval)
        :digital -> is_map(input.digital_approval)
        _ -> false
      end
  end

  def valid?(_), do: false

  def valid_ids?(%__MODULE__{
        payment_attempt_id: attempt,
        request_id: request
      }) do
    is_binary(attempt) and is_binary(request) and
      match?({:ok, ^attempt}, Ecto.UUID.cast(attempt)) and
      match?({:ok, ^request}, Ecto.UUID.cast(request))
  end
end
