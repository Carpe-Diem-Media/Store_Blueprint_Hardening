defmodule Store.Payments.Inputs.ReplaceLateSubscriptionInput do
  @moduledoc "One exact funding charge and the current consent IDs for all subscription lines."

  defstruct [
    :payment_attempt_id,
    :request_id,
    :user_id,
    :binding_id,
    :consent_ids,
    :customer_confirmed?,
    :availability_confirmed?
  ]

  @type t :: %__MODULE__{
          payment_attempt_id: Ecto.UUID.t(),
          request_id: Ecto.UUID.t(),
          user_id: Ecto.UUID.t(),
          binding_id: Ecto.UUID.t(),
          consent_ids: [Ecto.UUID.t()],
          customer_confirmed?: boolean(),
          availability_confirmed?: boolean()
        }

  def valid?(
        %__MODULE__{
          customer_confirmed?: true,
          availability_confirmed?: true,
          consent_ids: [_ | _] = ids
        } = input
      )
      when is_list(ids) do
    Enum.all?(
      [input.payment_attempt_id, input.request_id, input.user_id, input.binding_id | ids],
      fn id -> is_binary(id) and match?({:ok, ^id}, Ecto.UUID.cast(id)) end
    ) and
      length(ids) == MapSet.size(MapSet.new(ids))
  end

  def valid?(_), do: false
end
