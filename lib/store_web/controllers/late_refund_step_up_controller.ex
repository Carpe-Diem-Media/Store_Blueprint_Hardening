defmodule StoreWeb.LateRefundStepUpController do
  @moduledoc "Reauthenticate the signed-in administrator for late refund approval only."
  use StoreWeb, :controller

  alias Store.Accounts.LateRefundStepUp

  def create(conn, _params) do
    input = %LateRefundStepUp.Input{
      password: conn.body_params["password"],
      session_token: get_session(conn, :user_token)
    }

    conn = delete_session(conn, :late_refund_step_up)
    path = ~p"/admin/late-checkouts"

    case LateRefundStepUp.issue(conn.assigns.current_user, input) do
      {:ok, proof} ->
        conn
        |> put_session(:late_refund_step_up, proof)
        |> put_flash(:info, "Password confirmed. Review the charge before reserving a refund.")
        |> redirect(to: path)

      :limited ->
        conn |> put_resp_header("retry-after", "60") |> send_resp(429, "Try again in one minute.")

      :error ->
        conn
        |> put_flash(:error, "Password confirmation failed. Use your current account password.")
        |> redirect(to: path)
    end
  end
end
