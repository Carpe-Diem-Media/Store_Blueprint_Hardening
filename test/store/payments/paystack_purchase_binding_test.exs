defmodule Store.Payments.PaystackPurchaseBindingTest do
  use Store.DataCase, async: false

  alias Store.Payments.{
    ObservationReconciliation,
    PaymentIntent,
    PaystackCredential,
    PaystackPurchaseBinding
  }

  alias Store.Payments.Inputs.ObservePaymentIntentInput
  alias Store.Payments.Providers.Paystack
  alias Store.Subscriptions.{StoredPaymentMethod, Subscription}
  alias Store.SubscriptionsFixtures, as: Fixtures
  alias Store.Workers.EnsureSubscriptionsForPaidOrderWorker

  setup do
    payments = Application.get_env(:store, :payments)
    key = Application.get_env(:store, :paystack_credential_key)
    Application.put_env(:store, :paystack_credential_key, :crypto.strong_rand_bytes(32))

    on_exit(fn ->
      Application.put_env(:store, :payments, payments)

      if key,
        do: Application.put_env(:store, :paystack_credential_key, key),
        else: Application.delete_env(:store, :paystack_credential_key)
    end)

    customer = Fixtures.create_customer!("binding")
    %{variant: variant} = Fixtures.create_subscription_sellable!()
    plan = Fixtures.create_subscription_plan!(%{currency: "ZAR"})
    Fixtures.attach_variant_plan!(variant.id, plan.id)

    %{order: order} =
      Fixtures.create_paid_order_with_subscription_line!(customer.id, variant, plan, %{
        create_payment_intent?: false
      })

    reference = "checkout-" <> String.replace(order.id, "-", "")

    intent =
      PaymentIntent
      |> Ash.Changeset.for_create(
        :create,
        %{
          order_id: order.id,
          provider: :paystack,
          currency: "ZAR",
          amount_received_minor: plan.amount_minor,
          provider_request_reference: reference
        },
        context: %{system?: true}
      )
      |> Ash.create!(domain: Store.Payments, authorize?: false)

    %{intent: intent, owner: customer.id, email: to_string(customer.email)}
  end

  test "the first payer is immutable and a paid order alone cannot bind a card", %{
    intent: intent,
    owner: owner,
    email: email
  } do
    assert {:error, _} =
             PaystackPurchaseBinding.reserve_for_system(intent, Ash.UUIDv7.generate(), email)

    assert :ok = PaystackPurchaseBinding.reserve_for_system(intent, owner, email)
    assert :ok = PaystackPurchaseBinding.reserve_for_system(intent, owner, email)

    assert {:error, _} =
             PaystackPurchaseBinding.reserve_for_system(intent, owner, "changed@example.test")

    assert {:error, _} = PaystackPurchaseBinding.for_activation(intent, owner)
    assert [[encrypted, nil]] = binding_row(intent)
    refute encrypted =~ email
  end

  test "activation cannot reuse another owner's stored method", %{
    intent: intent,
    owner: owner,
    email: email
  } do
    other = Fixtures.create_customer!("other_owner")

    existing =
      StoredPaymentMethod
      |> Ash.Changeset.for_create(
        :create_or_reuse,
        %{
          user_id: other.id,
          provider: :paystack,
          provider_customer_ref: "CUS_fixture",
          provider_payment_method_ref: PaystackCredential.method_ref("AUTH_fixture"),
          status: :active
        },
        context: %{system?: true}
      )
      |> Ash.create!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})

    paid = apply_purchase(intent, owner, email)
    job = %Oban.Job{args: %{"order_id" => paid.order_id}}

    assert {:error, %Store.Support.Errors.Error{}} =
             EnsureSubscriptionsForPaidOrderWorker.perform(job)

    refute Repo.get_by(Subscription, source_order_id: paid.order_id)
    assert Repo.get!(StoredPaymentMethod, existing.id).user_id == other.id
  end

  test "only exact verified paid evidence can replace the encrypted payer and replay uses the stored card",
       %{intent: intent, owner: owner, email: email} do
    paid = apply_purchase(intent, owner, email)
    assert {:error, _} = PaystackPurchaseBinding.for_activation(paid, Ash.UUIDv7.generate())
    refute_received :verified
    configure(intent, "changed@example.test")
    assert {:error, _} = PaystackPurchaseBinding.for_activation(paid, owner)
    assert_receive :verified
    configure(intent, email)
    assert {:ok, bound} = PaystackPurchaseBinding.for_activation(paid, owner)
    assert_receive :verified
    assert bound.provider_customer_ref == "CUS_fixture"
    assert bound.provider_payment_method_ref == PaystackCredential.method_ref("AUTH_fixture")
    assert [[nil, encrypted]] = binding_row(intent)
    refute encrypted =~ "AUTH_fixture"
    refute encrypted =~ email
    assert {:ok, ^bound} = PaystackPurchaseBinding.for_activation(paid, owner)
    job = %Oban.Job{args: %{"order_id" => paid.order_id}}
    assert :ok = EnsureSubscriptionsForPaidOrderWorker.perform(job)
    assert :ok = EnsureSubscriptionsForPaidOrderWorker.perform(job)
    subscription = Repo.get_by!(Subscription, source_order_id: paid.order_id)
    assert subscription.provider_billing_ref == bound.provider_payment_method_ref

    method =
      Repo.get!(StoredPaymentMethod, subscription.stored_payment_method_id)

    assert method.user_id == owner
    assert method.provider_payment_method_ref == bound.provider_payment_method_ref
    assert subscription.billing_mode == :merchant_managed
    refute_received :verified

    assert {:ok, _} =
             Paystack.observe_payment(
               %{
                 provider_reference: "renewal-abc",
                 provider_reference_kind: :transaction_reference,
                 provider_customer_ref: bound.provider_customer_ref,
                 provider_payment_method_ref: bound.provider_payment_method_ref
               },
               []
             )
  end

  defp apply_purchase(intent, owner, email) do
    assert :ok = PaystackPurchaseBinding.reserve_for_system(intent, owner, email)
    configure(intent, email)

    assert {:ok, %{eligibility: :eligible}} =
             ObservationReconciliation.observe_payment_intent(%ObservePaymentIntentInput{
               payment_intent_id: intent.id
             })

    assert_receive :verified

    submitted =
      intent
      |> Ash.Changeset.for_update(:submit, %{}, context: %{system?: true})
      |> Ash.update!(domain: Store.Payments, authorize?: false)

    assert {:error, _} = PaystackPurchaseBinding.for_activation(submitted, owner)
    assert {:ok, %{payment_intent: paid}} = Store.Payments.apply_payment_success_once(submitted)
    paid
  end

  defp binding_row(intent) do
    Repo.query!(
      "SELECT encrypted_email,encrypted_authorization FROM paystack_purchase_bindings WHERE payment_intent_id=$1::text::uuid",
      [intent.id]
    ).rows
  end

  defp configure(intent, email) do
    parent = self()

    plug = fn %{method: "GET", request_path: "/transaction/verify/" <> reference} = conn ->
      send(parent, :verified)

      data = %{
        id: 876_123,
        reference: reference,
        domain: "test",
        currency: "ZAR",
        amount: intent.amount_received_minor,
        status: "success",
        channel: "card",
        customer: %{customer_code: "CUS_fixture", email: email},
        authorization: %{channel: "card", reusable: true, authorization_code: "AUTH_fixture"}
      }

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, Jason.encode!(%{status: true, data: data}))
    end

    Application.put_env(:store, :payments,
      enabled_providers: [:paystack],
      paystack: [restricted_key: "rk_test_fixture", request_options: [plug: plug]]
    )
  end
end
