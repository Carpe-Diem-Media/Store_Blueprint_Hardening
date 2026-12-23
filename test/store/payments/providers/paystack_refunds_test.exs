defmodule Store.Payments.Providers.PaystackRefundsTest do
  use ExUnit.Case, async: false

  alias Store.Payments.Providers.Paystack
  alias Store.Payments.Providers.Paystack.RefundRequest
  alias Store.Support.Errors.Error
  alias Store.Support.ID.UUIDv7

  @refund_id "018f4a1c-7b2d-7a91-8f01-62e0a3c4b5d6"
  @reference "refund-018f4a1c7b2d7a918f0162e0a3c4b5d6"

  defmodule TimeoutAdapter do
    def run(request) do
      send(self(), :refund_post)
      {request, %Mint.TransportError{reason: :timeout}}
    end
  end

  setup do
    keys = [:payments, :paystack_refund_test_mode]
    previous = Enum.map(keys, &{&1, Application.fetch_env(:store, &1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:store, key, value)
        {key, :error} -> Application.delete_env(:store, key)
      end)
    end)

    Application.put_env(:store, :payments, paystack: [restricted_key: "rk_test_fixture"])
    Application.put_env(:store, :paystack_refund_test_mode, true)
    :ok
  end

  test "submits explicit partial and full amounts once for every HTTP outcome" do
    for amount <- [2_500, 10_000], status <- [200, 400, 409, 302, 500] do
      request = %{refund_request() | amount_minor: amount}

      plug = fn conn ->
        send(self(), :refund_post)
        assert conn.method == "POST"
        assert conn.request_path == "/refund"
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        assert Jason.decode!(body) == %{
                 "transaction" => request.transaction_id,
                 "amount" => amount,
                 "currency" => "ZAR",
                 "reference" => @reference
               }

        conn
        |> Plug.Conn.put_resp_header("location", "https://example.test/")
        |> Plug.Conn.send_resp(status, "response")
      end

      assert {:ok, :verify_by_reference} = Paystack.submit_refund(request, request_options(plug))
      assert_received :refund_post
      refute_received :refund_post
    end
  end

  test "transport timeout remains ambiguous and is not retried" do
    assert {:ok, :verify_by_reference} =
             Paystack.submit_refund(refund_request(), request_options: [adapter: TimeoutAdapter])

    assert_received :refund_post
    refute_received :refund_post
  end

  test "lookup accepts documented statuses and returns only verified fields" do
    for status <- ["processed", "failed", "pending", "processing", "needs-attention"],
        provider_id <- [nil, 123] do
      request = %{refund_request() | provider_refund_id: provider_id}
      row = refund_row() |> Map.put("status", status) |> Map.put("customer_note", "private")

      plug = fn conn ->
        assert conn.method == "GET"
        assert conn.request_path == "/refund"
        assert Plug.Conn.fetch_query_params(conn).query_params == %{"reference" => @reference}
        json_response(conn, %{"status" => true, "data" => [row], "meta" => %{"total" => 1}})
      end

      assert {:ok, result} = Paystack.lookup_refund(request, request_options(plug))
      assert result == %{provider_refund_id: 123, status: status, reference: @reference}
    end
  end

  test "lookup rejects empty, ambiguous and mismatched evidence" do
    row = refund_row()

    responses = [
      %{"status" => true, "data" => [], "meta" => %{"total" => 0}},
      %{"status" => true, "data" => [row, row], "meta" => %{"total" => 2}},
      %{"status" => true, "data" => [row], "meta" => %{"total" => 2}},
      %{"status" => true, "data" => [row]},
      %{"status" => false, "data" => [row], "meta" => %{"total" => 1}}
    ]

    mismatches = [
      {"id", 124},
      {"id", "123"},
      {"transaction", 999},
      {"integration", 999},
      {"reference", "refund-other"},
      {"domain", "live"},
      {"amount", 1},
      {"currency", "USD"},
      {"status", "unknown"}
    ]

    responses =
      responses ++
        Enum.map(mismatches, fn {key, value} ->
          %{"status" => true, "data" => [Map.put(row, key, value)], "meta" => %{"total" => 1}}
        end)

    for response <- responses do
      plug = fn conn -> json_response(conn, response) end

      assert {:error, %Error{}} =
               Paystack.lookup_refund(
                 %{refund_request() | provider_refund_id: 123},
                 request_options(plug)
               )
    end
  end

  test "disabled gates and invalid requests never reach the transport" do
    opts = request_options(fn _ -> flunk("unexpected provider request") end)
    request = refund_request()

    for {key, value} <- [
          {:paystack_refund_test_mode, false},
          {:payments, [paystack: [restricted_key: nil]]},
          {:payments, [paystack: [restricted_key: "rk_live_fixture"]]},
          {:payments, [paystack: [restricted_key: "rk_test_"]]}
        ] do
      Application.put_env(:store, key, value)
      assert {:error, %Error{}} = Paystack.submit_refund(request, opts)
      assert {:error, %Error{}} = Paystack.lookup_refund(request, opts)
      Application.put_env(:store, :payments, paystack: [restricted_key: "rk_test_fixture"])
      Application.put_env(:store, :paystack_refund_test_mode, true)
    end

    for invalid <- [
          %{refund_id: "bad"},
          %{refund_id: String.upcase(@refund_id)},
          %{refund_id: UUIDv7.decode!(@refund_id)},
          %{refund_id: String.replace(@refund_id, "-7a91-", "-4a91-")},
          %{refund_id: String.replace(@refund_id, "-8f01-", "-cf01-")},
          %{transaction_id: 0},
          %{integration_id: 0},
          %{amount_minor: 0},
          %{currency: "USD"},
          %{provider_refund_id: 0}
        ] do
      invalid_request = struct(request, invalid)
      assert {:error, %Error{}} = Paystack.submit_refund(invalid_request, opts)
      assert {:error, %Error{}} = Paystack.lookup_refund(invalid_request, opts)
    end
  end

  defp request_options(plug),
    do: [request_options: [plug: plug, retry: :transient, redirect: true]]

  defp refund_request do
    %RefundRequest{
      refund_id: @refund_id,
      transaction_id: 1641,
      integration_id: 100_982,
      amount_minor: 10_000,
      currency: "ZAR",
      provider_refund_id: nil
    }
  end

  defp refund_row do
    %{
      "id" => 123,
      "transaction" => 1641,
      "integration" => 100_982,
      "reference" => @reference,
      "domain" => "test",
      "amount" => 10_000,
      "currency" => "ZAR",
      "status" => "processed"
    }
  end

  defp json_response(conn, response) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(response))
  end
end
