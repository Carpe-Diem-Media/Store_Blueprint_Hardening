defmodule Store.Payments.Inputs.ReserveLateRefundInput do
  @moduledoc "One explicit reservation against a single verified, unapplied checkout charge."

  alias Store.Support.Errors.Error

  defstruct [
    :payment_attempt_id,
    :request_id,
    :amount_minor,
    :currency,
    :expected_available_minor,
    :reason,
    :customer_confirmed?,
    :confirmed?
  ]

  @type t :: %__MODULE__{
          payment_attempt_id: Ecto.UUID.t(),
          request_id: Ecto.UUID.t(),
          amount_minor: pos_integer(),
          currency: String.t(),
          expected_available_minor: pos_integer(),
          reason: String.t(),
          customer_confirmed?: boolean(),
          confirmed?: boolean()
        }

  def validate(
        %__MODULE__{
          payment_attempt_id: attempt,
          request_id: request,
          currency: "ZAR",
          amount_minor: amount,
          expected_available_minor: available,
          reason: reason,
          customer_confirmed?: true,
          confirmed?: true
        } = input
      )
      when is_integer(amount) and amount > 0 and is_integer(available) and available > 0 and
             is_binary(reason) and byte_size(reason) <= 2000 do
    with {:ok, ^attempt} <- Ecto.UUID.cast(attempt),
         {:ok, ^request} <- Ecto.UUID.cast(request),
         true <- String.valid?(reason) and not String.contains?(reason, <<0>>),
         trimmed = String.trim(reason),
         true <- trimmed != "" and length(String.codepoints(trimmed)) <= 500 do
      {:ok, %{input | reason: trimmed}}
    else
      _ -> invalid()
    end
  end

  def validate(_), do: invalid()

  defp invalid,
    do:
      {:error,
       Error.new(
         "VALIDATION_ERROR",
         "Enter a positive ZAR amount, a reason and both confirmations"
       )}
end
