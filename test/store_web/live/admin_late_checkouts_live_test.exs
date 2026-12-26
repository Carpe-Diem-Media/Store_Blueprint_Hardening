defmodule StoreWeb.AdminLateCheckoutsLiveTest do
  use StoreWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias AshAuthentication.Plug.Helpers
  alias Store.TestFixtures
  alias StoreWeb.Params.Admin.LateCheckoutParams

  test "requires a staff session", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/admin/late-checkouts")
    customer = signed_in_user("customer")

    assert {:error, {:redirect, %{to: "/"}}} =
             live(session(conn, customer), ~p"/admin/late-checkouts")
  end

  for role <- [:admin, :super_admin, :support] do
    test "#{role} can discover and open the review queue", %{conn: conn} do
      user = signed_in_user(unquote(to_string(role)))
      TestFixtures.assign_role!(user, unquote(role))
      conn = session(conn, user)
      assert {:ok, account, _} = live(conn, ~p"/account")
      assert has_element?(account, "#account-link-late-checkouts")
      assert {:ok, view, _} = live(conn, ~p"/admin/late-checkouts")
      assert has_element?(view, "#late-checkout-filter")
      assert has_element?(view, "#late-checkout-empty")
    end
  end

  test "rejects malformed filter and cursor without crashing", %{conn: conn} do
    user = signed_in_user("support")
    TestFixtures.assign_role!(user, :support)
    conn = session(conn, user)
    assert {:ok, view, _} = live(conn, "/admin/late-checkouts?before_id=invalid")
    assert has_element?(view, "#late-checkout-error")
    assert {:ok, view, _} = live(conn, "/admin/late-checkouts?order_ref%5B%5D=x")
    assert has_element?(view, "#late-checkout-error")
  end

  test "builds bounded filtered cursor queries" do
    id = Ecto.UUID.generate()
    assert {:ok, query} = LateCheckoutParams.query(%{"order_ref" => " ORD-1 ", "before_id" => id})
    assert %{order_ref: "ORD-1", before_id: ^id, limit: 26} = query
    assert :error = LateCheckoutParams.query(%{"before_id" => "bad"})
    assert :error = LateCheckoutParams.query(%{"order_ref" => %{}})
  end

  defp signed_in_user(prefix) do
    email = TestFixtures.unique_email(prefix)
    TestFixtures.register_user!(email: email)
    TestFixtures.sign_in_user!(email)
  end

  defp session(conn, user), do: conn |> init_test_session(%{}) |> Helpers.store_in_session(user)
end
