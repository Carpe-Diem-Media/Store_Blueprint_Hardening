defmodule Store.Payments.Providers.Paystack.Authorization do
  @moduledoc false

  alias Store.Payments.PaystackCredential

  @derive {Inspect, only: []}
  defstruct [:provider_customer_ref, :provider_payment_method_ref, :provider_customer_email]

  @type t :: %__MODULE__{
          provider_customer_ref: String.t(),
          provider_payment_method_ref: String.t(),
          provider_customer_email: String.t()
        }

  # The caller must first validate the verified transaction's identity and successful outcome.
  @spec from_verification(term()) :: {:ok, t()} | :error
  def from_verification(%{
        "channel" => "card",
        "authorization" =>
          %{
            "channel" => "card",
            "reusable" => true,
            "authorization_code" => authorization_code
          } = authorization,
        "customer" => %{"customer_code" => customer_code, "email" => email}
      }) do
    if valid_codes?(customer_code, authorization_code) and
         is_binary(email) and String.valid?(email) and String.trim(email) != "" and
         Map.get(authorization, "email") in [nil, email] do
      {:ok,
       %__MODULE__{
         provider_customer_ref: customer_code,
         provider_payment_method_ref: authorization_code,
         provider_customer_email: email
       }}
    else
      :error
    end
  end

  def from_verification(_data), do: :error

  # A subsequent revocation can remove future reuse without changing the
  # identity of a payment that already reached Paystack.
  def matches_payment?(
        %{
          "channel" => "card",
          "authorization" => %{"channel" => "card", "authorization_code" => method},
          "customer" => %{"customer_code" => customer}
        },
        %{provider_customer_ref: customer, provider_payment_method_ref: expected}
      ) do
    valid_codes?(customer, method) and
      (expected == method or expected == PaystackCredential.method_ref(method))
  end

  def matches_payment?(_, _), do: false

  defp valid_codes?(customer, method) do
    valid_code?(method, ~r/\AAUTH_[a-zA-Z0-9_]+\z/) and
      valid_code?(customer, ~r/\ACUS_[a-zA-Z0-9_]+\z/)
  end

  defp valid_code?(code, pattern) when is_binary(code), do: Regex.match?(pattern, code)
  defp valid_code?(_code, _pattern), do: false
end
