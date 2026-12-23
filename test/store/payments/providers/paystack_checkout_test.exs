defmodule Store.Payments.Providers.PaystackCheckoutTest do
  use ExUnit.Case, async: true

  alias Store.Payments.Providers.Paystack
  alias Store.Payments.Types.ProviderObservation
  alias Store.Support.Errors.Error

  @reference "checkout-018f4a1c7b2d7a918f0162e0a3c4b5d6"

  test "initializes hosted checkout using the durable reference and exact money" do
    opts =
      stub(fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/transaction/initialize"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer rk_test_fixture"]
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert Jason.decode!(body) == %{
                 "amount" => 1000,
                 "currency" => "ZAR",
                 "reference" => @reference,
                 "email" => "payer@example.test",
                 "channels" => ["card"],
                 "callback_url" => "http://localhost:4000/checkout/return?checkout_key=checkout"
               }

        reply(conn, 200, %{
          "status" => true,
          "data" => %{
            "reference" => @reference,
            "access_code" => "session-code",
            "authorization_url" => "https://checkout.paystack.com/session-code"
          }
        })
      end)

    assert {:ok, %{provider: :paystack, provider_checkout_url: url}} =
             Paystack.create_intent(checkout_attrs(), opts)

    assert url == "https://checkout.paystack.com/session-code"
  end

  test "rejects an initialization response for another reference and preserves duplicate handling" do
    for {http, body} <- [
          {200,
           %{
             "status" => true,
             "data" => %{
               "reference" => "other-reference",
               "access_code" => "session-code",
               "authorization_url" => "https://checkout.paystack.com/session-code"
             }
           }},
          {400, %{"status" => false, "code" => "duplicate_reference"}}
        ] do
      assert {:error, %Error{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
               Paystack.create_intent(checkout_attrs(), stub(&reply(&1, http, body)))
    end
  end

  test "rejects unsupported setup, missing email, invalid reference, and live credentials" do
    opts = stub(fn _ -> flunk("No provider request should run") end)

    for fields <- [
          %{checkout_mode: :setup},
          %{has_subscription_lines?: true},
          %{customer_email: nil},
          %{provider_request_reference: "unsafe/path"}
        ] do
      assert {:error, %Error{}} =
               Paystack.create_intent(Map.merge(checkout_attrs(), fields), opts)
    end

    assert {:error, %Error{code: "PAYMENT_PROVIDER_DISABLED"}} =
             Paystack.create_intent(
               checkout_attrs(),
               Keyword.put(opts, :restricted_key, "rk_live_fixture")
             )
  end

  test "observes an exact transaction reference without treating a decline as final" do
    for {status, code, gateway, outcome, finality} <- [
          {"success", "00", "approved", :authoritative_success, :authoritative_success},
          {"failed", "05", "do_not_honor", :failure_observation, :non_terminal},
          {"ongoing", nil, nil, :unresolved, :non_terminal}
        ] do
      opts =
        stub(fn conn ->
          assert conn.method == "GET"
          assert conn.request_path == "/transaction/verify/#{@reference}"
          reply(conn, 200, transaction(status, code, gateway))
        end)

      assert {:ok, %ProviderObservation{} = observation} =
               Paystack.observe_payment(identity(), opts)

      assert observation.provider_reference == @reference
      assert observation.provider_transaction_id == "9007199254740993"
      assert observation.amount_minor == 1000
      assert observation.currency == "ZAR"
      assert observation.provider_environment == "test"
      assert observation.normalized_outcome == outcome
      assert Paystack.classify_payment_finality(observation) == finality
    end
  end

  test "rejects a verification result with the wrong reference or environment" do
    for field <- [%{"reference" => "another-reference"}, %{"domain" => "live"}] do
      body = update_in(transaction("success", "00", "approved")["data"], &Map.merge(&1, field))

      assert {:error, %Error{code: "PAYMENT_EVENT_UNVERIFIED"}} =
               Paystack.observe_payment(identity(), stub(&reply(&1, 200, body)))
    end
  end

  test "only the matching paid ZAR checkout yields a reusable authorization" do
    target = Map.put(checkout_attrs(), :provider_transaction_id, "9007199254740993")
    body = card_transaction()

    opts =
      stub(fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/transaction/verify/#{@reference}"
        reply(conn, 200, body)
      end)

    assert {:ok, authorization} = Paystack.verify_purchase_authorization(target, opts)
    assert authorization.provider_customer_ref == "CUS_fixture"
    assert authorization.provider_customer_email == target.customer_email
    assert authorization.provider_payment_method_ref == "AUTH_fixture"
    assert {:ok, observation} = Paystack.observe_payment(identity(), opts)
    refute inspect(observation) =~ "AUTH_fixture"
    refute inspect(observation) =~ target.customer_email

    for fields <- [
          %{"reference" => "another-checkout"},
          %{"domain" => "live"},
          %{"id" => 42},
          %{"amount" => 999},
          %{"currency" => "USD"},
          %{"status" => "pending"},
          %{"customer" => %{"email" => "other@example.test", "customer_code" => "CUS_fixture"}},
          %{"authorization" => Map.put(body["data"]["authorization"], "reusable", false)}
        ] do
      response = update_in(body, ["data"], &Map.merge(&1, fields))

      assert {:error, %Error{} = error} =
               Paystack.verify_purchase_authorization(target, stub(&reply(&1, 200, response)))

      refute inspect(error) =~ "AUTH_fixture"
      refute inspect(error) =~ target.customer_email
    end
  end

  test "authorization acquisition refuses renewal references or missing financial identity before HTTP" do
    opts = stub(fn _ -> flunk("unexpected request") end)
    target = Map.put(checkout_attrs(), :provider_transaction_id, "42")

    for fields <- [
          %{provider_transaction_id: nil},
          %{amount_minor: 0},
          %{currency: "USD"},
          %{provider_request_reference: String.replace(@reference, "checkout-", "renewal-")}
        ] do
      assert {:error, %Error{}} =
               Paystack.verify_purchase_authorization(Map.merge(target, fields), opts)
    end
  end

  test "a verified renewal must match the original card and customer even after revocation" do
    reference = String.replace(@reference, "checkout-", "renewal-")

    body =
      card_transaction()
      |> put_in(["data", "reference"], reference)
      |> put_in(["data", "authorization", "reusable"], false)

    opts =
      stub(fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/transaction/verify/#{reference}"
        reply(conn, 200, body)
      end)

    bound = %{
      provider_reference: reference,
      provider_reference_kind: :transaction_reference,
      provider_customer_ref: "CUS_fixture",
      provider_payment_method_ref: "AUTH_fixture"
    }

    assert {:ok, %{normalized_outcome: :authoritative_success} = observation} =
             Paystack.observe_payment(bound, opts)

    refute inspect(observation) =~ "AUTH_fixture"

    for mismatch <- [
          %{bound | provider_customer_ref: "CUS_other"},
          %{bound | provider_payment_method_ref: "AUTH_other"},
          Map.delete(bound, :provider_payment_method_ref)
        ] do
      assert {:error, %Error{code: "PAYMENT_EVENT_UNVERIFIED"}} =
               Paystack.observe_payment(mismatch, opts)
    end
  end

  defp card_transaction do
    update_in(
      transaction("success", "00", "approved"),
      ["data"],
      &Map.merge(&1, %{
        "channel" => "card",
        "customer" => %{"customer_code" => "CUS_fixture", "email" => "payer@example.test"},
        "authorization" => %{
          "channel" => "card",
          "reusable" => true,
          "authorization_code" => "AUTH_fixture"
        }
      })
    )
  end

  defp checkout_attrs do
    %{
      checkout_mode: :payment,
      amount_minor: 1000,
      currency: "ZAR",
      provider_request_reference: @reference,
      customer_email: "payer@example.test",
      return_url: "http://localhost:4000/checkout/return?checkout_key=checkout"
    }
  end

  defp identity do
    %{provider_reference: @reference, provider_reference_kind: :transaction_reference}
  end

  defp stub(plug), do: [restricted_key: "rk_test_fixture", request_options: [plug: plug]]

  defp reply(conn, status, body) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(status, Jason.encode!(body))
  end

  defp transaction(status, code, gateway) do
    %{
      "status" => true,
      "data" => %{
        "id" => 9_007_199_254_740_993,
        "reference" => @reference,
        "domain" => "test",
        "amount" => 1000,
        "currency" => "ZAR",
        "status" => status,
        "response_code" => code,
        "gateway_response_code" => gateway
      }
    }
  end
end
