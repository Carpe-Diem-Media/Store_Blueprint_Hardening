defmodule Store.Payments.PaystackCredential do
  @moduledoc false

  alias Plug.Crypto.MessageEncryptor
  alias Store.Payments.Providers.Paystack.Authorization

  @aad_prefix "store:paystack:test:credential:v1:"

  @spec seal(Authorization.t(), String.t(), String.t()) :: {:ok, binary()} | :error
  def seal(%Authorization{} = authorization, user_id, payment_intent_id) do
    with {:ok, aad} <- context(user_id, payment_intent_id) do
      encrypt(authorization, aad)
    end
  end

  def seal(_, _, _), do: :error

  defp encrypt(authorization, aad) do
    with {:ok, key} <- key(),
         {:ok, payload} <- encode(authorization) do
      {:ok, MessageEncryptor.encrypt(payload, aad, key, "")}
    end
  end

  @spec open(binary(), String.t(), String.t()) :: {:ok, Authorization.t()} | :error
  def open("XCP." <> _ = encrypted, user_id, payment_intent_id) do
    with {:ok, aad} <- context(user_id, payment_intent_id) do
      decrypt(encrypted, aad)
    end
  end

  def open(_, _, _), do: :error

  def seal_late(%Authorization{} = authorization, owner, intent, transaction) do
    with {:ok, aad} <- context(owner, intent) do
      encrypt(authorization, "late:" <> aad <> transaction)
    end
  end

  def open_late("XCP." <> _ = encrypted, owner, intent, transaction) do
    with {:ok, aad} <- context(owner, intent) do
      decrypt(encrypted, "late:" <> aad <> transaction)
    end
  end

  def open_late(_, _, _, _), do: :error

  defp decrypt(encrypted, aad) do
    with {:ok, key} <- key(),
         {:ok, payload} <- MessageEncryptor.decrypt(encrypted, aad, key, ""),
         {:ok, fields} <- Jason.decode(payload),
         {:ok, authorization} <- decode(fields) do
      {:ok, authorization}
    else
      _ -> :error
    end
  end

  @spec method_ref(binary()) :: String.t()
  def method_ref(authorization_code) when is_binary(authorization_code) do
    "paystack-card-" <> Base.encode16(:crypto.hash(:sha256, authorization_code), case: :lower)
  end

  def seal_email(email, user_id, intent_id) when is_binary(email) and email != "" do
    with {:ok, key} <- key(), {:ok, aad} <- context(user_id, intent_id) do
      {:ok, MessageEncryptor.encrypt(email, "payer:" <> aad, key, "")}
    end
  end

  def seal_email(_, _, _), do: :error

  def open_email("XCP." <> _ = encrypted, user_id, intent_id) do
    with {:ok, key} <- key(), {:ok, aad} <- context(user_id, intent_id) do
      MessageEncryptor.decrypt(encrypted, "payer:" <> aad, key, "")
    end
  end

  def open_email(_, _, _), do: :error

  defp key do
    case Application.get_env(:store, :paystack_credential_key) do
      key when is_binary(key) and byte_size(key) == 32 -> {:ok, key}
      _ -> :error
    end
  end

  defp context(user_id, payment_intent_id)
       when is_binary(user_id) and is_binary(payment_intent_id) do
    with {:ok, user} <- Ecto.UUID.dump(user_id),
         {:ok, intent} <- Ecto.UUID.dump(payment_intent_id) do
      {:ok, @aad_prefix <> user <> intent}
    end
  end

  defp context(_, _), do: :error

  defp encode(%Authorization{
         provider_customer_ref: customer,
         provider_payment_method_ref: method,
         provider_customer_email: email
       })
       when is_binary(customer) and is_binary(method) and is_binary(email) do
    case Jason.encode([customer, method, email]) do
      {:ok, payload} -> {:ok, payload}
      _ -> :error
    end
  end

  defp encode(_), do: :error

  defp decode([customer, method, email])
       when is_binary(customer) and is_binary(method) and is_binary(email) do
    {:ok,
     %Authorization{
       provider_customer_ref: customer,
       provider_payment_method_ref: method,
       provider_customer_email: email
     }}
  end

  defp decode(_), do: :error
end
