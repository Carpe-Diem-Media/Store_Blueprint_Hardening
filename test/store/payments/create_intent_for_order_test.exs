defmodule Store.Payments.CreateIntentForOrderTest do
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Store.DirectRepo

  import Ash.Expr
  import Ecto.Query
  import Store.TestSupport.PaystackWebhookFixture
  require Ash.Query

  alias AshAuthentication.Plug.Helpers
  alias Ecto.Adapters.SQL.Sandbox
  alias Store.Carts.Facade, as: CartsFacade
  alias Store.Carts.Inputs.CartItemInput
  alias Store.Checkout
  alias Store.Checkout.Inputs.{CheckoutFinalizeInput, CheckoutShippingInput, CheckoutStartInput}
  alias Store.Digital.{DigitalAsset, ProductDigitalLink}
  alias Store.Digital.Facade, as: DigitalFacade
  alias Store.Digital.Queries.DownloadGrantIndexQuery
  alias Store.Digital.Workers.IssueGrantsForPaidOrderWorker
  alias Store.Orders.Order
  alias Store.Orders.PaymentApplication
  alias Store.Orders.PaymentStatus
  alias Store.Payments
  alias Store.Payments.Facade, as: PaymentsFacade
  alias Store.Payments.Inputs.{CreateIntentForOrderInput, ObservePaymentIntentInput}
  alias Store.Payments.Inputs.{LateSubscriptionConsentInput, ReplaceLateSubscriptionInput}
  alias Store.Payments.Inputs.WebhookReceiptIngestInput
  alias Store.Payments.Interlocks
  alias Store.Payments.LateSubscriptionBinding
  alias Store.Payments.PaymentIntent
  alias Store.Payments.PaystackCredential
  alias Store.Payments.Queries.LateCheckoutQuery
  alias Store.Pricing.TaxRate
  alias Store.Repo
  alias Store.Shipping.Facade, as: ShippingFacade
  alias Store.Shipping.Inputs.QuoteRequest
  alias Store.Shipping.{ShippingMethod, ShippingRateRule, ShippingZone}
  alias Store.Subscriptions.Facade, as: SubscriptionsFacade
  alias Store.Subscriptions.Inputs.{QueueSubscriptionVariantChangeInput, SelectPaystackCardInput}

  alias Store.Subscriptions.{
    MembershipAdmission,
    PlanRevision,
    ReplacementStarts,
    Scheduler,
    StoredPaymentMethod,
    Subscription
  }

  alias Store.TestFixtures
  alias Store.TestSupport.StripeAPIStub
  alias Store.Workers.ActivateLateSubscriptionsWorker
  alias Store.Workers.EnsureFulfillmentForPaidOrderWorker
  alias Store.Workers.EnsureSubscriptionsForPaidOrderWorker
  alias Store.Workers.ExpirePendingProviderSetupOrdersWorker
  alias Store.Workers.ProcessRefundWebhookReceiptWorker
  alias Store.Workers.ProcessSubscriptionRenewalWorker
  alias Store.Workers.ProcessWebhookReceiptWorker
  alias Store.Workers.ReconcileLateRefundsWorker
  alias Store.Workers.RecoverPaystackCheckoutWorker
  alias Store.Workers.RunDueSubscriptionRenewalsWorker

  setup context do
    cond do
      context[:jc284_refund_race] -> setup_disposable_database!("refund")
      context[:jc284_checkout_race] -> setup_disposable_database!("checkout")
      context[:jc284_refresh_race] -> setup_disposable_database!("refresh")
      context[:jc284_certification_race] -> setup_disposable_database!("certification")
      context[:jc284_reservation_race] -> setup_disposable_database!("reservation")
      context[:jc284_sub_refund_race] -> setup_disposable_database!("sub_refund")
      context[:jc284_digital_race] -> setup_disposable_database!("digital")
      context[:jc284_after_sale_race] -> setup_disposable_database!("after_sale")
      context[:jc284_tier_race] -> setup_disposable_database!("tier")
      context[:jc284_start_race] -> setup_disposable_database!("start")
      context[:jc284_subscription_allocation_race] -> setup_disposable_database!("sub_alloc")
      context[:jc284_replacement_race] -> setup_disposable_database!("replacement")
      context[:jc284_late_dispatch_race] -> setup_disposable_database!("late_dispatch")
      true -> Store.DataCase.setup_sandbox(context)
    end

    previous = Application.get_env(:store, :payments, [])
    StripeAPIStub.setup_default(context)

    on_exit(fn ->
      Application.put_env(:store, :payments, previous)
    end)

    :ok
  end

  test "create_intent_for_order requires finalized totals" do
    token = Ash.UUIDv7.generate()
    actor = %{cart_token: token}
    variant_id = published_variant_id!()

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 1})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(nil, token, add_input)

    assert {:ok, start_input} = CheckoutStartInput.new(%{})
    assert {:ok, checkout_start} = Checkout.start_from_cart(nil, token, start_input)

    assert {:ok, create_intent_input} = CreateIntentForOrderInput.new(%{"provider" => "stripe"})

    assert {:error, error} =
             Payments.create_intent_for_order(
               actor,
               checkout_start.checkout_key,
               create_intent_input
             )

    assert error.code == "VALIDATION_ERROR"
  end

  test "create_intent_for_order uses finalized totals and is idempotent" do
    token = Ash.UUIDv7.generate()
    actor = %{cart_token: token}
    variant_id = published_variant_id!()
    create_pricing_rules!()

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 2})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(nil, token, add_input)

    assert {:ok, start_input} = CheckoutStartInput.new(%{})
    assert {:ok, checkout_start} = Checkout.start_from_cart(nil, token, start_input)

    selection =
      quote_selection!(%{
        destination_country_code: "US",
        destination_region_code: "CA",
        destination_postal_code: "94105",
        currency_code: "USD",
        shipping_weight_grams: 0
      })

    assert {:ok, shipping_input} =
             CheckoutShippingInput.new(%{
               "recipient_name" => "Jane Customer",
               "address_line1" => "1 Main St",
               "city" => "San Francisco",
               "country_code" => "US",
               "region_code" => "CA",
               "postal_code" => "94105",
               "phone" => "555-555-1212",
               "quote_hash" => selection.quote_hash,
               "shipping_method_code" => selection.shipping_method_code
             })

    assert {:ok, _checkout_with_shipping} =
             Checkout.set_shipping(actor, checkout_start.checkout_key, shipping_input)

    assert {:ok, finalize_input} = CheckoutFinalizeInput.new(%{})

    assert {:ok, finalized_checkout} =
             Checkout.finalize_totals(actor, checkout_start.checkout_key, finalize_input)

    assert finalized_checkout.totals_finalized?
    assert finalized_checkout.grand_total_minor > 0

    assert {:ok, create_intent_input} = CreateIntentForOrderInput.new(%{"provider" => "stripe"})

    assert {:ok, first} =
             Payments.create_intent_for_order(
               actor,
               checkout_start.checkout_key,
               create_intent_input
             )

    assert first.amount_minor == finalized_checkout.grand_total_minor
    assert first.currency == finalized_checkout.currency_code
    assert first.state == :submitted
    assert is_binary(first.provider_session_id)
    assert is_binary(first.redirect_url)
    ready_order = fetch_order!(checkout_start.order_id)
    assert ready_order.state == :pending_payment
    assert is_nil(ready_order.provider_setup_started_at)

    assert {:ok, second} =
             Payments.create_intent_for_order(
               actor,
               checkout_start.checkout_key,
               create_intent_input
             )

    assert second.payment_intent_id == first.payment_intent_id
    assert second.payment_intent_key == first.payment_intent_key
    assert second.duplicate? == true
  end

  test "create_intent_for_order denies guest actor when checkout includes digital-linked items" do
    token = Ash.UUIDv7.generate()
    guest_actor = %{cart_token: token}
    {variant_id, _admin, _product} = published_variant_with_admin!()
    create_digital_link_for_variant!(variant_id)
    create_pricing_rules!()

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 1})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(nil, token, add_input)

    assert {:ok, start_input} = CheckoutStartInput.new(%{})
    assert {:ok, checkout_start} = Checkout.start_from_cart(nil, token, start_input)

    selection =
      quote_selection!(%{
        destination_country_code: "US",
        destination_region_code: "CA",
        destination_postal_code: "94105",
        currency_code: "USD",
        shipping_weight_grams: 0
      })

    assert {:ok, shipping_input} =
             CheckoutShippingInput.new(%{
               "recipient_name" => "Digital Guest",
               "address_line1" => "1 Main St",
               "city" => "San Francisco",
               "country_code" => "US",
               "region_code" => "CA",
               "postal_code" => "94105",
               "phone" => "555-555-1212",
               "quote_hash" => selection.quote_hash,
               "shipping_method_code" => selection.shipping_method_code
             })

    assert {:ok, _checkout_with_shipping} =
             Checkout.set_shipping(guest_actor, checkout_start.checkout_key, shipping_input)

    assert {:ok, finalize_input} = CheckoutFinalizeInput.new(%{})

    assert {:ok, _finalized_checkout} =
             Checkout.finalize_totals(guest_actor, checkout_start.checkout_key, finalize_input)

    assert {:ok, create_intent_input} = CreateIntentForOrderInput.new(%{"provider" => "stripe"})

    assert {:error, error} =
             Payments.create_intent_for_order(
               guest_actor,
               checkout_start.checkout_key,
               create_intent_input
             )

    assert error.code == "DIGITAL_GRANT_DENIED"
  end

  test "create_intent_for_order rejects unknown provider input before persisting" do
    token = Ash.UUIDv7.generate()
    actor = %{cart_token: token}
    variant_id = published_variant_id!()
    create_pricing_rules!()

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 1})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(nil, token, add_input)

    assert {:ok, start_input} = CheckoutStartInput.new(%{})
    assert {:ok, checkout_start} = Checkout.start_from_cart(nil, token, start_input)

    selection =
      quote_selection!(%{
        destination_country_code: "US",
        destination_region_code: "CA",
        destination_postal_code: "94105",
        currency_code: "USD",
        shipping_weight_grams: 0
      })

    assert {:ok, shipping_input} =
             CheckoutShippingInput.new(%{
               "recipient_name" => "Provider Test",
               "address_line1" => "1 Main St",
               "city" => "San Francisco",
               "country_code" => "US",
               "region_code" => "CA",
               "postal_code" => "94105",
               "phone" => "555-555-1212",
               "quote_hash" => selection.quote_hash,
               "shipping_method_code" => selection.shipping_method_code
             })

    assert {:ok, _checkout_with_shipping} =
             Checkout.set_shipping(actor, checkout_start.checkout_key, shipping_input)

    assert {:ok, finalize_input} = CheckoutFinalizeInput.new(%{})

    assert {:ok, _finalized_checkout} =
             Checkout.finalize_totals(actor, checkout_start.checkout_key, finalize_input)

    assert {:error, error} = CreateIntentForOrderInput.new(%{"provider" => "not_real"})
    assert error.code == "PAYMENT_PROVIDER_UNSUPPORTED"

    assert 0 ==
             PaymentIntent
             |> Ash.Query.filter(expr(order_id == ^checkout_start.order_id))
             |> Ash.count!(domain: Store.Payments, authorize?: false)
  end

  test "create_intent_for_order rejects disabled provider and does not persist intent" do
    Application.put_env(:store, :payments,
      enabled_providers: [],
      stripe: [webhook_secret: "whsec_test_only_change_me"]
    )

    token = Ash.UUIDv7.generate()
    actor = %{cart_token: token}
    variant_id = published_variant_id!()
    create_pricing_rules!()

    assert {:ok, add_input} = CartItemInput.new(%{"variant_id" => variant_id, "qty" => 1})
    assert {:ok, _cart} = CartsFacade.add_item_for_user(nil, token, add_input)

    assert {:ok, start_input} = CheckoutStartInput.new(%{})
    assert {:ok, checkout_start} = Checkout.start_from_cart(nil, token, start_input)

    selection =
      quote_selection!(%{
        destination_country_code: "US",
        destination_region_code: "CA",
        destination_postal_code: "94105",
        currency_code: "USD",
        shipping_weight_grams: 0
      })

    assert {:ok, shipping_input} =
             CheckoutShippingInput.new(%{
               "recipient_name" => "Provider Disabled Test",
               "address_line1" => "1 Main St",
               "city" => "San Francisco",
               "country_code" => "US",
               "region_code" => "CA",
               "postal_code" => "94105",
               "phone" => "555-555-1212",
               "quote_hash" => selection.quote_hash,
               "shipping_method_code" => selection.shipping_method_code
             })

    assert {:ok, _checkout_with_shipping} =
             Checkout.set_shipping(actor, checkout_start.checkout_key, shipping_input)

    assert {:ok, finalize_input} = CheckoutFinalizeInput.new(%{})

    assert {:ok, _finalized_checkout} =
             Checkout.finalize_totals(actor, checkout_start.checkout_key, finalize_input)

    assert {:ok, create_intent_input} = CreateIntentForOrderInput.new(%{"provider" => "stripe"})

    assert {:error, error} =
             Payments.create_intent_for_order(
               actor,
               checkout_start.checkout_key,
               create_intent_input
             )

    assert error.code == "PAYMENT_PROVIDER_DISABLED"

    assert 0 ==
             PaymentIntent
             |> Ash.Query.filter(expr(order_id == ^checkout_start.order_id))
             |> Ash.count!(domain: Store.Payments, authorize?: false)
  end

  describe "Paystack Test Mode refund reconciliation" do
    setup context do
      previous = Application.fetch_env(:store, :paystack_refund_test_mode)
      previous_integration = Application.fetch_env(:store, :paystack_refund_integration_id)
      Application.put_env(:store, :paystack_refund_integration_id, 42)

      on_exit(fn ->
        case previous_integration do
          :error -> Application.delete_env(:store, :paystack_refund_integration_id)
          {:ok, old} -> Application.put_env(:store, :paystack_refund_integration_id, old)
        end
      end)

      Application.put_env(:store, :paystack_refund_test_mode, true)

      on_exit(fn ->
        case previous do
          :error -> Application.delete_env(:store, :paystack_refund_test_mode)
          {:ok, value} -> Application.put_env(:store, :paystack_refund_test_mode, value)
        end
      end)

      {user, checkout} =
        if context[:subscription_purchase] do
          {user, checkout, _plan} = subscription_checkout!()
          Application.put_env(:store, :paystack_subscription_test_mode, true)
          Application.put_env(:store, :paystack_credential_key, :crypto.strong_rand_bytes(32))
          configure_paystack!(checkout.grand_total_minor, {:subscription, to_string(user.email)})
          {user, checkout}
        else
          variant_id = published_variant_id!("ZAR")
          if context[:download], do: create_digital_link_for_variant!(variant_id)
          {user, checkout} = finalized_paystack_checkout!(variant_id, nil)
          configure_paystack!(checkout.grand_total_minor, "success")
          {user, checkout}
        end

      amount = checkout.grand_total_minor
      {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})
      {:ok, first} = Payments.create_intent_for_order(user, checkout.checkout_key, input)

      {:ok, success} =
        PaymentsFacade.observe_payment_intent_for_system(%ObservePaymentIntentInput{
          payment_intent_id: first.payment_intent_id
        })

      {:ok, %{outcome: :authoritative_success}} =
        PaymentsFacade.apply_observed_payment_outcome_for_system(success)

      attrs = %{
        order_id: checkout.order_id,
        payment_intent_id: first.payment_intent_id,
        requested_amount_minor: if(context[:partial], do: div(amount, 2), else: amount),
        currency: "ZAR",
        provider: :paystack,
        reason: "fixture",
        line_item_ids: []
      }

      opts =
        if context[:dispatch] do
          admin =
            TestFixtures.register_user!(email: TestFixtures.unique_email("paystack_refund_admin"))

          TestFixtures.assign_role!(admin, :admin)

          assert {:error, %{code: "STEP_UP_REQUIRED"}} =
                   Payments.request_refund(attrs, actor: admin)

          [actor: admin, context: %{step_up_at_mono_usec: Store.Support.Time.now_mono_usec()}]
        else
          [context: %{system?: true}, authorize?: false]
        end

      {:ok, refund} = Payments.request_refund(attrs, opts)

      data = %{
        transaction_reference: "checkout-" <> String.replace(checkout.order_id, "-", ""),
        refund_reference: "refund-" <> String.replace(refund.id, "-", ""),
        integration: 42,
        amount: Integer.to_string(refund.requested_amount_minor),
        currency: "ZAR",
        domain: "test",
        status: "processed"
      }

      %{refund: refund, data: data, attrs: attrs, opts: opts}
    end

    @tag dispatch: true, real_connections: true, jc284_refund_race: true
    test "competing refund claims survive worker death after the single POST", %{
      refund: refund,
      data: data
    } do
      stub_refund_lookup(data, :interrupt)

      {:ok, {{winner, first_monitor}, {loser, second_monitor}}} =
        Repo.transaction(fn ->
          [[holder]] =
            Repo.query!(
              "SELECT pg_backend_pid() FROM refunds WHERE id=$1::text::uuid FOR UPDATE",
              [refund.id]
            ).rows

          # First worker holds the dispatch update and waits for our refund lock.
          {first, blocker} = start_blocked_claim(refund.id, holder)
          # Second worker sees the same due row, then waits on the first update.
          {second, _} = start_blocked_claim(refund.id, blocker)
          {first, second}
        end)

      assert_receive {:refund_post, %{"reference" => reference, "amount" => amount}}, 5000
      assert reference == data.refund_reference
      assert amount == refund.requested_amount_minor
      assert_receive {:DOWN, ^first_monitor, :process, ^winner, :killed}, 5000
      assert_receive {:DOWN, ^second_monitor, :process, ^loser, :normal}, 5000
      refute_received :refund_lookup
      assert %{state: :submitted, provider_refund_id: nil} = Repo.get!(Payments.Refund, refund.id)
      assert [[1, false]] = dispatch_progress(refund.id)
      assert {:error, _} = cancel_refund(refund)

      make_refund_due!(refund.id)
      stub_refund_lookup(data, "processed")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received :refund_lookup
      refute_received {:refund_post, _}
      assert [[2, true]] = dispatch_progress(refund.id)
      assert fetch_order!(refund.order_id).state == :refunded

      assert Repo.get_by!(Store.Orders.RefundAdjustment, refund_id: refund.id).amount_minor ==
               -amount

      assert payment_application_count(refund.order_id) == 1
    end

    @tag dispatch: true, download: true
    test "signed refund and subsequent polling converge on one adjustment and revoked download",
         %{refund: refund, data: data} do
      [grant_job] = grant_jobs(%{"order_id" => refund.order_id})
      assert :ok = IssueGrantsForPaidOrderWorker.perform(grant_job)
      grant = Repo.get_by!(Store.Digital.DownloadGrant, order_id: refund.order_id)
      assert grant.status == :active

      stub_refund_lookup(data, "pending")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received {:refund_post, _}
      assert_received :refund_lookup
      assert Repo.get!(Store.Digital.DownloadGrant, grant.id).status == :active

      stub_refund_lookup(data, "processed")
      body = Jason.encode!(%{event: "refund.processed", data: data})

      deliver = fn ->
        conn = post_paystack(Phoenix.ConnTest.build_conn(), body)
        Phoenix.ConnTest.json_response(conn, 200)["data"]["webhook_receipt_id"]
      end

      id = deliver.()
      assert is_binary(id)
      refute_received :refund_lookup

      assert [job] =
               Oban.Testing.all_enqueued(Repo,
                 worker: ProcessRefundWebhookReceiptWorker,
                 args: %{"webhook_receipt_id" => id}
               )

      assert :ok = ProcessRefundWebhookReceiptWorker.perform(job)
      assert_received :refund_lookup
      assert Repo.get!(Payments.WebhookReceipt, id).processing_status == "processed"
      assert fetch_order!(refund.order_id).state == :refunded
      adjustment = Repo.get_by!(Store.Orders.RefundAdjustment, refund_id: refund.id)
      assert adjustment.amount_minor == -refund.requested_amount_minor
      revoked = Repo.get!(Store.Digital.DownloadGrant, grant.id)
      assert revoked.status == :revoked
      assert revoked.revoked_reason == "refund:" <> refund.id

      assert deliver.() == id
      assert :ok = ProcessRefundWebhookReceiptWorker.perform(job)
      refute_received :refund_lookup
      make_refund_due!(refund.id)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received :refund_lookup
      refute_received {:refund_post, _}
      assert Repo.get_by!(Store.Orders.RefundAdjustment, refund_id: refund.id).id == adjustment.id
      assert Repo.get_by!(Store.Digital.DownloadGrant, order_id: refund.order_id) == revoked
      assert payment_application_count(refund.order_id) == 1

      assert %{rows: [[true]]} =
               Repo.query!(
                 "SELECT completed_at IS NOT NULL FROM paystack_refund_dispatches WHERE refund_id=$1::text::uuid",
                 [refund.id]
               )
    end

    @tag dispatch: true, subscription_purchase: true
    test "subscription purchase refunds remain recorded without one-time dispatch", %{
      refund: refund
    } do
      assert Store.Repo.get!(Payments.Refund, refund.id).state == :requested

      assert %{rows: []} =
               Store.Repo.query!(
                 "SELECT 1 FROM paystack_refund_dispatches WHERE refund_id=$1::text::uuid",
                 [refund.id]
               )
    end

    @tag dispatch: true, partial: true
    test "lost submission response and missing events recover by lookup without a second POST", %{
      refund: refund,
      data: data,
      attrs: attrs,
      opts: opts
    } do
      assert {:ok, %{id: id}} = Payments.request_refund(attrs, opts)
      assert id == refund.id
      stub_refund_lookup(data, "pending")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(id)

      assert_received {:refund_post,
                       %{
                         "reference" => reference,
                         "amount" => amount,
                         "transaction" => 123_456_789,
                         "currency" => "ZAR"
                       }}

      assert reference == data.refund_reference
      assert amount == refund.requested_amount_minor
      assert_received :refund_lookup

      assert %{state: :submitted, provider_refund_id: "123"} =
               Store.Repo.get!(Payments.Refund, id)

      assert :ok = Payments.PaystackRefundDispatch.run_for_system(id)
      refute_received :refund_lookup
      stub_refund_lookup(data, "processed")
      make_refund_due!(id)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(id)
      assert_received :refund_lookup
      assert Store.Repo.get!(Payments.Refund, id).state == :succeeded

      assert Store.Repo.get_by!(Store.Orders.RefundAdjustment, refund_id: id).amount_minor ==
               -amount

      assert fetch_order!(refund.order_id).state == :paid
      make_refund_due!(id)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(id)
      refute_received :refund_lookup
      refute_received {:refund_post, _}
    end

    @tag dispatch: true
    test "an empty first lookup preserves the submitted claim and recovers without a webhook", %{
      refund: refund,
      data: data
    } do
      stub_refund_lookup(data, :missing)
      Application.put_env(:store, :paystack_refund_integration_id, 43)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      refute_received {:refund_post, _}
      Application.put_env(:store, :paystack_refund_integration_id, 42)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received {:refund_post, _}
      assert_received :refund_lookup

      assert %{state: :submitted, provider_refund_id: nil} =
               Store.Repo.get!(Payments.Refund, refund.id)

      make_refund_due!(refund.id)
      stub_refund_lookup(data, "processed")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received :refund_lookup
      refute_received {:refund_post, _}
      assert fetch_order!(refund.order_id).state == :refunded

      assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
               refund_job(refund_receipt!(%{data | integration: 43}))

      refute_received :refund_lookup
    end

    @tag dispatch: true
    test "cancellation before claim prevents submission", %{refund: refund, data: data} do
      stub_refund_lookup(data, "processed")
      assert {:ok, _} = cancel_refund(refund)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      refute_received {:refund_post, _}
      refute_received :refund_lookup
    end

    @tag dispatch: true
    test "an ambiguous claim prevents stale cancellation and exhausted work stays reserved", %{
      refund: refund,
      data: data
    } do
      stub_refund_lookup(data, "processing")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received {:refund_post, _}
      assert_received :refund_lookup
      assert {:error, _} = cancel_refund(refund)

      Store.Repo.query!(
        "UPDATE paystack_refund_dispatches SET attempts=9 WHERE refund_id=$1::text::uuid",
        [refund.id]
      )

      make_refund_due!(refund.id)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received :refund_lookup
      make_refund_due!(refund.id)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      refute_received :refund_lookup
      refute_received {:refund_post, _}
      assert Store.Repo.get!(Payments.Refund, refund.id).state == :submitted
    end

    test "only a submitted refund with both references can trigger lookup", %{
      refund: refund,
      data: data
    } do
      stub_refund_lookup(data, "processed")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      refute_received {:refund_post, _}
      assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} = refund_job(refund_receipt!(data))
      submit_fixture!(refund)

      for invalid <- [
            %{data | refund_reference: nil},
            %{data | transaction_reference: "checkout-" <> String.duplicate("0", 32)}
          ] do
        assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
                 refund_job(refund_receipt!(invalid))
      end

      refute_received :refund_lookup
      assert Store.Repo.get!(Payments.Refund, refund.id).state == :submitted
    end

    test "pending lookup retries and verified success settles once despite reordered receipts", %{
      refund: refund,
      data: data
    } do
      submit_fixture!(refund)
      receipt = refund_receipt!(data)
      stub_refund_lookup(data, "pending")
      assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} = refund_job(receipt)
      assert_receive :refund_lookup
      assert fetch_order!(refund.order_id).state == :paid
      refute Store.Repo.get_by(Store.Orders.RefundAdjustment, refund_id: refund.id)
      stub_refund_lookup(data, "processed")
      assert :ok = refund_job(receipt)
      assert_receive :refund_lookup
      assert :ok = refund_job(receipt)
      refute_received :refund_lookup
      assert :ok = refund_job(refund_receipt!(%{data | status: "pending"}))
      assert_receive :refund_lookup
      assert fetch_order!(refund.order_id).state == :refunded

      assert Store.Repo.get_by!(Store.Orders.RefundAdjustment, refund_id: refund.id).amount_minor ==
               -refund.requested_amount_minor

      assert Store.Repo.get_by!(PaymentApplication, order_id: refund.order_id).payment_intent_id ==
               refund.payment_intent_id
    end

    test "verified failure wins over a success notification", %{refund: refund, data: data} do
      submit_fixture!(refund)
      stub_refund_lookup(data, "failed")
      assert :ok = refund_job(refund_receipt!(data))
      assert Store.Repo.get!(Payments.Refund, refund.id).state == :failed
      assert fetch_order!(refund.order_id).state == :paid
      refute Store.Repo.get_by(Store.Orders.RefundAdjustment, refund_id: refund.id)
    end
  end

  defp setup_disposable_database!(kind) do
    assert System.get_env("GITHUB_ACTIONS") == "true"
    suffix = System.fetch_env!("STORE_TEST_DB_SUFFIX")
    assert suffix in ["_jc284_#{kind}_1", "_jc284_#{kind}_2"]
    database = "store_blueprint_test" <> suffix

    for repo <- [Repo, Store.DirectRepo] do
      assert repo.config()[:database] == database
      :ok = Sandbox.mode(repo, :auto)
      on_exit({:sandbox, repo}, fn -> Sandbox.mode(repo, :manual) end)
      assert [[^database]] = repo.query!("SELECT current_database()").rows
    end
  end

  defp start_blocked_claim(id, blocker, dispatch \\ Payments.PaystackRefundDispatch) do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        Repo.checkout(fn ->
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(parent, {:claim_backend, self(), backend})
          :ok = dispatch.run_for_system(id)
        end)
      end)

    assert_receive {:claim_backend, ^pid, worker}, 5000
    refute worker == blocker
    await_payment_lock(blocker, worker, 300)
    {{pid, monitor}, worker}
  end

  defp await_payment_lock(_, _, 0), do: flunk("payment worker did not reach the expected lock")

  defp await_payment_lock(blocker, worker, remaining) do
    unless Repo.query!("SELECT $1::integer[] && pg_blocking_pids($2::integer)", [
             List.wrap(blocker),
             worker
           ]).rows == [[true]] do
      Process.sleep(10)
      await_payment_lock(blocker, worker, remaining - 1)
    end
  end

  defp dispatch_progress(id) do
    Repo.query!(
      "SELECT attempts, completed_at IS NOT NULL FROM paystack_refund_dispatches WHERE refund_id=$1::text::uuid",
      [id]
    ).rows
  end

  defp make_refund_due!(id) do
    Store.Repo.query!(
      "UPDATE paystack_refund_dispatches SET next_attempt_at=timezone('utc',now()) WHERE refund_id=$1::text::uuid",
      [id]
    )
  end

  defp cancel_refund(refund) do
    refund
    |> Ash.Changeset.for_update(:cancel, %{finalized_at: DateTime.utc_now()},
      context: %{system?: true}
    )
    |> Ash.update(domain: Payments, authorize?: false)
  end

  defp submit_fixture!(refund) do
    refund
    |> Ash.Changeset.for_update(
      :mark_submitted,
      %{provider_refund_id: "123", submitted_at: DateTime.utc_now()},
      context: %{system?: true}
    )
    |> Ash.update!(domain: Payments, authorize?: false, context: %{system?: true})
  end

  defp refund_job(receipt),
    do:
      perform_job(ProcessRefundWebhookReceiptWorker, %{
        "webhook_receipt_id" => receipt.id
      })

  defp refund_receipt!(data) do
    event = "refund." <> data.status
    raw = Jason.encode!(%{event: event, data: data})
    hash = Base.encode16(:crypto.hash(:sha256, raw), case: :lower)

    Payments.WebhookReceipt
    |> Ash.Changeset.for_create(:ingest, %{
      provider: :paystack,
      provider_event_id: event <> ":" <> hash,
      event_type: event,
      raw_body: raw,
      headers: %{}
    })
    |> Ash.create!(domain: Payments, authorize?: false)
  end

  defp stub_refund_lookup(data, status) do
    owner = self()

    plug = fn
      %{method: "POST", request_path: "/refund"} = conn ->
        refute Repo.in_transaction?()
        {:ok, raw, conn} = Plug.Conn.read_body(conn)
        send(owner, {:refund_post, Jason.decode!(raw)})
        if status == :interrupt, do: Process.exit(self(), :kill)

        Plug.Conn.send_resp(conn, 504, "")

      %{method: "GET", request_path: "/refund"} = conn ->
        refute Repo.in_transaction?()
        send(owner, :refund_lookup)
        assert URI.decode_query(conn.query_string) == %{"reference" => data.refund_reference}

        row = %{
          transaction: Map.get(data, :transaction_id, 123_456_789),
          integration: Map.get(data, :integration, 42),
          id: Map.get(data, :provider_refund_id, 123),
          reference: data.refund_reference,
          currency: Map.get(data, :currency, "ZAR"),
          amount: String.to_integer(data.amount),
          domain: Map.get(data, :domain, "test"),
          status: status
        }

        rows = if status == :missing, do: [], else: [row]

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(
          200,
          Jason.encode!(%{status: true, meta: %{total: length(rows)}, data: rows})
        )
    end

    Application.put_env(:store, :payments,
      enabled_providers: [:paystack],
      paystack: [
        restricted_key: "rk_test_fixture",
        webhook_signing_secret: "whsec_controller_fixture",
        request_options: [plug: plug]
      ]
    )
  end

  test "Paystack checkout binds the exact reference and applies verified payment once" do
    {user, checkout} = finalized_paystack_checkout!()
    reference = "checkout-" <> String.replace(checkout.order_id, "-", "")
    amount = checkout.grand_total_minor

    configure_paystack!(amount, "failed")
    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})

    assert {:ok, first} = Payments.create_intent_for_order(user, checkout.checkout_key, input)
    assert first.redirect_url == "https://checkout.paystack.com/test-session"
    assert first.state == :submitted

    assert_receive {:paystack_initialized,
                    %{
                      "reference" => ^reference,
                      "amount" => ^amount,
                      "currency" => "ZAR",
                      "email" => payer_email
                    }}

    assert payer_email == to_string(user.email)

    assert Store.Repo.get!(PaymentIntent, first.payment_intent_id).provider_request_reference ==
             reference

    assert {:ok, %{duplicate?: true, redirect_url: same_url}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    assert same_url == first.redirect_url
    refute_received {:paystack_initialized, _}

    verification = %ObservePaymentIntentInput{payment_intent_id: first.payment_intent_id}
    assert {:ok, failure} = PaymentsFacade.observe_payment_intent_for_system(verification)
    assert failure.observation.normalized_outcome == :failure_observation
    assert failure.observation.metadata.feedback.code == "PAYMENT_FAILED"

    assert {:ok, %{outcome: :unresolved}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(failure)

    assert fetch_order!(checkout.order_id).state == :pending_payment

    configure_paystack!(amount + 1, "success")

    assert {:ok, %{eligibility: {:error, :amount_mismatch}} = mismatched} =
             PaymentsFacade.observe_payment_intent_for_system(verification)

    assert {:ok, %{outcome: :reconciliation_required}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(mismatched)

    assert fetch_order!(checkout.order_id).state == :pending_payment

    configure_paystack!(amount, "success")

    assert {:ok, %{eligibility: :eligible} = success} =
             PaymentsFacade.observe_payment_intent_for_system(verification)

    assert {:ok, %{outcome: :authoritative_success}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(success)

    assert {:ok, %{outcome: :already_applied_success}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(success)

    assert fetch_order!(checkout.order_id).state == :paid
  end

  test "Paystack renewal verification uses the stored reference, transaction, customer and method" do
    {_user, checkout} = finalized_paystack_checkout!()
    reference = "renewal-" <> String.replace(Ash.UUIDv7.generate(), "-", "")
    amount = checkout.grand_total_minor

    intent =
      PaymentIntent
      |> Ash.Changeset.for_create(
        :create,
        %{
          order_id: checkout.order_id,
          provider: :paystack,
          currency: "ZAR",
          amount_received_minor: amount,
          provider_request_reference: reference,
          provider_payment_id: "123456789",
          provider_customer_ref: "CUS_original",
          provider_payment_method_ref: "AUTH_original"
        },
        context: %{system?: true}
      )
      |> Ash.create!(domain: Store.Payments, authorize?: false)

    input = %ObservePaymentIntentInput{payment_intent_id: intent.id}
    configure_paystack!(amount, {:card, 123_456_789, "AUTH_original"})

    assert {:ok, %{eligibility: :eligible, evidence: evidence, observation: observation}} =
             PaymentsFacade.observe_payment_intent_for_system(input)

    assert observation.provider_reference == reference
    assert evidence.payment_intent_id == intent.id
    refute inspect(evidence) =~ "AUTH_original"

    configure_paystack!(amount, {:card, 123_456_790, "AUTH_original"})

    assert {:ok, %{eligibility: {:error, :provider_transaction_mismatch}}} =
             PaymentsFacade.observe_payment_intent_for_system(input)

    configure_paystack!(amount, {:card, 123_456_789, "AUTH_replacement"})

    assert {:error, %{code: "PAYMENT_EVENT_UNVERIFIED"}} =
             PaymentsFacade.observe_payment_intent_for_system(input)
  end

  test "an intent from the old Paystack scaffold requires review before dispatch" do
    {user, checkout} = finalized_paystack_checkout!()
    configure_paystack!(checkout.grand_total_minor, "ongoing")

    assert {:ok, %{payment_intent: legacy}} =
             Payments.create_or_reuse_payment_intent(%{
               order_id: checkout.order_id,
               amount_received_minor: checkout.grand_total_minor,
               currency: "ZAR",
               provider: :paystack
             })

    assert legacy.provider_request_reference == nil
    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})

    assert {:error,
            %{code: "PAYMENT_OUTCOME_UNRESOLVED", meta: %{reason: :missing_durable_reference}}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    refute_received {:paystack_initialized, _}
    assert Store.Repo.get!(PaymentIntent, legacy.id).provider_request_reference == nil
  end

  test "overlapping Pay clicks share one reference and a later click resumes the winning URL" do
    {user, checkout} = finalized_paystack_checkout!()
    test_pid = self()
    {:ok, submissions} = Agent.start_link(fn -> 0 end)

    configure_paystack!(checkout.grand_total_minor, "ongoing", fn conn, request ->
      case Agent.get_and_update(submissions, fn count -> {count, count + 1} end) do
        0 ->
          send(test_pid, {:initialize_waiting, self()})

          receive do
            :finish_initialize -> paystack_initialize_success(conn, request)
          after
            8_000 -> paystack_error(conn, 408, "request_timeout")
          end

        1 ->
          paystack_error(conn, 400, "duplicate_reference")
      end
    end)

    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})
    pay = fn -> Payments.create_intent_for_order(user, checkout.checkout_key, input) end
    first_click = Task.async(pay)
    first_request = receive_paystack_initialization!()

    provider_pid =
      receive do
        {:initialize_waiting, pid} -> pid
      after
        2_000 -> flunk("Paystack initialize never reached the response barrier")
      end

    try do
      assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} = pay.()
      assert receive_paystack_initialization!() == first_request
      assert fetch_order!(checkout.order_id).state == :pending_provider_setup
    after
      send(provider_pid, :finish_initialize)
    end

    assert {:ok, first} = Task.await(first_click)

    assert {:ok, %{duplicate?: true, payment_intent_id: id, redirect_url: url}} = pay.()
    assert id == first.payment_intent_id
    assert url == first.redirect_url
    assert_single_paystack_intent!(checkout.order_id, id, first_request["reference"])
    assert Agent.get(submissions, & &1) == 2
  end

  test "lost initialize response holds the original reference until verification proves payment" do
    {user, checkout} = finalized_paystack_checkout!()
    amount = checkout.grand_total_minor
    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})
    pay = fn -> Payments.create_intent_for_order(user, checkout.checkout_key, input) end

    configure_paystack!(amount, :not_found, fn conn, _ ->
      paystack_error(conn, 408, "request_timeout")
    end)

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} = pay.()
    request = receive_paystack_initialization!()
    intent = Store.Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
    assert intent.state == :created
    assert intent.provider_checkout_url == nil
    assert fetch_order!(checkout.order_id).state == :pending_provider_setup

    verification = %ObservePaymentIntentInput{payment_intent_id: intent.id}

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             PaymentsFacade.observe_payment_intent_for_system(verification)

    configure_paystack!(amount, "ongoing", fn conn, _ ->
      paystack_error(conn, 400, "duplicate_reference")
    end)

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} = pay.()
    assert receive_paystack_initialization!() == request
    assert_single_paystack_intent!(checkout.order_id, intent.id, request["reference"])

    assert {:ok, ongoing} = PaymentsFacade.observe_payment_intent_for_system(verification)

    assert {:ok, %{outcome: :unresolved}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(ongoing)

    assert {:error, %{code: "PAYMENT_EVENT_UNVERIFIED"}} =
             Interlocks.apply_payment_success_once(intent)

    assert payment_application_count(checkout.order_id) == 0

    configure_paystack!(amount, "success")

    assert {:ok, %{eligibility: :eligible} = success} =
             PaymentsFacade.observe_payment_intent_for_system(verification)

    assert {:ok, %{outcome: :authoritative_success}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(success)

    assert {:ok, %{outcome: :already_applied_success}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(success)

    assert fetch_order!(checkout.order_id).state == :paid
    assert Store.Repo.get!(PaymentIntent, intent.id).state == :succeeded
    assert payment_application_count(checkout.order_id) == 1
    assert {:error, %{code: "PAYMENT_ALREADY_SUCCEEDED"}} = pay.()
    refute_received {:paystack_initialized, _}
  end

  test "scheduled recovery verifies a lost initialize response until payment is applied" do
    {user, checkout} = finalized_paystack_checkout!()
    amount = checkout.grand_total_minor
    owner = self()
    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})
    pay = fn -> Payments.create_intent_for_order(user, checkout.checkout_key, input) end

    initialize = fn conn, _request ->
      intent = Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
      send(owner, {:jobs_before_post, recovery_jobs(intent.id)})
      paystack_error(conn, 408, "request_timeout")
    end

    configure_paystack!(amount, :not_found, initialize)
    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} = pay.()
    request = receive_paystack_initialization!()
    intent = Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
    assert_receive {:jobs_before_post, [job]}
    assert job.state == "scheduled"
    assert [^job] = recovery_jobs(intent.id)

    assert {:snooze, 60} = RecoverPaystackCheckoutWorker.perform(job)
    assert_receive {:recovery_verify, reference, false}
    assert reference == request["reference"]
    assert payment_application_count(checkout.order_id) == 0

    configure_paystack!(amount, "ongoing", initialize)
    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} = pay.()
    assert receive_paystack_initialization!() == request
    assert [^job] = recovery_jobs(intent.id)
    assert {:snooze, 60} = RecoverPaystackCheckoutWorker.perform(job)
    assert_receive {:recovery_verify, ^reference, false}
    assert payment_application_count(checkout.order_id) == 0

    configure_paystack!(amount + 1, "success", initialize)
    assert {:snooze, 60} = RecoverPaystackCheckoutWorker.perform(job)
    assert_receive {:recovery_verify, ^reference, false}
    assert payment_application_count(checkout.order_id) == 0

    configure_paystack!(amount, "success", initialize)
    assert :ok = RecoverPaystackCheckoutWorker.perform(job)
    assert_receive {:recovery_verify, ^reference, false}
    assert fetch_order!(checkout.order_id).state == :paid
    assert Repo.get!(PaymentIntent, intent.id).state == :succeeded
    assert payment_application_count(checkout.order_id) == 1
    assert :ok = RecoverPaystackCheckoutWorker.perform(job)
    refute_received {:recovery_verify, _, _}
    refute_received {:paystack_initialized, _}
    assert payment_application_count(checkout.order_id) == 1
  end

  test "a retry during the final verification preserves a scheduled lookup after acknowledgement" do
    {user, checkout, input, job} = interrupted_checkout!()
    order = fetch_order!(checkout.order_id)
    ttl = Store.Orders.pending_provider_setup_ttl_seconds()
    started_at = DateTime.add(DateTime.utc_now(), 30 - ttl, :second)

    {1, _} =
      Repo.update_all(from(o in Order, where: o.id == ^order.id),
        set: [provider_setup_started_at: started_at]
      )

    running = claim_checkout_job!(job, DateTime.utc_now())

    configure_paystack!(
      checkout.grand_total_minor,
      {:pause, self(), "ongoing"},
      &initialize_timeout/2
    )

    poll = Task.async(fn -> RecoverPaystackCheckoutWorker.perform(running) end)
    assert_receive {:paused_verify, verifier}, 5_000

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    receive_paystack_initialization!()
    send(verifier, :resume_verify)
    assert :ok = Task.await(poll)
    assert :ok = Oban.Engine.complete_job(Oban.config(), running)

    assert [successor] = recovery_jobs(job.args["payment_intent_id"])
    assert successor.id == job.id
    assert successor.state == "scheduled"
    assert successor.attempt == 0
    assert_recovered_checkout!(checkout, successor)
  end

  test "a verified lookup cannot apply after the pending setup window changes during GET" do
    {user, checkout, input, job} = interrupted_checkout!()
    configure_paystack!(checkout.grand_total_minor, {:pause, self(), "success"})
    poll = Task.async(fn -> RecoverPaystackCheckoutWorker.perform(job) end)
    assert_receive {:paused_verify, verifier}, 5_000

    expired_start =
      DateTime.add(
        DateTime.utc_now(),
        -Store.Orders.pending_provider_setup_ttl_seconds(),
        :second
      )

    {1, _} =
      Repo.update_all(from(o in Order, where: o.id == ^checkout.order_id),
        set: [provider_setup_started_at: expired_start]
      )

    send(verifier, :resume_verify)
    assert :ok = Task.await(poll)
    assert fetch_order!(checkout.order_id).state == :pending_provider_setup
    assert payment_application_count(checkout.order_id) == 0
    staff = review_staff!()

    assert [%{"provenance" => "deadline_reached", "deadline_at" => %NaiveDateTime{}}] =
             reviews(staff, checkout)

    assert :ok = RecoverPaystackCheckoutWorker.perform(job)

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    # An in-flight initialization may still persist its URL after the hold.
    Repo.update_all(from(i in PaymentIntent, where: i.order_id == ^checkout.order_id),
      set: [provider_checkout_url: "https://checkout.paystack.com/test-session"]
    )

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    refute_received {:paystack_initialized, _}

    assert {:ok, %{recovered_count: 0, swept_count: 1}} =
             ExpirePendingProviderSetupOrdersWorker.sweep()

    assert [%{"provenance" => "setup_expired"}] = reviews(staff, checkout)
  end

  test "the expiry sweep can win while a successful verification is in flight" do
    {_, checkout, _, job} = interrupted_checkout!()
    configure_paystack!(checkout.grand_total_minor, {:pause, self(), "success"})
    poll = Task.async(fn -> RecoverPaystackCheckoutWorker.perform(job) end)
    assert_receive {:paused_verify, verifier}, 5_000
    future = DateTime.add(DateTime.utc_now(), 61, :second)

    assert {:ok, %{swept_count: 1}} =
             ExpirePendingProviderSetupOrdersWorker.sweep(future, ttl_seconds: 60)

    send(verifier, :resume_verify)
    assert :ok = Task.await(poll)
    assert [%{"provenance" => "setup_expired"}] = reviews(review_staff!(), checkout)
    assert fetch_order!(checkout.order_id).state == :cancelled
    assert payment_application_count(checkout.order_id) == 0
  end

  test "a lost checkout worker claim is rescued once and a fresh claim is left alone" do
    {_, checkout, _, job} = interrupted_checkout!()
    running = claim_checkout_job!(job, DateTime.add(DateTime.utc_now(), -120, :second))

    assert {:ok, [%{id: id, state: "available"}]} =
             Payments.rescue_paystack_checkout_polls_for_system(job.id)

    assert id == job.id
    assert [available] = recovery_jobs(job.args["payment_intent_id"])
    restarted = claim_checkout_job!(available, DateTime.utc_now())
    assert {:ok, []} = Payments.rescue_paystack_checkout_polls_for_system(job.id)
    assert :ok = Oban.Engine.complete_job(Oban.config(), running)
    assert Store.DirectRepo.get!(Oban.Job, job.id).state == "executing"
    assert_recovered_checkout!(checkout, restarted)
  end

  defp interrupted_checkout!, do: interrupted_checkout!(finalized_paystack_checkout!())

  defp interrupted_checkout!({user, checkout}) do
    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})
    configure_paystack!(checkout.grand_total_minor, "ongoing", &initialize_timeout/2)

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    receive_paystack_initialization!()
    intent = Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
    assert [job] = recovery_jobs(intent.id)
    {user, checkout, input, job}
  end

  defp initialize_timeout(conn, _), do: paystack_error(conn, 408, "request_timeout")

  defp claim_checkout_job!(job, attempted_at) do
    job
    |> Ecto.Changeset.change(
      state: "executing",
      attempt: job.attempt + 1,
      attempted_at: attempted_at
    )
    |> Store.DirectRepo.update!()
  end

  defp assert_recovered_checkout!(checkout, job) do
    configure_paystack!(checkout.grand_total_minor, "success")
    assert :ok = RecoverPaystackCheckoutWorker.perform(job)
    assert fetch_order!(checkout.order_id).state == :paid
    assert payment_application_count(checkout.order_id) == 1
    refute_received {:paystack_initialized, _}
  end

  test "recovery stops polling at the setup deadline even before the expiry sweep" do
    {_, checkout, _, job} = interrupted_checkout!()
    config = Application.fetch_env!(:store, :payments)
    Application.put_env(:store, :payments, Keyword.put(config, :enabled_providers, []))
    assert :ok = RecoverPaystackCheckoutWorker.perform(job)
    refute_received {:recovery_verify, _, _}

    Application.put_env(:store, :payments, Keyword.put(config, :provider_setup_ttl_seconds, 45))
    assert :ok = RecoverPaystackCheckoutWorker.perform(job)
    assert_receive {:recovery_verify, _, false}

    order = fetch_order!(checkout.order_id)
    started_at = DateTime.add(order.provider_setup_started_at, -60, :second)

    {1, _} =
      Repo.update_all(from(o in Order, where: o.id == ^order.id),
        set: [provider_setup_started_at: started_at]
      )

    configure_paystack!(checkout.grand_total_minor, "success")
    assert :ok = RecoverPaystackCheckoutWorker.perform(job)
    refute_received {:recovery_verify, _, _}
    assert fetch_order!(order.id).state == :pending_provider_setup
    assert payment_application_count(order.id) == 0
  end

  @tag real_connections: true, jc284_checkout_race: true
  test "recovery does not apply success after the setup expires while waiting for the order lock" do
    {_, checkout, _, job} = interrupted_checkout!()
    intent = Repo.get!(PaymentIntent, job.args["payment_intent_id"])
    configure_paystack!(checkout.grand_total_minor, "success")
    deadline = DateTime.add(DateTime.utc_now(), 4, :second)

    started_at =
      DateTime.add(deadline, -Store.Orders.pending_provider_setup_ttl_seconds(), :second)

    {1, _} =
      Repo.update_all(from(o in Order, where: o.id == ^checkout.order_id),
        set: [provider_setup_started_at: started_at]
      )

    parent = self()

    {:ok, {worker, monitor}} =
      Repo.transaction(fn ->
        [[holder]] =
          Repo.query!("SELECT pg_backend_pid() FROM orders WHERE id=$1::text::uuid FOR UPDATE", [
            checkout.order_id
          ]).rows

        {worker, monitor} =
          spawn_monitor(fn ->
            Repo.checkout(fn ->
              [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
              send(parent, {:checkout_backend, self(), backend})
              send(parent, {:checkout_result, RecoverPaystackCheckoutWorker.perform(job)})
            end)
          end)

        assert_receive {:checkout_backend, ^worker, backend}, 5000
        assert_receive {:recovery_verify, reference, false}, 5000
        assert reference == intent.provider_request_reference
        refute backend == holder
        await_payment_lock(holder, backend, 300)

        # Only start waiting for expiry once PostgreSQL confirms the worker is blocked.
        remaining = DateTime.diff(deadline, DateTime.utc_now(), :millisecond)
        assert remaining > 0
        Process.sleep(remaining + 1)
        assert DateTime.compare(DateTime.utc_now(), deadline) != :lt

        {worker, monitor}
      end)

    assert_receive {:checkout_result, :ok}, 5000
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 5000
    assert fetch_order!(checkout.order_id).state == :pending_provider_setup
    assert Repo.get!(PaymentIntent, intent.id).state == :created
    assert payment_application_count(checkout.order_id) == 0
    assert [%{"provenance" => "deadline_reached"}] = reviews(review_staff!(), checkout)
    refute_received {:paystack_initialized, _}
  end

  @tag real_connections: true, jc284_refresh_race: true
  test "a refresh waiting behind a review hold cannot extend setup or initialize again" do
    {user, checkout, input, success, started_at} = expired_checkout_observation!()

    {:ok, retry} =
      Repo.transaction(fn ->
        assert {:error, %{meta: %{late_checkout_review: true}}} =
                 PaymentsFacade.apply_observed_payment_outcome_for_system(success)

        [[holder]] = Repo.query!("SELECT pg_backend_pid()").rows
        start_blocked_refresh(holder, user, checkout, input)
      end)

    assert_blocked_refresh(retry, checkout, started_at)
  end

  @tag real_connections: true, jc284_certification_race: true
  test "checkout success locks out refresh before inserting the review hold" do
    {user, checkout, input, success, started_at} = expired_checkout_observation!()

    {:ok, {verification, retry}} =
      Repo.transaction(fn ->
        # Hold the FK target so the certification INSERT must wait before the hold exists.
        [[holder]] =
          Repo.query!(
            "SELECT pg_backend_pid() FROM payment_attempts WHERE id = $1::text::uuid FOR UPDATE",
            [success.evidence.id]
          ).rows

        {verification, backend} =
          start_blocked_checkout(holder, fn ->
            PaymentsFacade.apply_observed_payment_outcome_for_system(success)
          end)

        refute Payments.LateCheckouts.held?(checkout.order_id)
        {verification, start_blocked_refresh(backend, user, checkout, input)}
      end)

    assert {:error, %{meta: %{late_checkout_review: true}}} = checkout_result(verification)
    assert_blocked_refresh(retry, checkout, started_at)

    assert [%{"provenance" => "deadline_reached", "provider_transaction_id" => "123456789"}] =
             reviews(review_staff!(), checkout)

    assert payment_application_count(checkout.order_id) == 0
    assert Repo.get!(PaymentIntent, success.payment_intent.id).state == :created

    for worker <- [
          IssueGrantsForPaidOrderWorker,
          EnsureFulfillmentForPaidOrderWorker,
          EnsureSubscriptionsForPaidOrderWorker
        ] do
      refute_enqueued(worker: worker, args: %{"order_id" => checkout.order_id})
    end
  end

  defp expired_checkout_observation! do
    {user, checkout, input, job} = interrupted_checkout!()
    configure_paystack!(checkout.grand_total_minor, "success")
    verification = %ObservePaymentIntentInput{payment_intent_id: job.args["payment_intent_id"]}
    assert {:ok, success} = PaymentsFacade.observe_payment_intent_for_system(verification)

    started_at =
      DateTime.add(
        DateTime.utc_now(),
        -Store.Orders.pending_provider_setup_ttl_seconds(),
        :second
      )

    {1, _} =
      Repo.update_all(from(o in Order, where: o.id == ^checkout.order_id),
        set: [provider_setup_started_at: started_at]
      )

    {user, checkout, input, success, started_at}
  end

  defp start_blocked_refresh(holder, user, checkout, input) do
    {retry, _backend} =
      start_blocked_checkout(holder, fn ->
        Payments.create_intent_for_order(user, checkout.checkout_key, input)
      end)

    retry
  end

  defp start_blocked_checkout(holder, operation) do
    parent = self()

    {worker, monitor} =
      spawn_monitor(fn ->
        Repo.checkout(fn ->
          [[backend]] = Repo.query!("SELECT pg_backend_pid()").rows
          send(parent, {:checkout_backend, self(), backend})
          send(parent, {:checkout_result, self(), operation.()})
        end)
      end)

    assert_receive {:checkout_backend, ^worker, backend}, 5000
    refute backend == holder
    await_payment_lock(holder, backend, 300)
    {{worker, monitor}, backend}
  end

  defp checkout_result({worker, monitor}) do
    assert_receive {:checkout_result, ^worker, result}, 5000
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 5000
    result
  end

  defp assert_blocked_refresh(retry, checkout, started_at) do
    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} = checkout_result(retry)

    assert %{state: :pending_provider_setup, provider_setup_started_at: ^started_at} =
             fetch_order!(checkout.order_id)

    refute_received {:paystack_initialized, _}
  end

  test "a verified success after stale setup cancellation does not apply payment" do
    {user, checkout} = finalized_paystack_checkout!()
    amount = checkout.grand_total_minor
    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})

    configure_paystack!(amount, "ongoing", fn conn, _ ->
      paystack_error(conn, 408, "request_timeout")
    end)

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    request = receive_paystack_initialization!()
    order = fetch_order!(checkout.order_id)
    intent = Store.Repo.get_by!(PaymentIntent, order_id: order.id)
    assert order.state == :pending_provider_setup
    future = DateTime.add(order.provider_setup_started_at, 61, :second)

    assert {:ok, %{recovered_count: 0, swept_count: 1, order_ids: [order_id]}} =
             ExpirePendingProviderSetupOrdersWorker.sweep(future, ttl_seconds: 60)

    assert order_id == order.id
    assert fetch_order!(order.id).state == :cancelled
    refute_received {:paystack_initialized, _}

    configure_paystack!(amount, "success")
    assert [job] = recovery_jobs(intent.id)
    assert :ok = RecoverPaystackCheckoutWorker.perform(job)
    refute_received {:recovery_verify, _, _}
    assert payment_application_count(order.id) == 0

    verification = %ObservePaymentIntentInput{payment_intent_id: intent.id}

    assert {:ok, %{eligibility: :eligible} = success} =
             PaymentsFacade.observe_payment_intent_for_system(verification)

    assert {:error,
            %{code: "PAYMENT_EVENT_UNVERIFIED", message: "order is not in a payable state"}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(success)

    assert fetch_order!(order.id).state == :cancelled
    assert Store.Repo.get!(PaymentIntent, intent.id).state == :created
    assert payment_application_count(order.id) == 0
    assert_single_paystack_intent!(order.id, intent.id, request["reference"])
    staff = review_staff!()

    assert [
             %{
               "provenance" => "setup_expired",
               "provider_transaction_id" => "123456789",
               "amount_minor" => ^amount,
               "expired_at" => %NaiveDateTime{}
             }
           ] = reviews(staff, checkout)
  end

  test "unproven cancellation keeps separate exact charges and acknowledges only verified receipts" do
    {user, checkout, _, job} = interrupted_checkout!()
    intent = Repo.get!(PaymentIntent, job.args["payment_intent_id"])
    order = fetch_order!(checkout.order_id)

    order
    |> Ash.Changeset.for_update(:cancel, %{}, context: %{system?: true})
    |> Ash.update!(domain: Store.Orders, authorize?: false, context: %{system?: true})

    staff = review_staff!()
    q = %LateCheckoutQuery{order_ref: order.order_ref}

    assert {:error, %{code: "FORBIDDEN"}} =
             PaymentsFacade.list_late_paystack_checkouts_for_admin(
               Map.put(user, :role, :admin),
               q
             )

    assert {:error, %{code: "VALIDATION_ERROR"}} =
             PaymentsFacade.list_late_paystack_checkouts_for_admin(staff, %{q | limit: 51})

    amount = checkout.grand_total_minor
    receipt = checkout_receipt_job!(intent.provider_request_reference, amount, 123_456_789)
    configure_paystack!(amount + 1, "success")
    assert {:error, _} = ProcessWebhookReceiptWorker.perform(receipt)
    assert [] = reviews(staff, checkout)
    configure_paystack!(amount, "success")
    assert :ok = ProcessWebhookReceiptWorker.perform(receipt)

    assert Repo.get!(Payments.WebhookReceipt, receipt.args["webhook_receipt_id"]).processing_status ==
             "processed"

    assert :ok = ProcessWebhookReceiptWorker.perform(receipt)

    assert [%{"provenance" => "cancellation_unconfirmed", "expired_at" => nil} = first] =
             reviews(staff, checkout)

    verification = %ObservePaymentIntentInput{payment_intent_id: intent.id}
    assert {:ok, success} = PaymentsFacade.observe_payment_intent_for_system(verification)

    assert {:error, %{meta: %{late_checkout_review: true}}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(success)

    assert [^first] = reviews(staff, checkout)

    configure_paystack!(amount, {:card, 123_456_790, "AUTH_fixture"})

    assert :ok =
             ProcessWebhookReceiptWorker.perform(
               checkout_receipt_job!(intent.provider_request_reference, amount, 123_456_790)
             )

    assert {:ok, [%{"provider_transaction_id" => "123456790"} = second]} =
             PaymentsFacade.list_late_paystack_checkouts_for_admin(staff, %{q | limit: 1})

    assert {:ok, [^first]} =
             PaymentsFacade.list_late_paystack_checkouts_for_admin(staff, %{
               q
               | before_id: second["payment_attempt_id"]
             })

    assert payment_application_count(order.id) == 0
    assert fetch_order!(order.id).state == :cancelled

    for worker <- [
          IssueGrantsForPaidOrderWorker,
          EnsureFulfillmentForPaidOrderWorker,
          EnsureSubscriptionsForPaidOrderWorker
        ] do
      refute_enqueued(worker: worker, args: %{"order_id" => order.id})
    end
  end

  defp enable_refund_dispatch! do
    for {key, value} <- [paystack_refund_test_mode: true, paystack_refund_integration_id: 42] do
      previous = Application.fetch_env(:store, key)
      Application.put_env(:store, key, value)

      on_exit(fn -> restore_refund_setting(key, previous) end)
    end
  end

  defp restore_refund_setting(key, :error), do: Application.delete_env(:store, key)
  defp restore_refund_setting(key, {:ok, old}), do: Application.put_env(:store, key, old)

  describe "refunds for late replacement orders" do
    setup do
      enable_refund_dispatch!()

      {checkout, attempt_id} = cancelled_late_checkout!()
      admin = reservation_staff!(:admin)
      original = fetch_order!(checkout.order_id)
      intent = Repo.get_by!(PaymentIntent, order_id: original.id)

      assert {:ok, %{order_id: replacement_id}} =
               replace_late(admin, replacement_input(attempt_id))

      attrs = %{
        order_id: replacement_id,
        payment_intent_id: intent.id,
        requested_amount_minor: div(checkout.grand_total_minor, 2),
        currency: "ZAR",
        provider: :paystack,
        reason: "replacement refund",
        line_item_ids: []
      }

      %{
        checkout: checkout,
        attempt_id: attempt_id,
        admin: admin,
        original: original,
        intent: intent,
        attrs: attrs,
        opts: [actor: admin, context: recent_step_up()]
      }
    end

    @tag real_connections: true, jc284_after_sale_race: true
    test "concurrent partial settlements close only the replacement", ctx do
      %{attrs: attrs, opts: opts, intent: intent, checkout: checkout} = ctx
      remaining = checkout.grand_total_minor - attrs.requested_amount_minor
      assert {:ok, first} = Payments.request_refund(attrs, opts)

      assert {:ok, second} =
               Payments.request_refund(
                 %{attrs | requested_amount_minor: remaining, reason: "remaining balance"},
                 opts
               )

      # Both workers must pass verification and reach the replacement lock
      # before either can commit its adjustment and check the final balance.
      {:ok, {one, two}} =
        Repo.transaction(fn ->
          [[holder]] =
            Repo.query!(
              "SELECT pg_backend_pid() FROM orders WHERE id=$1::text::uuid FOR NO KEY UPDATE",
              [attrs.order_id]
            ).rows

          stub_refund_lookup(replacement_refund_data(first, intent), "processed")

          {one, waiter} =
            start_blocked_checkout(holder, fn ->
              Payments.PaystackRefundDispatch.run_for_system(first.id)
            end)

          assert_received :refund_lookup

          stub_refund_lookup(
            Map.put(replacement_refund_data(second, intent), :provider_refund_id, 124),
            "processed"
          )

          {two, _} =
            start_blocked_checkout([holder, waiter], fn ->
              Payments.PaystackRefundDispatch.run_for_system(second.id)
            end)

          assert_received :refund_lookup
          {one, two}
        end)

      assert :ok = checkout_result(one)
      assert :ok = checkout_result(two)
      assert fetch_order!(attrs.order_id).state == :refunded
      assert fetch_order!(checkout.order_id).state == :cancelled

      for refund <- [first, second] do
        adjustment = Repo.get_by!(Store.Orders.RefundAdjustment, refund_id: refund.id)
        assert adjustment.order_id == attrs.order_id
        assert adjustment.amount_minor == -refund.requested_amount_minor
      end
    end

    test "inconsistent allocation stops approval and a queued submission", %{
      attrs: attrs,
      opts: opts,
      intent: intent
    } do
      assert {:ok, refund} = Payments.request_refund(attrs, opts)
      stub_refund_lookup(replacement_refund_data(refund, intent), "processed")

      assert %{num_rows: 1} =
               Repo.query!(
                 "UPDATE late_checkout_allocations SET amount_minor=amount_minor - 1 WHERE replacement_order_id=$1::text::uuid",
                 [attrs.order_id]
               )

      assert {:error, %{code: "REFUND_NOT_ALLOWED"}} =
               Payments.request_refund(%{attrs | reason: "second request"}, opts)

      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert Repo.get!(Payments.Refund, refund.id).state == :requested
      refute_received {:refund_post, _}
      refute_received :refund_lookup
    end

    test "partial lookup and verified webhook settle the remaining balance once", ctx do
      %{attrs: attrs, opts: opts, original: original, intent: intent, checkout: checkout} = ctx
      amount = attrs.requested_amount_minor
      remaining = checkout.grand_total_minor - amount
      assert {:ok, first} = Payments.request_refund(attrs, opts)
      assert {:ok, %{id: first_id}} = Payments.request_refund(attrs, opts)
      assert first_id == first.id
      data = replacement_refund_data(first, intent)
      stub_refund_lookup(data, "processed")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(first.id)
      assert_received {:refund_post, %{"transaction" => 123_456_789, "amount" => ^amount}}
      assert_received :refund_lookup
      assert Repo.get!(Payments.Refund, first.id).state == :succeeded
      assert fetch_order!(attrs.order_id).state == :paid

      assert Repo.get_by!(Store.Orders.RefundAdjustment, refund_id: first.id).amount_minor ==
               -amount

      assert {:error, %{code: "REFUND_EXCEEDS_REFUNDABLE"}} =
               Payments.request_refund(%{attrs | requested_amount_minor: remaining + 1}, opts)

      assert {:ok, second} =
               Payments.request_refund(
                 %{attrs | requested_amount_minor: remaining, reason: "remaining balance"},
                 opts
               )

      second_data = replacement_refund_data(second, intent)
      lookup = Map.put(second_data, :provider_refund_id, 124)
      stub_refund_lookup(lookup, "pending")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(second.id)
      assert_received {:refund_post, %{"transaction" => 123_456_789, "amount" => ^remaining}}
      assert_received :refund_lookup
      stub_refund_lookup(lookup, "processed")
      body = Jason.encode!(%{event: "refund.processed", data: second_data})

      deliver = fn ->
        conn = post_paystack(Phoenix.ConnTest.build_conn(), body)
        Phoenix.ConnTest.json_response(conn, 200)["data"]["webhook_receipt_id"]
      end

      receipt_id = deliver.()

      assert [job] =
               Oban.Testing.all_enqueued(Repo,
                 worker: ProcessRefundWebhookReceiptWorker,
                 args: %{"webhook_receipt_id" => receipt_id}
               )

      assert :ok = ProcessRefundWebhookReceiptWorker.perform(job)
      assert_received :refund_lookup
      assert deliver.() == receipt_id
      assert :ok = ProcessRefundWebhookReceiptWorker.perform(job)
      refute_received :refund_lookup
      assert fetch_order!(attrs.order_id).state == :refunded
      adjustment = Repo.get_by!(Store.Orders.RefundAdjustment, refund_id: second.id)
      assert adjustment.amount_minor == -remaining
      assert adjustment.order_id == attrs.order_id
      assert {:ok, %{id: ^first_id}} = Payments.request_refund(attrs, opts)
      make_refund_due!(second.id)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(second.id)
      assert_received :refund_lookup
      refute_received {:refund_post, _}
      assert Repo.get_by!(Store.Orders.RefundAdjustment, refund_id: second.id).id == adjustment.id
      assert fetch_order!(original.id) == original
      assert Repo.get!(PaymentIntent, intent.id) == intent
    end

    test "wrong transaction and absent lookup retry with GET only", %{
      attrs: attrs,
      opts: opts,
      intent: intent
    } do
      assert {:ok, refund} = Payments.request_refund(attrs, opts)
      data = replacement_refund_data(refund, intent)
      stub_refund_lookup(Map.put(data, :transaction_id, 123_456_790), "processed")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received {:refund_post, _}
      assert_received :refund_lookup
      assert Repo.get!(Payments.Refund, refund.id).state == :submitted
      refute Repo.get_by(Store.Orders.RefundAdjustment, refund_id: refund.id)
      make_refund_due!(refund.id)
      stub_refund_lookup(data, :missing)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received :refund_lookup
      refute_received {:refund_post, _}
      assert Repo.get!(Payments.Refund, refund.id).state == :submitted
      make_refund_due!(refund.id)
      stub_refund_lookup(data, "processed")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received :refund_lookup
      refute_received {:refund_post, _}
      assert Repo.get!(Payments.Refund, refund.id).state == :succeeded
    end

    test "replacement refunds require an admin and ordinary recent step-up", %{
      attrs: attrs,
      admin: admin,
      opts: opts
    } do
      scoped = struct(Store.Accounts.LateRefundStepUp, recent_step_up())

      assert {:error, _} =
               Payments.request_refund(attrs, authorize?: false, context: %{system?: true})

      assert {:error, _} =
               Payments.request_refund(attrs, actor: review_staff!(), context: recent_step_up())

      assert {:error, _} = Payments.request_refund(attrs, actor: admin)
      assert {:error, _} = Payments.request_refund(attrs, actor: admin, context: scoped)
      assert {:error, _} = Payments.request_refund(%{attrs | provider: :stripe}, opts)

      assert {:error, _} =
               Payments.request_refund(attrs,
                 actor: admin,
                 context: %{late_refund_step_up: scoped}
               )

      assert {:ok, _} = Payments.request_refund(attrs, opts)
    end

    test "disabled dispatch gate records only a local refund", %{attrs: attrs, opts: opts} do
      Application.put_env(:store, :paystack_refund_test_mode, false)
      assert {:ok, refund} = Payments.request_refund(attrs, opts)
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      Application.put_env(:store, :paystack_refund_test_mode, true)
      assert {:ok, _} = Payments.request_refund(attrs, opts)
      assert dispatch_progress(refund.id) == []
      refute_received {:refund_post, _}
      refute_received :refund_lookup
    end

    test "a missing or mismatched allocation cannot authorize the payment intent", %{
      attrs: attrs,
      opts: opts
    } do
      {other_checkout, other_attempt} =
        cancelled_late_checkout!(
          interrupted_checkout!(),
          {:card, 123_456_790, "AUTH_other"},
          123_456_790
        )

      other_intent = Repo.get_by!(PaymentIntent, order_id: other_checkout.order_id)

      assert {:error, _} =
               Payments.request_refund(%{attrs | payment_intent_id: other_intent.id}, opts)

      assert {:error, _} =
               Payments.request_refund(%{attrs | order_id: other_checkout.order_id}, opts)

      assert {:ok, %{order_id: other_replacement}} =
               replace_late(reservation_staff!(:admin), replacement_input(other_attempt))

      assert {:error, _} = Payments.request_refund(%{attrs | order_id: other_replacement}, opts)
    end

    test "a second charge on the same reference remains independently refundable", ctx do
      %{attrs: attrs, opts: opts, checkout: checkout, intent: intent, admin: admin} = ctx
      amount = checkout.grand_total_minor
      configure_paystack!(amount, {:card, 123_456_790, "AUTH_fixture"})

      assert :ok =
               ProcessWebhookReceiptWorker.perform(
                 checkout_receipt_job!(intent.provider_request_reference, amount, 123_456_790)
               )

      assert {:ok, refund} =
               Payments.request_refund(
                 Map.merge(attrs, %{requested_amount_minor: amount, scope_kind: :full_refund}),
                 opts
               )

      stub_refund_lookup(replacement_refund_data(refund, intent), "processed")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund.id)
      assert_received {:refund_post, %{"transaction" => 123_456_789, "amount" => ^amount}}
      assert_received :refund_lookup
      assert Repo.get!(Payments.Refund, refund.id).state == :succeeded

      assert fetch_order!(attrs.order_id).state == :refunded

      assert {:error, _} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 admin,
                 late_refund_input(ctx.attempt_id, amount, amount),
                 recent_step_up()
               )

      second =
        Enum.find(
          reviews(review_staff!(), checkout),
          &(&1["provider_transaction_id"] == "123456790")
        )

      assert second["available_minor"] == amount

      assert {:ok, _} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 admin,
                 late_refund_input(second["payment_attempt_id"], amount, amount),
                 recent_step_up()
               )
    end
  end

  defp replacement_refund_data(refund, intent) do
    %{
      transaction_reference: intent.provider_request_reference,
      refund_reference: "refund-" <> String.replace(refund.id, "-", ""),
      integration: 42,
      amount: Integer.to_string(refund.requested_amount_minor),
      currency: "ZAR",
      domain: "test",
      status: "processed"
    }
  end

  @endpoint StoreWeb.Endpoint
  @review_downloads "button[phx-click=review_downloads]"
  @approve_downloads "form[phx-submit=approve_downloads]"
  @digital_checks %{
    "customer_confirmed" => "true",
    "availability_confirmed" => "true",
    "content_confirmed" => "true"
  }

  describe "digital-only late replacement" do
    import Phoenix.LiveViewTest
    import Phoenix.ConnTest

    setup do
      {variant, admin, _} = published_variant_with_admin!("ZAR", :digital)
      {second, _, _} = published_variant_with_admin!("ZAR", :digital)
      links = Enum.map([variant, second], &create_digital_link_for_variant!/1)
      create_pricing_rules!("ZA", "WC", "ZAR")
      {buyer, checkout} = start_paystack_checkout!(variant, nil, [{second, nil}])

      {:ok, finalize} =
        CheckoutFinalizeInput.new(%{billing_country_code: "ZA", billing_region_code: "WC"})

      assert {:ok, %{shipping_required?: false} = finalized} =
               Checkout.finalize_totals(buyer, checkout.checkout_key, finalize)

      {_, attempt} =
        cancelled_late_checkout!(
          interrupted_checkout!({buyer, finalized}),
          "success",
          123_456_789
        )

      input = %{replacement_input(attempt) | delivery: :digital}

      assert {:ok, approval} =
               PaymentsFacade.review_late_digital_for_admin(admin, input, recent_step_up())

      input = %{input | digital_approval: approval}

      %{
        buyer: buyer,
        admin: admin,
        input: input,
        links: links,
        original: fetch_order!(checkout.order_id),
        intent: Repo.get_by!(PaymentIntent, order_id: checkout.order_id),
        variants: [variant, second]
      }
    end

    @tag :digital_queue
    test "the queue approves only the reviewed files and limits once", ctx do
      [link | _] = ctx.links
      change_download!(link, %{grant_max_downloads: 2, grant_expires_in_days: 1})
      {verified, view, path} = digital_queue(ctx)
      refute has_element?(view, @approve_downloads)
      refute has_element?(view, "[phx-submit=replace_checkout]")
      refute has_element?(view, "[phx-click=prepare_subscription]")
      refute has_element?(view, "[phx-submit=reserve_refund]")
      html = view |> element(@review_downloads) |> render_click()
      assert html =~ ctx.original.order_ref
      assert html =~ "Phase 21 Pay Product"
      assert html =~ "Expires 1 day after grant issuance"
      assert html =~ "2 signed links"
      assert html =~ "Expires 30 days after grant issuance"
      assert html =~ "No signed link cap"
      assert html =~ "cannot count completed transfers"

      for line <- ctx.input.digital_approval["lines"], file <- line["assets"] do
        assert html =~ file["key"]
        refute html =~ file["identity"]
        refute html =~ file["id"]
      end

      for private <- [
            ctx.input.payment_attempt_id,
            ctx.intent.id,
            "123456789",
            "downloads-bucket",
            "assets/phase24.pdf"
          ] do
        refute html =~ private
      end

      assert [] == digital_allocations(ctx)
      {:ok, stale, _} = live(recycle(verified), path)
      stale |> element(@review_downloads) |> render_click()

      assert view
             |> form(@approve_downloads, @digital_checks)
             |> render_submit(%{
               "payment_attempt_id" => Ash.UUIDv7.generate(),
               "digital_approval" => %{},
               "delivery" => "physical"
             }) =~ "Downloads queued. No new charge was made."

      refute has_element?(view, @approve_downloads)
      refute has_element?(view, @review_downloads)

      assert stale |> form(@approve_downloads, @digital_checks) |> render_submit() =~
               "Digital approval paused"

      assert [[id, approval]] = digital_allocations(ctx)
      assert approval["attempt"] == ctx.input.payment_attempt_id
      assert approval["actor"] == ctx.admin.id
      assert fetch_order!(ctx.original.id).state == :cancelled
      assert fetch_order!(id).state == :paid
      assert payment_application_count(id) == 1
      assert [job] = grant_jobs(%{"order_id" => id})
      assert [] == digital_grants(ctx.buyer)
      assert :ok = IssueGrantsForPaidOrderWorker.perform(job)
      assert [_, _] = grants = digital_grants(ctx.buyer)
      assert Enum.all?(grants, &(&1.order_id == id))
      assert [] == digital_grants(ctx.admin)
    end

    @tag :digital_queue
    test "fresh review keys, confirmations and current limits are mandatory", ctx do
      {_, view, _} = digital_queue(ctx)

      for field <- Map.keys(@digital_checks) do
        view |> element(@review_downloads) |> render_click()

        assert view
               |> form(@approve_downloads, Map.delete(@digital_checks, field))
               |> render_submit() =~ "Digital approval paused"

        refute has_element?(view, @approve_downloads)
      end

      [old] =
        view
        |> element(@review_downloads)
        |> render_click()
        |> LazyHTML.from_document()
        |> LazyHTML.query(@approve_downloads <> " input[name=request_id]")
        |> LazyHTML.attribute("value")

      view |> element(@review_downloads) |> render_click()

      assert render_submit(view, "approve_downloads", Map.put(@digital_checks, "request_id", old)) =~
               "Digital approval paused"

      view |> element(@review_downloads) |> render_click()
      change_download!(hd(ctx.links), %{grant_max_downloads: 7})

      assert view |> form(@approve_downloads, @digital_checks) |> render_submit() =~
               "Review the files and limits again"

      refute has_element?(view, @approve_downloads)
      assert view |> element(@review_downloads) |> render_click() =~ "7 signed links"
      asset = Repo.get!(DigitalAsset, hd(ctx.links).digital_asset_id)
      change_download!(asset, %{status: :archived})

      assert view |> form(@approve_downloads, @digital_checks) |> render_submit() =~
               "A file is unavailable"

      refute has_element?(view, @approve_downloads)
      assert [] == digital_allocations(ctx)
    end

    @tag :digital_queue
    test "support, refund proof and a revoked login cannot approve downloads", ctx do
      {verified, view, path} = digital_queue(ctx)

      refund =
        post(queue_session(ctx.admin), "/admin/late-checkouts/step-up", %{
          "password" => "Password123!"
        })

      for session <- [queue_session(review_staff!()), recycle(refund)] do
        {:ok, reader, _} = live(session, path)
        refute has_element?(reader, @review_downloads)
        refute has_element?(reader, @approve_downloads)
      end

      view |> element(@review_downloads) |> render_click()
      assert redirected_to(delete(recycle(verified), "/sign-out")) == "/"

      assert view |> form(@approve_downloads, @digital_checks) |> render_submit() =~
               "Digital approval paused"

      refute has_element?(view, @review_downloads)
      assert [] == digital_allocations(ctx)
    end

    defp digital_queue(ctx) do
      path = "/admin/late-checkouts?order_ref=#{ctx.original.order_ref}"
      session = queue_session(ctx.admin)
      {:ok, locked, _} = live(session, path)
      assert has_element?(locked, "#replacement-step-up")
      refute has_element?(locked, @review_downloads)

      verified =
        post(session, "/admin/late-checkouts/replacement-step-up", %{"password" => "Password123!"})

      {:ok, view, _} = live(recycle(verified), path)
      {verified, view, path}
    end

    defp digital_allocations(ctx) do
      Repo.query!(
        "SELECT replacement_order_id::text, digital_approval FROM late_checkout_allocations WHERE order_id=$1::text::uuid",
        [ctx.original.id]
      ).rows
    end

    @tag :digital_replacement
    test "staff approval binds the reviewed downloads, including effective defaults", ctx do
      %{input: input, original: original, admin: admin, links: [link | _]} = ctx
      approval = input.digital_approval
      assert approval["order_ref"] == original.order_ref
      assert approval["amount_minor"] == original.grand_total_minor
      assert length(approval["lines"]) == 2
      refute inspect(approval) =~ "downloads-bucket"
      refute inspect(approval) =~ "assets/phase24.pdf"

      for line <- approval["lines"] do
        assert [%{"ttl_days" => 30, "max_downloads" => nil}] = line["assets"]
      end

      assert [] == grant_jobs(%{"order_id" => original.id})

      assert {:error, %{code: "STALE_RECORD"}} =
               replace_late(admin, %{input | request_id: Ash.UUIDv7.generate()})

      change_download!(link, %{grant_max_downloads: 3, grant_expires_in_days: 5})
      assert {:error, %{code: "STALE_RECORD"}} = replace_late(admin, input)

      assert {:ok, revised} =
               PaymentsFacade.review_late_digital_for_admin(admin, input, recent_step_up())

      updated = %{input | digital_approval: revised}
      stocks = Enum.map(ctx.variants, &replacement_stock/1)
      assert {:ok, %{order_id: id, replayed?: false}} = replace_late(admin, updated)
      assert {:ok, %{order_id: ^id, replayed?: true}} = replace_late(admin, updated)
      assert {:error, %{code: "IDEMPOTENCY_KEY_REUSE_MISMATCH"}} = replace_late(admin, input)
      assert Enum.map(ctx.variants, &replacement_stock/1) == stocks
      assert fetch_order!(original.id) == original
      assert Repo.get!(PaymentIntent, ctx.intent.id) == ctx.intent
      assert replacement_lines(original.id) == replacement_lines(id)

      assert %{
               state: :paid,
               shipping_total_minor: 0,
               billing_country_code: "ZA",
               checkout_key: nil
             } = fetch_order!(id)

      assert payment_application_count(id) == 1
      refute_enqueued(worker: EnsureFulfillmentForPaidOrderWorker, args: %{"order_id" => id})
      refute_enqueued(worker: EnsureSubscriptionsForPaidOrderWorker, args: %{"order_id" => id})
      assert [job] = grant_jobs(%{"order_id" => id})
      assert [] == digital_grants(ctx.buyer)
      assert :ok = IssueGrantsForPaidOrderWorker.perform(job)
      assert [_, _] = grants = digital_grants(ctx.buyer)
      grant = Enum.find(grants, &(&1.digital_asset_id == link.digital_asset_id))
      assert grant.max_downloads == 3
      assert DateTime.diff(grant.expires_at, grant.issued_at) == 5 * 86_400
      assert [] == digital_grants(admin)
      assert {:error, _} = DigitalFacade.issue_signed_download_url_for_user(admin, grant.id)
      original_config = Application.fetch_env!(:store, :digital)

      try do
        Application.put_env(
          :store,
          :digital,
          Keyword.put(original_config, :fake_host, "unsafe.invalid")
        )

        assert {:error, %{code: "DIGITAL_REDIRECT_UNSAFE"}} =
                 DigitalFacade.issue_signed_download_url_for_user(ctx.buyer, grant.id)
      after
        Application.put_env(:store, :digital, original_config)
      end

      assert [] == issued_slots(grant)

      for _ <- 1..3 do
        assert {:ok, _} = DigitalFacade.issue_signed_download_url_for_user(ctx.buyer, grant.id)
      end

      assert :ok = IssueGrantsForPaidOrderWorker.perform(job)
      assert digital_grants(ctx.buyer) == grants

      assert {:error, %{code: "DIGITAL_GRANT_DENIED"}} =
               DigitalFacade.issue_signed_download_url_for_user(ctx.buyer, grant.id)

      assert [[1], [2], [3]] == issued_slots(grant)
    end

    defp issued_slots(grant) do
      Repo.query!(
        "SELECT slot FROM replacement_download_issuances WHERE grant_id=$1::text::uuid ORDER BY slot",
        [grant.id]
      ).rows
    end

    @tag real_connections: true, jc284_digital_race: true
    test "signing serializes with catalog edits, the last slot and a settling refund", ctx do
      enable_refund_dispatch!()
      for link <- ctx.links, do: change_download!(link, %{grant_max_downloads: 1})

      assert {:ok, review} =
               PaymentsFacade.review_late_digital_for_admin(
                 ctx.admin,
                 ctx.input,
                 recent_step_up()
               )

      assert {:ok, %{order_id: id}} =
               replace_late(ctx.admin, %{ctx.input | digital_approval: review})

      assert [job] = grant_jobs(%{"order_id" => id})
      assert :ok = IssueGrantsForPaidOrderWorker.perform(job)
      [first, other] = digital_grants(ctx.buyer)
      sign = fn grant -> DigitalFacade.issue_signed_download_url_for_user(ctx.buyer, grant.id) end
      asset = Repo.get!(DigitalAsset, first.digital_asset_id)

      # The signer sees the old committed locator until it reaches the catalog lock.
      {:ok, {changed, stale}} =
        Repo.transaction(fn ->
          changed = change_download!(asset, %{storage_object_key: "changed-during-signing.pdf"})
          [[holder]] = Repo.query!("SELECT pg_backend_pid()").rows
          {stale, _} = start_blocked_checkout(holder, fn -> sign.(first) end)
          {changed, stale}
        end)

      assert {:error, %{code: "DIGITAL_GRANT_DENIED"}} = checkout_result(stale)
      assert [] == issued_slots(first)
      change_download!(changed, %{storage_object_key: asset.storage_object_key})

      {:ok, contenders} =
        Repo.transaction(fn ->
          [[holder]] =
            Repo.query!(
              "SELECT pg_backend_pid() FROM orders WHERE id=$1::text::uuid FOR UPDATE",
              [id]
            ).rows

          {one, waiter} = start_blocked_checkout(holder, fn -> sign.(first) end)
          {two, _} = start_blocked_checkout([holder, waiter], fn -> sign.(first) end)
          [one, two]
        end)

      results = Enum.map(contenders, &checkout_result/1)
      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &match?({:error, %{code: "DIGITAL_GRANT_DENIED"}}, &1)) == 1
      assert [[1]] == issued_slots(first)

      attrs = %{
        order_id: id,
        payment_intent_id: ctx.intent.id,
        provider: :paystack,
        currency: "ZAR",
        requested_amount_minor: div(ctx.original.grand_total_minor, 2),
        reason: "return second download",
        line_item_ids: [other.order_line_item_id]
      }

      assert {:ok, refund} =
               Payments.request_refund(attrs, actor: ctx.admin, context: recent_step_up())

      stub_refund_lookup(replacement_refund_data(refund, ctx.intent), "processed")

      # Settlement owns the order lock and waits for this grant. A signer
      # seeing the still-active grant must wait until revocation commits.
      {:ok, {settlement, signing}} =
        Repo.transaction(fn ->
          [[holder]] =
            Repo.query!(
              "SELECT pg_backend_pid() FROM download_grants WHERE id=$1::text::uuid FOR UPDATE",
              [other.id]
            ).rows

          {settlement, waiter} =
            start_blocked_checkout(holder, fn ->
              Payments.PaystackRefundDispatch.run_for_system(refund.id)
            end)

          {signing, _} = start_blocked_checkout(waiter, fn -> sign.(other) end)
          {settlement, signing}
        end)

      assert :ok = checkout_result(settlement)
      assert {:error, %{code: "DIGITAL_GRANT_REVOKED"}} = checkout_result(signing)
      assert [] == issued_slots(other)
    end

    @tag :digital_replacement
    test "changed assets or limits pause all issuance and signing until restored", ctx do
      [link | _] = ctx.links
      asset = Repo.get!(DigitalAsset, link.digital_asset_id)
      changed = change_download!(asset, %{storage_object_key: "different.pdf"})
      assert {:error, %{code: "STALE_RECORD"}} = replace_late(ctx.admin, ctx.input)
      asset = change_download!(changed, %{storage_object_key: asset.storage_object_key})
      assert {:ok, %{order_id: id}} = replace_late(ctx.admin, ctx.input)
      assert [job] = grant_jobs(%{"order_id" => id})
      retry = %{job | attempt: 2}
      changed_link = change_download!(link, %{grant_max_downloads: 9})
      assert {:snooze, 3600} = IssueGrantsForPaidOrderWorker.perform(retry)
      change_download!(changed_link, %{grant_max_downloads: nil})
      archived = change_download!(asset, %{status: :archived})
      assert {:snooze, 3600} = IssueGrantsForPaidOrderWorker.perform(retry)
      assert [] == digital_grants(ctx.buyer)
      restored = change_download!(archived, %{status: :active})
      assert :ok = IssueGrantsForPaidOrderWorker.perform(retry)
      assert [_, _] = grants = digital_grants(ctx.buyer)
      grant = Enum.find(grants, &(&1.digital_asset_id == asset.id))
      changed = change_download!(restored, %{storage_object_key: "other.pdf"})

      assert {:error, %{code: "DIGITAL_GRANT_DENIED"}} =
               DigitalFacade.issue_signed_download_url_for_user(ctx.buyer, grant.id)

      change_download!(changed, %{storage_object_key: asset.storage_object_key})

      assert {:ok, %{signed_url: _}} =
               DigitalFacade.issue_signed_download_url_for_user(ctx.buyer, grant.id)

      create_digital_link_for_variant!(hd(ctx.variants))
      assert {:snooze, 3600} = IssueGrantsForPaidOrderWorker.perform(retry)
      assert {:ok, %{order_id: ^id, replayed?: true}} = replace_late(ctx.admin, ctx.input)
      assert Enum.map(digital_grants(ctx.buyer), & &1.id) == Enum.map(grants, & &1.id)
    end

    @tag :digital_replacement
    test "settlement revokes only the replacement grants in scope, including on replay", ctx do
      enable_refund_dispatch!()
      assert {:ok, %{order_id: id}} = replace_late(ctx.admin, ctx.input)
      assert [job] = grant_jobs(%{"order_id" => id})
      assert :ok = IssueGrantsForPaidOrderWorker.perform(job)
      assert [first, other] = digital_grants(ctx.buyer)

      [[original_line]] =
        Repo.query!(
          "SELECT id::text FROM order_line_items WHERE order_id=$1::text::uuid LIMIT 1",
          [ctx.original.id]
        ).rows

      amount = div(ctx.original.grand_total_minor, 2)

      attrs = %{
        order_id: id,
        payment_intent_id: ctx.intent.id,
        provider: :paystack,
        currency: "ZAR",
        requested_amount_minor: amount,
        reason: "return one download",
        line_item_ids: [first.order_line_item_id]
      }

      opts = [actor: ctx.admin, context: recent_step_up()]

      assert {:error, %{code: "REFUND_NOT_ALLOWED"}} =
               Payments.request_refund(%{attrs | line_item_ids: [original_line]}, opts)

      assert {:error, %{code: "REFUND_NOT_ALLOWED"}} =
               Payments.request_refund(Map.put(attrs, :scope_kind, :shipping_refund), opts)

      full = Map.put(attrs, :scope_kind, :full_refund)

      assert {:error, %{code: "REFUND_NOT_ALLOWED"}} =
               Payments.request_refund(%{full | line_item_ids: []}, opts)

      assert {:error, %{code: "REFUND_NOT_ALLOWED"}} =
               Payments.request_refund(
                 %{full | requested_amount_minor: ctx.original.grand_total_minor},
                 opts
               )

      assert {:ok, partial} = Payments.request_refund(attrs, opts)
      stub_refund_lookup(replacement_refund_data(partial, ctx.intent), "processed")
      assert :ok = Payments.PaystackRefundDispatch.run_for_system(partial.id)
      assert_received {:refund_post, %{"transaction" => 123_456_789, "amount" => ^amount}}
      assert :ok = IssueGrantsForPaidOrderWorker.perform(job)
      assert Repo.get!(Store.Digital.DownloadGrant, first.id).status == :revoked
      assert Repo.get!(Store.Digital.DownloadGrant, other.id).status == :active
      assert fetch_order!(id).state == :paid
      remaining = ctx.original.grand_total_minor - amount

      assert {:ok, final} =
               Payments.request_refund(
                 %{
                   attrs
                   | requested_amount_minor: remaining,
                     reason: "remaining balance",
                     line_item_ids: []
                 },
                 opts
               )

      stub_refund_lookup(
        Map.put(replacement_refund_data(final, ctx.intent), :provider_refund_id, 124),
        "processed"
      )

      assert :ok = Payments.PaystackRefundDispatch.run_for_system(final.id)
      assert_received {:refund_post, %{"transaction" => 123_456_789, "amount" => ^remaining}}
      assert fetch_order!(id).state == :refunded
      assert {:error, _} = IssueGrantsForPaidOrderWorker.perform(job)
      assert Repo.get!(Store.Digital.DownloadGrant, other.id).status == :revoked
      assert fetch_order!(ctx.original.id) == ctx.original
      assert Repo.get!(PaymentIntent, ctx.intent.id) == ctx.intent
    end

    defp change_download!(record, attrs) do
      record
      |> Ash.Changeset.for_update(:update, attrs, context: %{system?: true})
      |> Ash.update!(domain: Store.Digital, authorize?: false, context: %{system?: true})
    end

    defp digital_grants(actor) do
      {:ok, query} = DownloadGrantIndexQuery.new(%{})
      {:ok, grants} = DigitalFacade.list_download_grants_for_user(actor, query)
      grants
    end

    @tag :digital_replacement
    test "only explicit stepped-up digital approval can use an intact charge", ctx do
      %{input: input, admin: admin, original: original} = ctx

      assert {:error, _} =
               replace_late(admin, %{input | delivery: :physical, digital_approval: nil})

      assert {:error, _} = replace_late(admin, %{input | digital_approval: nil})

      assert {:error, %{code: "FORBIDDEN"}} =
               PaymentsFacade.review_late_digital_for_admin(
                 review_staff!(),
                 input,
                 recent_step_up()
               )

      assert {:error, %{code: "STEP_UP_REQUIRED"}} =
               PaymentsFacade.review_late_digital_for_admin(admin, input, %{})

      assert {:error, %{code: "FORBIDDEN"}} = replace_late(review_staff!(), input)

      assert {:error, %{code: "STEP_UP_REQUIRED"}} =
               PaymentsFacade.replace_late_checkout_for_admin(admin, input, %{})

      assert {:error, _} = replace_late(admin, %{input | availability_confirmed?: false})
      assert {:error, _} = replace_late(admin, %{input | customer_confirmed?: false})

      assert {:ok, _} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 admin,
                 late_refund_input(input.payment_attempt_id, 100, original.grand_total_minor),
                 recent_step_up()
               )

      assert {:error, %{code: "STALE_RECORD"}} = replace_late(admin, input)
      assert fetch_order!(original.id).state == :cancelled
      assert payment_application_count(original.id) == 0
      assert [] == grant_jobs(%{"order_id" => original.id})

      assert [] ==
               Repo.query!(
                 "SELECT 1 FROM late_checkout_allocations WHERE order_id=$1::text::uuid",
                 [original.id]
               ).rows
    end
  end

  test "late replacement requires an admin, recent step-up and both confirmations" do
    {_checkout, attempt_id} = cancelled_late_checkout!()
    admin = reservation_staff!(:admin)
    input = replacement_input(attempt_id)

    assert {:error, _} = replace_late(review_staff!(), input)
    scoped = struct(Store.Accounts.LateRefundStepUp, recent_step_up())

    for proof <- [
          %{},
          scoped,
          %{late_refund_step_up: scoped},
          Map.put(recent_step_up(), :late_refund_step_up, scoped)
        ] do
      assert {:error, %{code: "STEP_UP_REQUIRED"}} =
               PaymentsFacade.replace_late_checkout_for_admin(admin, input, proof)
    end

    assert {:error, _} =
             PaymentsFacade.replace_late_checkout_for_admin(admin, input, %{
               step_up_at_mono_usec: Store.Support.Time.now_mono_usec() - 86_400_000_000
             })

    for field <- [:customer_confirmed?, :availability_confirmed?] do
      assert {:error, _} = replace_late(admin, Map.put(input, field, false))
    end
  end

  test "late replacement copies immutable terms, consumes stock and applies the original payment once" do
    {checkout, attempt_id} = cancelled_late_checkout!()
    admin = reservation_staff!(:admin)
    original = fetch_order!(checkout.order_id)
    intent = Repo.get_by!(PaymentIntent, order_id: original.id)
    lines = replacement_lines(original.id)
    [[variant_id, quantity | _]] = lines
    stock = replacement_stock(variant_id)
    input = replacement_input(attempt_id)

    assert {:error, %{code: "VALIDATION_ERROR"}} =
             replace_late(admin, %{input | delivery: :digital, digital_approval: %{}})

    assert {:ok, %{order_id: replacement_id, replayed?: false}} = replace_late(admin, input)
    assert {:ok, %{order_id: ^replacement_id, replayed?: true}} = replace_late(admin, input)

    assert {:error, %{code: "IDEMPOTENCY_KEY_REUSE_MISMATCH"}} =
             replace_late(admin, %{input | delivery: :digital, digital_approval: %{}})

    assert {:error, _} = replace_late(reservation_staff!(:super_admin), input)
    assert {:error, _} = replace_late(admin, replacement_input(attempt_id))
    assert fetch_order!(original.id) == original
    replacement = fetch_order!(replacement_id)
    assert replacement.state == :paid
    assert replacement.user_id == original.user_id
    assert replacement.order_ref != original.order_ref
    assert is_nil(replacement.checkout_key)
    assert Repo.get!(PaymentIntent, intent.id) == intent

    assert [[allocation_id]] =
             Repo.query!(
               "SELECT id::text FROM late_checkout_allocations WHERE replacement_order_id=$1::text::uuid AND actor_id=$2::text::uuid",
               [replacement_id, admin.id]
             ).rows

    assert late_audit_count(allocation_id, "LATE_CHECKOUT_ALLOCATED") == 1

    verification = %ObservePaymentIntentInput{payment_intent_id: intent.id}
    assert {:ok, success} = PaymentsFacade.observe_payment_intent_for_system(verification)

    assert {:error, %{meta: %{late_checkout_review: true}}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(success)

    assert {:ok, %{order_id: ^replacement_id, replayed?: true}} =
             replace_late(admin, %{input | payment_attempt_id: success.evidence.id})

    assert fetch_order!(original.id) == original

    for field <- [
          :currency_code,
          :items_subtotal_minor,
          :shipping_total_minor,
          :tax_total_minor,
          :grand_total_minor,
          :shipping_recipient_name,
          :shipping_address_line1,
          :shipping_city,
          :shipping_country_code,
          :shipping_postal_code
        ] do
      assert Map.fetch!(replacement, field) == Map.fetch!(original, field)
    end

    assert replacement_lines(replacement_id) == lines
    assert replacement_stock(variant_id) == stock - quantity
    assert payment_application_count(original.id) == 0

    assert [%PaymentApplication{payment_intent_id: intent_id}] =
             Repo.all(
               from application in PaymentApplication,
                 where: application.order_id == ^replacement_id
             )

    assert intent_id == intent.id

    assert [
             %{
               "allocated_minor" => allocated,
               "available_minor" => 0,
               "outstanding_minor" => 0,
               "settled_minor" => 0
             }
           ] =
             reviews(review_staff!(), checkout)

    assert allocated == checkout.grand_total_minor
    assert {:error, _} = replace_late(admin, %{input | availability_confirmed?: false})

    assert {:error, _} =
             PaymentsFacade.reserve_late_refund_for_admin(
               admin,
               late_refund_input(
                 attempt_id,
                 checkout.grand_total_minor,
                 checkout.grand_total_minor
               ),
               recent_step_up()
             )

    assert [["fulfillment"], ["receipt"]] =
             Repo.query!(
               """
               SELECT h.kind FROM paid_handoffs h
               JOIN payment_applications a ON a.id = h.payment_application_id
               WHERE a.order_id = $1::text::uuid ORDER BY h.kind
               """,
               [replacement_id]
             ).rows

    Oban.Testing.assert_enqueued(Repo,
      worker: EnsureFulfillmentForPaidOrderWorker,
      args: %{"order_id" => replacement_id}
    )
  end

  describe "late subscription authorization preparation" do
    setup :late_subscription_case

    test "rotation preserves purchased terms and a mismatched revision fails closed", ctx do
      %{plan: plan, input: input, checkout: checkout} = ctx
      purchased = Repo.get_by!(PlanRevision, subscription_plan_id: plan.id)

      purchased
      |> Ash.Changeset.for_update(:retire, %{}, context: %{system?: true})
      |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})

      newer =
        Store.SubscriptionsFixtures.create_plan_revision!(plan, %{
          amount_minor: purchased.amount_minor + 100
        })

      assert {:ok, _} = LateSubscriptionBinding.prepare_for_system(input)
      assert_received {:recovery_verify, _, false}

      assert %{num_rows: 1} =
               Repo.query!(
                 "UPDATE order_line_items SET subscription_plan_revision_id_snapshot=$1::text::uuid WHERE order_id=$2::text::uuid",
                 [newer.id, checkout.order_id]
               )

      assert {:error, _} = LateSubscriptionBinding.prepare_for_system(input)
      refute_received {:recovery_verify, _, _}
    end

    test "seals only the certified original payer and reuses the transaction across recertification",
         ctx do
      %{input: input, intent: intent, email: email, checkout: checkout} = ctx
      assert [] == late_bindings(intent.id)
      assert {:ok, id} = LateSubscriptionBinding.prepare_for_system(input)
      assert_received {:recovery_verify, _, false}
      assert [[^id, "831763", sealed]] = late_bindings(intent.id)
      refute String.contains?(sealed, [email, "AUTH_purchase"])

      assert {:ok,
              %{provider_customer_email: ^email, provider_payment_method_ref: "AUTH_purchase"}} =
               PaystackCredential.open_late(sealed, input.user_id, intent.id, "831763")

      assert :error = PaystackCredential.open(sealed, input.user_id, intent.id)
      assert :error = PaystackCredential.open_late(sealed, input.user_id, intent.id, "831764")

      assert :error =
               PaystackCredential.open_late(sealed, Ash.UUIDv7.generate(), intent.id, "831763")

      assert :error =
               PaystackCredential.open_late(
                 sealed,
                 input.user_id,
                 Ash.UUIDv7.generate(),
                 "831763"
               )

      assert {:ok, success} =
               PaymentsFacade.observe_payment_intent_for_system(%ObservePaymentIntentInput{
                 payment_intent_id: intent.id
               })

      assert {:error, %{meta: %{late_checkout_review: true}}} =
               PaymentsFacade.apply_observed_payment_outcome_for_system(success)

      assert_received {:recovery_verify, _, false}

      assert {:ok, ^id} =
               LateSubscriptionBinding.prepare_for_system(%{
                 input
                 | payment_attempt_id: success.evidence.id
               })

      assert [[^id, "831763", ^sealed]] = late_bindings(intent.id)
      refute_received {:recovery_verify, _, _}
      assert [] == Payments.PaystackPurchaseBinding.options_for_owner(input.user_id)
      assert {:error, _} = Payments.PaystackPurchaseBinding.for_activation(intent, input.user_id)
      assert nil == Repo.get_by(StoredPaymentMethod, user_id: input.user_id)

      assert nil ==
               Repo.get_by(Store.Subscriptions.Subscription, source_order_id: checkout.order_id)

      assert fetch_order!(checkout.order_id).state == :cancelled
      assert payment_application_count(checkout.order_id) == 0
      refute_received {:renewal_charge, _}
    end

    test "rejects substituted identity, disabled mode, mismatched payer and nonreusable card",
         ctx do
      %{input: input, amount: amount, email: email} = ctx

      for field <- [:user_id, :payment_intent_id, :payment_attempt_id] do
        assert {:error, _} =
                 LateSubscriptionBinding.prepare_for_system(
                   Map.put(input, field, Ash.UUIDv7.generate())
                 )
      end

      Application.put_env(:store, :paystack_subscription_test_mode, false)
      assert {:error, _} = LateSubscriptionBinding.prepare_for_system(input)
      refute_received {:recovery_verify, _, _}
      Application.put_env(:store, :paystack_subscription_test_mode, true)

      for response <- [
            {:subscription, "wrong@example.com"},
            {:subscription, email, 831_763, false}
          ] do
        configure_paystack!(amount, response)

        assert {:error, %{code: "PAYMENT_EVENT_UNVERIFIED"}} =
                 LateSubscriptionBinding.prepare_for_system(input)
      end

      assert [] == late_bindings(input.payment_intent_id)
    end

    test "distinct charges on one reference cannot supply each other's card", ctx do
      %{input: input, amount: amount, email: email, intent: intent} = ctx
      configure_paystack!(amount, {:subscription, email, 831_765, true})

      assert :ok =
               ProcessWebhookReceiptWorker.perform(
                 checkout_receipt_job!(intent.provider_request_reference, amount, 831_765)
               )

      second =
        Enum.find(
          reviews(review_staff!(), ctx.checkout),
          &(&1["provider_transaction_id"] == "831765")
        )

      assert {:error, _} = LateSubscriptionBinding.prepare_for_system(input)
      other = %{input | payment_attempt_id: second["payment_attempt_id"]}
      assert {:ok, second_id} = LateSubscriptionBinding.prepare_for_system(other)
      configure_paystack!(amount, {:subscription, email})
      assert {:ok, first_id} = LateSubscriptionBinding.prepare_for_system(input)
      assert [[^first_id, "831763", _], [^second_id, "831765", sealed]] = late_bindings(intent.id)

      Repo.query!(
        "UPDATE late_subscription_bindings SET encrypted_authorization=$1 WHERE id=$2::text::uuid",
        [sealed, first_id]
      )

      assert {:error, _} = LateSubscriptionBinding.prepare_for_system(input)
      assert {:ok, ^second_id} = LateSubscriptionBinding.prepare_for_system(other)
    end

    test "existing method must be active and owned, including on replay", %{input: input} do
      method = late_method!(input.user_id)
      assert {:ok, _} = LateSubscriptionBinding.prepare_for_system(input)
      assert_received {:recovery_verify, _, false}

      for action <- [:mark_inactive, :mark_revoked] do
        method
        |> Ash.Changeset.for_update(action, %{}, context: %{system?: true})
        |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})

        assert {:error, _} = LateSubscriptionBinding.prepare_for_system(input)
      end

      refute_received {:recovery_verify, _, _}
      assert Repo.get!(StoredPaymentMethod, method.id).status == :revoked
    end

    test "foreign method cannot be claimed by the original buyer", %{input: input} do
      late_method!(TestFixtures.register_user!().id)
      assert {:error, _} = LateSubscriptionBinding.prepare_for_system(input)
      assert [] == late_bindings(input.payment_intent_id)
    end

    test "a refund winning during verification blocks persistence", ctx do
      %{input: input, amount: amount, email: email} = ctx
      configure_paystack!(amount, {:pause, self(), {:subscription, email}})
      task = Task.async(fn -> LateSubscriptionBinding.prepare_for_system(input) end)
      assert_receive {:paused_verify, pid}, 5000

      assert {:ok, _} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 reservation_staff!(:admin),
                 late_refund_input(input.payment_attempt_id, 100, amount),
                 recent_step_up()
               )

      send(pid, :resume_verify)
      assert {:error, _} = Task.await(task)
      assert [] == late_bindings(input.payment_intent_id)
    end
  end

  defp late_subscription_case(context) do
    terms =
      cond do
        context[:fixed_term] ->
          %{term_mode: :fixed_end_at, term_end_at: DateTime.add(DateTime.utc_now(), 3 * 86_400)}

        context[:daily_fixed_anchor] ->
          %{interval_unit: :day, anchor_mode: :fixed_day_of_month, anchor_day_of_month: 31}

        context[:replacement_renewal] ->
          %{interval_unit: :day}

        true ->
          %{}
      end

    {user, checkout, plan} = subscription_checkout!(context[:extra_line], terms)
    Application.put_env(:store, :paystack_subscription_test_mode, true)
    Application.put_env(:store, :paystack_credential_key, :crypto.strong_rand_bytes(32))
    interrupted = interrupted_checkout!({user, checkout})
    email = to_string(user.email)
    {_, attempt} = cancelled_late_checkout!(interrupted, {:subscription, email}, 831_763)
    intent = Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
    assert_received {:recovery_verify, _, false}

    input = %LateSubscriptionBinding{
      user_id: user.id,
      payment_intent_id: intent.id,
      payment_attempt_id: attempt
    }

    %{
      input: input,
      user: user,
      plan: plan,
      intent: intent,
      checkout: checkout,
      email: email,
      amount: checkout.grand_total_minor
    }
  end

  @prepare "button[phx-click=prepare_subscription]"
  @consent_form "form[phx-submit=record_consent]"
  @approve_subscription "form[phx-submit=approve_subscription]"
  @final_confirmations %{
    "final_customer_confirmed" => "true",
    "final_availability_confirmed" => "true"
  }

  describe "late subscription staff queue" do
    import Phoenix.LiveViewTest
    import Phoenix.ConnTest
    setup :late_subscription_case

    setup ctx do
      admin = reservation_staff!(:admin)
      path = "/admin/late-checkouts?order_ref=#{fetch_order!(ctx.checkout.order_id).order_ref}"
      %{admin: admin, path: path, session: queue_session(admin)}
    end

    @tag :staff_approval
    @tag extra_line: :subscription
    test "only separate final approval schedules every saved line against the exact payment",
         ctx do
      {verified, view} = prepared_queue(ctx)
      [one, two] = consent_forms(view)
      refute has_element?(view, @approve_subscription)
      view |> form(one, consent_params(1)) |> render_submit()
      refute has_element?(view, @approve_subscription)
      view |> form(two, consent_params(2)) |> render_submit()
      assert has_element?(view, @approve_subscription, "first period only")
      assert has_element?(view, @approve_subscription, "every month")
      agreements = queue_consents(ctx)

      for [_, _, start, _] <- agreements do
        assert has_element?(
                 view,
                 @approve_subscription,
                 Calendar.strftime(start, "%Y-%m-%d %H:%M:%S")
               )
      end

      for field <- Map.keys(@final_confirmations) do
        assert view
               |> form(@approve_subscription, Map.delete(@final_confirmations, field))
               |> render_submit() =~ "Confirm customer approval"
      end

      {:ok, other, _} = live(recycle(verified), ctx.path)
      other |> element(@prepare) |> render_click()
      assert has_element?(other, @approve_subscription)
      assert_unallocated(ctx)

      assert view
             |> form(@approve_subscription, @final_confirmations)
             |> render_submit(%{
               "payment_attempt_id" => Ash.UUIDv7.generate(),
               "binding_id" => Ash.UUIDv7.generate(),
               "consent_ids" => []
             }) =~ "Starts scheduled"

      refute has_element?(view, @approve_subscription)

      assert other |> form(@approve_subscription, @final_confirmations) |> render_submit() =~
               "Subscription review unavailable"

      [[order, attempt]] =
        Repo.query!(
          "SELECT replacement_order_id::text, payment_attempt_id::text FROM late_checkout_allocations WHERE order_id=$1::text::uuid",
          [ctx.checkout.order_id]
        ).rows

      assert attempt == ctx.input.payment_attempt_id
      assert fetch_order!(ctx.checkout.order_id).state == :cancelled
      replacement = fetch_order!(order)
      assert replacement.state == :paid
      assert replacement.user_id == ctx.user.id
      assert render(view) =~ replacement.order_ref
      assert payment_application_count(order) == 1
      assert Repo.get!(PaymentIntent, ctx.intent.id) == ctx.intent

      assert Enum.map(agreements, fn [id, _, start, _] -> [id, start] end) ==
               Repo.query!(
                 """
                 SELECT s.consent_id::text, s.starts_at FROM late_subscription_starts s
                 JOIN order_line_items l ON l.id=s.replacement_line_id
                 WHERE l.order_id=$1::text::uuid ORDER BY s.starts_at
                 """,
                 [order]
               ).rows

      refute Repo.get_by(Subscription, source_order_id: order)
      refute_received {:recovery_verify, _, _}
      refute_received {:renewal_charge, _}
    end

    @tag :staff_approval
    test "revising consent invalidates both the previous form key and another tab's approval",
         ctx do
      {verified, view} = prepared_queue(ctx)
      view |> form(@consent_form, consent_params(1)) |> render_submit()

      [key] =
        render(view)
        |> LazyHTML.from_document()
        |> LazyHTML.query(@approve_subscription <> " input[name=request_id]")
        |> LazyHTML.attribute("value")

      {:ok, stale, _} = live(recycle(verified), ctx.path)
      stale |> element(@prepare) |> render_click()
      assert has_element?(stale, @approve_subscription)
      view |> form(@consent_form, consent_params(2)) |> render_submit()

      assert render_submit(
               view,
               "approve_subscription",
               Map.put(@final_confirmations, "request_id", key)
             ) =~ "Subscription review unavailable"

      assert stale |> form(@approve_subscription, @final_confirmations) |> render_submit() =~
               "Subscription review unavailable"

      assert_unallocated(ctx)
    end

    @tag :staff_approval
    test "final approval rechecks a signed-out login and a competing refund", ctx do
      {verified, view} = prepared_queue(ctx)
      view |> form(@consent_form, consent_params(1)) |> render_submit()
      assert redirected_to(delete(recycle(verified), "/sign-out")) == "/"

      assert view |> form(@approve_subscription, @final_confirmations) |> render_submit() =~
               "Subscription review unavailable"

      assert_unallocated(ctx)

      {_, fresh} =
        prepared_queue(%{ctx | session: queue_session(reservation_staff!(:super_admin))})

      assert {:ok, _} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 ctx.admin,
                 late_refund_input(ctx.input.payment_attempt_id, 100, ctx.amount),
                 recent_step_up()
               )

      assert fresh |> form(@approve_subscription, @final_confirmations) |> render_submit() =~
               "Subscription review unavailable"

      refute has_element?(fresh, @prepare)
      assert_unallocated(ctx)
    end

    @tag :staff_approval
    test "a different payment on the same reference needs its own agreement", ctx do
      {verified, view} = prepared_queue(ctx)
      view |> form(@consent_form, consent_params(1)) |> render_submit()
      assert has_element?(view, @approve_subscription)

      configure_paystack!(ctx.amount, {:subscription, ctx.email, 831_765, true})

      assert :ok =
               ProcessWebhookReceiptWorker.perform(
                 checkout_receipt_job!(ctx.intent.provider_request_reference, ctx.amount, 831_765)
               )

      assert_received {:recovery_verify, _, false}

      position =
        Enum.find_index(
          reviews(ctx.admin, ctx.checkout),
          &(&1["provider_transaction_id"] == "831765")
        ) + 1

      {:ok, other, _} = live(recycle(verified), ctx.path)
      other |> element("tbody tr:nth-child(#{position}) " <> @prepare) |> render_click()
      assert_received {:recovery_verify, _, false}
      assert has_element?(other, @consent_form, "different payment")
      refute has_element?(other, @approve_subscription)
      assert_unallocated(ctx)
    end

    defp prepared_queue(ctx) do
      verified =
        post(ctx.session, "/admin/late-checkouts/replacement-step-up", %{
          "password" => "Password123!"
        })

      {:ok, view, _} = live(recycle(verified), ctx.path)
      view |> element(@prepare) |> render_click()
      if queue_consents(ctx) == [], do: assert_received({:recovery_verify, _, false})
      {verified, view}
    end

    @tag :staff_consent
    @tag :daily_fixed_anchor
    test "daily consent follows the agreed start even with a fixed calendar day", ctx do
      revision = Repo.get_by!(PlanRevision, subscription_plan_id: ctx.plan.id)

      assert %{interval_unit: :day, anchor_mode: :fixed_day_of_month, anchor_day_of_month: 31} =
               revision

      verified =
        post(ctx.session, "/admin/late-checkouts/replacement-step-up", %{
          "password" => "Password123!"
        })

      {:ok, view, _} = live(recycle(verified), ctx.path)
      view |> element(@prepare) |> render_click()
      assert has_element?(view, @consent_form, "every day")
      refute has_element?(view, @consent_form, "Billing falls on day 31")
      refute has_element?(view, @consent_form, "shorter month")
      assert has_element?(view, @consent_form, "Billing follows the agreed start.")
    end

    @tag :staff_consent
    @tag extra_line: :subscription
    test "explicit preparation and revision preserve each frozen line and reject a stale tab",
         ctx do
      {:ok, locked, _} = live(ctx.session, ctx.path)
      assert has_element?(locked, "#replacement-step-up")
      refute has_element?(locked, @prepare)

      verified =
        post(ctx.session, "/admin/late-checkouts/replacement-step-up", %{
          "password" => "Password123!"
        })

      {:ok, view, _} = live(recycle(verified), ctx.path)
      {:ok, stale, _} = live(recycle(verified), ctx.path)
      refute has_element?(view, "form[phx-submit=replace_checkout]")
      refute has_element?(view, "form[phx-submit=reserve_refund]")
      refute has_element?(view, @consent_form)
      refute_received {:recovery_verify, _, _}

      html = view |> element(@prepare) |> render_click()
      assert_received {:recovery_verify, _, false}
      revision = Repo.get_by!(PlanRevision, subscription_plan_id: ctx.plan.id)
      assert html =~ "Billing timezone #{revision.billing_timezone}"
      assert html =~ "every month"
      assert html =~ "Quantity"
      assert html =~ "Agreed start in UTC"
      assert html =~ "ZAR"

      for private <- [
            ctx.email,
            ctx.input.payment_attempt_id,
            ctx.intent.provider_request_reference,
            "AUTH_purchase",
            "831763"
          ] do
        refute html =~ private
      end

      stale |> element(@prepare) |> render_click()
      [first, second] = consent_forms(view)
      [outdated, _] = consent_forms(stale)
      params = consent_params(1)

      assert view |> form(first, Map.delete(params, "recurring_confirmed")) |> render_submit() =~
               "four confirmations"

      assert view |> form(first, %{params | "starts_at" => "2020-01-01T00:00"}) |> render_submit() =~
               "future UTC"

      assert [] = queue_consents(ctx)

      assert view
             |> form(first, params)
             |> render_submit(%{
               "binding_id" => Ash.UUIDv7.generate(),
               "unit_amount_minor" => "1"
             }) =~ "Consent recorded"

      assert [[id, nil, _, true]] = queue_consents(ctx)

      assert stale |> form(outdated, consent_params(2)) |> render_submit() =~
               "Subscription review unavailable"

      refute has_element?(stale, @consent_form)
      assert view |> form(second, params) |> render_submit() =~ "Consent recorded"
      [revision, _] = consent_forms(view)
      assert has_element?(view, revision, "Revise consent")
      assert view |> form(revision, consent_params(3)) |> render_submit() =~ "Consent recorded"

      assert [[^id, nil, start, true], [_, nil, _, true], [_, ^id, later, true]] =
               queue_consents(ctx)

      assert NaiveDateTime.after?(later, start)
      assert_unallocated(ctx)
    end

    @tag :staff_consent
    test "support, refund-only proof and signed-out tabs cannot prepare or record", ctx do
      refund = post(ctx.session, "/admin/late-checkouts/step-up", %{"password" => "Password123!"})

      for conn <- [queue_session(review_staff!()), recycle(refund)] do
        {:ok, reader, _} = live(conn, ctx.path)
        refute has_element?(reader, @prepare)
        refute has_element?(reader, @consent_form)
        refute has_element?(reader, @approve_subscription)
      end

      verified =
        post(ctx.session, "/admin/late-checkouts/replacement-step-up", %{
          "password" => "Password123!"
        })

      {:ok, view, _} = live(recycle(verified), ctx.path)
      {:ok, other, _} = live(recycle(verified), ctx.path)
      view |> element(@prepare) |> render_click()
      assert_received {:recovery_verify, _, false}
      assert redirected_to(delete(recycle(verified), "/sign-out")) == "/"
      assert other |> element(@prepare) |> render_click() =~ "Subscription review unavailable"

      assert view |> form(@consent_form, consent_params(1)) |> render_submit() =~
               "Subscription review unavailable"

      assert [] = queue_consents(ctx)
      assert_unallocated(ctx)
    end

    @tag :staff_consent
    test "disabled preparation makes no request and logout during verification blocks binding",
         ctx do
      verified =
        post(ctx.session, "/admin/late-checkouts/replacement-step-up", %{
          "password" => "Password123!"
        })

      proof = Plug.Conn.get_session(verified, :late_replacement_step_up)
      context = %{late_replacement_step_up: proof}

      input = %Payments.LateSubscriptionPreparation{
        payment_attempt_id: ctx.input.payment_attempt_id
      }

      Application.put_env(:store, :paystack_subscription_test_mode, false)
      {:ok, disabled, _} = live(recycle(verified), ctx.path)
      refute has_element?(disabled, @prepare)

      assert {:error, _} =
               PaymentsFacade.prepare_late_subscription_for_admin(ctx.admin, input, context)

      refute_received {:recovery_verify, _, _}

      Application.put_env(:store, :paystack_subscription_test_mode, true)
      configure_paystack!(ctx.amount, {:pause, self(), {:subscription, ctx.email}})

      task =
        Task.async(fn ->
          PaymentsFacade.prepare_late_subscription_for_admin(ctx.admin, input, context)
        end)

      assert_receive {:paused_verify, verifier}, 5_000
      assert_received {:recovery_verify, _, false}
      assert redirected_to(delete(recycle(verified), "/sign-out")) == "/"
      send(verifier, :resume_verify)
      assert {:error, _} = Task.await(task)
      assert [] == late_bindings(ctx.intent.id)
      assert_unallocated(ctx)
    end

    @tag :staff_consent
    @tag extra_line: :physical
    test "mixed orders cannot prepare even by direct command", ctx do
      verified =
        post(ctx.session, "/admin/late-checkouts/replacement-step-up", %{
          "password" => "Password123!"
        })

      {:ok, view, _} = live(recycle(verified), ctx.path)
      refute has_element?(view, @prepare)

      input = %Payments.LateSubscriptionPreparation{
        payment_attempt_id: ctx.input.payment_attempt_id
      }

      assert {:error, %{code: "STALE_RECORD"}} =
               PaymentsFacade.prepare_late_subscription_for_admin(
                 ctx.admin,
                 input,
                 recent_step_up()
               )

      assert_unallocated(ctx)
    end
  end

  defp queue_session(actor) do
    Phoenix.ConnTest.build_conn()
    |> Plug.Test.init_test_session(%{})
    |> Helpers.store_in_session(actor)
  end

  defp consent_forms(view) do
    view
    |> Phoenix.LiveViewTest.render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(@consent_form)
    |> LazyHTML.attribute("id")
    |> Enum.map(&("#" <> &1))
  end

  defp consent_params(days) do
    %{
      "starts_at" =>
        Calendar.strftime(DateTime.add(DateTime.utc_now(), days * 86_400), "%Y-%m-%dT%H:%M"),
      "customer_confirmed" => "true",
      "availability_confirmed" => "true",
      "recurring_confirmed" => "true",
      "start_confirmed" => "true"
    }
  end

  defp queue_consents(ctx) do
    Repo.query!(
      """
        SELECT c.id::text,c.supersedes_id::text,c.starts_at,
          c.unit_amount_minor=r.amount_minor AND c.quantity=l.quantity AND b.payment_attempt_id=$1::text::uuid
        FROM late_subscription_consents c
        JOIN late_subscription_bindings b ON b.id=c.binding_id
        JOIN order_line_items l ON l.id=c.order_line_item_id
        JOIN plan_revisions r ON r.id=l.subscription_plan_revision_id_snapshot
        WHERE l.order_id=$2::text::uuid ORDER BY c.confirmed_at
      """,
      [ctx.input.payment_attempt_id, ctx.checkout.order_id]
    ).rows
  end

  describe "late subscription consent" do
    setup :late_subscription_case

    setup ctx do
      assert {:ok, binding} = LateSubscriptionBinding.prepare_for_system(ctx.input)
      assert_received {:recovery_verify, _, false}
      revision = Repo.get_by!(PlanRevision, subscription_plan_id: ctx.plan.id)

      [[line, quantity]] =
        Repo.query!(
          "SELECT id::text, quantity FROM order_line_items WHERE order_id=$1::text::uuid",
          [ctx.checkout.order_id]
        ).rows

      consent =
        consent_input(
          ctx,
          binding,
          revision,
          line,
          quantity,
          DateTime.add(DateTime.utc_now(), 86_400)
        )

      %{consent: consent, admin: reservation_staff!(:admin), revision: revision}
    end

    test "records purchased terms and one audit without allocating funds or starting access",
         ctx do
      %{admin: admin, consent: input, checkout: checkout, revision: revision} = ctx

      revision
      |> Ash.Changeset.for_update(:retire, %{}, context: %{system?: true})
      |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})

      newer =
        Store.SubscriptionsFixtures.create_plan_revision!(ctx.plan, %{
          amount_minor: revision.amount_minor + 10
        })

      assert {:error, _} =
               record_consent(admin, %{
                 input
                 | plan_revision_id: newer.id,
                   unit_amount_minor: newer.amount_minor
               })

      assert {:ok, %{id: id, replayed?: false}} = record_consent(admin, input)
      assert {:ok, %{id: ^id, replayed?: true}} = record_consent(admin, input)
      assert 1 == late_audit_count(id, "LATE_SUBSCRIPTION_CONSENT_RECORDED")

      assert [
               [
                 admin.id,
                 input.user_id,
                 input.binding_id,
                 input.order_line_item_id,
                 revision.id,
                 revision.amount_minor,
                 input.quantity,
                 revision.currency,
                 Atom.to_string(revision.interval_unit),
                 revision.interval_count,
                 revision.billing_timezone,
                 DateTime.to_naive(input.starts_at),
                 true
               ]
             ] ==
               Repo.query!(
                 """
                 SELECT actor_id::text,user_id::text,binding_id::text,order_line_item_id::text,plan_revision_id::text,
                        unit_amount_minor,quantity,currency,interval_unit,interval_count,billing_timezone,starts_at,confirmed_at<=starts_at
                 FROM late_subscription_consents WHERE id=$1::text::uuid
                 """,
                 [id]
               ).rows

      assert [%{"available_minor" => available, "allocated_minor" => 0}] =
               reviews(admin, checkout)

      assert available == ctx.amount
      assert fetch_order!(checkout.order_id).state == :cancelled
      assert payment_application_count(checkout.order_id) == 0
      refute Repo.get_by(Store.Subscriptions.Subscription, source_order_id: checkout.order_id)
      refute Repo.get_by(StoredPaymentMethod, user_id: input.user_id)
      refute_received {:recovery_verify, _, _}
      refute_received {:renewal_charge, _}
    end

    test "requires current replacement authority and all four explicit confirmations", %{
      admin: admin,
      consent: input
    } do
      assert {:error, %{code: "FORBIDDEN"}} = record_consent(review_staff!(), input)

      for proof <- [
            %{},
            %{late_refund_step_up: recent_step_up()},
            %{step_up_at_mono_usec: Store.Support.Time.now_mono_usec() - 901_000_000}
          ] do
        assert {:error, %{code: "STEP_UP_REQUIRED"}} =
                 PaymentsFacade.record_late_subscription_consent_for_admin(admin, input, proof)
      end

      for field <- [
            :customer_confirmed?,
            :availability_confirmed?,
            :recurring_confirmed?,
            :start_confirmed?
          ] do
        assert {:error, _} = record_consent(admin, Map.put(input, field, false))
      end

      assert {:ok, %{replayed?: false}} = record_consent(reservation_staff!(:super_admin), input)
    end

    test "rejects backdating and mismatched owner, binding, line, price, quantity, cadence and zone",
         %{admin: admin, consent: input} do
      for {key, value} <- [
            starts_at: DateTime.add(DateTime.utc_now(), -60),
            starts_at: nil,
            user_id: Ash.UUIDv7.generate(),
            binding_id: Ash.UUIDv7.generate(),
            order_line_item_id: Ash.UUIDv7.generate(),
            plan_revision_id: Ash.UUIDv7.generate(),
            unit_amount_minor: input.unit_amount_minor + 1,
            quantity: input.quantity + 1,
            currency: "USD",
            interval_unit: :year,
            interval_count: input.interval_count + 1,
            billing_timezone: "America/New_York"
          ] do
        assert {:error, _} = record_consent(admin, Map.put(input, key, value))
      end

      assert {:ok, %{replayed?: false}} = record_consent(admin, input)
    end

    test "changed replay or competing consent cannot supersede an agreement implicitly", %{
      admin: admin,
      consent: input
    } do
      assert {:ok, %{id: first}} = record_consent(admin, input)
      changed = %{input | starts_at: DateTime.add(input.starts_at, 1)}
      assert {:error, %{code: "IDEMPOTENCY_KEY_REUSE_MISMATCH"}} = record_consent(admin, changed)
      assert {:error, _} = record_consent(reservation_staff!(:admin), input)
      next = %{changed | request_id: Ash.UUIDv7.generate()}
      assert {:error, %{code: "STALE_RECORD"}} = record_consent(admin, next)
      next = %{next | supersedes_id: first}
      assert {:ok, %{id: second, replayed?: false}} = record_consent(admin, next)
      assert first != second
      assert {:error, _} = record_consent(admin, input)
      assert {:error, _} = record_consent(admin, %{next | request_id: Ash.UUIDv7.generate()})
      assert {:ok, %{id: ^second, replayed?: true}} = record_consent(admin, next)
    end

    test "another certified transaction cannot inherit consent for the same line", ctx do
      assert {:ok, %{id: original}} = record_consent(ctx.admin, ctx.consent)
      configure_paystack!(ctx.amount, {:subscription, ctx.email, 831_765, true})

      assert :ok =
               ProcessWebhookReceiptWorker.perform(
                 checkout_receipt_job!(ctx.intent.provider_request_reference, ctx.amount, 831_765)
               )

      second =
        Enum.find(reviews(ctx.admin, ctx.checkout), &(&1["provider_transaction_id"] == "831765"))

      assert {:ok, binding} =
               LateSubscriptionBinding.prepare_for_system(%{
                 ctx.input
                 | payment_attempt_id: second["payment_attempt_id"]
               })

      changed = %{ctx.consent | binding_id: binding}

      assert {:error, %{code: "IDEMPOTENCY_KEY_REUSE_MISMATCH"}} =
               record_consent(ctx.admin, changed)

      assert {:error, %{code: "STALE_RECORD"}} =
               record_consent(ctx.admin, %{changed | request_id: Ash.UUIDv7.generate()})

      assert {:ok, %{id: ^original, replayed?: true}} = record_consent(ctx.admin, ctx.consent)
    end

    test "a competing refund invalidates both replay and a new confirmation", ctx do
      assert {:ok, %{id: id}} = record_consent(ctx.admin, ctx.consent)

      assert {:ok, _} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 ctx.admin,
                 late_refund_input(ctx.input.payment_attempt_id, 100, ctx.amount),
                 recent_step_up()
               )

      assert {:error, _} = record_consent(ctx.admin, ctx.consent)

      assert {:error, _} =
               record_consent(ctx.admin, %{
                 ctx.consent
                 | request_id: Ash.UUIDv7.generate(),
                   supersedes_id: id
               })

      assert 1 == late_audit_count(id, "LATE_SUBSCRIPTION_CONSENT_RECORDED")
    end

    test "revocation after preparation prevents consent without provider fallback", ctx do
      method = late_method!(ctx.input.user_id)

      method
      |> Ash.Changeset.for_update(:mark_revoked, %{}, context: %{system?: true})
      |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})

      assert {:error, %{code: "STALE_RECORD"}} = record_consent(ctx.admin, ctx.consent)
      refute_received {:recovery_verify, _, _}
    end
  end

  defp consent_input(ctx, binding, revision, line, quantity, starts_at) do
    %LateSubscriptionConsentInput{
      request_id: Ash.UUIDv7.generate(),
      binding_id: binding,
      user_id: ctx.input.user_id,
      order_line_item_id: line,
      plan_revision_id: revision.id,
      quantity: quantity,
      unit_amount_minor: revision.amount_minor,
      currency: revision.currency,
      interval_unit: revision.interval_unit,
      interval_count: revision.interval_count,
      billing_timezone: revision.billing_timezone,
      starts_at: starts_at,
      customer_confirmed?: true,
      availability_confirmed?: true,
      recurring_confirmed?: true,
      start_confirmed?: true
    }
  end

  describe "late subscription allocation" do
    setup :late_subscription_case

    setup ctx do
      previous = Application.get_env(:store, :paystack_replacement_renewal_test_mode, false)

      on_exit(fn ->
        Application.put_env(:store, :paystack_replacement_renewal_test_mode, previous)
      end)

      if ctx[:replacement_renewal] || ctx[:fixed_term] do
        Application.put_env(:store, :paystack_renewal_test_mode, true)
        Application.put_env(:store, :paystack_replacement_renewal_test_mode, true)
      end

      :ok
    end

    setup ctx do
      assert {:ok, binding} = LateSubscriptionBinding.prepare_for_system(ctx.input)
      assert_received {:recovery_verify, _, false}
      admin = reservation_staff!(:admin)

      lines =
        Repo.query!(
          """
          SELECT id::text, quantity, subscription_plan_revision_id_snapshot::text FROM order_line_items
          WHERE order_id=$1::text::uuid AND subscription_plan_id_snapshot IS NOT NULL ORDER BY line_no
          """,
          [ctx.checkout.order_id]
        ).rows

      agreements =
        lines
        |> Enum.with_index(1)
        |> Enum.map(fn {[line, quantity, revision_id], index} ->
          revision = Repo.get!(PlanRevision, revision_id)

          consent =
            consent_input(
              ctx,
              binding,
              revision,
              line,
              quantity,
              DateTime.add(DateTime.utc_now(), 86_400 * index)
            )

          assert {:ok, %{id: id}} = record_consent(admin, consent)
          {id, consent}
        end)

      allocation = %ReplaceLateSubscriptionInput{
        payment_attempt_id: ctx.input.payment_attempt_id,
        binding_id: binding,
        user_id: ctx.input.user_id,
        consent_ids: Enum.map(agreements, &elem(&1, 0)),
        request_id: Ash.UUIDv7.generate(),
        customer_confirmed?: true,
        availability_confirmed?: true
      }

      %{admin: admin, agreements: agreements, allocation: allocation}
    end

    @tag :subscription_replacement_refund
    @tag replacement_renewal: true
    test "requests reserve one balance before and after activation without dispatch or cancellation",
         ctx do
      enable_refund_dispatch!()
      {order, [id]} = scheduled_replacement!(ctx)
      opts = [actor: ctx.admin, context: recent_step_up()]
      attrs = subscription_refund(ctx, order, div(ctx.amount, 2))

      assert {:error, _} = Payments.request_refund(attrs, actor: ctx.admin)

      assert {:error, _} =
               Payments.request_refund(attrs, actor: ctx.user, context: recent_step_up())

      assert {:ok, %{state: :requested, id: first}} = Payments.request_refund(attrs, opts)
      assert {:ok, %{id: ^first}} = Payments.request_refund(attrs, opts)

      assert {:error, %{code: "IDEMPOTENCY_KEY_REUSE_MISMATCH"}} =
               Payments.request_refund(%{attrs | reason: "changed"}, opts)

      move_start!(id, -60)
      assert {:ok, :applied} = activate_start(id)
      sub = Repo.get_by!(Subscription, source_order_id: order)
      assert sub.next_renewal_at == sub.current_period_end_at
      grant = active_grant!(sub)
      remaining = ctx.amount - attrs.requested_amount_minor

      assert {:error, %{code: "REFUND_EXCEEDS_REFUNDABLE"}} =
               Payments.request_refund(subscription_refund(ctx, order, remaining + 1), opts)

      assert {:ok, last} =
               Payments.request_refund(subscription_refund(ctx, order, remaining), opts)

      for refund_id <- [first, last.id] do
        assert dispatch_progress(refund_id) == []
        assert :ok = Payments.PaystackRefundDispatch.run_for_system(refund_id)
        refund = Repo.get!(Payments.Refund, refund_id)
        assert refund.state == :requested
        assert {:error, %{code: "REFUND_NOT_ALLOWED"}} = Payments.ReplacementRefund.route(refund)
        refute Repo.get_by(Store.Orders.RefundAdjustment, refund_id: refund_id)
      end

      refute_received {:refund_post, _}
      refute_received :refund_lookup
      assert fetch_order!(ctx.checkout.order_id).state == :cancelled
      assert Repo.get!(PaymentIntent, ctx.intent.id) == ctx.intent
      assert fetch_order!(order).state == :paid
      assert payment_application_count(order) == 1
      assert Repo.get!(Subscription, sub.id) == sub
      assert active_grant!(sub) == grant
    end

    @tag :subscription_replacement_refund
    @tag extra_line: :subscription
    test "every scheduled line must match the funded charge even with a second success", ctx do
      configure_paystack!(ctx.amount, {:subscription, ctx.email, 831_765, true})

      assert :ok =
               ProcessWebhookReceiptWorker.perform(
                 checkout_receipt_job!(ctx.intent.provider_request_reference, ctx.amount, 831_765)
               )

      second =
        Enum.find(
          reviews(review_staff!(), ctx.checkout),
          &(&1["provider_transaction_id"] == "831765")
        )

      assert {:ok, other} =
               LateSubscriptionBinding.prepare_for_system(%{
                 ctx.input
                 | payment_attempt_id: second["payment_attempt_id"]
               })

      {order, [_, later]} = scheduled_replacement!(ctx)
      attrs = subscription_refund(ctx, order, ctx.amount)
      opts = [actor: ctx.admin, context: recent_step_up()]
      assert {:ok, refund} = Payments.request_refund(attrs, opts)
      assert refund.state == :requested

      assert {:ok, _} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 ctx.admin,
                 late_refund_input(second["payment_attempt_id"], ctx.amount, ctx.amount),
                 recent_step_up()
               )

      assert %{num_rows: 1} =
               Repo.query!(
                 """
                 UPDATE late_subscription_consents c SET binding_id=$1::text::uuid
                 FROM late_subscription_starts s WHERE s.consent_id=c.id AND s.id=$2::text::uuid
                 """,
                 [other, later]
               )

      assert {:error, %{code: "REFUND_NOT_ALLOWED"}} = Payments.request_refund(attrs, opts)
    end

    @tag real_connections: true, jc284_sub_refund_race: true
    test "competing subscription replacement requests serialize on the original intent", ctx do
      {order, [_]} = scheduled_replacement!(ctx)
      opts = [actor: ctx.admin, context: recent_step_up()]

      {:ok, {one, two}} =
        Repo.transaction(fn ->
          [[holder]] =
            Repo.query!(
              "SELECT pg_backend_pid() FROM payment_intents WHERE id=$1::text::uuid FOR UPDATE",
              [ctx.intent.id]
            ).rows

          request = fn ->
            Payments.request_refund(subscription_refund(ctx, order, ctx.amount), opts)
          end

          {one, waiter} = start_blocked_checkout(holder, request)
          {two, _} = start_blocked_checkout([holder, waiter], request)
          {one, two}
        end)

      results = [checkout_result(one), checkout_result(two)]
      assert Enum.any?(results, &match?({:ok, %{state: :requested}}, &1))
      assert Enum.any?(results, &match?({:error, %{code: "REFUND_EXCEEDS_REFUNDABLE"}}, &1))
    end

    test "an implicit membership draft keeps its tier and can finalize after rejected allocation",
         ctx do
      [[variant | _]] = replacement_lines(ctx.checkout.order_id)
      {_, other} = subscription_offer!()
      Store.SubscriptionsFixtures.attach_variant_plan!(variant, other.id, false)
      {token, input} = membership_cart!(ctx, :implicit)
      assert {:ok, pending} = Checkout.start_from_cart(ctx.user, token, input)

      inventory = fn ->
        Repo.query!(
          "SELECT stock_on_hand,reserved_count FROM inventory_items WHERE variant_id=$1::text::uuid",
          [variant]
        ).rows
      end

      [[_, _]] = before = inventory.()

      assert {:error, %{code: "SUBSCRIPTION_DUPLICATE"}} =
               allocate_subscription(ctx.admin, ctx.allocation)

      assert inventory.() == before

      assert [%{"available_minor" => available, "allocated_minor" => 0}] =
               reviews(ctx.admin, ctx.checkout)

      assert available == ctx.amount
      {_, finalized} = finalize_started_checkout!(ctx.user, pending)
      assert finalized.order_id == pending.order_id

      assert [[ctx.plan.id]] ==
               Repo.query!(
                 "SELECT subscription_plan_id_snapshot::text FROM order_line_items WHERE order_id=$1::text::uuid",
                 [pending.order_id]
               ).rows
    end

    test "an implicit draft cannot claim an ambiguous or inactive attachment", ctx do
      [[variant | _]] = replacement_lines(ctx.checkout.order_id)
      {token, input} = membership_cart!(ctx, :implicit)
      assert {:ok, _} = Checkout.start_from_cart(ctx.user, token, input)
      {_, other} = subscription_offer!()
      Store.SubscriptionsFixtures.attach_variant_plan!(variant, other.id)
      assert :ok = MembershipAdmission.plans(ctx.user.id, [ctx.plan.id, other.id])
      Store.SubscriptionsFixtures.attach_variant_plan!(variant, ctx.plan.id, false)
      assert :ok = MembershipAdmission.plans(ctx.user.id, [ctx.plan.id])

      assert {:error, %{code: "SUBSCRIPTION_DUPLICATE"}} =
               MembershipAdmission.plans(ctx.user.id, [other.id])
    end

    test "ordinary pending then paid membership holds its tier before activation", ctx do
      [[variant | _]] = replacement_lines(ctx.checkout.order_id)
      {_, other} = subscription_offer!()
      Store.SubscriptionsFixtures.attach_variant_plan!(variant, other.id)
      {token, input} = membership_cart!(ctx)
      assert {:ok, pending} = Checkout.start_from_cart(ctx.user, token, input)
      assert :ok = MembershipAdmission.plans(ctx.user.id, [other.id])
      stock = replacement_stock(variant)

      assert {:error, %{code: "SUBSCRIPTION_DUPLICATE"}} =
               allocate_subscription(ctx.admin, ctx.allocation)

      {user, checkout} = finalize_started_checkout!(ctx.user, pending)

      configure_paystack!(
        checkout.grand_total_minor,
        {:subscription, to_string(user.email), 831_789, true}
      )

      {:ok, request} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})
      {:ok, first} = Payments.create_intent_for_order(user, checkout.checkout_key, request)

      {:ok, observed} =
        PaymentsFacade.observe_payment_intent_for_system(%ObservePaymentIntentInput{
          payment_intent_id: first.payment_intent_id
        })

      assert {:ok, %{outcome: :authoritative_success}} =
               PaymentsFacade.apply_observed_payment_outcome_for_system(observed)

      assert fetch_order!(checkout.order_id).state == :paid
      refute Repo.get_by(Subscription, source_order_id: checkout.order_id)
      remaining = replacement_stock(variant)
      assert remaining < stock

      assert {:error, %{code: "SUBSCRIPTION_DUPLICATE"}} =
               allocate_subscription(ctx.admin, ctx.allocation)

      assert replacement_stock(variant) == remaining

      assert [] ==
               Repo.query!(
                 "SELECT id FROM late_checkout_allocations WHERE order_id=$1::text::uuid",
                 [ctx.checkout.order_id]
               ).rows
    end

    test "the scheduled tier blocks a prepared checkout before and after activation", ctx do
      {token, input} = membership_cart!(ctx)
      {_, [id]} = scheduled_replacement!(ctx)

      Repo.query!(
        "UPDATE subscription_plans SET entitlement_scope_key='membership:changed' WHERE id=$1::text::uuid",
        [ctx.plan.id]
      )

      same_tier =
        Store.SubscriptionsFixtures.create_subscription_plan!(%{
          entitlement_kind: :membership_access,
          entitlement_scope_key: ctx.plan.entitlement_scope_key
        })

      assert {:error, %{code: "SUBSCRIPTION_DUPLICATE"}} =
               SubscriptionsFacade.ensure_membership_purchase_allowed_for_system(
                 ctx.user.id,
                 same_tier.id
               )

      assert {:error, %{code: "SUBSCRIPTION_DUPLICATE"}} =
               Checkout.start_from_cart(ctx.user, token, input)

      {_, other} = subscription_offer!()

      assert :ok =
               SubscriptionsFacade.ensure_membership_purchase_allowed_for_system(
                 ctx.user.id,
                 other.id
               )

      move_start!(id, -60)
      assert {:ok, _} = activate_start(id)

      assert {:error, %{code: "SUBSCRIPTION_DUPLICATE"}} =
               Checkout.start_from_cart(ctx.user, token, input)
    end

    @tag fixed_term: true
    test "a fixed term closes at its exclusive boundary and releases the tier exactly once",
         ctx do
      alias Store.Entitlements.Types.EntitlementSet
      {order, [id]} = scheduled_replacement!(ctx)
      start = move_start!(id, -60)
      assert {:ok, :applied} = activate_start(id)
      sub = Repo.get_by!(Subscription, source_order_id: order)
      boundary = Repo.get!(PlanRevision, sub.current_plan_revision_id).term_end_at
      assert sub.current_period_end_at == boundary
      assert sub.cancel_at_period_end_at == boundary
      assert is_nil(sub.next_renewal_at)

      assert {:error, _} =
               SubscriptionsFacade.cancel_subscription_for_user(
                 ctx.user,
                 sub.id,
                 :rescind_period_end
               )

      before = DateTime.add(boundary, -1, :microsecond)
      grant = active_grant!(sub)

      set = %EntitlementSet{
        user_id: sub.user_id,
        grants: [grant],
        fetched_at: start,
        expires_at: boundary
      }

      assert [grant] == EntitlementSet.effective_grants(set, before)
      assert [] == EntitlementSet.effective_grants(set, boundary)

      assert {:error, %{code: "SUBSCRIPTION_DUPLICATE"}} =
               SubscriptionsFacade.ensure_membership_purchase_allowed_for_system(
                 ctx.user.id,
                 ctx.plan.id
               )

      opts = [now: boundary, after_boundary_at: before, after_id: sub.id, limit: 1]

      assert {:ok, %{canceled_count: 1, failed_count: 0}} =
               SubscriptionsFacade.run_due_scheduled_cancellations_for_system(opts)

      assert {:ok, %{canceled_count: 0}} =
               SubscriptionsFacade.run_due_scheduled_cancellations_for_system(opts)

      closed = Repo.get!(Subscription, sub.id)
      assert closed.status == :canceled
      assert closed.ended_at == boundary

      assert :ok =
               SubscriptionsFacade.ensure_membership_purchase_allowed_for_system(
                 ctx.user.id,
                 ctx.plan.id
               )

      assert {:ok, :noop} = activate_start(id)

      assert {:ok, :noop} =
               SubscriptionsFacade.process_due_subscription_renewal_for_system(sub.id,
                 now: boundary
               )

      refute Repo.get_by(Store.Subscriptions.RenewalAttempt, subscription_id: sub.id)
      refute_received {:renewal_charge, _}
    end

    @tag real_connections: true, jc284_tier_race: true
    test "allocation and ordinary checkout serialize before either can spend the tier", ctx do
      {token, input} = membership_cart!(ctx, :implicit)

      allocate = fn -> allocate_subscription(ctx.admin, ctx.allocation) end
      checkout = fn -> Checkout.start_from_cart(ctx.user, token, input) end

      {winner, waiter} =
        case System.fetch_env!("STORE_TEST_DB_SUFFIX") do
          "_jc284_tier_1" -> {allocate, checkout}
          "_jc284_tier_2" -> {checkout, allocate}
        end

      {:ok, {first, second}} =
        Repo.transaction(fn ->
          :ok = MembershipAdmission.lock_owner(ctx.user.id)
          [[holder]] = Repo.query!("SELECT pg_backend_pid()").rows
          {first, _} = start_blocked_checkout(holder, winner)
          {second, _} = start_blocked_checkout(holder, waiter)
          {first, second}
        end)

      assert {:ok, %{order_id: _}} = checkout_result(first)
      assert {:error, %{code: "SUBSCRIPTION_DUPLICATE"}} = checkout_result(second)
    end

    @tag extra_line: :subscription
    test "due replacement activates only its funded line with exclusive access end and no renewal",
         ctx do
      alias Store.Entitlements.Types.EntitlementSet
      Application.put_env(:store, :paystack_renewal_test_mode, true)
      refute ReplacementStarts.renewals_enabled?()
      {order, [id, later]} = scheduled_replacement!(ctx)
      assert {:ok, :noop} = activate_start(id)
      refute Repo.get_by(Subscription, source_order_id: order)
      start = move_start!(id, -3600)
      assert {:ok, result} = activate_start(id)
      assert result in [:applied, :applied_projection_pending]
      assert {:ok, :noop} = activate_start(id)
      Application.put_env(:store, :paystack_replacement_renewal_test_mode, true)
      assert {:ok, :noop} = activate_start(id)
      assert {:ok, :noop} = activate_start(later)

      sub = Repo.get_by!(Subscription, source_order_id: order)
      revision = Repo.get!(PlanRevision, sub.current_plan_revision_id)
      assert {:ok, period} = Scheduler.initial_period(start, revision)
      boundary = period.current_period_end_at
      assert sub.started_at == start
      assert sub.current_period_start_at == start
      assert sub.current_period_end_at == boundary
      assert sub.user_id == ctx.input.user_id

      assert sub.stored_payment_method_id ==
               Repo.get_by!(StoredPaymentMethod, user_id: sub.user_id).id

      assert sub.next_renewal_at == nil
      assert Repo.get!(PaymentIntent, ctx.intent.id) == ctx.intent
      assert fetch_order!(ctx.checkout.order_id).state == :cancelled

      assert Repo.get_by!(Store.Subscriptions.CompositionSnapshot, subscription_id: sub.id).payment_intent_id ==
               ctx.intent.id

      grant = active_grant!(sub)

      set = %EntitlementSet{
        user_id: sub.user_id,
        grants: [grant],
        fetched_at: start,
        expires_at: boundary
      }

      assert [] == EntitlementSet.effective_grants(set, DateTime.add(start, -1, :microsecond))
      assert [grant] == EntitlementSet.effective_grants(set, start)

      assert [grant] ==
               EntitlementSet.effective_grants(set, DateTime.add(boundary, -1, :microsecond))

      assert [] == EntitlementSet.effective_grants(set, boundary)
      assert {:ok, jobs} = SubscriptionsFacade.list_due_renewal_jobs_for_system(now: boundary)
      refute Enum.any?(jobs, &(&1.subscription_id == sub.id))

      assert {:ok, :noop} =
               SubscriptionsFacade.process_due_subscription_renewal_for_system(sub.id,
                 now: boundary
               )

      refute Repo.get_by(Store.Subscriptions.RenewalAttempt, subscription_id: sub.id)
      assert {:ok, nil} = Store.Fulfillment.Facade.get_fulfillment_by_order_id_for_system(order)
      refute_received {:recovery_verify, _, _}
      refute_received {:renewal_charge, _}
    end

    test "an elapsed first period requires review without catch-up", ctx do
      {order, [id]} = scheduled_replacement!(ctx)
      move_start!(id, -400 * 86_400)
      assert_start_review(id, order, "period_elapsed")
      refute Repo.get_by(StoredPaymentMethod, user_id: ctx.input.user_id)
    end

    @tag replacement_renewal: true
    test "a claim pins only the allocated charge across an ambiguous response and replay", ctx do
      configure_paystack!(ctx.amount, {:subscription, ctx.email, 831_765, true})

      assert :ok =
               ProcessWebhookReceiptWorker.perform(
                 checkout_receipt_job!(ctx.intent.provider_request_reference, ctx.amount, 831_765)
               )

      second =
        Enum.find(
          reviews(review_staff!(), ctx.checkout),
          &(&1["provider_transaction_id"] == "831765")
        )

      assert {:ok, other} =
               LateSubscriptionBinding.prepare_for_system(%{
                 ctx.input
                 | payment_attempt_id: second["payment_attempt_id"]
               })

      refute other == ctx.allocation.binding_id

      sub = replacement_due!(ctx)
      boundary = sub.current_period_end_at
      assert [] = scheduled_replacement_jobs(sub, DateTime.add(boundary, -1, :microsecond))
      assert [job] = scheduled_replacement_jobs(sub, boundary)
      args = job.args
      next_end = DateTime.add(boundary, 86_400)
      assert args["renewal_key"] == Scheduler.renewal_key(sub.id, next_end)
      refute_received {:renewal_charge, _}

      configure_paystack!(
        ctx.plan.amount_minor,
        {:subscription, ctx.email, 831_764, true, "pending"}
      )

      assert {:error, _} = perform_job(ProcessSubscriptionRenewalWorker, args)

      assert_receive {:renewal_charge,
                      %{
                        "reference" => reference,
                        "authorization_code" => "AUTH_purchase",
                        "amount" => amount,
                        "email" => email
                      }}

      assert amount == ctx.plan.amount_minor
      assert email == ctx.email
      assert_receive {:renewal_verified, ^reference}
      assert [[binding, "831763", purchase]] = replacement_claims(sub)
      assert binding == ctx.allocation.binding_id
      assert purchase == ctx.intent.id
      Application.put_env(:store, :paystack_replacement_renewal_test_mode, false)
      assert {:ok, jobs} = SubscriptionsFacade.list_due_renewal_jobs_for_system(now: boundary)

      assert Enum.any?(
               jobs,
               &(&1.subscription_id == sub.id and &1.renewal_key == args["renewal_key"])
             )

      revoke_replacement_card!(sub)
      configure_paystack!(ctx.plan.amount_minor, {:subscription, ctx.email})
      assert :ok = perform_job(ProcessSubscriptionRenewalWorker, args)
      assert_receive {:renewal_verified, ^reference}
      renewed = Repo.get!(Subscription, sub.id)
      assert renewed.current_period_start_at == boundary
      assert renewed.current_period_end_at == next_end
      assert renewed.next_renewal_at == next_end
      assert active_grant!(renewed).valid_to_at == next_end
      attempt = Repo.get_by!(Store.Subscriptions.RenewalAttempt, subscription_id: sub.id)
      assert attempt.renewal_key == args["renewal_key"]
      Application.put_env(:store, :paystack_replacement_renewal_test_mode, true)
      assert :ok = perform_job(ProcessSubscriptionRenewalWorker, args)
      assert payment_application_count(attempt.order_id) == 1

      assert Repo.get!(Subscription, sub.id).current_period_end_at ==
               renewed.current_period_end_at

      assert [[^binding, "831763", ^purchase]] = replacement_claims(sub)
      refute_received {:renewal_charge, _}
    end

    @tag replacement_renewal: true
    test "a paused replacement skips fresh work without hiding the next due subscription", ctx do
      sub = replacement_due!(ctx)
      boundary = sub.next_renewal_at
      [job] = scheduled_replacement_jobs(sub, boundary)
      Application.put_env(:store, :paystack_replacement_renewal_test_mode, false)

      {variant, plan} = subscription_offer!()
      now = DateTime.add(boundary, 1, :microsecond)

      %{subscription: ordinary} =
        Store.SubscriptionsFixtures.create_subscription_fixture!(ctx.user.id, variant, plan, %{
          provider: :paystack,
          next_renewal_at: now
        })

      assert {:ok, %{jobs: [], cursor: cursor}} =
               SubscriptionsFacade.list_due_renewal_job_page_for_system(
                 now: now,
                 limit: 1,
                 after_id: sub.id,
                 after_renewal_at: DateTime.add(boundary, -1, :microsecond)
               )

      assert cursor == %{id: sub.id, timestamp: boundary}

      assert {:ok, %{jobs: [next]}} =
               SubscriptionsFacade.list_due_renewal_job_page_for_system(
                 now: now,
                 limit: 1,
                 after_id: cursor.id,
                 after_renewal_at: cursor.timestamp
               )

      assert next.subscription_id == ordinary.id

      assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
      refute Repo.get_by(Store.Subscriptions.RenewalAttempt, subscription_id: sub.id)
      assert {:ok, _} = SubscriptionsFacade.cancel_subscription_for_user(ctx.user, sub.id, :now)
      Application.put_env(:store, :paystack_replacement_renewal_test_mode, true)
      assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
      assert [] == replacement_claims(sub)
      refute_received {:renewal_charge, _}
    end

    @tag replacement_renewal: true
    test "a separately selected paid card changes only the collection source", ctx do
      {variant, plan} = subscription_offer!()
      [[old | _]] = replacement_lines(ctx.checkout.order_id)
      assert {:ok, _} = CartsFacade.remove_item_for_user(ctx.user, Ash.UUIDv7.generate(), old)
      {_, draft} = start_paystack_checkout!(variant.id, plan.id, [], ctx.user)
      {_, checkout} = finalize_started_checkout!(ctx.user, draft)
      configure_paystack!(checkout.grand_total_minor, {:subscription, ctx.email, 831_765, true})
      {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})

      assert {:ok, result} =
               Payments.create_intent_for_order(ctx.user, checkout.checkout_key, input)

      assert {:ok, verified} =
               PaymentsFacade.observe_payment_intent_for_system(%ObservePaymentIntentInput{
                 payment_intent_id: result.payment_intent_id
               })

      assert {:ok, _} = PaymentsFacade.apply_observed_payment_outcome_for_system(verified)

      assert :ok =
               perform_job(EnsureSubscriptionsForPaidOrderWorker, %{order_id: checkout.order_id})

      sub = replacement_due!(ctx)

      {:ok, selection} =
        SelectPaystackCardInput.new(%{
          purchase_intent_id: result.payment_intent_id,
          expected_generation: sub.payment_method_setup_generation
        })

      assert {:ok, selected} =
               SubscriptionsFacade.select_paystack_card_for_user(ctx.user, sub.id, selection)

      refute selected.stored_payment_method_id == sub.stored_payment_method_id
      revoke_replacement_card!(sub)
      configure_paystack!(ctx.plan.amount_minor, {:subscription, ctx.email, 831_766, true})
      assert :ok = perform_job(ProcessSubscriptionRenewalWorker, %{subscription_id: sub.id})
      assert_receive {:renewal_charge, %{"authorization_code" => "AUTH_other"}}
      assert [[binding, "831763", purchase]] = replacement_claims(sub)
      assert binding == ctx.allocation.binding_id
      assert purchase == result.payment_intent_id
    end

    @tag replacement_renewal: true
    test "a same-price variant change binds the new target but cannot claim replacement funds",
         ctx do
      %{variant: variant} =
        Store.SubscriptionsFixtures.create_subscription_sellable!(%{
          base_variant_currency_code: "ZAR"
        })

      Store.SubscriptionsFixtures.attach_variant_plan!(variant.id, ctx.plan.id)
      sub = replacement_due!(ctx)
      refute variant.id == sub.variant_id

      {:ok, input} =
        QueueSubscriptionVariantChangeInput.new(%{
          subscription_id: sub.id,
          variant_id: variant.id
        })

      assert {:ok, queued} =
               SubscriptionsFacade.queue_subscription_variant_change_for_user(
                 ctx.user,
                 sub.id,
                 input
               )

      result = perform_job(ProcessSubscriptionRenewalWorker, %{subscription_id: sub.id})
      attempt = Repo.get_by!(Store.Subscriptions.RenewalAttempt, subscription_id: sub.id)
      assert is_binary(attempt.contract_change_id)
      assert attempt.contract_change_id == queued.current_contract_change_id
      assert attempt.variant_id == variant.id
      assert attempt.plan_revision_id == sub.current_plan_revision_id
      assert attempt.amount_minor == sub.renewal_amount_minor
      assert attempt.quantity == sub.quantity
      assert attempt.currency == sub.renewal_currency

      assert {:error,
              %{
                code: "PAYMENT_EVENT_UNVERIFIED",
                message: "Replacement renewal evidence unavailable"
              }} = result

      assert [] == replacement_claims(sub)
      refute_received {:renewal_charge, _}
      assert payment_application_count(attempt.order_id) == 0
      assert Repo.get!(Subscription, sub.id).current_period_end_at == sub.current_period_end_at
    end

    for {timing, offset} <- [early: 3600, elapsed: -90_000] do
      @tag replacement_renewal: true
      test "the claim rejects an #{timing} replacement period even with a stale due date", ctx do
        {order, [id]} = scheduled_replacement!(ctx)
        move_start!(id, -3600)
        assert {:ok, :applied} = activate_start(id)
        sub = Repo.get_by!(Subscription, source_order_id: order)
        configure_paystack!(ctx.plan.amount_minor, {:subscription, ctx.email})
        Application.put_env(:store, :paystack_renewal_test_mode, true)
        boundary = DateTime.add(DateTime.utc_now(), unquote(offset))

        Repo.query!(
          """
          UPDATE subscriptions SET current_period_end_at=$2::timestamp,
            current_period_start_at=$2::timestamp-interval '1 day',next_renewal_at=now()-interval '1 second'
          WHERE id=$1::text::uuid
          """,
          [sub.id, DateTime.to_naive(boundary)]
        )

        assert {:error, %{code: "PAYMENT_EVENT_UNVERIFIED"}} =
                 perform_job(ProcessSubscriptionRenewalWorker, %{subscription_id: sub.id})

        assert [] == replacement_claims(sub)
        refute_received {:renewal_charge, _}
      end
    end

    @tag replacement_renewal: true
    test "a conflicting binding rolls back the claim instead of falling back to the intent",
         ctx do
      sub = replacement_due!(ctx)

      Repo.query!(
        "UPDATE late_subscription_bindings SET transaction_id='831765' WHERE id=$1::text::uuid",
        [ctx.allocation.binding_id]
      )

      assert {:error, _} =
               perform_job(ProcessSubscriptionRenewalWorker, %{subscription_id: sub.id})

      assert [] == replacement_claims(sub)

      Repo.query!(
        "UPDATE late_subscription_bindings SET transaction_id='831763' WHERE id=$1::text::uuid",
        [ctx.allocation.binding_id]
      )

      revoke_replacement_card!(sub)

      assert {:error, _} =
               perform_job(ProcessSubscriptionRenewalWorker, %{subscription_id: sub.id})

      assert [] == replacement_claims(sub)
      refute_received {:renewal_charge, _}
      assert Repo.get!(Subscription, sub.id).current_period_end_at == sub.current_period_end_at
    end

    test "a revoked prepared method remains revoked at activation", ctx do
      {order, [id]} = scheduled_replacement!(ctx)
      move_start!(id, -60)
      method = late_method!(ctx.input.user_id)

      method
      |> Ash.Changeset.for_update(:mark_revoked, %{}, context: %{system?: true})
      |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})

      assert_start_review(id, order, "evidence_unavailable")
      assert Repo.get!(StoredPaymentMethod, method.id).status == :revoked
    end

    test "a different funding transaction cannot activate a line", ctx do
      {order, [id]} = scheduled_replacement!(ctx)
      move_start!(id, -60)

      Repo.query!(
        "UPDATE late_checkout_allocations SET provider_transaction_id='831764' WHERE replacement_order_id=$1::text::uuid",
        [order]
      )

      assert_start_review(id, order, "evidence_unavailable")
    end

    test "a changed frozen quantity blocks access", ctx do
      {order, [id]} = scheduled_replacement!(ctx)
      move_start!(id, -60)

      Repo.query!(
        "UPDATE late_subscription_consents SET quantity=quantity+1 WHERE id=$1::text::uuid",
        [hd(ctx.allocation.consent_ids)]
      )

      assert_start_review(id, order, "evidence_unavailable")
    end

    test "the schedule cannot override its consent instant", ctx do
      {order, [id]} = scheduled_replacement!(ctx)

      Repo.query!(
        "UPDATE late_subscription_starts SET starts_at=now()-interval '1 minute' WHERE id=$1::text::uuid",
        [id]
      )

      assert_start_review(id, order, "evidence_unavailable")
    end

    @tag real_connections: true, jc284_start_race: true
    test "an interrupted batch recovers and serializes concurrent activation", ctx do
      {order, [id]} = scheduled_replacement!(ctx)
      move_start!(id, -60)
      assert [^id] = ReplacementStarts.claim_due()
      assert [] = ReplacementStarts.claim_due()

      Repo.query!(
        "UPDATE late_subscription_starts SET retry_at=now()-interval '1 second' WHERE id=$1::text::uuid",
        [id]
      )

      {:ok, {first, second}} =
        Repo.transaction(fn ->
          [[holder]] =
            Repo.query!(
              "SELECT pg_backend_pid() FROM orders WHERE id=$1::text::uuid FOR UPDATE",
              [ctx.checkout.order_id]
            ).rows

          {first, backend} =
            start_blocked_checkout(holder, fn ->
              ActivateLateSubscriptionsWorker.perform(%Oban.Job{})
            end)

          {second, _} = start_blocked_checkout(backend, fn -> activate_start(id) end)
          {first, second}
        end)

      assert :ok = checkout_result(first)
      assert {:ok, :noop} = checkout_result(second)
      sub = Repo.get_by!(Subscription, source_order_id: order)

      assert Repo.get_by!(Store.Subscriptions.AccessEffect, subscription_id: sub.id).source_version ==
               1

      assert active_grant!(sub)
      assert [] = ReplacementStarts.claim_due()
    end

    @tag extra_line: :subscription
    test "allocates once, schedules every agreed line and routes only a receipt", ctx do
      %{admin: admin, allocation: input, checkout: checkout, intent: intent} = ctx
      original = replacement_lines(checkout.order_id)
      assert length(original) == 2
      stock = for [variant, qty | _] <- original, do: {variant, replacement_stock(variant) - qty}
      assert {:ok, %{order_id: id, replayed?: false}} = allocate_subscription(admin, input)

      assert {:ok, %{order_id: ^id, replayed?: true}} =
               allocate_subscription(admin, %{
                 input
                 | consent_ids: Enum.reverse(input.consent_ids)
               })

      assert {:error, _} =
               allocate_subscription(admin, %{input | consent_ids: tl(input.consent_ids)})

      assert {:error, _} =
               allocate_subscription(admin, %{input | request_id: Ash.UUIDv7.generate()})

      assert {:error, _} =
               replace_late(admin, %{
                 replacement_input(input.payment_attempt_id)
                 | request_id: input.request_id
               })

      assert replacement_lines(id) == original
      assert fetch_order!(id).state == :paid
      assert fetch_order!(id).user_id == input.user_id
      assert fetch_order!(checkout.order_id).state == :cancelled
      assert Repo.get!(PaymentIntent, intent.id) == intent
      assert payment_application_count(checkout.order_id) == 0
      assert payment_application_count(id) == 1
      for {variant, remaining} <- stock, do: assert(replacement_stock(variant) == remaining)

      expected =
        for {consent_id, c} <- ctx.agreements,
            do: [
              consent_id,
              c.order_line_item_id,
              c.plan_revision_id,
              DateTime.to_naive(c.starts_at)
            ]

      assert expected ==
               Repo.query!(
                 """
                 SELECT s.consent_id::text,s.original_line_id::text,n.subscription_plan_revision_id_snapshot::text,s.starts_at
                 FROM late_subscription_starts s JOIN order_line_items n ON n.id=s.replacement_line_id
                 WHERE n.order_id=$1::text::uuid ORDER BY n.line_no
                 """,
                 [id]
               ).rows

      assert [[allocation_id]] =
               Repo.query!(
                 "SELECT id::text FROM late_checkout_allocations WHERE replacement_order_id=$1::text::uuid",
                 [id]
               ).rows

      assert late_audit_count(allocation_id, "LATE_CHECKOUT_ALLOCATED") == 1

      assert [["receipt"]] ==
               Repo.query!(
                 """
                 SELECT h.kind FROM paid_handoffs h JOIN payment_applications p ON p.id=h.payment_application_id
                 WHERE p.order_id=$1::text::uuid
                 """,
                 [id]
               ).rows

      assert {:ok, _} = Payments.PaidHandoffs.recover_for_system(order_id: id)

      assert {:error, _} =
               EnsureFulfillmentForPaidOrderWorker.perform(%Oban.Job{args: %{"order_id" => id}})

      assert {:ok, nil} = Store.Fulfillment.Facade.get_fulfillment_by_order_id_for_system(id)

      assert {:error, _} =
               Store.Subscriptions.Facade.create_subscriptions_from_paid_order_for_system(id)

      assert {:error, _} =
               Store.Subscriptions.Facade.reconcile_paid_subscription_renewal_for_system(id)

      refute Repo.get_by(Store.Subscriptions.Subscription, source_order_id: id)
      refute Repo.get_by(StoredPaymentMethod, user_id: input.user_id)

      assert {:error, _} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 admin,
                 late_refund_input(input.payment_attempt_id, 100, ctx.amount),
                 recent_step_up()
               )

      assert {:error, _} = Payments.ReplacementRefund.capture(id, intent.id)
      refute_received {:recovery_verify, _, _}
      refute_received {:renewal_charge, _}
    end

    @tag extra_line: :subscription
    test "missing, duplicated or superseded agreements roll back the whole allocation", ctx do
      %{
        admin: admin,
        allocation: input,
        checkout: checkout,
        agreements: [{first, consent}, {second, _}]
      } = ctx

      stock =
        for [variant | _] <- replacement_lines(checkout.order_id),
            do: {variant, replacement_stock(variant)}

      for ids <- [[], [first], [second, second], [first, Ash.UUIDv7.generate()]] do
        assert {:error, _} = allocate_subscription(admin, %{input | consent_ids: ids})
      end

      assert {:ok, %{id: current}} =
               record_consent(admin, %{
                 consent
                 | request_id: Ash.UUIDv7.generate(),
                   supersedes_id: first,
                   starts_at: DateTime.add(consent.starts_at, 100)
               })

      assert {:error, _} = allocate_subscription(admin, input)
      assert_unallocated(ctx)
      for {variant, before} <- stock, do: assert(replacement_stock(variant) == before)
      assert {:ok, _} = allocate_subscription(admin, %{input | consent_ids: [current, second]})
    end

    test "checks replacement authority, confirmations, exact owner, binding and active method",
         ctx do
      %{admin: admin, allocation: input} = ctx
      assert {:error, _} = allocate_subscription(review_staff!(), input)
      assert {:error, _} = PaymentsFacade.replace_late_subscription_for_admin(admin, input, %{})

      for {field, value} <- [
            customer_confirmed?: false,
            availability_confirmed?: false,
            user_id: Ash.UUIDv7.generate(),
            binding_id: Ash.UUIDv7.generate()
          ] do
        assert {:error, _} = allocate_subscription(admin, Map.put(input, field, value))
      end

      late_method!(input.user_id)
      |> Ash.Changeset.for_update(:mark_revoked, %{}, context: %{system?: true})
      |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})

      assert {:error, _} = allocate_subscription(admin, input)
      assert_unallocated(ctx)
    end

    test "elapsed agreement and insufficient stock cannot create a replacement", ctx do
      %{admin: admin, allocation: input, agreements: [{consent_id, _}]} = ctx
      [[variant | _]] = replacement_lines(ctx.checkout.order_id)

      Repo.query!(
        "UPDATE late_subscription_consents SET confirmed_at=now()-interval '2 days', starts_at=now()-interval '1 day' WHERE id=$1::text::uuid",
        [consent_id]
      )

      assert {:error, %{code: "STALE_RECORD"}} = allocate_subscription(admin, input)
      assert_unallocated(ctx)

      Repo.query!("UPDATE inventory_items SET stock_on_hand=0 WHERE variant_id=$1::text::uuid", [
        variant
      ])

      assert {:error, %{code: "OUT_OF_STOCK"}} = allocate_subscription(admin, input)
      assert_unallocated(ctx)
    end

    @tag extra_line: :physical
    test "mixed orders cannot dispatch future lines through ordinary fulfillment", ctx do
      assert {:error, _} = allocate_subscription(ctx.admin, ctx.allocation)
      assert_unallocated(ctx)
    end

    test "a reserved charge cannot fund agreed starts", ctx do
      assert {:ok, _} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 ctx.admin,
                 late_refund_input(ctx.input.payment_attempt_id, 100, ctx.amount),
                 recent_step_up()
               )

      assert {:error, %{code: "STALE_RECORD"}} = allocate_subscription(ctx.admin, ctx.allocation)
      assert_unallocated(ctx)
    end

    @tag real_connections: true, jc284_subscription_allocation_race: true
    test "a refund holding the original order wins over the waiting subscription allocation",
         ctx do
      {:ok, {refund, allocation}} =
        Repo.transaction(fn ->
          [[holder]] =
            Repo.query!(
              "SELECT pg_backend_pid() FROM payment_intents WHERE id=$1::text::uuid FOR UPDATE",
              [ctx.intent.id]
            ).rows

          {winner, owner} =
            start_blocked_checkout(holder, fn ->
              PaymentsFacade.reserve_late_refund_for_admin(
                ctx.admin,
                late_refund_input(ctx.input.payment_attempt_id, 100, ctx.amount),
                recent_step_up()
              )
            end)

          {waiter, _} =
            start_blocked_checkout(owner, fn ->
              allocate_subscription(ctx.admin, ctx.allocation)
            end)

          {winner, waiter}
        end)

      assert {:ok, _} = checkout_result(refund)
      assert {:error, %{code: "STALE_RECORD"}} = checkout_result(allocation)
      assert_unallocated(ctx)
    end
  end

  defp membership_cart!(ctx, choice \\ :explicit) do
    token = Ash.UUIDv7.generate()
    [[variant | _]] = replacement_lines(ctx.checkout.order_id)
    attrs = %{"variant_id" => variant, "qty" => 1}

    attrs =
      case choice do
        :explicit ->
          Map.put(attrs, "subscription_plan_id", ctx.plan.id)

        :implicit ->
          # Replace any explicit item left in the owner's cart by the expired checkout.
          assert {:ok, _} = CartsFacade.remove_item_for_user(ctx.user, token, variant)
          attrs
      end

    {:ok, item} = CartItemInput.new(attrs)
    assert {:ok, cart} = CartsFacade.add_item_for_user(ctx.user, token, item)
    if choice == :implicit, do: assert([%{subscription_plan_id: nil}] = cart.items)
    {:ok, input} = CheckoutStartInput.new(%{})
    {token, input}
  end

  defp revoke_replacement_card!(sub) do
    Repo.get!(StoredPaymentMethod, sub.stored_payment_method_id)
    |> Ash.Changeset.for_update(:mark_revoked, %{}, context: %{system?: true})
    |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})
  end

  defp replacement_due!(ctx) do
    {order, [id]} = scheduled_replacement!(ctx)
    move_start!(id, -86_400 + 4)
    assert {:ok, :applied} = activate_start(id)
    sub = Repo.get_by!(Subscription, source_order_id: order)
    assert sub.next_renewal_at == sub.current_period_end_at
    assert sub.next_renewal_at == DateTime.add(sub.started_at, 86_400)
    configure_paystack!(ctx.plan.amount_minor, {:subscription, ctx.email})

    wait = DateTime.diff(sub.current_period_end_at, DateTime.utc_now(), :millisecond)
    assert wait < 5000
    Process.sleep(max(0, wait + 2))
    sub
  end

  defp scheduled_replacement_jobs(sub, now) do
    assert :ok =
             perform_job(RunDueSubscriptionRenewalsWorker, %{
               now: DateTime.to_iso8601(now),
               after_renewal_at:
                 DateTime.to_iso8601(DateTime.add(sub.current_period_end_at, -1, :microsecond)),
               after_id: sub.id,
               limit: 1
             })

    all_enqueued(worker: ProcessSubscriptionRenewalWorker, args: %{subscription_id: sub.id})
  end

  defp replacement_claims(sub) do
    Repo.query!(
      """
      SELECT l.binding_id::text,l.transaction_id,k.paystack_purchase_intent_id::text
      FROM late_renewal_claims l JOIN renewal_collection_attempts k ON k.id=l.collection_id
      JOIN renewal_attempts r ON r.id=k.renewal_attempt_id WHERE r.subscription_id=$1::text::uuid
      """,
      [sub.id]
    ).rows
  end

  defp subscription_refund(ctx, order, amount) do
    %{
      order_id: order,
      payment_intent_id: ctx.intent.id,
      requested_amount_minor: amount,
      currency: "ZAR",
      provider: :paystack,
      reason: "subscription replacement refund",
      line_item_ids: [],
      idempotency_key: Ash.UUIDv7.generate()
    }
  end

  defp scheduled_replacement!(ctx) do
    assert {:ok, %{order_id: order}} = allocate_subscription(ctx.admin, ctx.allocation)

    rows =
      Repo.query!(
        "SELECT s.id::text FROM late_subscription_starts s JOIN late_checkout_allocations a ON a.id=s.allocation_id WHERE a.replacement_order_id=$1::text::uuid ORDER BY s.starts_at",
        [order]
      ).rows

    {order, List.flatten(rows)}
  end

  defp activate_start(id), do: SubscriptionsFacade.activate_replacement_start_for_system(id)

  defp move_start!(id, offset) do
    start = DateTime.add(DateTime.utc_now(), offset)

    Repo.query!(
      """
      WITH moved AS (
        UPDATE late_subscription_starts SET starts_at=$2::timestamp WHERE id=$1::text::uuid RETURNING consent_id
      )
      UPDATE late_subscription_consents SET starts_at=$2::timestamp,confirmed_at=$2::timestamp-interval '1 hour'
      FROM moved WHERE id=moved.consent_id
      """,
      [id, DateTime.to_naive(start)]
    )

    start
  end

  defp assert_start_review(id, order, reason) do
    assert {:ok, :review} = activate_start(id)
    assert {:ok, :noop} = activate_start(id)

    assert [[^reason, nil]] =
             Repo.query!(
               "SELECT review_reason,activated_at FROM late_subscription_starts WHERE id=$1::text::uuid",
               [id]
             ).rows

    refute Repo.get_by(Subscription, source_order_id: order)
    refute_received {:renewal_charge, _}
  end

  defp allocate_subscription(actor, input),
    do: PaymentsFacade.replace_late_subscription_for_admin(actor, input, recent_step_up())

  defp assert_unallocated(ctx) do
    assert fetch_order!(ctx.checkout.order_id).state == :cancelled

    assert [] ==
             Repo.query!(
               "SELECT id FROM late_checkout_allocations WHERE order_id=$1::text::uuid",
               [ctx.checkout.order_id]
             ).rows

    assert [] ==
             Repo.query!(
               "SELECT id FROM orders WHERE user_id=$1::text::uuid AND id<>$2::text::uuid",
               [ctx.input.user_id, ctx.checkout.order_id]
             ).rows

    assert payment_application_count(ctx.checkout.order_id) == 0
    refute_received {:recovery_verify, _, _}
  end

  defp record_consent(admin, input),
    do: PaymentsFacade.record_late_subscription_consent_for_admin(admin, input, recent_step_up())

  defp late_method!(owner) do
    StoredPaymentMethod
    |> Ash.Changeset.for_create(
      :create_or_reuse,
      %{
        user_id: owner,
        provider: :paystack,
        provider_customer_ref: "CUS_purchase",
        provider_payment_method_ref: PaystackCredential.method_ref("AUTH_purchase"),
        status: :active
      },
      context: %{system?: true}
    )
    |> Ash.create!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})
  end

  defp late_bindings(intent) do
    Repo.query!(
      "SELECT id::text, transaction_id, encrypted_authorization FROM late_subscription_bindings WHERE payment_intent_id=$1::text::uuid ORDER BY transaction_id",
      [intent]
    ).rows
  end

  test "a subscription charge cannot fund a physical replacement" do
    {user, checkout, _plan} = subscription_checkout!()
    Application.put_env(:store, :paystack_subscription_test_mode, true)
    Application.put_env(:store, :paystack_credential_key, :crypto.strong_rand_bytes(32))
    interrupted = interrupted_checkout!({user, checkout})

    {_, attempt_id} =
      cancelled_late_checkout!(interrupted, {:subscription, to_string(user.email)}, 831_763)

    assert {:error, %{code: "VALIDATION_ERROR"}} =
             replace_late(reservation_staff!(:admin), replacement_input(attempt_id))

    assert [%{"allocated_minor" => 0, "replacement_eligible" => false}] =
             reviews(review_staff!(), checkout)
  end

  test "a physical line with digital access cannot use the physical-only replacement" do
    {checkout, attempt_id} = cancelled_late_checkout!()
    [[variant_id | _]] = replacement_lines(checkout.order_id)
    link = create_digital_link_for_variant!(variant_id)

    assert {:error, %{code: "VALIDATION_ERROR"}} =
             replace_late(reservation_staff!(:admin), replacement_input(attempt_id))

    assert [%{"allocated_minor" => 0, "replacement_eligible" => false}] =
             reviews(review_staff!(), checkout)

    Repo.query!("UPDATE digital_assets SET status='archived' WHERE id=$1::text::uuid", [
      link.digital_asset_id
    ])

    assert [%{"replacement_eligible" => true}] = reviews(review_staff!(), checkout)
  end

  test "insufficient stock rolls back replacement and leaves the charge refundable" do
    {checkout, attempt_id} = cancelled_late_checkout!()
    [[variant_id | _]] = replacement_lines(checkout.order_id)

    Repo.query!(
      "UPDATE inventory_items SET stock_on_hand = 0 WHERE variant_id = $1::text::uuid",
      [variant_id]
    )

    admin = reservation_staff!(:admin)
    original = fetch_order!(checkout.order_id)

    before_count =
      Repo.aggregate(from(order in Order, where: order.user_id == ^original.user_id), :count)

    assert {:error, _} = replace_late(admin, replacement_input(attempt_id))

    assert Repo.aggregate(from(order in Order, where: order.user_id == ^original.user_id), :count) ==
             before_count

    assert fetch_order!(checkout.order_id).state == :cancelled
    assert payment_application_count(checkout.order_id) == 0
    assert [%{"allocated_minor" => 0}] = reviews(review_staff!(), checkout)

    assert {:ok, _} =
             PaymentsFacade.reserve_late_refund_for_admin(
               admin,
               late_refund_input(
                 attempt_id,
                 checkout.grand_total_minor,
                 checkout.grand_total_minor
               ),
               recent_step_up()
             )
  end

  test "a partial refund reservation prevents replacement at the original price" do
    {checkout, attempt_id} = cancelled_late_checkout!()
    admin = reservation_staff!(:admin)
    amount = checkout.grand_total_minor

    assert {:ok, _} =
             PaymentsFacade.reserve_late_refund_for_admin(
               admin,
               late_refund_input(attempt_id, div(amount, 2), amount),
               recent_step_up()
             )

    assert {:error, _} = replace_late(admin, replacement_input(attempt_id))
  end

  test "a second charge cannot replace an already replaced order but remains refundable" do
    {checkout, attempt_id} = cancelled_late_checkout!()
    admin = reservation_staff!(:admin)
    amount = checkout.grand_total_minor
    assert {:ok, _} = replace_late(admin, replacement_input(attempt_id))
    intent = Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
    configure_paystack!(amount, {:card, 123_456_790, "AUTH_fixture"})

    assert :ok =
             ProcessWebhookReceiptWorker.perform(
               checkout_receipt_job!(intent.provider_request_reference, amount, 123_456_790)
             )

    second =
      Enum.find(
        reviews(review_staff!(), checkout),
        &(&1["provider_transaction_id"] == "123456790")
      )

    assert second["allocated_minor"] == 0
    assert second["available_minor"] == amount
    assert {:error, _} = replace_late(admin, replacement_input(second["payment_attempt_id"]))

    assert {:ok, _} =
             PaymentsFacade.reserve_late_refund_for_admin(
               admin,
               late_refund_input(second["payment_attempt_id"], amount, amount),
               recent_step_up()
             )
  end

  @tag real_connections: true, jc284_replacement_race: true
  test "replacement serializes with refund reservation and competing replacement" do
    {checkout, attempt_id} = cancelled_late_checkout!()
    admin = reservation_staff!(:admin)
    input = replacement_input(attempt_id)
    amount = checkout.grand_total_minor
    intent = Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
    configure_paystack!(amount, {:card, 123_456_790, "AUTH_fixture"})

    assert :ok =
             ProcessWebhookReceiptWorker.perform(
               checkout_receipt_job!(intent.provider_request_reference, amount, 123_456_790)
             )

    second =
      Enum.find(
        reviews(review_staff!(), checkout),
        &(&1["provider_transaction_id"] == "123456790")
      )

    # Hold only the intent. The first approval owns the order while waiting for it.
    {:ok, {winner, refund, replacement}} =
      Repo.transaction(fn ->
        [[holder]] =
          Repo.query!(
            "SELECT pg_backend_pid() FROM payment_intents WHERE id=$1::text::uuid FOR UPDATE",
            [intent.id]
          ).rows

        {winner, owner} = start_blocked_checkout(holder, fn -> replace_late(admin, input) end)

        {refund, waiter} =
          start_blocked_checkout(owner, fn ->
            PaymentsFacade.reserve_late_refund_for_admin(
              admin,
              late_refund_input(attempt_id, amount, amount),
              recent_step_up()
            )
          end)

        # PostgreSQL queues the next tuple lock behind the first waiter.
        {replacement, _} =
          start_blocked_checkout(waiter, fn ->
            replace_late(admin, replacement_input(second["payment_attempt_id"]))
          end)

        {winner, refund, replacement}
      end)

    assert {:ok, %{order_id: id}} = checkout_result(winner)
    assert fetch_order!(id).state == :paid
    assert {:error, %{code: "STALE_RECORD"}} = checkout_result(refund)
    assert {:error, %{code: "IDEMPOTENCY_KEY_REUSE_MISMATCH"}} = checkout_result(replacement)

    assert Enum.sum(Enum.map(reviews(review_staff!(), checkout), & &1["allocated_minor"])) ==
             amount
  end

  defp replacement_input(attempt_id) do
    struct(Store.Payments.Inputs.ReplaceLateCheckoutInput,
      payment_attempt_id: attempt_id,
      request_id: Ash.UUIDv7.generate(),
      customer_confirmed?: true,
      availability_confirmed?: true
    )
  end

  defp replace_late(actor, input),
    do: PaymentsFacade.replace_late_checkout_for_admin(actor, input, recent_step_up())

  defp replacement_lines(order_id) do
    Repo.query!(
      """
      SELECT variant_id_snapshot::text, quantity, currency, unit_price_minor, line_total_minor,
             sku_snapshot, product_title_snapshot, variant_title_snapshot, discount_allocated_minor,
             net_line_total_minor, tax_category_snapshot, tax_rate_id_snapshot::text,
             tax_rate_code_snapshot, tax_rate_bps_snapshot, tax_minor
      FROM order_line_items WHERE order_id = $1::text::uuid ORDER BY line_no
      """,
      [order_id]
    ).rows
  end

  defp replacement_stock(variant_id) do
    [[stock]] =
      Repo.query!("SELECT stock_on_hand FROM inventory_items WHERE variant_id = $1::text::uuid", [
        variant_id
      ]).rows

    stock
  end

  test "late refund reservations enforce authorization, confirmation and available balance" do
    {checkout, attempt_id} = cancelled_late_checkout!()
    amount = checkout.grand_total_minor
    support = review_staff!()
    admin = reservation_staff!(:admin)
    super_admin = reservation_staff!(:super_admin)
    input = late_refund_input(attempt_id, amount, amount)
    step_up = recent_step_up()

    assert {:error, %{code: "FORBIDDEN"}} =
             PaymentsFacade.reserve_late_refund_for_admin(support, input, step_up)

    assert {:error, %{code: "STEP_UP_REQUIRED"}} =
             PaymentsFacade.reserve_late_refund_for_admin(admin, input, %{})

    assert {:error, %{code: "STEP_UP_REQUIRED"}} =
             PaymentsFacade.reserve_late_refund_for_admin(admin, input, %{
               step_up_at_mono_usec: Store.Support.Time.now_mono_usec() - 86_400_000_000
             })

    for field <- [:customer_confirmed?, :confirmed?] do
      assert {:error, %{code: "VALIDATION_ERROR"}} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 admin,
                 Map.put(input, field, false),
                 step_up
               )
    end

    for invalid <- [
          %{input | currency: "USD"},
          %{input | amount_minor: 0},
          %{input | reason: "  "}
        ] do
      assert {:error, %{code: "VALIDATION_ERROR"}} =
               PaymentsFacade.reserve_late_refund_for_admin(admin, invalid, step_up)
    end

    partial = div(amount, 2)
    input = %{input | amount_minor: partial}

    assert {:ok, %{id: id, replayed?: false}} =
             PaymentsFacade.reserve_late_refund_for_admin(admin, input, step_up)

    assert {:ok, %{id: ^id, replayed?: true}} =
             PaymentsFacade.reserve_late_refund_for_admin(admin, input, step_up)

    assert {:error, %{code: "IDEMPOTENCY_KEY_REUSE_MISMATCH"}} =
             PaymentsFacade.reserve_late_refund_for_admin(
               admin,
               %{input | reason: "changed"},
               step_up
             )

    assert {:error, %{code: "IDEMPOTENCY_KEY_REUSE_MISMATCH"}} =
             PaymentsFacade.reserve_late_refund_for_admin(super_admin, input, step_up)

    actor_id = admin.id
    reason = input.reason

    assert [[^actor_id, ^reason, true, %NaiveDateTime{}, ^partial, ^amount, meta]] =
             Repo.query!(
               """
               SELECT r.actor_id::text, r.reason, r.customer_confirmed, r.approved_at, r.amount_minor,
                      r.available_before_minor, l.meta
               FROM late_refund_reservations r JOIN audit_logs l
                 ON l.record_id = r.id AND l.actor_id = r.actor_id AND l.request_id = r.request_id::text
               WHERE r.id = $1::text::uuid AND l.action = 'LATE_REFUND_RESERVED'
               """,
               [id]
             ).rows

    refute inspect(meta) =~ reason
    assert fetch_order!(checkout.order_id).state == :cancelled
    assert payment_application_count(checkout.order_id) == 0

    remaining = amount - partial

    assert [
             %{
               "outstanding_minor" => ^amount,
               "reserved_minor" => ^partial,
               "available_minor" => ^remaining
             }
           ] = reviews(support, checkout)

    stale = late_refund_input(attempt_id, remaining, amount)

    assert {:error, %{code: "STALE_RECORD"}} =
             PaymentsFacade.reserve_late_refund_for_admin(admin, stale, step_up)

    assert {:error, %{code: "REFUND_EXCEEDS_REFUNDABLE"}} =
             PaymentsFacade.reserve_late_refund_for_admin(
               admin,
               late_refund_input(attempt_id, remaining + 1, remaining),
               step_up
             )

    assert {:ok, %{replayed?: false}} =
             PaymentsFacade.reserve_late_refund_for_admin(
               super_admin,
               late_refund_input(attempt_id, remaining, remaining),
               step_up
             )

    assert [
             %{
               "outstanding_minor" => ^amount,
               "reserved_minor" => ^amount,
               "available_minor" => 0
             }
           ] = reviews(support, checkout)
  end

  test "reservations follow charge identity across recertification and leave other charges independent" do
    {checkout, attempt_id} = cancelled_late_checkout!()
    amount = checkout.grand_total_minor
    admin = reservation_staff!(:admin)
    staff = review_staff!()
    input = late_refund_input(attempt_id, div(amount, 2), amount)

    assert {:ok, %{id: id, replayed?: false}} =
             PaymentsFacade.reserve_late_refund_for_admin(admin, input, recent_step_up())

    intent = Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
    configure_paystack!(amount, "success")
    verification = %ObservePaymentIntentInput{payment_intent_id: intent.id}
    assert {:ok, success} = PaymentsFacade.observe_payment_intent_for_system(verification)

    assert {:error, %{meta: %{late_checkout_review: true}}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(success)

    assert {:ok, %{id: ^id, replayed?: true}} =
             PaymentsFacade.reserve_late_refund_for_admin(
               admin,
               %{input | payment_attempt_id: success.evidence.id},
               recent_step_up()
             )

    configure_paystack!(amount, {:card, 123_456_790, "AUTH_fixture"})

    assert :ok =
             ProcessWebhookReceiptWorker.perform(
               checkout_receipt_job!(intent.provider_request_reference, amount, 123_456_790)
             )

    rows = reviews(staff, checkout)
    first = Enum.find(rows, &(&1["provider_transaction_id"] == "123456789"))
    second = Enum.find(rows, &(&1["provider_transaction_id"] == "123456790"))
    assert first["reserved_minor"] == div(amount, 2)
    assert second["reserved_minor"] == 0
    assert second["available_minor"] == amount

    assert {:ok, %{replayed?: false}} =
             PaymentsFacade.reserve_late_refund_for_admin(
               admin,
               late_refund_input(second["payment_attempt_id"], amount, amount),
               recent_step_up()
             )

    first_after =
      Enum.find(reviews(staff, checkout), &(&1["provider_transaction_id"] == "123456789"))

    assert first_after == first
  end

  test "a pending review hold and an ordinary cancelled attempt cannot be reserved" do
    {_, checkout, _, success, _} = expired_checkout_observation!()

    assert {:error, %{meta: %{late_checkout_review: true}}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(success)

    admin = reservation_staff!(:admin)
    amount = checkout.grand_total_minor

    assert {:error, %{code: "REFUND_NOT_ALLOWED"}} =
             PaymentsFacade.reserve_late_refund_for_admin(
               admin,
               late_refund_input(success.evidence.id, amount, amount),
               recent_step_up()
             )

    fetch_order!(checkout.order_id)
    |> Ash.Changeset.for_update(:cancel, %{}, context: %{system?: true})
    |> Ash.update!(domain: Store.Orders, authorize?: false, context: %{system?: true})

    assert [%{"provenance" => "cancellation_unconfirmed"}] = reviews(review_staff!(), checkout)

    assert {:error, %{code: "REFUND_NOT_ALLOWED"}} =
             PaymentsFacade.reserve_late_refund_for_admin(
               admin,
               late_refund_input(success.evidence.id, amount, amount),
               recent_step_up()
             )
  end

  @tag real_connections: true, jc284_reservation_race: true
  test "competing reservations serialize and the second sees a stale balance" do
    {checkout, attempt_id} = cancelled_late_checkout!()
    amount = checkout.grand_total_minor
    admin = reservation_staff!(:admin)
    first = late_refund_input(attempt_id, div(amount, 2), amount)
    second = late_refund_input(attempt_id, div(amount, 2), amount)

    {:ok, competitor} =
      Repo.transaction(fn ->
        assert {:ok, %{replayed?: false}} =
                 PaymentsFacade.reserve_late_refund_for_admin(admin, first, recent_step_up())

        [[holder]] = Repo.query!("SELECT pg_backend_pid()").rows

        {competitor, _} =
          start_blocked_checkout(holder, fn ->
            PaymentsFacade.reserve_late_refund_for_admin(admin, second, recent_step_up())
          end)

        competitor
      end)

    assert {:error, %{code: "STALE_RECORD"}} = checkout_result(competitor)
    reserved = div(amount, 2)
    available = amount - reserved

    assert [%{"reserved_minor" => ^reserved, "available_minor" => ^available}] =
             reviews(review_staff!(), checkout)
  end

  describe "late refund Test Mode dispatch" do
    setup do
      for {key, value} <- [
            paystack_late_refund_test_mode: true,
            paystack_refund_test_mode: true,
            paystack_refund_integration_id: 42
          ] do
        previous = Application.fetch_env(:store, key)
        Application.put_env(:store, key, value)

        on_exit(fn ->
          case previous do
            :error -> Application.delete_env(:store, key)
            {:ok, old} -> Application.put_env(:store, key, old)
          end
        end)
      end

      :ok
    end

    test "local reservations never acquire dispatch on replay and submission changes the key" do
      {checkout, attempt_id} = cancelled_late_checkout!()
      admin = reservation_staff!(:admin)
      amount = checkout.grand_total_minor
      input = late_refund_input(attempt_id, div(amount, 2), amount)
      Application.put_env(:store, :paystack_late_refund_test_mode, false)

      assert {:ok, %{id: id}} =
               PaymentsFacade.reserve_late_refund_for_admin(admin, input, recent_step_up())

      Application.put_env(:store, :paystack_late_refund_test_mode, true)

      assert {:ok, %{id: ^id, replayed?: true}} =
               PaymentsFacade.reserve_late_refund_for_admin(admin, input, recent_step_up())

      assert {:error, %{code: "IDEMPOTENCY_KEY_REUSE_MISMATCH"}} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 admin,
                 submit_late_refund(input),
                 recent_step_up()
               )

      assert [] == late_dispatch(id)
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      refute_received {:refund_post, _}

      remaining = amount - div(amount, 2)

      explicit_local =
        Map.put(late_refund_input(attempt_id, remaining, remaining), :submit?, false)

      assert {:ok, %{id: local_id}} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 admin,
                 explicit_local,
                 recent_step_up()
               )

      assert [] == late_dispatch(local_id)
      assert PaymentStatus.from_order(fetch_order!(checkout.order_id)).notice == :review
    end

    test "explicit submission requires enabled matching approval" do
      {checkout, attempt_id} = cancelled_late_checkout!()
      admin = reservation_staff!(:admin)

      input =
        submit_late_refund(
          late_refund_input(attempt_id, checkout.grand_total_minor, checkout.grand_total_minor)
        )

      Application.put_env(:store, :paystack_late_refund_test_mode, false)

      assert {:error, _} =
               PaymentsFacade.reserve_late_refund_for_admin(admin, input, recent_step_up())

      Application.put_env(:store, :paystack_late_refund_test_mode, true)

      assert {:error, _} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 admin,
                 Map.put(input, :submission_integration_id, 43),
                 recent_step_up()
               )

      Application.put_env(:store, :paystack_refund_test_mode, false)

      assert {:error, _} =
               PaymentsFacade.reserve_late_refund_for_admin(admin, input, recent_step_up())

      Application.put_env(:store, :paystack_refund_test_mode, true)
      config = Application.fetch_env!(:store, :payments)
      Application.put_env(:store, :payments, Keyword.put(config, :enabled_providers, []))

      assert {:error, _} =
               PaymentsFacade.reserve_late_refund_for_admin(admin, input, recent_step_up())

      assert [] ==
               Repo.query!(
                 """
                 SELECT d.reservation_id FROM late_refund_dispatches d JOIN late_refund_reservations r
                   ON r.id=d.reservation_id WHERE r.order_id=$1::text::uuid
                 """,
                 [checkout.order_id]
               ).rows
    end

    test "a partial settlement reduces outstanding once and preserves the unreserved remainder" do
      {checkout, attempt_id} = cancelled_late_checkout!()
      admin = reservation_staff!(:admin)
      gross = checkout.grand_total_minor
      amount = div(gross, 2)
      remaining = gross - amount
      input = submit_late_refund(late_refund_input(attempt_id, amount, gross))

      assert {:ok, %{id: id}} =
               PaymentsFacade.reserve_late_refund_for_admin(admin, input, recent_step_up())

      data = late_refund_data(id, amount)
      stub_refund_lookup(data, "processed")
      Application.put_env(:store, :paystack_late_refund_test_mode, false)
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      Application.put_env(:store, :paystack_late_refund_test_mode, true)
      Application.put_env(:store, :paystack_refund_integration_id, 43)
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      assert [[0, 42, "pending", nil]] = late_dispatch(id)
      refute_received {:refund_post, _}
      refute_received :refund_lookup
      Application.put_env(:store, :paystack_refund_integration_id, 42)
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)

      assert_received {:refund_post,
                       %{"transaction" => 123_456_789, "amount" => ^amount, "currency" => "ZAR"}}

      assert_received :refund_lookup

      assert {:ok, %{id: ^id, replayed?: true}} =
               PaymentsFacade.reserve_late_refund_for_admin(admin, input, recent_step_up())

      assert [
               %{
                 "reserved_minor" => 0,
                 "available_minor" => ^remaining,
                 "settled_minor" => ^amount,
                 "outstanding_minor" => ^remaining
               }
             ] = reviews(review_staff!(), checkout)

      assert [[adjustment, %NaiveDateTime{}]] =
               Repo.query!(
                 "SELECT adjustment_minor, completed_at FROM late_refund_dispatches WHERE reservation_id=$1::text::uuid",
                 [id]
               ).rows

      assert adjustment == -amount

      assert {:error, %{code: "STALE_RECORD"}} =
               replace_late(admin, replacement_input(attempt_id))

      assert PaymentStatus.from_order(fetch_order!(checkout.order_id)).notice ==
               :late_partial_refund

      assert {:error, %{code: "REFUND_EXCEEDS_REFUNDABLE"}} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 admin,
                 late_refund_input(attempt_id, gross, remaining),
                 recent_step_up()
               )

      second = submit_late_refund(late_refund_input(attempt_id, remaining, remaining))

      assert {:ok, %{id: other}} =
               PaymentsFacade.reserve_late_refund_for_admin(admin, second, recent_step_up())

      stub_refund_lookup(late_refund_data(other, remaining), "processed")
      assert :ok = Payments.LateRefundDispatch.run_for_system(other)
      assert [[1, 42, "pending", nil]] = late_dispatch(other)
      assert late_audit_count(other, "LATE_REFUND_SETTLED") == 0
    end

    test "pending lookup pins the provider ID and processed lookup settles exactly once" do
      {checkout, id, amount} = submitted_late_refund!()
      data = late_refund_data(id, amount)
      stub_refund_lookup(data, "pending")
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      assert_receive {:refund_post, %{"reference" => reference, "amount" => ^amount}}
      assert reference == data.refund_reference
      assert_received :refund_lookup
      assert [[1, 42, "pending", "123"]] = late_dispatch(id)
      assert PaymentStatus.from_order(fetch_order!(checkout.order_id)).notice == :review

      assert [%{"reserved_minor" => ^amount, "settled_minor" => 0}] =
               reviews(review_staff!(), checkout)

      make_late_refund_due!(id)
      stub_refund_lookup(data, "processed")
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      assert_received :refund_lookup
      refute_received {:refund_post, _}
      assert [[2, 42, "processed", "123"]] = late_dispatch(id)
      assert PaymentStatus.from_order(fetch_order!(checkout.order_id)).notice == :late_full_refund

      assert [
               %{
                 "outstanding_minor" => 0,
                 "reserved_minor" => 0,
                 "settled_minor" => ^amount,
                 "available_minor" => 0
               }
             ] = reviews(review_staff!(), checkout)

      assert late_audit_count(id, "LATE_REFUND_SETTLED") == 1
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      assert late_audit_count(id, "LATE_REFUND_SETTLED") == 1
      assert fetch_order!(checkout.order_id).state == :cancelled
      assert payment_application_count(checkout.order_id) == 0
    end

    test "mismatched provider identity does not settle; failure releases once" do
      {checkout, id, amount} = submitted_late_refund!()
      data = late_refund_data(id, amount)
      stub_refund_lookup(data, "pending")
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      assert_received {:refund_post, _}
      assert_received :refund_lookup
      make_late_refund_due!(id)
      stub_refund_lookup(Map.put(data, :provider_refund_id, 456), "processed")
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      assert_received :refund_lookup

      assert [%{"reserved_minor" => ^amount, "settled_minor" => 0}] =
               reviews(review_staff!(), checkout)

      assert late_audit_count(id, "LATE_REFUND_SETTLED") == 0
      assert PaymentStatus.from_order(fetch_order!(checkout.order_id)).notice == :review
      make_late_refund_due!(id)
      stub_refund_lookup(data, "failed")
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      assert_received :refund_lookup
      refute_received {:refund_post, _}
      assert [[_, 42, "failed", "123"]] = late_dispatch(id)
      assert PaymentStatus.from_order(fetch_order!(checkout.order_id)).notice == :review

      assert [%{"reserved_minor" => 0, "available_minor" => ^amount, "settled_minor" => 0}] =
               reviews(review_staff!(), checkout)

      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      assert late_audit_count(id, "LATE_REFUND_RELEASED") == 1
      assert [%{"payment_attempt_id" => attempt_id}] = reviews(review_staff!(), checkout)

      assert {:ok, %{replayed?: false}} =
               PaymentsFacade.reserve_late_refund_for_admin(
                 reservation_staff!(:admin),
                 late_refund_input(attempt_id, amount, amount),
                 recent_step_up()
               )

      assert fetch_order!(checkout.order_id).state == :cancelled
      assert payment_application_count(checkout.order_id) == 0
    end

    test "exhausted pending dispatch remains reserved for manual review" do
      {checkout, id, amount} = submitted_late_refund!()
      stub_refund_lookup(late_refund_data(id, amount), "pending")

      for _ <- 1..10 do
        make_late_refund_due!(id)
        assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      end

      assert [[10, 42, "pending", "123"]] = late_dispatch(id)
      make_late_refund_due!(id)
      assert :ok = Payments.LateRefundDispatch.run_for_system(id)
      assert [[10, 42, "pending", "123"]] = late_dispatch(id)
      assert_received {:refund_post, _}
      refute_received {:refund_post, _}

      assert [%{"reserved_minor" => ^amount, "manual_review" => true}] =
               reviews(review_staff!(), checkout)

      assert late_audit_count(id, "LATE_REFUND_RELEASED") == 0
      assert late_audit_count(id, "LATE_REFUND_SETTLED") == 0
    end

    @tag real_connections: true, jc284_late_dispatch_race: true
    test "a crashed first claimant is recovered by lookup without a second POST" do
      {checkout, id, amount} = submitted_late_refund!()
      data = late_refund_data(id, amount)
      stub_refund_lookup(data, :interrupt)

      {:ok, {{winner, first_monitor}, {loser, second_monitor}}} =
        Repo.transaction(fn ->
          [[holder]] =
            Repo.query!(
              "SELECT pg_backend_pid() FROM late_refund_dispatches WHERE reservation_id=$1::text::uuid FOR UPDATE",
              [id]
            ).rows

          # Both workers select the due row before either can commit the claim.
          {first, blocker} = start_blocked_claim(id, holder, Payments.LateRefundDispatch)
          {second, _} = start_blocked_claim(id, blocker, Payments.LateRefundDispatch)
          {first, second}
        end)

      assert_receive {:refund_post, %{"reference" => reference}}, 5000
      assert reference == data.refund_reference
      assert_receive {:DOWN, ^first_monitor, :process, ^winner, :killed}, 5000
      assert_receive {:DOWN, ^second_monitor, :process, ^loser, :normal}, 5000
      refute_received {:refund_post, _}
      refute_received :refund_lookup
      assert [[1, 42, "pending", nil]] = late_dispatch(id)
      make_late_refund_due!(id)
      stub_refund_lookup(data, "processed")
      assert :ok = ReconcileLateRefundsWorker.perform(%Oban.Job{})
      assert_received :refund_lookup
      refute_received {:refund_post, _}
      assert [[2, 42, "processed", "123"]] = late_dispatch(id)
      assert [%{"settled_minor" => ^amount}] = reviews(review_staff!(), checkout)
      assert late_audit_count(id, "LATE_REFUND_SETTLED") == 1
      assert fetch_order!(checkout.order_id).state == :cancelled
    end
  end

  defp submit_late_refund(input),
    do: input |> Map.put(:submit?, true) |> Map.put(:submission_integration_id, 42)

  defp submitted_late_refund! do
    {checkout, attempt_id} = cancelled_late_checkout!()
    amount = checkout.grand_total_minor
    input = submit_late_refund(late_refund_input(attempt_id, amount, amount))

    assert {:ok, %{id: id}} =
             PaymentsFacade.reserve_late_refund_for_admin(
               reservation_staff!(:admin),
               input,
               recent_step_up()
             )

    {checkout, id, amount}
  end

  defp late_refund_data(id, amount),
    do: %{
      refund_reference: "refund-" <> String.replace(id, "-", ""),
      amount: Integer.to_string(amount)
    }

  defp late_dispatch(id) do
    Repo.query!(
      "SELECT attempts, integration_id, status, provider_refund_id FROM late_refund_dispatches WHERE reservation_id=$1::text::uuid",
      [id]
    ).rows
  end

  defp make_late_refund_due!(id) do
    Repo.query!(
      "UPDATE late_refund_dispatches SET next_attempt_at=timezone('utc',now()) WHERE reservation_id=$1::text::uuid",
      [id]
    )
  end

  defp late_audit_count(id, action) do
    [[count]] =
      Repo.query!(
        "SELECT count(*) FROM audit_logs WHERE record_id=$1::text::uuid AND action=$2",
        [id, action]
      ).rows

    count
  end

  defp cancelled_late_checkout!,
    do: cancelled_late_checkout!(interrupted_checkout!(), "success", 123_456_789)

  defp cancelled_late_checkout!({_, checkout, _, job}, response, transaction_id) do
    order = fetch_order!(checkout.order_id)
    future = DateTime.add(order.provider_setup_started_at, 61, :second)

    assert {:ok, %{swept_count: 1}} =
             ExpirePendingProviderSetupOrdersWorker.sweep(future, ttl_seconds: 60)

    intent = Repo.get!(PaymentIntent, job.args["payment_intent_id"])
    configure_paystack!(checkout.grand_total_minor, response)

    assert :ok =
             ProcessWebhookReceiptWorker.perform(
               checkout_receipt_job!(
                 intent.provider_request_reference,
                 checkout.grand_total_minor,
                 transaction_id
               )
             )

    assert [%{"payment_attempt_id" => attempt_id}] = reviews(review_staff!(), checkout)
    {checkout, attempt_id}
  end

  defp reservation_staff!(role) do
    staff = TestFixtures.register_user!(email: TestFixtures.unique_email("late_reservation"))
    TestFixtures.assign_role!(staff, role)
    staff
  end

  defp recent_step_up, do: %{step_up_at_mono_usec: Store.Support.Time.now_mono_usec()}

  defp late_refund_input(attempt_id, amount, expected) do
    struct(Store.Payments.Inputs.ReserveLateRefundInput,
      payment_attempt_id: attempt_id,
      request_id: Ash.UUIDv7.generate(),
      amount_minor: amount,
      currency: "ZAR",
      expected_available_minor: expected,
      reason: "Customer requested a refund",
      customer_confirmed?: true,
      confirmed?: true
    )
  end

  defp review_staff! do
    staff = TestFixtures.register_user!(email: TestFixtures.unique_email("late_review"))
    TestFixtures.assign_role!(staff, :support)
    staff
  end

  defp reviews(staff, checkout) do
    q = %LateCheckoutQuery{order_ref: fetch_order!(checkout.order_id).order_ref}
    assert {:ok, rows} = PaymentsFacade.list_late_paystack_checkouts_for_admin(staff, q)
    rows
  end

  defp checkout_receipt_job!(reference, amount, id) do
    raw_body =
      Jason.encode!(%{
        event: "charge.success",
        data: %{
          id: id,
          status: "success",
          reference: reference,
          domain: "test",
          amount: amount,
          currency: "ZAR"
        }
      })

    {:ok, input} =
      WebhookReceiptIngestInput.new(%{
        provider: :paystack,
        idempotency_key: "paystack:charge.success:#{id}",
        provider_event_id: "charge.success:#{id}",
        event_type: "charge.success",
        verification_status: "verified",
        raw_body: raw_body,
        headers: %{}
      })

    assert {:ok, %{receipt: receipt}} =
             PaymentsFacade.ingest_webhook_receipt_for_system(input)

    %Oban.Job{args: %{"webhook_receipt_id" => receipt.id}}
  end

  test "a refresh after a lost redirect obtains the stored Paystack URL without dispatching again" do
    {user, checkout} = finalized_paystack_checkout!()
    configure_paystack!(checkout.grand_total_minor, "ongoing")
    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})

    # Discard the first caller's response to simulate a disconnect during navigation.
    Task.async(fn ->
      assert {:ok, _} = Payments.create_intent_for_order(user, checkout.checkout_key, input)
    end)
    |> Task.await()

    request = receive_paystack_initialization!()
    intent = Store.Repo.get_by!(PaymentIntent, order_id: checkout.order_id)

    assert {:ok, %{duplicate?: true, payment_intent_id: id, redirect_url: url}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    assert id == intent.id
    assert url == intent.provider_checkout_url
    assert URI.parse(url).host == "checkout.paystack.com"
    assert [job] = recovery_jobs(intent.id)
    assert :ok = RecoverPaystackCheckoutWorker.perform(job)
    refute_received {:recovery_verify, _, _}
    assert_single_paystack_intent!(checkout.order_id, id, request["reference"])
    refute_received {:paystack_initialized, _}
  end

  test "CER-PT-002/003: competing verified Paystack evidence and late failure preserve one grant" do
    {variant_id, _, _} = published_variant_with_admin!("ZAR", :digital)
    digital_link = create_digital_link_for_variant!(variant_id)
    create_pricing_rules!("ZA", "WC", "ZAR")
    {user, checkout} = start_paystack_checkout!(variant_id)

    {:ok, finalize} =
      CheckoutFinalizeInput.new(%{billing_country_code: "ZA", billing_region_code: "WC"})

    assert {:ok, %{shipping_required?: false, shipping_total_minor: 0} = checkout} =
             Checkout.finalize_totals(user, checkout.checkout_key, finalize)

    other_user = TestFixtures.register_user!(email: TestFixtures.unique_email("other_buyer"))
    {:ok, grants_query} = DownloadGrantIndexQuery.new(%{})
    grant_job_args = %{"order_id" => checkout.order_id}
    reference = "checkout-" <> String.replace(checkout.order_id, "-", "")
    amount = checkout.grand_total_minor

    configure_paystack!(amount + 1, "success", fn conn, _ ->
      paystack_error(conn, 408, "request_timeout")
    end)

    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    assert %{"reference" => ^reference} = receive_paystack_initialization!()
    intent = Store.Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
    verify_input = %ObservePaymentIntentInput{payment_intent_id: intent.id}

    job = checkout_receipt_job!(reference, amount, 123_456_789)

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             ProcessWebhookReceiptWorker.perform(job)

    assert fetch_order!(checkout.order_id).state == :pending_provider_setup
    assert payment_application_count(checkout.order_id) == 0
    refute_enqueued(worker: IssueGrantsForPaidOrderWorker, args: grant_job_args)
    assert {:ok, []} = DigitalFacade.list_download_grants_for_user(user, grants_query)
    configure_paystack!(amount, "failed")
    assert {:ok, earlier_failure} = PaymentsFacade.observe_payment_intent_for_system(verify_input)
    assert earlier_failure.observation.normalized_outcome == :failure_observation

    assert {:ok, %{outcome: :unresolved}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(earlier_failure)

    configure_paystack!(amount, "success")
    assert {:ok, verified} = PaymentsFacade.observe_payment_intent_for_system(verify_input)

    assert {:error, :interrupted_before_commit} =
             Repo.transaction(fn ->
               assert {:ok, %{outcome: :authoritative_success}} =
                        PaymentsFacade.apply_observed_payment_outcome_for_system(verified)

               assert payment_application_count(checkout.order_id) == 1
               assert [%Oban.Job{}] = grant_jobs(grant_job_args)
               Repo.rollback(:interrupted_before_commit)
             end)

    assert fetch_order!(checkout.order_id).state == :pending_provider_setup
    assert payment_application_count(checkout.order_id) == 0
    assert grant_jobs(grant_job_args) == []
    refute_enqueued(worker: IssueGrantsForPaidOrderWorker, args: grant_job_args)

    # Independent evidence delivery processes enter reconciliation together.
    verification =
      Task.async(fn ->
        receive do
          :apply -> PaymentsFacade.apply_observed_payment_outcome_for_system(verified)
        end
      end)

    webhook =
      Task.async(fn ->
        receive do
          :apply -> ProcessWebhookReceiptWorker.perform(job)
        end
      end)

    send(verification.pid, :apply)
    send(webhook.pid, :apply)
    assert {:ok, %{outcome: outcome}} = Task.await(verification)
    assert outcome in [:authoritative_success, :already_applied_success]
    assert :ok = Task.await(webhook)
    assert fetch_order!(checkout.order_id).state == :paid
    assert payment_application_count(checkout.order_id) == 1
    assert {:ok, []} = DigitalFacade.list_download_grants_for_user(user, grants_query)

    Oban.Testing.refute_enqueued(Repo,
      worker: EnsureFulfillmentForPaidOrderWorker,
      args: grant_job_args
    )

    assert [grant_job] = grant_jobs(grant_job_args)
    assert :ok = IssueGrantsForPaidOrderWorker.perform(grant_job)

    assert {:ok, [grant]} = DigitalFacade.list_download_grants_for_user(user, grants_query)
    assert grant.order_id == checkout.order_id
    assert grant.digital_asset_id == digital_link.digital_asset_id
    assert grant.status == :active
    assert {:ok, []} = DigitalFacade.list_download_grants_for_user(other_user, grants_query)

    assert {:ok, %{outcome: :already_applied_success}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(earlier_failure)

    assert :ok = ProcessWebhookReceiptWorker.perform(job)

    assert [^grant_job] = grant_jobs(grant_job_args)

    assert :ok = IssueGrantsForPaidOrderWorker.perform(grant_job)

    assert {:ok, [%{id: grant_id}]} =
             DigitalFacade.list_download_grants_for_user(user, grants_query)

    assert grant_id == grant.id
    assert fetch_order!(checkout.order_id).state == :paid
    assert payment_application_count(checkout.order_id) == 1
  end

  test "a download archived during hosted checkout survives a transient failure after snoozing" do
    {variant_id, _, _} = published_variant_with_admin!("ZAR", :digital)
    link = create_digital_link_for_variant!(variant_id)
    create_pricing_rules!("ZA", "WC", "ZAR")
    {user, checkout} = start_paystack_checkout!(variant_id)

    {:ok, finalize} =
      CheckoutFinalizeInput.new(%{billing_country_code: "ZA", billing_region_code: "WC"})

    {:ok, checkout} = Checkout.finalize_totals(user, checkout.checkout_key, finalize)
    configure_paystack!(checkout.grand_total_minor, "success")
    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})
    assert {:ok, _} = Payments.create_intent_for_order(user, checkout.checkout_key, input)
    receive_paystack_initialization!()

    archived =
      DigitalAsset
      |> Repo.get!(link.digital_asset_id)
      |> Ash.Changeset.for_update(:archive, %{}, context: %{system?: true})
      |> Ash.update!(domain: Store.Digital, authorize?: false, context: %{system?: true})

    intent = Repo.get_by!(PaymentIntent, order_id: checkout.order_id)
    verify = %ObservePaymentIntentInput{payment_intent_id: intent.id}
    assert {:ok, verified} = PaymentsFacade.observe_payment_intent_for_system(verify)

    assert {:ok, %{outcome: :authoritative_success}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(verified)

    assert [job] = grant_jobs(%{"order_id" => checkout.order_id})
    assert {:error, %{code: "DIGITAL_GRANT_DENIED"}} = IssueGrantsForPaidOrderWorker.perform(job)

    waiting =
      job
      |> Ecto.Changeset.change(
        state: "executing",
        attempt: 2,
        attempted_at: DateTime.utc_now()
      )
      |> Repo.update!()

    assert {:snooze, 3600} =
             IssueGrantsForPaidOrderWorker.perform(%{waiting | attempt: waiting.max_attempts})

    assert {:snooze, 3600} = IssueGrantsForPaidOrderWorker.perform(waiting)
    assert :ok = Oban.Engine.snooze_job(%{Oban.config() | repo: Repo}, waiting, 3600)
    scheduled = Repo.get!(Oban.Job, waiting.id)
    assert scheduled.state == "scheduled"
    assert scheduled.meta["snoozed"] == 1
    # A failed execution after the snooze must still have a retry available.
    next =
      scheduled
      |> Ecto.Changeset.change(
        state: "executing",
        attempt: scheduled.attempt + 1,
        attempted_at: DateTime.utc_now()
      )
      |> Repo.update!()

    assert next.attempt < next.max_attempts

    failure = %{
      kind: :error,
      reason: RuntimeError.exception("temporary lookup failure"),
      stacktrace: []
    }

    assert :ok =
             Oban.Engine.error_job(
               %{Oban.config() | repo: Repo},
               %{next | unsaved_error: failure},
               1
             )

    retry = Repo.get!(Oban.Job, next.id)
    assert retry.state == "retryable"
    {:ok, query} = DownloadGrantIndexQuery.new(%{})
    assert {:ok, []} = DigitalFacade.list_download_grants_for_user(user, query)

    archived
    |> Ash.Changeset.for_update(:update, %{status: :active}, context: %{system?: true})
    |> Ash.update!(domain: Store.Digital, authorize?: false, context: %{system?: true})

    assert :ok = IssueGrantsForPaidOrderWorker.perform(retry)
    assert :ok = IssueGrantsForPaidOrderWorker.perform(retry)
    assert {:ok, [grant]} = DigitalFacade.list_download_grants_for_user(user, query)
    assert grant.digital_asset_id == link.digital_asset_id
    assert payment_application_count(checkout.order_id) == 1
  end

  defp grant_jobs(args) do
    Oban.Testing.all_enqueued(Repo, worker: IssueGrantsForPaidOrderWorker, args: args)
  end

  test "a cart with only a download-linked product still requires a shipping quote" do
    variant_id = published_variant_id!("ZAR")
    _digital_link = create_digital_link_for_variant!(variant_id)
    {user, checkout} = start_paystack_checkout!(variant_id)
    {:ok, finalize} = CheckoutFinalizeInput.new(%{})

    assert {:error, %{code: "SHIPPING_RATE_NOT_FOUND"}} =
             Checkout.finalize_totals(user, checkout.checkout_key, finalize)
  end

  test "Paystack checkout binds the paid card, activates once and renews access once" do
    {user, checkout, plan} = subscription_checkout!()
    configure_paystack!(checkout.grand_total_minor, {:subscription, to_string(user.email)})
    {:ok, input} = CreateIntentForOrderInput.new(%{"provider" => "paystack"})

    assert {:error, %{code: "PAYMENT_PROVIDER_UNSUPPORTED"}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    Application.put_env(:store, :paystack_subscription_test_mode, true)
    Application.delete_env(:store, :paystack_credential_key)

    assert {:error, %{code: "PAYMENT_EVENT_UNVERIFIED"}} =
             Payments.create_intent_for_order(user, checkout.checkout_key, input)

    refute_received {:paystack_initialized, _}
    Application.put_env(:store, :paystack_credential_key, :crypto.strong_rand_bytes(32))
    assert {:ok, result} = Payments.create_intent_for_order(user, checkout.checkout_key, input)
    assert_receive {:paystack_initialized, %{"email" => email}}
    assert email == to_string(user.email)

    assert {:ok, verified} =
             PaymentsFacade.observe_payment_intent_for_system(%ObservePaymentIntentInput{
               payment_intent_id: result.payment_intent_id
             })

    assert {:ok, _} = PaymentsFacade.apply_observed_payment_outcome_for_system(verified)

    assert [job] =
             all_enqueued(
               repo: Store.Repo,
               worker: EnsureSubscriptionsForPaidOrderWorker,
               args: %{order_id: checkout.order_id}
             )

    assert :ok = EnsureSubscriptionsForPaidOrderWorker.perform(job)
    assert :ok = EnsureSubscriptionsForPaidOrderWorker.perform(job)

    subscription =
      Store.Repo.get_by!(Store.Subscriptions.Subscription, source_order_id: checkout.order_id)

    assert subscription.user_id == user.id

    assert subscription.provider_billing_ref ==
             PaystackCredential.method_ref("AUTH_purchase")

    assert payment_application_count(checkout.order_id) == 1
    initial = active_grant!(subscription)
    assert initial.user_id == user.id
    assert initial.scope_key == plan.entitlement_scope_key

    configure_paystack!(plan.amount_minor, {:subscription, email})
    Application.put_env(:store, :paystack_renewal_test_mode, true)

    Store.Repo.query!(
      "UPDATE subscriptions SET next_renewal_at=now()-interval '1 second' WHERE id=$1::text::uuid",
      [subscription.id]
    )

    args = %{subscription_id: subscription.id}
    assert :ok = perform_job(ProcessSubscriptionRenewalWorker, args)

    assert_receive {:renewal_charge,
                    %{
                      "reference" => reference,
                      "email" => ^email,
                      "authorization_code" => "AUTH_purchase",
                      "currency" => "ZAR",
                      "amount" => amount
                    }}

    assert amount == plan.amount_minor
    assert_receive {:renewal_verified, ^reference}
    renewed = Store.Repo.get!(Store.Subscriptions.Subscription, subscription.id)
    assert DateTime.after?(renewed.current_period_end_at, subscription.current_period_end_at)
    grant = active_grant!(renewed)
    assert grant.user_id == user.id
    assert grant.scope_key == plan.entitlement_scope_key
    assert grant.valid_to_at == renewed.current_period_end_at
    assert DateTime.after?(grant.valid_to_at, initial.valid_to_at)
    assert :ok = perform_job(ProcessSubscriptionRenewalWorker, args)
    assert :ok = EnsureSubscriptionsForPaidOrderWorker.perform(job)
    assert active_grant!(renewed) == grant

    assert Store.Repo.get!(Store.Subscriptions.Subscription, subscription.id).current_period_end_at ==
             renewed.current_period_end_at

    attempt =
      Store.Repo.get_by!(Store.Subscriptions.RenewalAttempt, subscription_id: subscription.id)

    assert payment_application_count(attempt.order_id) == 1
    refute_received {:renewal_charge, _}
    refute_received {:paystack_initialized, _}
  end

  defp subscription_checkout!(extra_line \\ nil, terms \\ %{}) do
    flags = Application.get_env(:store, :subscription_features, [])
    key = Application.fetch_env(:store, :paystack_credential_key)

    renewal_mode = Application.fetch_env(:store, :paystack_renewal_test_mode)

    on_exit(fn ->
      case renewal_mode do
        :error -> Application.delete_env(:store, :paystack_renewal_test_mode)
        {:ok, value} -> Application.put_env(:store, :paystack_renewal_test_mode, value)
      end

      Application.put_env(:store, :subscription_features, flags)
      Application.delete_env(:store, :paystack_subscription_test_mode)

      case key do
        :error -> Application.delete_env(:store, :paystack_credential_key)
        {:ok, value} -> Application.put_env(:store, :paystack_credential_key, value)
      end
    end)

    Application.put_env(
      :store,
      :subscription_features,
      Keyword.put(flags, :expose_purchase?, true)
    )

    {variant, plan} = subscription_offer!(terms)

    extra =
      case extra_line do
        :subscription ->
          {other, other_plan} = subscription_offer!()
          [{other.id, other_plan.id}]

        :physical ->
          [{published_variant_id!("ZAR"), nil}]

        nil ->
          []
      end

    {user, checkout} = finalized_paystack_checkout!(variant.id, plan.id, extra)
    {user, checkout, plan}
  end

  defp subscription_offer!(terms \\ %{}) do
    %{variant: variant} =
      Store.SubscriptionsFixtures.create_subscription_sellable!(%{
        base_variant_currency_code: "ZAR"
      })

    plan =
      Store.SubscriptionsFixtures.create_subscription_plan!(%{
        interval_unit: Map.get(terms, :interval_unit, :month),
        currency: "ZAR",
        entitlement_kind: :membership_access,
        entitlement_scope_key: "membership:#{Ash.UUIDv7.generate()}"
      })

    Store.SubscriptionsFixtures.attach_variant_plan!(variant.id, plan.id)
    Store.SubscriptionsFixtures.create_plan_revision!(plan, terms)
    {variant, plan}
  end

  defp active_grant!(subscription) do
    Store.Repo.get_by!(Store.Entitlements.EntitlementGrant,
      source_kind: :subscription,
      source_id: subscription.id,
      status: :active
    )
  end

  defp finalized_paystack_checkout!,
    do: finalized_paystack_checkout!(published_variant_id!("ZAR"), nil)

  defp finalized_paystack_checkout!(variant_id, plan_id, extra \\ []) do
    create_pricing_rules!("ZA", "WC", "ZAR")
    {user, checkout} = start_paystack_checkout!(variant_id, plan_id, extra)
    finalize_started_checkout!(user, checkout)
  end

  defp finalize_started_checkout!(user, checkout) do
    selection =
      quote_selection!(%{
        destination_country_code: "ZA",
        destination_region_code: "WC",
        destination_postal_code: "8001",
        currency_code: "ZAR",
        shipping_weight_grams: 0
      })

    {:ok, shipping} =
      CheckoutShippingInput.new(%{
        "recipient_name" => "Paystack Customer",
        "address_line1" => "1 Main St",
        "city" => "Cape Town",
        "country_code" => "ZA",
        "region_code" => "WC",
        "postal_code" => "8001",
        "phone" => "0215551212",
        "quote_hash" => selection.quote_hash,
        "shipping_method_code" => selection.shipping_method_code
      })

    {:ok, _checkout} = Checkout.set_shipping(user, checkout.checkout_key, shipping)
    {:ok, finalize} = CheckoutFinalizeInput.new(%{})
    {:ok, checkout} = Checkout.finalize_totals(user, checkout.checkout_key, finalize)
    {user, checkout}
  end

  defp start_paystack_checkout!(variant_id, plan_id \\ nil, extra \\ []) do
    user = TestFixtures.register_user!(email: TestFixtures.unique_email("paystack_payer"))
    start_paystack_checkout!(variant_id, plan_id, extra, user)
  end

  defp start_paystack_checkout!(variant_id, plan_id, extra, user) do
    token = Ash.UUIDv7.generate()

    for {variant, plan} <- [{variant_id, plan_id} | extra] do
      attrs = %{"variant_id" => variant, "qty" => 1}

      {:ok, add_input} =
        CartItemInput.new(if(plan, do: Map.put(attrs, "subscription_plan_id", plan), else: attrs))

      {:ok, _cart} = CartsFacade.add_item_for_user(user, token, add_input)
    end

    {:ok, start_input} = CheckoutStartInput.new(%{})
    {:ok, checkout} = Checkout.start_from_cart(user, token, start_input)
    {user, checkout}
  end

  defp configure_paystack!(amount, payment_status, initialize \\ &paystack_initialize_success/2) do
    owner = self()

    plug = fn
      %{method: "POST", request_path: "/transaction/initialize"} = conn ->
        {:ok, data, conn} = Plug.Conn.read_body(conn)
        request = Jason.decode!(data)
        send(owner, {:paystack_initialized, request})
        initialize.(conn, request)

      %{method: "POST", request_path: "/transaction/charge_authorization"} = conn ->
        {:ok, data, conn} = Plug.Conn.read_body(conn)
        send(owner, {:renewal_charge, Jason.decode!(data)})
        Plug.Conn.send_resp(conn, 504, "")

      %{method: "GET", request_path: "/transaction/verify/renewal-" <> suffix} = conn ->
        reference = "renewal-" <> suffix
        send(owner, {:renewal_verified, reference})
        stub_paystack_verification(conn, reference, amount, payment_status)

      %{method: "GET", request_path: "/transaction/verify/" <> reference} = conn ->
        send(owner, {:recovery_verify, reference, Repo.in_transaction?()})
        stub_paystack_verification(conn, reference, amount, payment_status)
    end

    previous = Application.get_env(:store, :payments, [])

    Application.put_env(
      :store,
      :payments,
      Keyword.merge(previous,
        enabled_providers: [:paystack],
        paystack: [restricted_key: "rk_test_fixture", request_options: [plug: plug]]
      )
    )
  end

  defp recovery_jobs(intent_id) do
    Oban.Testing.all_enqueued(
      repo: Store.DirectRepo,
      worker: RecoverPaystackCheckoutWorker,
      args: %{payment_intent_id: intent_id}
    )
  end

  defp receive_paystack_initialization! do
    receive do
      {:paystack_initialized, request} -> request
    after
      2_000 -> flunk("Paystack initialize request was not sent")
    end
  end

  defp assert_single_paystack_intent!(order_id, intent_id, reference) do
    assert [%PaymentIntent{id: ^intent_id, provider_request_reference: ^reference}] =
             Store.Repo.all(from intent in PaymentIntent, where: intent.order_id == ^order_id)
  end

  defp payment_application_count(order_id) do
    Store.Repo.aggregate(
      from(application in PaymentApplication, where: application.order_id == ^order_id),
      :count
    )
  end

  defp paystack_initialize_success(conn, request) do
    paystack_reply(conn, %{
      "reference" => request["reference"],
      "access_code" => "test-session",
      "authorization_url" => "https://checkout.paystack.com/test-session"
    })
  end

  defp stub_paystack_verification(conn, reference, amount, {:pause, parent, status}) do
    send(parent, {:paused_verify, self()})
    assert_receive :resume_verify, 5_000
    stub_paystack_verification(conn, reference, amount, status)
  end

  defp stub_paystack_verification(conn, _reference, _amount, :not_found),
    do: paystack_error(conn, 404, "transaction_not_found")

  defp stub_paystack_verification(conn, reference, amount, {:subscription, email}) do
    id = if String.starts_with?(reference, "renewal-"), do: 831_764, else: 831_763
    stub_paystack_verification(conn, reference, amount, {:subscription, email, id, true})
  end

  defp stub_paystack_verification(conn, reference, amount, {:subscription, email, id, reusable}) do
    stub_paystack_verification(
      conn,
      reference,
      amount,
      {:subscription, email, id, reusable, "success"}
    )
  end

  defp stub_paystack_verification(
         conn,
         reference,
         amount,
         {:subscription, email, id, reusable, status}
       ) do
    paystack_reply(conn, %{
      "id" => id,
      "reference" => reference,
      "domain" => "test",
      "amount" => amount,
      "currency" => "ZAR",
      "status" => status,
      "channel" => "card",
      "customer" => %{"customer_code" => "CUS_purchase", "email" => email},
      "authorization" => %{
        "channel" => "card",
        "reusable" => reusable,
        "authorization_code" =>
          if(id in [831_765, 831_766], do: "AUTH_other", else: "AUTH_purchase")
      }
    })
  end

  defp stub_paystack_verification(conn, reference, amount, {:card, id, method}) do
    paystack_reply(conn, %{
      "id" => id,
      "reference" => reference,
      "domain" => "test",
      "amount" => amount,
      "currency" => "ZAR",
      "status" => "success",
      "channel" => "card",
      "customer" => %{"customer_code" => "CUS_original"},
      "authorization" => %{"channel" => "card", "authorization_code" => method}
    })
  end

  defp stub_paystack_verification(conn, reference, amount, status) do
    paystack_reply(conn, %{
      "id" => 123_456_789,
      "reference" => reference,
      "domain" => "test",
      "amount" => amount,
      "currency" => "ZAR",
      "status" => status
    })
  end

  defp paystack_error(conn, http_status, code) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(http_status, Jason.encode!(%{"status" => false, "code" => code}))
  end

  defp paystack_reply(conn, data) do
    conn
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(200, Jason.encode!(%{"status" => true, "data" => data}))
  end

  defp create_pricing_rules!(country \\ "US", region \\ "CA", currency \\ "USD") do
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

  defp fetch_order!(order_id) do
    assert {:ok, [order]} =
             Order
             |> Ash.Query.filter(expr(id == ^order_id))
             |> Ash.read(domain: Store.Orders, authorize?: false)

    order
  end

  defp quote_selection!(attrs) do
    {:ok, request} = QuoteRequest.new(attrs)
    {:ok, [option | _]} = ShippingFacade.quote_options_for_system(request)

    %{
      quote_hash: option.quote_hash,
      shipping_method_code: option.shipping_method_code
    }
  end

  defp published_variant_id!(currency \\ "USD") do
    {variant_id, _admin, _product} = published_variant_with_admin!(currency)
    variant_id
  end

  defp published_variant_with_admin!(currency \\ "USD", kind \\ :simple) do
    admin = TestFixtures.register_user!(email: TestFixtures.unique_email("phase21_pay_admin"))
    _role = TestFixtures.assign_role!(admin, :admin)

    product =
      Store.Catalog.Product
      |> Ash.Changeset.for_create(
        :create_draft,
        %{
          slug: "phase21-pay-#{System.unique_integer([:positive])}",
          title: "Phase 21 Pay Product",
          product_kind: kind,
          base_variant_sku: "P21-PAY-#{System.unique_integer([:positive])}",
          base_variant_currency_code: currency,
          base_variant_price_minor: 2_000,
          base_variant_stock_on_hand: 50
        }
      )
      |> Ash.create!(domain: Store.Catalog, actor: admin)

    published =
      product
      |> Ash.Changeset.for_update(:publish, %{})
      |> Ash.update!(domain: Store.Catalog, actor: admin)

    {published.default_variant_id, admin, published}
  end

  defp create_digital_link_for_variant!(variant_id) do
    digital_asset =
      DigitalAsset
      |> Ash.Changeset.for_create(:create, %{
        key: "phase24-digital-link-#{System.unique_integer([:positive])}",
        title: "Phase 24 Digital Link",
        content_type: "application/pdf",
        byte_size: 1024,
        storage_provider: "s3",
        storage_bucket: "downloads-bucket",
        storage_object_key: "assets/phase24.pdf",
        status: :active
      })
      |> Ash.create!(domain: Store.Digital, authorize?: false, context: %{system?: true})

    ProductDigitalLink
    |> Ash.Changeset.for_create(
      :create,
      %{
        variant_id: variant_id,
        digital_asset_id: digital_asset.id,
        position: 0
      },
      context: %{system?: true}
    )
    |> Ash.create!(domain: Store.Digital, authorize?: false, context: %{system?: true})
  end
end
