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

  # Only snapshot the agreements displayed for this payment. Allocation checks
  # the complete set and the database clock again after inventory waits.
  def from_review(attempt, [first | _] = lines) do
    now = NaiveDateTime.utc_now()

    if Enum.all?(lines, fn line ->
         line.other_charge? == false and is_binary(line.input.supersedes_id) and
           NaiveDateTime.compare(line.current_start, now) != :lt
       end) do
      %__MODULE__{
        payment_attempt_id: attempt,
        request_id: Ash.UUIDv7.generate(),
        user_id: first.input.user_id,
        binding_id: first.input.binding_id,
        consent_ids: Enum.map(lines, & &1.input.supersedes_id)
      }
    end
  end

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
