defmodule StoreWeb.CartCheckoutLiveTest do
  use StoreWeb.ConnCase, async: false

  import Ash.Expr
  require Ash.Query
  import Phoenix.LiveViewTest

  alias AshAuthentication.Plug.Helpers
  alias Store.Carts.Facade, as: CartsFacade
  alias Store.Carts.Inputs.CartItemInput
  alias Store.Carts.Queries.CartLoadQuery
  alias Store.Catalog.InventoryItem
  alias Store.Checkout
  alias Store.Checkout.Inputs.{CheckoutFinalizeInput, CheckoutShippingInput, CheckoutStartInput}
  alias Store.Orders
  alias Store.Orders.Order
  alias Store.Payments
  alias Store.Payments.Facade, as: PaymentsFacade
  alias Store.Payments.Inputs.{CreateIntentForOrderInput, ObservePaymentIntentInput}
  alias Store.Payments.Inputs.{ReplaceLateCheckoutInput, ReserveLateRefundInput}
  alias Store.Payments.PaymentIntent
  alias Store.Payments.Queries.LateCheckoutQuery
  alias Store.Pricing.TaxRate
  alias Store.Repo
  alias Store.Shipping.Facade, as: ShippingFacade
  alias Store.Shipping.Inputs.QuoteRequest
  alias Store.Shipping.{ShippingMethod, ShippingRateRule, ShippingZone}
  alias Store.TestFixtures
  alias Store.TestSupport.StripeAPIStub

  setup do
    previous = Application.get_env(:store, :live_warm_load_jitter_ms)
    Application.put_env(:store, :live_warm_load_jitter_ms, {0, 0})

    on_exit(fn ->
      Application.put_env(:store, :live_warm_load_jitter_ms, previous)
    end)

    :ok
  end

  test "guest can view/update/remove cart lines", %{conn: conn} do
    %{title: title, variant_id: variant_id} = published_product_fixture()
    token = Ash.UUIDv7.generate()
    conn = with_cart_token(conn, token)

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 2})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(nil, token, add_input)

    {:ok, cart_view, _html} = live(conn, ~p"/cart")
    html = render_until(cart_view, title)
    assert html =~ title

    cart_view
    |> element("form[phx-submit='update_qty']")
    |> render_submit(%{"variant_id" => variant_id, "qty" => "4"})

    assert {:ok, query} = CartLoadQuery.new(%{"include_items" => true})
    assert {:ok, cart_view_after_update} = CartsFacade.get_cart_view_for_user(nil, token, query)
    assert [%{qty: 4}] = Enum.filter(cart_view_after_update.items, &(&1.variant_id == variant_id))

    cart_view
    |> element("#remove-#{variant_id}")
    |> render_click()

    assert render(cart_view) =~ "Your cart is empty."
  end

  test "start checkout redirects to checkout page with checkout_key", %{conn: conn} do
    %{variant_id: variant_id} = published_product_fixture()
    token = Ash.UUIDv7.generate()
    conn = with_cart_token(conn, token)

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 2})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(nil, token, add_input)

    {:ok, cart_view, _html} = live(conn, ~p"/cart")
    _ = render_until(cart_view, "Start Checkout")
    cart_view |> element("#start-checkout") |> render_click()

    {redirect_path, _flash} = assert_redirect(cart_view)
    assert String.starts_with?(redirect_path, "/checkout?checkout_key=")

    %URI{query: query} = URI.parse(redirect_path)
    %{"checkout_key" => checkout_key} = URI.decode_query(query || "")
    assert {:error, denied} = Checkout.get_draft_for_user(nil, checkout_key)
    assert denied.code == "NOT_FOUND"
    assert {:ok, _draft} = Checkout.get_draft_for_user(%{cart_token: token}, checkout_key)
  end

  test "/cart static pass emits zero-query mount telemetry", %{conn: conn} do
    %{variant_id: variant_id} = published_product_fixture()
    token = Ash.UUIDv7.generate()
    conn = with_cart_token(conn, token)
    parent = self()
    handler = {__MODULE__, :cart_mount, System.unique_integer([:positive])}

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 1})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(nil, token, add_input)

    :telemetry.attach(
      handler,
      [:store, :cart_live, :mount],
      fn _event, measurements, metadata, pid ->
        send(pid, {:cart_mount, measurements, metadata})
      end,
      parent
    )

    try do
      {:ok, view, _html} = live(conn, ~p"/cart")
      _ = render_until(view, "Start Checkout")

      assert_receive {:cart_mount, measurements, %{phase: :static} = metadata}
      assert measurements.query_count == 0
      assert metadata.result == :ok

      assert_receive {:cart_mount, measurements, %{phase: :live} = metadata}
      assert is_integer(measurements.query_count)
      assert metadata.result == :ok
    after
      :telemetry.detach(handler)
    end
  end

  test "/checkout renders phase 21 flow keyed by checkout_key", %{conn: conn} do
    %{variant_id: variant_id} = published_product_fixture()
    token = Ash.UUIDv7.generate()
    conn = with_cart_token(conn, token)

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 1})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(nil, token, add_input)

    assert {:ok, start_input} = CheckoutStartInput.new(%{})
    assert {:ok, start_result} = Checkout.start_from_cart(nil, token, start_input)

    {:ok, view, _html} = live(conn, "/checkout?checkout_key=#{start_result.checkout_key}")
    html = render_until(view, "Continue To Payment")

    assert html =~ "Review shipping, finalize totals, then continue to payment."
    assert html =~ "Save Shipping"
    assert html =~ "Finalize Totals"
    assert html =~ "Continue To Payment"
  end

  test "PAY-INV-005: a forged Paystack return cannot start or settle payment", %{conn: conn} do
    %{variant_id: variant_id} = published_product_fixture()
    token = Ash.UUIDv7.generate()
    conn = with_cart_token(conn, token)

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 1})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(nil, token, add_input)

    assert {:ok, start_input} = CheckoutStartInput.new(%{})
    assert {:ok, start_result} = Checkout.start_from_cart(nil, token, start_input)

    configure_purchase_provider!(:paystack, [:paystack])
    reference = "checkout-" <> String.replace(start_result.order_id, "-", "")

    {:ok, view, _html} =
      live(
        conn,
        "/checkout/return?checkout_key=#{start_result.checkout_key}&reference=#{reference}&status=success"
      )

    html = render_until(view, "Payment return received.")

    assert html =~ "Payment return received. This page is read-only"
    refute has_element?(view, "#pay-now")

    assert render_click(view, "create_payment_intent", %{"provider" => "paystack"}) =~
             "Payment return received. This page is read-only"

    assert {:ok, [order]} =
             Order
             |> Ash.Query.filter(expr(id == ^start_result.order_id))
             |> Ash.read(domain: Store.Orders, authorize?: false)

    assert order.state == :pending_payment
    assert Repo.get_by(PaymentIntent, order_id: start_result.order_id) == nil
  end

  test "checkout live shows explicit out-of-stock message on finalize failure", %{conn: conn} do
    checkout = setup_checkout_with_shipping!()
    conn = with_cart_token(conn, checkout.token)

    inventory = Repo.get_by!(InventoryItem, variant_id: checkout.variant_id)

    assert {:ok, _updated_inventory} =
             inventory
             |> Ash.Changeset.for_update(
               :set_on_hand,
               %{stock_on_hand: 0, allow_oversell: false},
               context: %{system?: true}
             )
             |> Ash.update(domain: Store.Catalog, authorize?: false, context: %{system?: true})

    {:ok, view, _html} = live(conn, "/checkout?checkout_key=#{checkout.checkout_key}")
    _html = render_until(view, "Finalize Totals")

    view
    |> element("#finalize-totals")
    |> render_click()

    assert render(view) =~
             "One or more items are no longer available. Review your cart and try again."
  end

  test "two checkout tabs use the configured Paystack gateway and reuse the redirect", %{
    conn: conn
  } do
    buyer = TestFixtures.register_user!(email: TestFixtures.unique_email("paystack_live_buyer"))
    checkout = setup_checkout_with_shipping!(buyer, {"ZA", "WC", "8001", "ZAR"})
    reference = "checkout-" <> String.replace(checkout.order_id, "-", "")
    url = "https://checkout.paystack.com/test-liveview"
    test_pid = self()

    plug = fn %{method: "POST", request_path: "/transaction/initialize"} = conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      assert %{"currency" => "ZAR", "reference" => ^reference} = Jason.decode!(body)
      send(test_pid, {:paystack_initialized, reference})

      Plug.Conn.send_resp(
        Plug.Conn.put_resp_content_type(conn, "application/json"),
        200,
        Jason.encode!(%{
          "status" => true,
          "data" => %{
            "reference" => reference,
            "authorization_url" => url,
            "access_code" => "test-liveview"
          }
        })
      )
    end

    configure_purchase_provider!(:paystack, [:stripe, :paystack],
      paystack: [restricted_key: "rk_test_fixture", request_options: [plug: plug]]
    )

    conn = conn |> with_cart_token(checkout.token) |> Helpers.store_in_session(buyer)
    {:ok, view, _html} = live(conn, "/checkout?checkout_key=#{checkout.checkout_key}")
    _html = render_until(view, "Finalize Totals")
    assert view |> element("#finalize-totals") |> render_click() =~ "Totals finalized"

    {:ok, other_tab, _html} = live(conn, "/checkout?checkout_key=#{checkout.checkout_key}")
    _html = render_until(other_tab, "Continue To Payment")

    assert {:error, {:redirect, %{to: ^url}}} =
             view |> element("#pay-now") |> render_click(%{"provider" => "stripe"})

    assert_receive {:paystack_initialized, ^reference}

    assert {:error, {:redirect, %{to: ^url}}} =
             other_tab |> element("#pay-now") |> render_click()

    refute_received {:paystack_initialized, _}

    assert %PaymentIntent{provider: :paystack, provider_request_reference: ^reference} =
             Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
  end

  test "checkout Pay still starts Stripe checkout when Stripe is configured",
       %{conn: conn} = context do
    StripeAPIStub.setup_default(context)
    configure_purchase_provider!(:stripe, [:stripe])
    checkout = setup_checkout_with_shipping!()
    conn = with_cart_token(conn, checkout.token)
    {:ok, view, _html} = live(conn, "/checkout?checkout_key=#{checkout.checkout_key}")
    _html = render_until(view, "Finalize Totals")
    assert view |> element("#finalize-totals") |> render_click() =~ "Totals finalized"

    assert {:error, {:redirect, %{to: "https://checkout.stripe.test/session/" <> _}}} =
             view |> element("#pay-now") |> render_click()

    assert %PaymentIntent{provider: :stripe} =
             Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
  end

  test "digital checkout collects billing location and never renders shipping controls", %{
    conn: conn
  } do
    buyer = TestFixtures.register_user!(email: TestFixtures.unique_email("digital_buyer"))
    %{variant_id: variant_id} = published_product_fixture("ZAR", :digital)
    create_pricing_rules!("ZA", "WC", "ZAR")
    token = Ash.UUIDv7.generate()
    {:ok, add} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 1})
    assert {:ok, _} = CartsFacade.add_item_for_user(buyer, token, add)
    {:ok, start} = CheckoutStartInput.new(%{})
    assert {:ok, checkout} = Checkout.start_from_cart(buyer, token, start)

    conn = conn |> with_cart_token(token) |> Helpers.store_in_session(buyer)
    {:ok, view, _html} = live(conn, "/checkout?checkout_key=#{checkout.checkout_key}")
    _html = render_until(view, "Finalize Totals")

    refute has_element?(view, "form[phx-submit=set_shipping]")
    refute has_element?(view, "#checkout-shipping-total")
    assert has_element?(view, "#pay-now[disabled]")

    assert view
           |> form("#digital-billing", %{
             "billing_country_code" => "ZA",
             "billing_region_code" => "WC"
           })
           |> render_submit() =~ "ZAR 21.60"

    refute has_element?(view, "form[phx-submit=set_shipping]")
    refute has_element?(view, "#pay-now[disabled]")
  end

  test "checkout cannot start payment using a disabled default gateway", %{conn: conn} do
    checkout = setup_checkout_with_shipping!()
    configure_purchase_provider!(:paystack, [:stripe])
    conn = with_cart_token(conn, checkout.token)
    {:ok, view, _html} = live(conn, "/checkout?checkout_key=#{checkout.checkout_key}")
    _html = render_until(view, "Finalize Totals")
    assert view |> element("#finalize-totals") |> render_click() =~ "Totals finalized"
    assert has_element?(view, "#pay-now[disabled]")

    assert render_click(view, "create_payment_intent", %{"provider" => "stripe"}) =~
             "Payment is currently unavailable."

    assert Repo.get_by(PaymentIntent, order_id: checkout.order_id) == nil
  end

  test "/checkout static pass emits zero-query mount telemetry and expired pending checkout updates live",
       %{conn: conn} do
    parent = self()
    handler = {__MODULE__, :checkout_mount, System.unique_integer([:positive])}
    checkout = setup_checkout_with_shipping!()
    conn = with_cart_token(conn, checkout.token)

    order =
      Repo.get!(Order, checkout.order_id)
      |> Ash.Changeset.for_update(
        :begin_provider_setup,
        %{provider_setup_started_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)},
        context: %{system?: true}
      )
      |> Ash.update!(domain: Store.Orders, authorize?: false, context: %{system?: true})

    :telemetry.attach(
      handler,
      [:store, :checkout_live, :mount],
      fn _event, measurements, metadata, pid ->
        send(pid, {:checkout_mount, measurements, metadata})
      end,
      parent
    )

    try do
      {:ok, view, _html} = live(conn, "/checkout?checkout_key=#{checkout.checkout_key}")
      html = render_until(view, "Payment setup is already in progress for this order.")

      assert html =~ "Payment setup is already in progress for this order."

      assert_receive {:checkout_mount, measurements, %{phase: :static} = metadata}
      assert measurements.query_count == 0
      assert metadata.result == :ok

      assert_receive {:checkout_mount, measurements, %{phase: :live} = metadata}
      assert is_integer(measurements.query_count)
      assert metadata.result == :ok

      assert {:ok, %{swept_count: 1, order_ids: [id]}} =
               Orders.sweep_stale_pending_provider_setup(DateTime.add(DateTime.utc_now(), 61),
                 ttl_seconds: 60
               )

      assert id == order.id

      assert render_until(view, "This checkout expired before payment setup completed.") =~
               "This checkout expired before payment setup completed."

      assert has_element?(view, "a[href='/cart']", "Restart Checkout")
    after
      :telemetry.detach(handler)
    end
  end

  test "ordinary cancellation offers help without claiming payment or expiry", %{conn: conn} do
    {buyer, checkout, _} = interrupted_payment!()

    Repo.get!(Order, checkout.order_id)
    |> Ash.Changeset.for_update(:cancel, %{}, context: %{system?: true})
    |> Ash.update!(domain: Orders, authorize?: false, context: %{system?: true})

    session = conn |> with_cart_token(checkout.token) |> Helpers.store_in_session(buyer)

    for path <- [
          "/checkout/cancel?checkout_key=#{checkout.checkout_key}&status=success",
          "/account/orders/#{checkout.order_ref}"
        ] do
      {:ok, page, _} = live(session, path)
      html = render_until(page, "This order was cancelled")
      assert html =~ "This order was cancelled"
      assert html =~ "If you were charged"
      assert html =~ checkout.order_ref
      refute html =~ "Payment under review"
      refute html =~ "We received your payment"
      refute html =~ "expired"
      refute has_element?(page, "#pay-now")
    end
  end

  test "a verified charge after cancellation updates both open views and survives stale events",
       %{conn: conn} do
    {buyer, checkout, intent} = interrupted_payment!()
    session = conn |> with_cart_token(checkout.token) |> Helpers.store_in_session(buyer)
    path = "/checkout?checkout_key=#{checkout.checkout_key}"
    order_path = "/account/orders/#{checkout.order_ref}"
    {:ok, view, _} = live(session, path)
    {:ok, detail, _} = live(session, order_path)
    assert render_until(view, "Resume Payment") =~ "Resume Payment"

    assert {:ok, %{swept_count: 1}} =
             Orders.sweep_stale_pending_provider_setup(DateTime.add(DateTime.utc_now(), 61),
               ttl_seconds: 60
             )

    for page <- [view, detail] do
      html = render_until(page, "If you were charged")
      assert html =~ "If you were charged"
      refute html =~ "We received your payment"
    end

    verify_late!(intent)

    for page <- [view, detail] do
      assert_review(page, checkout, intent)

      for state <- [:pending_payment, :pending_provider_setup, :cancelled] do
        send(
          page.pid,
          {:order_state_changed, checkout.order_id, state, :pending_provider_setup_expired,
           DateTime.utc_now()}
        )
      end

      assert_review(page, checkout, intent)
    end

    {:ok, reloaded, html} = live(session, order_path)
    assert html =~ "Payment under review"
    assert_review(reloaded, checkout, intent)
    stranger = TestFixtures.register_user!(email: TestFixtures.unique_email("other_buyer"))

    assert {:ok, nil} =
             Orders.Facade.get_payment_status_for_user(stranger, %Orders.Queries.OrderShowQuery{
               id: checkout.order_id
             })

    assert {:error, _} = Checkout.get_payment_status_for_user(stranger, checkout.checkout_key)

    assert {:error, {:live_redirect, %{to: "/account"}}} =
             live(
               conn |> init_test_session(%{}) |> Helpers.store_in_session(stranger),
               order_path
             )
  end

  test "only the owner sees both linked references on detail, checkout and read-only callbacks",
       %{conn: conn} do
    {buyer, checkout, intent, admin, input} = replacement_case!()
    session = conn |> with_cart_token(checkout.token) |> Helpers.store_in_session(buyer)
    path = "/account/orders/#{checkout.order_ref}"
    checkout_path = "/checkout?checkout_key=#{checkout.checkout_key}"
    {:ok, detail, _} = live(session, path)
    {:ok, view, _} = live(session, checkout_path)
    for page <- [detail, view], do: assert_review(page, checkout, intent)

    replacement = replace_order!(admin, input)
    target = "/account/orders/#{replacement.order_ref}"
    assert replace_order!(admin, input).id == replacement.id

    for page <- [detail, view] do
      assert_replaced(page, target, intent)

      send(
        page.pid,
        {:order_state_changed, checkout.order_id, :pending_payment, :stale, DateTime.utc_now()}
      )

      assert_replaced(page, target, intent)
    end

    for uri <- [
          path,
          checkout_path,
          "/checkout/return?checkout_key=#{checkout.checkout_key}",
          "/checkout/cancel?checkout_key=#{checkout.checkout_key}"
        ] do
      {:ok, page, _} = live(session, uri)
      assert_replaced(page, target, intent)

      if String.starts_with?(uri, "/checkout") do
        assert render_click(page, "create_payment_intent", %{}) =~ "Replacement order created"
      end
    end

    {:ok, linked, html} = live(session, target)
    assert html =~ "View original order"
    assert has_element?(linked, "#linked-order[href='#{path}']", checkout.order_ref)
    refute_received :initialized
    stranger = TestFixtures.register_user!()
    assert {:ok, nil} = Orders.Facade.get_order_detail_for_user(stranger, replacement.order_ref)

    assert {:ok, %{linked_order_ref: nil}} =
             Orders.Facade.get_payment_status_for_user(
               admin,
               %Orders.Queries.OrderShowQuery{id: checkout.order_id}
             )

    assert {:ok, %{linked_order_ref: nil}} =
             Orders.Facade.get_payment_status_for_user(
               admin,
               %Orders.Queries.OrderShowQuery{id: replacement.id}
             )

    draft = Repo.get_by!(Checkout.CheckoutDraft, order_id: checkout.order_id)
    token = Repo.get!(Store.Carts.Cart, draft.cart_id).token

    assert {:error, _} =
             Checkout.get_payment_status_for_user(%{cart_token: token}, checkout.checkout_key)

    # Even when a guest draft permits a token read, it cannot authorize the linked order.
    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE checkout_drafts SET user_id=NULL WHERE order_id=$1::text::uuid",
               [checkout.order_id]
             )

    for actor <- [%{cart_token: token}, Map.put(stranger, :cart_token, token)] do
      assert {:ok,
              %{
                notice: :received,
                linked_order_ref: nil,
                replacement_refund: nil,
                other_payments: nil
              }} =
               Checkout.get_payment_status_for_user(actor, checkout.checkout_key)
    end

    {:ok, guest, _} = live(with_cart_token(conn, token), checkout_path)
    guest_html = render_until(guest, "Payment received")
    assert guest_html =~ "Do not pay again"
    refute guest_html =~ replacement.order_ref
    refute guest_html =~ "replacement"
    refute has_element?(guest, "#linked-order")

    assert %{num_rows: 1} =
             Repo.query!("UPDATE orders SET user_id=$1::text::uuid WHERE id=$2::text::uuid", [
               stranger.id,
               replacement.id
             ])

    assert {:ok, %{linked_order_ref: nil}} =
             Checkout.get_payment_status_for_user(buyer, checkout.checkout_key)

    assert {:ok, %{linked_order_ref: nil}} =
             Orders.Facade.get_payment_status_for_user(
               stranger,
               %Orders.Queries.OrderShowQuery{id: replacement.id}
             )
  end

  test "open linked orders and checkout separate replacement refunds from additional charges", %{
    conn: conn
  } do
    {buyer, checkout, intent, admin, input} = replacement_case!()
    replacement = replace_order!(admin, input)
    enable_simulated_late_refunds()
    session = conn |> with_cart_token(checkout.token) |> Helpers.store_in_session(buyer)

    pages =
      for uri <- [
            "/account/orders/#{checkout.order_ref}",
            "/account/orders/#{replacement.order_ref}",
            "/checkout?checkout_key=#{checkout.checkout_key}"
          ] do
        {:ok, page, _} = live(session, uri)
        assert render_until(page, "Do not pay again") =~ "Do not pay again"
        page
      end

    gross = replacement.grand_total_minor
    settle_after_sale!(admin, replacement, intent, 100, 913_000_001)

    for page <- pages do
      assert render_until(page, "part of the replacement") =~ "part of the replacement"
      refute render(page) =~ "reviewing"
    end

    verify_late!(intent)

    for page <- pages do
      assert render_until(page, "reviewing additional payments") =~
               "reviewing additional payments"
    end

    settle_after_sale!(admin, replacement, intent, gross - 100, 913_000_002)

    for page <- pages do
      html = render_until(page, "replacement order payment in full")
      assert html =~ "replacement order payment in full"
      assert html =~ "reviewing additional payments"
      refute html =~ "all verified payments"
    end

    {:ok, _, reloaded} = live(session, "/account/orders/#{replacement.order_ref}")
    assert reloaded =~ "replacement order payment in full"
    assert reloaded =~ "reviewing additional payments"
    assert reloaded =~ "State: refunded"

    settle_late_charge!(admin, checkout, 100, 913_000_003)

    for page <- pages do
      assert render_until(page, "part of the additional payments") =~
               "reviewing the remaining balance"
    end

    settle_late_charge!(admin, checkout, gross - 100, 913_000_004)

    for page <- pages do
      html = render_until(page, "refunded all additional payments")
      assert html =~ "refunded all additional payments"
      assert html =~ "replacement order payment in full"
      refute html =~ "reviewing"
      refute html =~ "Private staff reason"
    end

    verify_late!(intent)

    for page <- pages do
      assert render_until(page, "reviewing the remaining balance") =~
               "reviewing the remaining balance"

      refute render(page) =~ "refunded all additional payments"
    end
  end

  @replace_form "form[phx-submit=replace_checkout]"
  @confirm_replacement %{"customer_confirmed" => "true", "availability_confirmed" => "true"}

  test "replacement password unlocks only the exact physical command and stale tabs cannot spend twice",
       %{conn: conn} do
    {_, checkout, intent, admin, input} = replacement_case!()
    path = "/admin/late-checkouts?order_ref=#{checkout.order_ref}"
    session = conn |> init_test_session(%{}) |> Helpers.store_in_session(admin)
    refund = post(session, "/admin/late-checkouts/step-up", %{"password" => "Password123!"})
    {:ok, refund_view, _} = live(recycle(refund), path)
    assert has_element?(refund_view, "form[phx-submit=reserve_refund]")
    refute has_element?(refund_view, @replace_form)

    assert {:error, %{code: "STEP_UP_REQUIRED"}} =
             PaymentsFacade.replace_late_checkout_for_admin(admin, input, %{
               late_replacement_step_up: get_session(refund, :late_refund_step_up)
             })

    verified = replacement_session(conn, admin, path)
    proof = get_session(verified, :late_replacement_step_up)
    refute get_session(verified, :step_up_at_mono_usec)

    for context <- [proof, %{late_refund_step_up: proof}, %{late_replacement_step_up: proof}] do
      assert {:error, %{code: "STEP_UP_REQUIRED"}} =
               PaymentsFacade.late_refund_access_for_admin(admin, context)
    end

    for invalid <- [
          %{proof | clock_id: "wrong"},
          %{proof | confirmed_at: proof.confirmed_at - 960_000_000}
        ] do
      assert {:error, %{code: "STEP_UP_REQUIRED"}} =
               PaymentsFacade.replace_late_checkout_for_admin(admin, input, %{
                 late_replacement_step_up: invalid
               })
    end

    {:ok, first, html} = live(recycle(verified), path)
    {:ok, competing, _} = live(recycle(verified), path)
    refute html =~ input.payment_attempt_id
    refute has_element?(first, "form[phx-submit=reserve_refund]")
    assert has_element?(first, @replace_form, checkout.order_ref)

    assert first |> form(@replace_form, %{"customer_confirmed" => "true"}) |> render_submit() =~
             "both confirmations"

    assert first
           |> form(@replace_form, @confirm_replacement)
           |> render_submit(%{"payment_attempt_id" => Ash.UUIDv7.generate()}) =~
             "Replacement created"

    refute has_element?(first, @replace_form)

    assert competing |> form(@replace_form, @confirm_replacement) |> render_submit() =~
             "Replacement unavailable"

    assert Repo.get!(Order, checkout.order_id).state == :cancelled

    assert [[ref, "paid"]] =
             Repo.query!(
               """
               SELECT o.order_ref, o.state FROM late_checkout_allocations a
               JOIN orders o ON a.replacement_order_id=o.id WHERE a.order_id=$1::text::uuid
               """,
               [checkout.order_id]
             ).rows

    assert render(first) =~ ref
    verify_late!(intent)
    {:ok, more, _} = live(recycle(verified), path)
    refute has_element?(more, @replace_form)
    {:ok, refunds, _} = live(recycle(refund), path)
    assert has_element?(refunds, "form[phx-submit=reserve_refund]")
    refute_received :initialized
  end

  test "replacement rejects support and a signed-out administrator's open tab", %{conn: conn} do
    {_, checkout, _, admin, _} = replacement_case!()
    path = "/admin/late-checkouts?order_ref=#{checkout.order_ref}"
    support = TestFixtures.register_user!()
    TestFixtures.assign_role!(support, :support)

    denied =
      conn
      |> init_test_session(%{})
      |> Helpers.store_in_session(support)
      |> post("/admin/late-checkouts/replacement-step-up", %{"password" => "Password123!"})

    refute get_session(denied, :late_replacement_step_up)
    {:ok, reader, _} = live(recycle(denied), path)
    refute has_element?(reader, "#replacement-step-up")
    refute has_element?(reader, @replace_form)
    verified = replacement_session(conn, admin, path)
    {:ok, view, _} = live(recycle(verified), path)
    assert redirected_to(delete(recycle(verified), "/sign-out")) == "/"

    assert view |> form(@replace_form, @confirm_replacement) |> render_submit() =~
             "Replacement unavailable"

    refute has_element?(view, @replace_form)
    assert has_element?(view, "#replacement-step-up")
  end

  test "fresh stock failure and competing refund leave the original cancelled", %{conn: conn} do
    {_, checkout, _, admin, _} = replacement_case!()
    path = "/admin/late-checkouts?order_ref=#{checkout.order_ref}"
    verified = replacement_session(conn, admin, path)
    {:ok, view, _} = live(recycle(verified), path)

    Repo.query!("UPDATE inventory_items SET stock_on_hand=0 WHERE variant_id=$1::text::uuid", [
      checkout.variant_id
    ])

    assert view |> form(@replace_form, @confirm_replacement) |> render_submit() =~
             "Insufficient stock"

    refund =
      post(recycle(verified), "/admin/late-checkouts/step-up", %{"password" => "Password123!"})

    {:ok, other, _} = live(recycle(refund), path)

    assert other
           |> form("form[phx-submit=reserve_refund]", %{
             "amount_minor" => "100",
             "reservation_reason" => "Customer requested partial refund",
             "customer_confirmed" => "true",
             "confirmed" => "true"
           })
           |> render_submit() =~ "Refund reserved"

    assert view |> form(@replace_form, @confirm_replacement) |> render_submit() =~
             "Replacement unavailable"

    refute has_element?(view, @replace_form)
    assert Repo.get!(Order, checkout.order_id).state == :cancelled

    assert [] ==
             Repo.query!(
               "SELECT 1 FROM late_checkout_allocations WHERE order_id=$1::text::uuid",
               [checkout.order_id]
             ).rows
  end

  defp replacement_session(conn, admin, path) do
    page = conn |> init_test_session(%{}) |> Helpers.store_in_session(admin) |> get(path)

    [csrf] =
      html_response(page, 200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("#replacement-step-up input[name=_csrf_token]")
      |> LazyHTML.attribute("value")

    verified =
      page
      |> recycle()
      |> put_private(:plug_skip_csrf_protection, false)
      |> post("/admin/late-checkouts/replacement-step-up", %{
        "password" => "Password123!",
        "_csrf_token" => csrf
      })

    assert redirected_to(verified) == "/admin/late-checkouts"
    verified
  end

  defp replacement_case! do
    {buyer, checkout, intent} = interrupted_payment!()

    assert {:ok, %{swept_count: 1}} =
             Orders.sweep_stale_pending_provider_setup(DateTime.add(DateTime.utc_now(), 61),
               ttl_seconds: 60
             )

    verify_late!(intent)
    admin = TestFixtures.register_user!()
    TestFixtures.assign_role!(admin, :admin)

    assert {:ok, [charge]} =
             PaymentsFacade.list_late_paystack_checkouts_for_admin(admin, %LateCheckoutQuery{
               order_ref: checkout.order_ref
             })

    input = %ReplaceLateCheckoutInput{
      payment_attempt_id: charge["payment_attempt_id"],
      request_id: Ash.UUIDv7.generate(),
      customer_confirmed?: true,
      availability_confirmed?: true
    }

    {buyer, checkout, intent, admin, input}
  end

  defp replace_order!(admin, input) do
    assert {:ok, %{order_id: id}} =
             PaymentsFacade.replace_late_checkout_for_admin(admin, input, %{
               step_up_at_mono_usec: Store.Support.Time.now_mono_usec()
             })

    Repo.get!(Order, id)
  end

  defp assert_replaced(page, target, intent) do
    html = render_until(page, "Replacement order created")
    assert html =~ "This order remains cancelled"
    assert html =~ "Do not pay again"
    assert has_element?(page, "#linked-order[href='#{target}']", "View replacement order")

    assert has_element?(
             page,
             "#order-payment-notice a[href='mailto:#{Store.Comms.support_email()}']"
           )

    refute has_element?(page, "#pay-now")

    for text <- [
          "under review",
          "Restart Checkout",
          "Fulfillment not created yet",
          intent.provider_request_reference,
          "812345601",
          "AUTH_private"
        ] do
      refute html =~ text
    end
  end

  defp settle_after_sale!(admin, order, intent, amount, provider_id) do
    attrs = %{
      order_id: order.id,
      payment_intent_id: intent.id,
      requested_amount_minor: amount,
      currency: "ZAR",
      provider: :paystack,
      reason: "Private staff reason"
    }

    assert {:ok, refund} =
             Payments.request_refund(attrs,
               actor: admin,
               context: %{step_up_at_mono_usec: Store.Support.Time.now_mono_usec()}
             )

    simulate_refund!(Payments.PaystackRefundDispatch, refund.id, amount, provider_id, 812_345_601)
  end

  test "open owner views follow exact late refunds, including another charge after full settlement",
       %{conn: conn} do
    {buyer, checkout, intent} = interrupted_payment!()

    assert {:ok, %{swept_count: 1}} =
             Orders.sweep_stale_pending_provider_setup(DateTime.add(DateTime.utc_now(), 61),
               ttl_seconds: 60
             )

    verify_late!(intent)
    enable_simulated_late_refunds()
    admin = TestFixtures.register_user!()
    TestFixtures.assign_role!(admin, :admin)
    session = conn |> with_cart_token(checkout.token) |> Helpers.store_in_session(buyer)
    order_path = "/account/orders/#{checkout.order_ref}"
    checkout_path = "/checkout?checkout_key=#{checkout.checkout_key}"
    {:ok, detail, _} = live(session, order_path)
    {:ok, view, _} = live(session, checkout_path)
    for page <- [detail, view], do: assert_review(page, checkout, intent)

    gross = Repo.get!(Order, checkout.order_id).grand_total_minor
    settle_late_charge!(admin, checkout, 100, 912_345_601)

    for page <- [detail, view] do
      assert render_until(page, "Partial refund processed") =~ "reviewing the remaining balance"
      refute has_element?(page, "#pay-now")
    end

    settle_late_charge!(admin, checkout, gross - 100, 912_345_602)

    for page <- [detail, view] do
      assert render_until(page, "Refunded in full") =~ "all verified payments"
      refute render(page) =~ "under review"
    end

    for path <- [
          order_path,
          checkout_path,
          "/checkout/return?checkout_key=#{checkout.checkout_key}",
          "/checkout/cancel?checkout_key=#{checkout.checkout_key}"
        ] do
      {:ok, page, _} = live(session, path)
      html = render_until(page, "Refunded in full")
      assert html =~ "Refunded in full"
      assert html =~ checkout.order_ref
      assert html =~ "Do not pay again"

      assert has_element?(
               page,
               "#order-payment-notice a[href='mailto:#{Store.Comms.support_email()}']"
             )

      refute has_element?(page, "#pay-now")

      for private <- [
            "Private staff reason",
            intent.provider_request_reference,
            "812345601",
            "912345601",
            "AUTH_private",
            "If you were charged",
            "Restart Checkout"
          ] do
        refute html =~ private
      end

      if String.starts_with?(path, "/checkout") do
        assert render_click(page, "create_payment_intent", %{}) =~ "Refunded in full"
      end
    end

    stranger = TestFixtures.register_user!()

    assert {:ok, nil} =
             Orders.Facade.get_payment_status_for_user(stranger, %Orders.Queries.OrderShowQuery{
               id: checkout.order_id
             })

    assert {:error, _} = Checkout.get_payment_status_for_user(stranger, checkout.checkout_key)

    assert {:error, _} =
             Checkout.get_payment_status_for_user(
               %{cart_token: Ash.UUIDv7.generate()},
               checkout.checkout_key
             )

    verify_late!(intent)

    for page <- [detail, view] do
      assert render_until(page, "Partial refund processed") =~ "reviewing the remaining balance"
      refute render(page) =~ "Refunded in full"
    end

    settle_late_charge!(admin, checkout, gross, 912_345_603)

    for page <- [detail, view],
        do: assert(render_until(page, "Refunded in full") =~ "Refunded in full")

    assert Repo.get!(Order, checkout.order_id).state == :cancelled
    refute_received :initialized
  end

  test "held payments block checkout actions on mount and return and cancel stay read-only", %{
    conn: conn
  } do
    {buyer, checkout, intent} = interrupted_payment!()
    session = conn |> with_cart_token(checkout.token) |> Helpers.store_in_session(buyer)
    {:ok, open, _} = live(session, "/checkout?checkout_key=#{checkout.checkout_key}")
    assert render_until(open, "Resume Payment") =~ "Resume Payment"
    verify_late!(intent)
    assert_review(open, checkout, intent)

    for path <- [
          "/checkout",
          "/checkout/return",
          "/checkout/cancel",
          "/account/orders/#{checkout.order_ref}"
        ] do
      {:ok, page, _} =
        live(session, path <> "?checkout_key=#{checkout.checkout_key}&status=failed")

      assert_review(page, checkout, intent)

      if String.starts_with?(path, "/checkout") do
        assert render_click(page, "create_payment_intent", %{}) =~ "Payment under review"
      end
    end

    assert Repo.get!(Order, checkout.order_id).state == :pending_provider_setup
    refute_received :initialized
  end

  test "only a trusted stepped-up administrator can reserve a verified expired charge", %{
    conn: conn
  } do
    {_, checkout, intent} = interrupted_payment!()
    verify_late!(intent)
    path = "/admin/late-checkouts?order_ref=#{checkout.order_ref}"
    admin = TestFixtures.register_user!(email: TestFixtures.unique_email("reserve_admin"))
    TestFixtures.assign_role!(admin, :admin)
    session = conn |> init_test_session(%{}) |> Helpers.store_in_session(admin)
    now = Store.Support.Time.now_mono_usec()
    page = get(session, path)

    [csrf] =
      html_response(page, 200)
      |> LazyHTML.from_document()
      |> LazyHTML.query("#refund-step-up input[name=_csrf_token]")
      |> LazyHTML.attribute("value")

    verified =
      page
      |> recycle()
      |> put_private(:plug_skip_csrf_protection, false)
      |> post("/admin/late-checkouts/step-up", %{
        "password" => "Password123!",
        "_csrf_token" => csrf
      })

    assert redirected_to(verified) == "/admin/late-checkouts"
    trusted = recycle(verified)
    {:ok, pending, _} = live(trusted, path)
    refute has_element?(pending, "form[phx-submit=reserve_refund]")

    assert {:ok, %{swept_count: 1}} =
             Orders.sweep_stale_pending_provider_setup(DateTime.add(DateTime.utc_now(), 61),
               ttl_seconds: 60
             )

    {:ok, blocked, _} = live(session, path)
    assert has_element?(blocked, "#refund-step-up", "Confirm your password")
    refute has_element?(blocked, "form[phx-submit=reserve_refund]")

    params = %{
      "amount_minor" => "100",
      "reservation_reason" => "Customer requested partial refund",
      "customer_confirmed" => "true",
      "confirmed" => "true"
    }

    assert render_submit(blocked, "reserve_refund", Map.put(params, "step_up_at_mono_usec", now)) =~
             "Check the amount"

    support = TestFixtures.register_user!(email: TestFixtures.unique_email("reserve_support"))
    TestFixtures.assign_role!(support, :support)

    {:ok, reader, _} =
      live(
        conn
        |> init_test_session(%{"step_up_at_mono_usec" => now})
        |> Helpers.store_in_session(support),
        path
      )

    refute has_element?(reader, "form[phx-submit=reserve_refund]")

    {:ok, first, html} = live(trusted, path)
    {:ok, second, _} = live(trusted, path)
    refute html =~ intent.provider_request_reference
    refute html =~ "812345601"
    selector = "form[phx-submit=reserve_refund]"

    assert first |> form(selector, Map.delete(params, "confirmed")) |> render_submit() =~
             "Check the amount"

    assert first |> form(selector, params) |> render_submit() =~ "No funds have been sent"

    assert second |> form(selector, params) |> render_submit() =~
             "Check your access and the latest balance"

    assert has_element?(second, "td:nth-child(3)", "ZAR 1.00")

    other_session = TestFixtures.sign_in_user!(to_string(admin.email))

    other_verified =
      conn
      |> init_test_session(%{})
      |> Helpers.store_in_session(other_session)
      |> post("/admin/late-checkouts/step-up", %{"password" => "Password123!"})

    {:ok, switched, _} = live(recycle(other_verified), path)
    assert has_element?(switched, selector)

    failed =
      post(recycle(other_verified), "/admin/late-checkouts/step-up", %{"password" => "incorrect"})

    refute get_session(failed, :late_refund_step_up)

    replacement =
      post(recycle(failed), "/auth/user/password/sign_in", %{
        "user" => %{"email" => to_string(support.email), "password" => "Password123!"}
      })

    assert redirected_to(replacement) == "/"
    assert replacement.assigns.current_user.id == support.id

    assert switched |> form(selector, params) |> render_submit() =~
             "Check your access and the latest balance"

    refute has_element?(switched, selector)
    assert has_element?(switched, "td:nth-child(3)", "ZAR 1.00")
    {:ok, independent, _} = live(trusted, path)
    assert has_element?(independent, selector)
    assert redirected_to(delete(trusted, "/sign-out")) == "/"

    assert first |> form(selector, params) |> render_submit() =~
             "Check your access and the latest balance"

    refute has_element?(first, selector)
    assert has_element?(first, "td:nth-child(3)", "ZAR 1.00")
    assert Repo.get!(Order, checkout.order_id).state == :cancelled
    refute_received :initialized
  end

  test "an open local form never escalates and submission needs separate staff approval", %{
    conn: conn
  } do
    {_, checkout, intent} = interrupted_payment!()
    verify_late!(intent)

    assert {:ok, %{swept_count: 1}} =
             Orders.sweep_stale_pending_provider_setup(DateTime.add(DateTime.utc_now(), 61),
               ttl_seconds: 60
             )

    admin = TestFixtures.register_user!()
    TestFixtures.assign_role!(admin, :admin)

    session =
      conn
      |> init_test_session(%{})
      |> Helpers.store_in_session(admin)
      |> post("/admin/late-checkouts/step-up", %{"password" => "Password123!"})
      |> recycle()

    path = "/admin/late-checkouts?order_ref=#{checkout.order_ref}"
    {:ok, local, _} = live(session, path)
    selector = "form[phx-submit=reserve_refund]"
    assert has_element?(local, selector, "Local only")

    params = %{
      "amount_minor" => "100",
      "reservation_reason" => "Partial refund requested",
      "customer_confirmed" => "true",
      "confirmed" => "true"
    }

    enable_simulated_late_refunds()

    assert local |> form(selector, params) |> render_submit() =~ "No funds have been sent"
    assert has_element?(local, selector, "Approve Test Mode submission")
    assert local |> form(selector, params) |> render_submit() =~ "Check the amount"
    approval = Map.put(params, "submit_refund", "true")
    assert local |> form(selector, approval) |> render_submit() =~ "approved for submission"
    assert has_element?(local, "td", "Local only: ZAR 1.00")
    assert has_element?(local, "td", "Test Mode settlement pending")

    assert [[2, 1, 42]] =
             Repo.query!(
               """
               SELECT count(*), count(d.reservation_id), max(d.integration_id)
               FROM late_refund_reservations r LEFT JOIN late_refund_dispatches d ON r.id=d.reservation_id
               WHERE r.order_id=$1::text::uuid
               """,
               [checkout.order_id]
             ).rows
  end

  test "staff filter and page separate verified charges without displaying payment identifiers",
       %{conn: conn} do
    {_, checkout, intent} = interrupted_payment!()
    for _ <- 1..26, do: verify_late!(intent)
    staff = TestFixtures.register_user!(email: TestFixtures.unique_email("queue_support"))
    TestFixtures.assign_role!(staff, :support)
    conn = conn |> init_test_session(%{}) |> Helpers.store_in_session(staff)
    {:ok, view, _} = live(conn, "/admin/late-checkouts?order_ref=unrelated")
    assert has_element?(view, "#late-checkout-empty")
    html = render_patch(view, "/admin/late-checkouts?order_ref=#{checkout.order_ref}")
    assert has_element?(view, "#late-checkout-list tbody tr:nth-child(25)")
    refute has_element?(view, "#late-checkout-list tbody tr:nth-child(26)")
    assert html =~ "Setup deadline reached"
    assert html =~ "ZAR "
    refute html =~ intent.provider_request_reference
    refute html =~ "812345601"
    assert has_element?(view, "#late-checkout-next[href*='order_ref=#{checkout.order_ref}']")
    view |> element("#late-checkout-next") |> render_click()
    assert has_element?(view, "#late-checkout-list tbody tr", checkout.order_ref)
    refute has_element?(view, "#late-checkout-list tbody tr:nth-child(2)")
    refute has_element?(view, "#late-checkout-next")
  end

  defp enable_simulated_late_refunds do
    for {key, value} <- [
          paystack_refund_test_mode: true,
          paystack_late_refund_test_mode: true,
          paystack_refund_integration_id: 42
        ] do
      previous = Application.fetch_env(:store, key)
      Application.put_env(:store, key, value)

      on_exit(fn -> restore_setting(key, previous) end)
    end
  end

  defp restore_setting(key, :error), do: Application.delete_env(:store, key)
  defp restore_setting(key, {:ok, value}), do: Application.put_env(:store, key, value)

  defp settle_late_charge!(admin, checkout, amount, provider_id) do
    assert {:ok, rows} =
             PaymentsFacade.list_late_paystack_checkouts_for_admin(
               admin,
               %LateCheckoutQuery{order_ref: checkout.order_ref}
             )

    [charge] = Enum.filter(rows, &(&1["available_minor"] > 0))

    input = %ReserveLateRefundInput{
      payment_attempt_id: charge["payment_attempt_id"],
      request_id: Ash.UUIDv7.generate(),
      expected_available_minor: charge["available_minor"],
      amount_minor: amount,
      currency: "ZAR",
      reason: "Private staff reason",
      customer_confirmed?: true,
      confirmed?: true,
      submit?: true,
      submission_integration_id: 42
    }

    assert {:ok, %{id: id}} =
             PaymentsFacade.reserve_late_refund_for_admin(admin, input, %{
               step_up_at_mono_usec: Store.Support.Time.now_mono_usec()
             })

    simulate_refund!(
      Payments.LateRefundDispatch,
      id,
      amount,
      provider_id,
      String.to_integer(charge["provider_transaction_id"])
    )
  end

  defp simulate_refund!(dispatch, id, amount, provider_id, transaction) do
    reference = "refund-" <> String.replace(id, "-", "")

    plug = fn
      %{method: "POST", request_path: "/refund"} = conn ->
        Plug.Conn.send_resp(conn, 504, "")

      %{method: "GET", request_path: "/refund"} = conn ->
        row = %{
          id: provider_id,
          amount: amount,
          currency: "ZAR",
          domain: "test",
          integration: 42,
          status: "processed",
          reference: reference,
          transaction: transaction
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{status: true, data: [row], meta: %{total: 1}})
        )
    end

    previous = Application.fetch_env!(:store, :payments)

    try do
      Application.put_env(
        :store,
        :payments,
        put_in(previous, [:paystack, :request_options], plug: plug)
      )

      assert :ok = dispatch.run_for_system(id)
      assert :ok = dispatch.run_for_system(id)
    after
      Application.put_env(:store, :payments, previous)
    end
  end

  defp assert_review(page, checkout, intent) do
    html = render_until(page, "Payment under review")
    assert html =~ "Our team is reviewing it"
    assert html =~ "Do not pay again"
    assert html =~ checkout.order_ref

    assert has_element?(
             page,
             "#order-payment-notice a[href='mailto:#{Store.Comms.support_email()}']"
           )

    refute html =~ "Restart Checkout"
    refute html =~ "Please restart"
    refute html =~ intent.provider_request_reference
    refute html =~ "812345601"
    refute html =~ "AUTH_private"
    refute has_element?(page, "#pay-now")
  end

  defp interrupted_payment! do
    buyer = TestFixtures.register_user!(email: TestFixtures.unique_email("late_buyer"))
    fixture = setup_checkout_with_shipping!(buyer, {"ZA", "WC", "8001", "ZAR"})

    {:ok, checkout} =
      Checkout.finalize_totals(buyer, fixture.checkout_key, %CheckoutFinalizeInput{})

    parent = self()
    ids = :atomics.new(1, [])

    plug = fn
      %{method: "POST"} = conn ->
        send(parent, :initialized)

        Plug.Conn.send_resp(
          Plug.Conn.put_resp_content_type(conn, "application/json"),
          408,
          Jason.encode!(%{status: false, code: "request_timeout"})
        )

      %{method: "GET", request_path: "/transaction/verify/" <> reference} = conn ->
        data = %{
          id: 812_345_600 + :atomics.add_get(ids, 1, 1),
          reference: reference,
          domain: "test",
          amount: checkout.grand_total_minor,
          currency: "ZAR",
          status: "success",
          authorization: %{authorization_code: "AUTH_private"}
        }

        Plug.Conn.send_resp(
          Plug.Conn.put_resp_content_type(conn, "application/json"),
          200,
          Jason.encode!(%{status: true, data: data})
        )
    end

    configure_purchase_provider!(:paystack, [:paystack],
      paystack: [restricted_key: "rk_test_fixture", request_options: [plug: plug]]
    )

    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             Payments.create_intent_for_order(buyer, checkout.checkout_key, input)

    assert_received :initialized
    order = Repo.get!(Order, checkout.order_id)

    started =
      DateTime.add(DateTime.utc_now(), -Orders.pending_provider_setup_ttl_seconds(), :second)

    order
    |> Ash.Changeset.for_update(:refresh_provider_setup, %{provider_setup_started_at: started},
      context: %{system?: true}
    )
    |> Ash.update!(domain: Orders, authorize?: false, context: %{system?: true})

    {buyer, Map.put(fixture, :order_ref, order.order_ref),
     Repo.get_by!(PaymentIntent, order_id: order.id)}
  end

  defp verify_late!(intent) do
    {:ok, success} =
      PaymentsFacade.observe_payment_intent_for_system(%ObservePaymentIntentInput{
        payment_intent_id: intent.id
      })

    assert {:error, %{meta: %{late_checkout_review: true}}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(success)
  end

  defp with_cart_token(conn, token) do
    conn
    |> init_test_session(%{})
    |> Plug.Test.put_req_cookie("cart_token", token)
  end

  defp published_product_fixture(currency \\ "USD", kind \\ :simple) do
    admin = TestFixtures.register_user!(email: TestFixtures.unique_email("phase20_live_admin"))
    _role = TestFixtures.assign_role!(admin, :admin)

    slug = "phase20-live-#{System.unique_integer([:positive])}"

    product =
      Store.Catalog.Product
      |> Ash.Changeset.for_create(
        :create_draft,
        %{
          slug: slug,
          title: "Phase 20 Live Product",
          product_kind: kind,
          base_variant_sku: "P20-LIVE-#{System.unique_integer([:positive])}",
          base_variant_currency_code: currency,
          base_variant_price_minor: 2_000,
          base_variant_stock_on_hand: 25
        }
      )
      |> Ash.create!(domain: Store.Catalog, actor: admin)

    published =
      product
      |> Ash.Changeset.for_update(:publish, %{})
      |> Ash.update!(domain: Store.Catalog, actor: admin)

    %{slug: published.slug, title: published.title, variant_id: published.default_variant_id}
  end

  defp setup_checkout_with_shipping!(
         buyer \\ nil,
         {country, region, postal, currency} \\ {"US", "CA", "94105", "USD"}
       ) do
    %{variant_id: variant_id} = published_product_fixture(currency)
    token = Ash.UUIDv7.generate()
    actor = buyer || %{cart_token: token}
    _shipping_setup = create_pricing_rules!(country, region, currency)

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 1})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(buyer, token, add_input)
    assert {:ok, start_input} = CheckoutStartInput.new(%{})
    assert {:ok, start_result} = Checkout.start_from_cart(buyer, token, start_input)

    selection =
      quote_selection!(%{
        destination_country_code: country,
        destination_region_code: region,
        destination_postal_code: postal,
        currency_code: currency,
        shipping_weight_grams: 0
      })

    assert {:ok, shipping_input} =
             CheckoutShippingInput.new(%{
               "recipient_name" => "Jane Customer",
               "address_line1" => "1 Main St",
               "city" => "San Francisco",
               "country_code" => country,
               "region_code" => region,
               "postal_code" => postal,
               "phone" => "555-555-1212",
               "quote_hash" => selection.quote_hash,
               "shipping_method_code" => selection.shipping_method_code
             })

    assert {:ok, _checkout} =
             Checkout.set_shipping(actor, start_result.checkout_key, shipping_input)

    %{
      token: token,
      checkout_key: start_result.checkout_key,
      order_id: start_result.order_id,
      variant_id: variant_id
    }
  end

  defp configure_purchase_provider!(provider, enabled, extra \\ []) do
    previous = Application.get_env(:store, :payments, [])

    config =
      Keyword.merge(extra, default_purchase_provider_for_ui: provider, enabled_providers: enabled)

    Application.put_env(:store, :payments, Keyword.merge(previous, config))
    on_exit(fn -> Application.put_env(:store, :payments, previous) end)
  end

  defp create_pricing_rules!(country, region, currency) do
    unique = System.unique_integer([:positive])
    method_code = "GROUND-#{unique}"

    method =
      ShippingMethod
      |> Ash.Changeset.for_create(
        :create,
        %{code: method_code, name: "Ground #{unique}", active: true, sort_order: 100},
        context: %{system?: true}
      )
      |> Ash.create!(domain: Store.Shipping, authorize?: false, context: %{system?: true})

    zone =
      ShippingZone
      |> Ash.Changeset.for_create(
        :create,
        %{
          code: "#{country}-#{region}-#{unique}",
          country_code: country,
          region_code: region,
          active: true
        },
        context: %{system?: true}
      )
      |> Ash.create!(domain: Store.Shipping, authorize?: false, context: %{system?: true})

    _rate =
      ShippingRateRule
      |> Ash.Changeset.for_create(
        :create,
        %{
          code: "GROUND_RULE_#{unique}",
          shipping_zone_id: zone.id,
          shipping_method_id: method.id,
          currency: currency,
          shipping_cost_minor: 500,
          active: true,
          precedence_rank: 10
        },
        context: %{system?: true}
      )
      |> Ash.create!(domain: Store.Shipping, authorize?: false, context: %{system?: true})

    _tax =
      TaxRate
      |> Ash.Changeset.for_create(
        :create,
        %{
          code: "#{region}-STANDARD-#{unique}",
          country_code: country,
          region_code: region,
          product_tax_category: "STANDARD",
          rate_basis_points: 800,
          shipping_taxable: true,
          active: true,
          precedence_rank: 10
        },
        context: %{system?: true}
      )
      |> Ash.create!(domain: Store.Pricing, authorize?: false, context: %{system?: true})
  end

  defp quote_selection!(attrs) do
    {:ok, request} = QuoteRequest.new(attrs)
    {:ok, [option | _]} = ShippingFacade.quote_options_for_system(request)

    %{
      quote_hash: option.quote_hash,
      shipping_method_code: option.shipping_method_code
    }
  end

  defp render_until(view, needle, attempts \\ 20)

  defp render_until(view, needle, attempts) when attempts > 0 do
    html = render(view)

    if html =~ needle do
      html
    else
      Process.sleep(20)
      render_until(view, needle, attempts - 1)
    end
  end

  defp render_until(view, _needle, 0), do: render(view)
end
