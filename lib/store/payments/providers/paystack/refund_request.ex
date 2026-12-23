defmodule Store.Payments.Providers.Paystack.RefundRequest do
  @moduledoc """
  Frozen identifiers and approved amount for one Test Mode refund.
  The caller owns authorization and binding to the verified purchase.
  """

  alias Store.Support.Errors.Error
  alias Store.Support.ID.UUIDv7

  @enforce_keys [:refund_id, :transaction_id, :integration_id, :amount_minor, :currency]
  defstruct @enforce_keys ++ [provider_refund_id: nil]

  @statuses ~w(pending processing needs-attention processed failed)

  def payload(%__MODULE__{currency: "ZAR"} = request) do
    refund_id = request.refund_id

    with true <- positive?(request.transaction_id) and positive?(request.integration_id),
         true <- positive?(request.amount_minor),
         true <- is_nil(request.provider_refund_id) or positive?(request.provider_refund_id),
         {:ok, <<_::48, 7::4, _::12, 2::2, _::62>> = uuid} <- UUIDv7.decode(refund_id),
         ^refund_id <- UUIDv7.encode!(uuid) do
      {:ok,
       %{
         transaction: request.transaction_id,
         amount: request.amount_minor,
         currency: "ZAR",
         reference: "refund-" <> Base.encode16(uuid, case: :lower)
       }}
    else
      _ -> invalid()
    end
  end

  def payload(_), do: invalid()

  defp invalid, do: {:error, Error.new("VALIDATION_ERROR", "Invalid Paystack refund request")}
  defp positive?(value), do: is_integer(value) and value > 0

  # List Refunds returns the transaction ID directly. Never return provider
  # notes, payer details or the raw response to the caller.
  def observation(request, reference, response) do
    with {:ok, 200, %{"status" => true, "data" => [row], "meta" => %{"total" => 1}}} <- response,
         %{
           "domain" => "test",
           "currency" => "ZAR",
           "reference" => ^reference,
           "transaction" => transaction,
           "integration" => integration,
           "amount" => amount,
           "id" => id,
           "status" => status
         }
         when status in @statuses <- row,
         true <- transaction === request.transaction_id and integration === request.integration_id,
         true <- amount === request.amount_minor and positive?(id),
         true <- is_nil(request.provider_refund_id) or request.provider_refund_id === id do
      {:ok, %{provider_refund_id: id, reference: reference, status: status}}
    else
      _ ->
        {:error, Error.new("PAYMENT_OUTCOME_UNRESOLVED", "Paystack refund could not be verified")}
    end
  end
end
