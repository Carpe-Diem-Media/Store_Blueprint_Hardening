defmodule Store.Payments.Providers.Paystack.AuthorizationTest do
  use ExUnit.Case, async: true

  alias Store.Payments.Providers.Paystack.Authorization

  defp verification do
    %{
      "channel" => "card",
      "authorization" => %{
        "channel" => "card",
        "reusable" => true,
        "authorization_code" => "AUTH_test_123"
      },
      "customer" => %{"customer_code" => "CUS_test123", "email" => "Original@Example.com"}
    }
  end

  test "extracts only the reusable authorization and original customer identity" do
    data = put_in(verification(), ["authorization", "email"], "Original@Example.com")

    assert {:ok, authorization} = Authorization.from_verification(data)
    assert authorization.provider_customer_ref == "CUS_test123"
    assert authorization.provider_payment_method_ref == "AUTH_test_123"
    assert authorization.provider_customer_email == "Original@Example.com"
    refute inspect(authorization) =~ "CUS_test123"
    refute inspect(authorization) =~ "AUTH_test_123"
    refute inspect(authorization) =~ "Original@Example.com"
  end

  test "accepts absent or null authorization email" do
    assert {:ok, _} = Authorization.from_verification(verification())

    assert {:ok, _} =
             Authorization.from_verification(
               put_in(verification(), ["authorization", "email"], nil)
             )
  end

  test "rejects conflicting authorization email and unsupported payment channels" do
    for data <- [
          put_in(verification(), ["authorization", "email"], "other@example.com"),
          put_in(verification(), ["channel"], "bank"),
          put_in(verification(), ["authorization", "channel"], "bank"),
          put_in(verification(), ["authorization", "reusable"], false),
          put_in(verification(), ["authorization", "reusable"], "true")
        ] do
      assert :error = Authorization.from_verification(data)
    end
  end

  test "rejects missing and malformed identity fields" do
    for data <- [
          nil,
          %{},
          put_in(verification(), ["authorization"], nil),
          put_in(verification(), ["customer"], nil),
          put_in(verification(), ["authorization", "authorization_code"], "AUTH_"),
          put_in(verification(), ["authorization", "authorization_code"], "AUTH_bad code"),
          put_in(verification(), ["authorization", "authorization_code"], nil),
          put_in(verification(), ["customer", "customer_code"], "CUS_"),
          put_in(verification(), ["customer", "customer_code"], "CUS_bad/code"),
          put_in(verification(), ["customer", "email"], " "),
          put_in(verification(), ["customer", "email"], nil)
        ] do
      assert :error = Authorization.from_verification(data)
    end
  end
end
