defmodule Store.TestSupport.PaystackWebhookFixture do
  @moduledoc false
  use StoreWeb, :verified_routes

  def post_paystack(conn, raw_body, clock_offset \\ 0) do
    timestamp = Integer.to_string(System.system_time(:second) + clock_offset)
    signed = [timestamp, ".", raw_body]
    digest = :crypto.mac(:hmac, :sha512, "whsec_controller_fixture", signed)
    signature = "t=#{timestamp},v1=whk_fixture:" <> Base.encode16(digest, case: :lower)

    conn
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("paystack-signature", signature)
    |> Phoenix.ConnTest.dispatch(StoreWeb.Endpoint, :post, ~p"/api/webhooks/paystack", raw_body)
  end
end
