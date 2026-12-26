defmodule StoreWeb.LateRefundStepUpController do
  @moduledoc "Reauthenticate the signed-in administrator for one late checkout purpose."
  use StoreWeb, :controller

  alias Store.Accounts.LateRefundStepUp

  def create(conn, _params) do
    confirm(
      conn,
      :late_refund_step_up,
      &LateRefundStepUp.issue/2,
      "Password confirmed. Review the charge before reserving a refund."
    )
  end

  def replacement(conn, _params) do
    confirm(
      conn,
      :late_replacement_step_up,
      &LateRefundStepUp.issue_replacement/2,
      "Password confirmed. Review the original order before creating a replacement."
    )
  end

  defp confirm(conn, key, issue, message) do
    input = %LateRefundStepUp.Input{
      password: conn.body_params["password"],
      session_token: get_session(conn, :user_token)
    }

    conn = delete_session(conn, key)
    path = ~p"/admin/late-checkouts"

    case issue.(conn.assigns.current_user, input) do
      {:ok, proof} ->
        conn
        |> put_session(key, proof)
        |> put_flash(:info, message)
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
