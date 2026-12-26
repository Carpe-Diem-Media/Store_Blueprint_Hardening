defmodule StoreWeb.AuthController do
  @moduledoc """
  Handles success and failure responses for AshAuthentication routes.
  """

  use StoreWeb, :controller
  use AshAuthentication.Phoenix.Controller

  def success(conn, activity, user, _token) do
    return_to = get_session(conn, :return_to) || ~p"/"

    message =
      case activity do
        {:confirm_new_user, :confirm} -> "Your email address has now been confirmed"
        {:password, :reset} -> "Your password has been reset"
        _ -> "You are now signed in"
      end

    conn
    |> clear_checkout_proofs(user)
    |> delete_session(:return_to)
    |> store_in_session(user)
    |> assign(:current_user, user)
    |> put_flash(:info, message)
    |> redirect(to: return_to)
  end

  # A session switch must also invalidate approvals on the previous user's open tabs.
  defp clear_checkout_proofs(conn, user) do
    previous = get_session(conn, :user_token)

    conn =
      if is_binary(previous) and previous != user.__metadata__[:token],
        do: revoke_session_tokens(conn, []),
        else: conn

    conn |> delete_session(:late_refund_step_up) |> delete_session(:late_replacement_step_up)
  end

  def failure(conn, _activity, _reason) do
    conn
    |> put_flash(:error, "Authentication failed")
    |> redirect(to: ~p"/sign-in")
  end

  def sign_out(conn, _params) do
    return_to = get_session(conn, :return_to) || ~p"/"

    conn
    |> revoke_session_tokens([])
    |> clear_session(:store)
    |> put_flash(:info, "You are now signed out")
    |> redirect(to: return_to)
  end
end
