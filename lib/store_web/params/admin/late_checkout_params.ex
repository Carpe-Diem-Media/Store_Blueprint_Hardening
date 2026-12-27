defmodule StoreWeb.Params.Admin.LateCheckoutParams do
  @moduledoc false
  alias Store.Payments.Inputs.{
    ReplaceLateCheckoutInput,
    ReplaceLateSubscriptionInput,
    ReserveLateRefundInput
  }

  alias Store.Payments.Queries.LateCheckoutQuery

  def query(params) when is_map(params) do
    with {:ok, ref} <- order_ref(Map.get(params, "order_ref")),
         {:ok, cursor} <- cursor(Map.get(params, "before_id")) do
      {:ok, %LateCheckoutQuery{order_ref: ref, before_id: cursor, limit: 26}}
    end
  end

  def consent(%{"starts_at" => <<minute::binary-size(16)>>} = params, input) do
    case DateTime.from_iso8601(minute <> ":00Z") do
      {:ok, start, 0} ->
        {:ok,
         %{
           input
           | starts_at: start,
             customer_confirmed?: params["customer_confirmed"] == "true",
             availability_confirmed?: params["availability_confirmed"] == "true",
             recurring_confirmed?: params["recurring_confirmed"] == "true",
             start_confirmed?: params["start_confirmed"] == "true"
         }}

      _ ->
        :error
    end
  end

  def consent(_, _), do: :error

  def subscription_approval(params, %ReplaceLateSubscriptionInput{} = input) do
    %{
      input
      | customer_confirmed?: params["final_customer_confirmed"] == "true",
        availability_confirmed?: params["final_availability_confirmed"] == "true"
    }
  end

  def digital_approval(
        %{
          "customer_confirmed" => "true",
          "availability_confirmed" => "true",
          "content_confirmed" => "true",
          "request_id" => key
        },
        %ReplaceLateCheckoutInput{delivery: :digital, request_id: key} = reviewed
      ) do
    {:ok, %{reviewed | customer_confirmed?: true, availability_confirmed?: true}}
  end

  def digital_approval(_, _), do: :error

  def replacement(params, row) do
    %ReplaceLateCheckoutInput{
      payment_attempt_id: row["payment_attempt_id"],
      request_id: row["replacement_request_id"],
      customer_confirmed?: params["customer_confirmed"] == "true",
      availability_confirmed?: params["availability_confirmed"] == "true"
    }
  end

  def reservation(%{"amount_minor" => value} = params, row)
      when is_binary(value) and byte_size(value) <= 19 do
    case Integer.parse(value) do
      {amount, ""} ->
        ReserveLateRefundInput.validate(%ReserveLateRefundInput{
          payment_attempt_id: row["payment_attempt_id"],
          request_id: row["request_id"],
          expected_available_minor: row["available_minor"],
          currency: row["currency"],
          amount_minor: amount,
          reason: params["reservation_reason"],
          submit?: params["submit_refund"] == "true",
          submission_integration_id: row["submission_integration_id"],
          customer_confirmed?: params["customer_confirmed"] == "true",
          confirmed?: params["confirmed"] == "true"
        })

      _ ->
        :error
    end
  end

  def reservation(_, _), do: :error

  defp order_ref(nil), do: {:ok, nil}

  defp order_ref(ref) when is_binary(ref) and byte_size(ref) <= 255 do
    case String.trim(ref) do
      "" -> {:ok, nil}
      value -> {:ok, value}
    end
  end

  defp order_ref(_), do: :error

  defp cursor(nil), do: {:ok, nil}

  defp cursor(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, ^value} -> {:ok, value}
      _ -> :error
    end
  end

  defp cursor(_), do: :error
end
