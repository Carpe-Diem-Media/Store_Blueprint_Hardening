defmodule StoreWeb.LateRefundStepUpControllerTest do
  use StoreWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias AshAuthentication.Plug.Helpers
  alias Store.Payments.Facade
  alias Store.Repo
  alias Store.Support.Time
  alias Store.TestFixtures

  @path "/admin/late-checkouts/step-up"
  @queue "/admin/late-checkouts"
  @password "Fixture-Password123!"

  test "a password POST keeps the same login and scopes the proof to this refund session", %{
    conn: conn
  } do
    {admin, session} = staff(conn, :super_admin)

    response =
      post(session, @path, %{
        "password" => @password,
        "return_to" => "https://example.invalid",
        "step_up_at_mono_usec" => 0,
        "user_id" => Ash.UUIDv7.generate()
      })

    assert redirected_to(response) == @queue
    assert get_session(response, :user_token) == get_session(session, :user_token)
    refute get_session(response, :step_up_at_mono_usec)
    proof = get_session(response, :late_refund_step_up)
    assert proof.user_id == admin.id
    assert Time.within_window_usec?(proof.step_up_at_mono_usec, Time.minutes_to_usec(15))
    refute response.resp_body =~ @password
    assert :ok = Facade.late_refund_access_for_admin(admin, %{late_refund_step_up: proof})

    for invalid <- [
          %{proof | clock_id: "another-runtime"},
          %{proof | step_up_at_mono_usec: Time.now_mono_usec() - Time.minutes_to_usec(16)},
          %{proof | step_up_at_mono_usec: Time.now_mono_usec() + Time.minutes_to_usec(1)}
        ] do
      assert {:error, %{code: "STEP_UP_REQUIRED"}} =
               Facade.late_refund_access_for_admin(admin, %{late_refund_step_up: invalid})
    end

    {other, _} = staff(conn, :admin)

    for user <- [other, TestFixtures.sign_in_user!(to_string(admin.email), @password)] do
      copied =
        conn
        |> init_test_session(%{})
        |> Helpers.store_in_session(user)
        |> put_session(:late_refund_step_up, proof)

      {:ok, view, _} = live(copied, @queue)
      assert has_element?(view, "#refund-step-up")
    end

    Repo.query!("UPDATE role_assignments SET role = 'support' WHERE user_id = $1::text::uuid", [
      admin.id
    ])

    assert {:error, %{code: "FORBIDDEN"}} =
             Facade.late_refund_access_for_admin(admin, %{late_refund_step_up: proof})
  end

  test "requires CSRF and a valid password for the authenticated administrator", %{conn: conn} do
    {admin, session} = staff(conn, :admin)

    assert_error_sent 403, fn ->
      session
      |> put_private(:plug_skip_csrf_protection, false)
      |> post(@path, %{"password" => @password})
    end

    {_, support} = staff(conn, :support)

    for {client, params} <- [
          {conn, %{"password" => @password}},
          {support, %{"password" => @password}},
          {session,
           %{
             "password" => "wrong",
             "user_id" => admin.id,
             "step_up_at_mono_usec" => Time.now_mono_usec()
           }},
          {session, %{}},
          {session, %{"password" => ["invalid"]}}
        ] do
      response = post(client, @path, params)
      refute get_session(response, :late_refund_step_up)
      refute response.resp_body =~ @password
    end

    Repo.query!("UPDATE users SET hashed_password = NULL WHERE id = $1::text::uuid", [admin.id])
    refute get_session(post(session, @path, %{"password" => @password}), :late_refund_step_up)
  end

  defmodule DenyAttempts do
    def check(:late_refund_password, id, 5, 60, []) do
      send(self(), {:limited, id})
      {:ok, %{decision: :deny}}
    end

    def check(:admin, _, _, _, _), do: {:ok, %{decision: :allow}}
  end

  test "limits attempts by authenticated account even with a correct password", %{conn: conn} do
    {admin, session} = staff(conn, :admin)
    original = Application.fetch_env!(:store, :rate_limit)
    on_exit(fn -> Application.put_env(:store, :rate_limit, original) end)
    Application.put_env(:store, :rate_limit, Keyword.put(original, :backend, DenyAttempts))
    id = admin.id

    for path <- [@path, "/admin/late-checkouts/replacement-step-up"] do
      response = post(session, path, %{"password" => @password})
      assert response.status == 429
      refute get_session(response, :late_refund_step_up)
      refute get_session(response, :late_replacement_step_up)
      assert_received {:limited, ^id}
    end
  end

  defp staff(conn, role) do
    user = TestFixtures.register_user!(password: @password)
    TestFixtures.assign_role!(user, role)
    {user, conn |> init_test_session(%{}) |> Helpers.store_in_session(user)}
  end
end
