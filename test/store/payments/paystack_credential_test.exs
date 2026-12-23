defmodule Store.Payments.PaystackCredentialTest do
  use ExUnit.Case, async: false

  alias Store.Payments.PaystackCredential
  alias Store.Payments.Providers.Paystack.Authorization

  @user "018f2ab0-1111-7000-8000-000000000001"
  @other_user "018f2ab0-1111-7000-8000-000000000002"
  @intent "018f2ab0-1111-7000-8000-000000000003"
  @other_intent "018f2ab0-1111-7000-8000-000000000004"
  @key :binary.copy(<<1>>, 32)

  setup do
    original = Application.fetch_env(:store, :paystack_credential_key)
    Application.put_env(:store, :paystack_credential_key, @key)

    on_exit(fn ->
      case original do
        {:ok, value} -> Application.put_env(:store, :paystack_credential_key, value)
        :error -> Application.delete_env(:store, :paystack_credential_key)
      end
    end)

    :ok
  end

  defp authorization do
    %Authorization{
      provider_customer_ref: "CUS_fixture",
      provider_payment_method_ref: "AUTH_fixture",
      provider_customer_email: "fixture@example.invalid"
    }
  end

  test "round trips without exposing credential fields" do
    assert {:ok, encrypted} = PaystackCredential.seal(authorization(), @user, @intent)
    refute encrypted =~ "AUTH_fixture"
    refute encrypted =~ "fixture@example.invalid"
    assert {:ok, result} = PaystackCredential.open(encrypted, @user, @intent)
    assert result == authorization()
  end

  test "rejects a different owner or intent and a tampered token" do
    assert {:ok, encrypted} = PaystackCredential.seal(authorization(), @user, @intent)
    assert :error = PaystackCredential.open(encrypted, @other_user, @intent)
    assert :error = PaystackCredential.open(encrypted, @user, @other_intent)
    assert :error = PaystackCredential.open(encrypted <> "A", @user, @intent)
    assert :error = PaystackCredential.open(encrypted, "invalid", @intent)
  end

  test "requires the dedicated 32-byte key" do
    assert {:ok, encrypted} = PaystackCredential.seal(authorization(), @user, @intent)

    for key <- [nil, "short", :binary.copy(<<2>>, 32)] do
      Application.put_env(:store, :paystack_credential_key, key)
      assert :error = PaystackCredential.open(encrypted, @user, @intent)

      if key in [nil, "short"],
        do: assert(:error = PaystackCredential.seal(authorization(), @user, @intent))
    end

    Application.delete_env(:store, :paystack_credential_key)
    assert :error = PaystackCredential.seal(authorization(), @user, @intent)
    assert :error = PaystackCredential.open(encrypted, @user, @intent)
  end

  test "method reference is a deterministic lowercase SHA-256 digest" do
    expected =
      "paystack-card-" <> Base.encode16(:crypto.hash(:sha256, "AUTH_fixture"), case: :lower)

    assert PaystackCredential.method_ref("AUTH_fixture") == expected
    refute PaystackCredential.method_ref("AUTH_other") == expected
  end
end
