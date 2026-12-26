defmodule Store.Payments.PaystackPurchaseBindingTest do
  use ExUnit.Case, async: false

  import Ecto.Query
  alias Ecto.Adapters.SQL.Sandbox
  alias Store.Repo

  alias AshAuthentication.Plug.Helpers
  alias Store.Orders.PaymentApplication

  alias Store.Payments.{
    ObservationReconciliation,
    PaymentIntent,
    PaystackCredential,
    PaystackPurchaseBinding,
    WebhookReceipt
  }

  alias Store.Payments.Facade, as: PaymentsFacade
  alias Store.Payments.Inputs.ObservePaymentIntentInput
  alias Store.Payments.Providers.Paystack

  alias Store.Subscriptions.{
    RenewalAttempt,
    RenewalCollectionAttempt,
    Scheduler,
    StoredPaymentMethod,
    Subscription
  }

  alias Store.Subscriptions.Facade, as: SubscriptionsFacade
  alias Store.Subscriptions.Inputs.SelectPaystackCardInput
  alias Store.SubscriptionsFixtures, as: Fixtures

  alias Store.TestSupport.PhysicalRenewalFixtures

  alias Store.Workers.{
    EnsureSubscriptionsForPaidOrderWorker,
    ProcessSubscriptionRenewalWorker,
    ReconcilePaidSubscriptionRenewalWorker,
    RunDueSubscriptionRenewalsWorker
  }

  defp setup_committed!(order) do
    # Renewal history is immutable. Only commit fixtures in a disposable CI partition.
    assert System.get_env("GITHUB_ACTIONS") == "true"
    database = "store_blueprint_test_jc272_#{order}_#{System.fetch_env!("JC272_RUN")}"
    assert System.fetch_env!("JC272_RUN") in ["1", "2"]

    for repo <- [Repo, Store.DirectRepo] do
      assert repo.config()[:database] == database
      :ok = Sandbox.mode(repo, :auto)
      on_exit({:sandbox, repo}, fn -> Sandbox.mode(repo, :manual) end)
      assert [[^database]] = repo.query!("SELECT current_database()").rows
    end

    :ok
  end

  setup context do
    if context[:real_connections],
      do: setup_committed!(context.race_order),
      else: Store.DataCase.setup_sandbox(context)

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

    variant =
      if context[:physical] do
        variant
        |> Ash.Changeset.for_update(:update, %{weight_grams: 250}, context: %{system?: true})
        |> Ash.update!(domain: Store.Catalog, authorize?: false)
      else
        variant
      end

    plan =
      Fixtures.create_subscription_plan!(%{
        currency: "ZAR",
        interval_unit: context[:interval_unit] || :month
      })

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

    rule =
      if context[:physical],
        do: PhysicalRenewalFixtures.configure_shipping!(order, variant, "ZAR")

    %{
      intent: intent,
      owner: customer.id,
      actor: customer,
      email: to_string(customer.email),
      variant: variant,
      plan: plan,
      rule: rule
    }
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

  for {cadence, unit, started_at, due_at, renewed_until} <- [
        {"monthly", :month, ~U[2024-12-31 10:00:00.000000Z], ~U[2025-01-31 10:00:00.000000Z],
         ~U[2025-02-28 10:00:00.000000Z]},
        {"annual", :year, ~U[2022-03-01 10:00:00.000000Z], ~U[2023-03-01 10:00:00.000000Z],
         ~U[2024-03-01 10:00:00.000000Z]}
      ] do
    @tag interval_unit: unit, started_at: started_at, due_at: due_at, renewed_until: renewed_until
    test "#{cadence} Paystack renewal becomes due at the boundary and applies once", ctx do
      subscription = activated_paystack(ctx)
      id = subscription.id
      configure_renewal(ctx, "success")

      # Activation uses the wall clock. Backdate only this subscription to a complete period.
      {1, _} =
        Repo.update_all(from(s in Subscription, where: s.id == ^id),
          set: [
            started_at: ctx.started_at,
            current_period_start_at: ctx.started_at,
            current_period_end_at: ctx.due_at,
            next_renewal_at: ctx.due_at
          ]
        )

      assert [] = scheduled_renewals(id, DateTime.add(ctx.due_at, -1, :microsecond))
      assert [job] = scheduled_renewals(id, ctx.due_at)
      key = Scheduler.renewal_key(id, ctx.renewed_until)
      assert job.args["renewal_key"] == key
      refute_received {:posted, _}
      assert :ok = ProcessSubscriptionRenewalWorker.perform(job)

      assert_receive {:posted,
                      %{"amount" => amount, "currency" => "ZAR", "reference" => reference}}

      assert amount === ctx.plan.amount_minor
      assert_receive {:observed, ^reference}
      attempt = Repo.get_by!(RenewalAttempt, subscription_id: id)
      assert attempt.renewal_key == key
      assert attempt.plan_revision_id == subscription.current_plan_revision_id

      assert attempt.charged_contract_snapshot["interval_unit"] ==
               Atom.to_string(ctx.interval_unit)

      collection = Repo.get_by!(RenewalCollectionAttempt, renewal_attempt_id: attempt.id)
      assert reference == "renewal-" <> String.replace(collection.id, "-", "")
      application = Repo.get_by!(PaymentApplication, order_id: attempt.order_id)
      assert application.payment_intent_id == collection.payment_intent_id

      renewed = Repo.get!(Subscription, id)
      assert renewed.current_period_start_at == ctx.due_at
      assert renewed.current_period_end_at == ctx.renewed_until
      assert renewed.next_renewal_at == ctx.renewed_until

      # The next period is also overdue today. Replay the original keyed job.
      assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
      refute_received {:posted, _}
      assert Repo.get_by!(RenewalAttempt, subscription_id: id).id == attempt.id
      assert Repo.get_by!(PaymentApplication, order_id: attempt.order_id).id == application.id
      assert Repo.get!(Subscription, id) == renewed
    end
  end

  defp scheduled_renewals(id, now) do
    assert :ok =
             RunDueSubscriptionRenewalsWorker.perform(%Oban.Job{
               args: %{"now" => DateTime.to_iso8601(now)}
             })

    Oban.Testing.all_enqueued(
      repo: Store.DirectRepo,
      worker: ProcessSubscriptionRenewalWorker,
      args: %{"subscription_id" => id}
    )
  end

  test "the worker commits one claim, verifies a lost response and extends the period once",
       ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "success")
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)

    assert_receive {:posted,
                    %{
                      "reference" => reference,
                      "amount" => amount,
                      "email" => email,
                      "authorization_code" => "AUTH_fixture",
                      "currency" => "ZAR"
                    }}

    assert amount == ctx.intent.amount_received_minor
    assert email == ctx.email
    assert_receive {:observed, ^reference}
    attempt = Repo.get_by!(RenewalAttempt, subscription_id: subscription.id)
    collection = Repo.get_by!(RenewalCollectionAttempt, renewal_attempt_id: attempt.id)
    assert reference == "renewal-" <> String.replace(collection.id, "-", "")
    assert collection.financial_outcome == :verified_success

    assert Repo.get_by!(PaymentApplication, order_id: attempt.order_id).payment_intent_id ==
             collection.payment_intent_id

    reconcile = %Oban.Job{
      args: %{
        "order_id" => attempt.order_id,
        "renewal_attempt_id" => attempt.id,
        "collection_attempt_id" => collection.id,
        "payment_intent_id" => collection.payment_intent_id
      }
    }

    renewed = Repo.get!(Subscription, subscription.id)
    assert DateTime.after?(renewed.current_period_end_at, subscription.current_period_end_at)
    assert :ok = ReconcilePaidSubscriptionRenewalWorker.perform(reconcile)
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)

    assert Repo.get!(Subscription, subscription.id).current_period_end_at ==
             renewed.current_period_end_at

    refute_received {:posted, _}
  end

  test "a late renewal webhook verifies a pending charge and recovers access once", ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "pending")
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:posted, %{"reference" => reference, "amount" => amount}}
    assert_receive {:observed, ^reference}
    receipt = renewal_receipt(reference, amount, 876_124)

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             Store.Payments.process_payment_webhook_receipt(receipt, context: %{system?: true})

    assert_receive {:observed, ^reference}

    assert Repo.get!(Subscription, subscription.id).current_period_end_at ==
             subscription.current_period_end_at

    configure_renewal(ctx, "success")

    assert :ok =
             Store.Payments.process_payment_webhook_receipt(receipt, context: %{system?: true})

    assert_receive {:observed, ^reference}
    extended = Repo.get!(Subscription, subscription.id).current_period_end_at
    assert DateTime.after?(extended, subscription.current_period_end_at)

    assert :ok =
             Store.Payments.process_payment_webhook_receipt(receipt, context: %{system?: true})

    assert_receive {:observed, ^reference}
    assert Repo.get!(Subscription, subscription.id).current_period_end_at == extended
    refute_received {:posted, _}
  end

  defp renewal_receipt(reference, amount, transaction_id) do
    data = %{
      id: transaction_id,
      reference: reference,
      amount: amount,
      currency: "ZAR",
      status: "success",
      domain: "test"
    }

    %WebhookReceipt{
      provider: :paystack,
      verification_status: "verified",
      received_at: DateTime.utc_now(),
      raw_body: Jason.encode!(%{event: "charge.success", data: data})
    }
  end

  test "an earlier verified transaction becomes visible when a different payment wins", ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "pending")
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:posted, %{"reference" => reference, "amount" => amount}}
    assert_receive {:observed, ^reference}
    collection = collection_for(subscription)
    configure_renewal(Map.put(ctx, :transaction_id, 876_127), "success")
    input = %ObservePaymentIntentInput{payment_intent_id: collection.payment_intent_id}

    assert {:ok, %{eligibility: :eligible}} =
             PaymentsFacade.observe_payment_intent_for_system(input)

    assert_receive {:observed, ^reference}
    assert excess_rows(collection.renewal_attempt_id) == []

    configure_renewal(ctx, "success")
    receipt = renewal_receipt(reference, amount, 876_124)

    assert :ok =
             Store.Payments.process_payment_webhook_receipt(receipt, context: %{system?: true})

    assert_receive {:observed, ^reference}
    assert [["876127", _, _, _, ^amount, "ZAR"]] = excess_rows(collection.renewal_attempt_id)
    refute_received {:posted, _}
  end

  test "upgrade recovers a paid application interrupted before collection settlement", ctx do
    {subscription, job, collection, _, _} = legacy_paid_application(ctx)
    assert %{num_rows: 1} = backfill_winners(collection)
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
    settled = collection_for(subscription)
    assert settled.id == collection.id
    assert settled.financial_outcome == :verified_success
    extended = Repo.get!(Subscription, subscription.id).current_period_end_at
    assert DateTime.after?(extended, subscription.current_period_end_at)
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
    assert Repo.get!(Subscription, subscription.id).current_period_end_at == extended
    refute_received {:posted, _}
  end

  test "upgrade leaves conflicting historical certifications for settlement review", ctx do
    {subscription, _, collection, reference, amount} = legacy_paid_application(ctx)
    configure_renewal(Map.put(ctx, :transaction_id, 876_125), "success")
    receipt = renewal_receipt(reference, amount, 876_125)

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             Store.Payments.process_payment_webhook_receipt(receipt, context: %{system?: true})

    assert %{num_rows: 0} = backfill_winners(collection)
    assert excess_rows(collection.renewal_attempt_id) == []
    assert collection_for(subscription).financial_outcome == :unresolved

    assert Repo.get!(Subscription, subscription.id).current_period_end_at ==
             subscription.current_period_end_at

    refute_received {:posted, _}
  end

  defp legacy_paid_application(ctx) do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "success")
    {pid, monitor} = pause_worker(job, :paid_handoffs_committed, :payments)
    assert_receive {:posted, %{"reference" => reference, "amount" => amount}}
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5000
    collection = collection_for(subscription)
    assert collection.financial_outcome == :unresolved

    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE payment_applications SET renewal_payment_attempt_id = NULL WHERE payment_intent_id = $1::text::uuid",
               [collection.payment_intent_id]
             )

    {subscription, job, collection, reference, amount}
  end

  defp backfill_winners(collection) do
    sql = File.read!("priv/repo/contracts/20261223120000_paystack_renewal_winners.sql")

    Repo.query!(sql <> " AND a.payment_intent_id = $1::text::uuid", [collection.payment_intent_id])
  end

  test "a second transaction cannot take the winner's identity after payment commit", ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "success")
    {pid, monitor} = pause_worker(job, :paid_handoffs_committed, :payments)
    assert_receive {:posted, %{"reference" => reference, "amount" => amount}}
    assert_receive {:observed, ^reference}
    collection = collection_for(subscription)
    assert collection.financial_outcome == :unresolved
    renewal = Repo.get!(RenewalAttempt, collection.renewal_attempt_id)
    application = Repo.get_by!(PaymentApplication, order_id: renewal.order_id)
    assert application.payment_intent_id == collection.payment_intent_id

    assert [[winner_id, "876124"]] =
             Repo.query!(
               """
               SELECT a.renewal_payment_attempt_id::text, e.provider_transaction_id
               FROM payment_applications a JOIN payment_attempts e ON e.id = a.renewal_payment_attempt_id
               WHERE a.id = $1::text::uuid
               """,
               [application.id]
             ).rows

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5000
    configure_renewal(Map.put(ctx, :transaction_id, 876_125), "success")
    receipt = renewal_receipt(reference, amount, 876_125)

    assert :ok =
             Store.Payments.process_payment_webhook_receipt(receipt, context: %{system?: true})

    assert_receive {:observed, ^reference}
    assert [["876125", _, _, _, ^amount, "ZAR"]] = excess_rows(renewal.id)
    assert collection_for(subscription).payment_attempt_id == winner_id

    assert [["876124"]] =
             Repo.query!(
               "SELECT applied_transaction_id FROM paystack_renewal_excesses WHERE renewal_attempt_id=$1::text::uuid",
               [renewal.id]
             ).rows

    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
    refute_received {:posted, _}
  end

  test "a second verified renewal transaction records one excess without another paid period",
       ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "success")
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:posted, %{"reference" => reference}}
    assert_receive {:observed, ^reference}

    renewal = Repo.get_by!(RenewalAttempt, subscription_id: subscription.id)
    collection = collection_for(subscription)
    application = Repo.get_by!(PaymentApplication, order_id: renewal.order_id)
    renewed_until = Repo.get!(Subscription, subscription.id).current_period_end_at
    assert DateTime.after?(renewed_until, subscription.current_period_end_at)
    input = %ObservePaymentIntentInput{payment_intent_id: collection.payment_intent_id}

    configure_renewal(
      Map.merge(ctx, %{
        transaction_id: 876_125,
        charge_amount: ctx.intent.amount_received_minor + 1
      }),
      "success"
    )

    assert {:ok, %{eligibility: {:error, _}}} =
             PaymentsFacade.observe_payment_intent_for_system(input)

    assert_receive {:observed, ^reference}
    assert excess_rows(renewal.id) == []

    configure_renewal(Map.put(ctx, :transaction_id, 876_126), "success")
    assert {:ok, %{evidence: evidence}} = PaymentsFacade.observe_payment_intent_for_system(input)
    assert_receive {:observed, ^reference}

    expected = [
      "876126",
      renewal.id,
      application.id,
      evidence.id,
      ctx.intent.amount_received_minor,
      "ZAR"
    ]

    assert excess_rows(renewal.id) == [expected]
    assert {:ok, _} = PaymentsFacade.observe_payment_intent_for_system(input)
    assert_receive {:observed, ^reference}
    configure_renewal(ctx, "success")
    assert {:ok, _} = PaymentsFacade.observe_payment_intent_for_system(input)
    assert_receive {:observed, ^reference}
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)

    assert excess_rows(renewal.id) == [expected]
    assert Repo.get!(Subscription, subscription.id).current_period_end_at == renewed_until

    assert Repo.aggregate(
             from(a in PaymentApplication, where: a.order_id == ^renewal.order_id),
             :count
           ) == 1

    refute_received {:posted, _}
  end

  test "the system facade cannot submit a fresh charge even with sandbox dispatch enabled", ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "success")

    assert {:error, %{code: "RENEWAL_DISPATCH_UNAVAILABLE"}} =
             SubscriptionsFacade.process_due_subscription_renewal_for_system(subscription.id)

    refute_received {:posted, _}
    prepared = collection_for(subscription)
    reference = "renewal-" <> String.replace(prepared.id, "-", "")
    receipt = renewal_receipt(reference, ctx.intent.amount_received_minor, 876_124)

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             Store.Payments.process_payment_webhook_receipt(receipt, context: %{system?: true})

    refute_received {:observed, _}
    assert collection_for(subscription).dispatch_state == :not_started
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:posted, _}
    refute_received {:posted, _}
  end

  @tag :physical
  test "a submitted physical renewal recovers at the original price after its rate is withdrawn",
       ctx do
    {subscription, job} = due_paystack(ctx)

    ctx =
      Map.put(
        ctx,
        :charge_amount,
        ctx.intent.amount_received_minor + ctx.rule.shipping_cost_minor
      )

    configure_renewal(ctx, "pending")
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:posted, %{"reference" => reference, "amount" => amount}}
    assert amount == ctx.charge_amount
    assert_receive {:observed, ^reference}
    collection = collection_for(subscription)
    assert collection.reservation_generation_id

    ctx.rule
    |> Ash.Changeset.for_update(:update, %{active: false}, context: %{system?: true})
    |> Ash.update!(domain: Store.Shipping, authorize?: false)

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             ProcessSubscriptionRenewalWorker.perform(job)

    assert_receive {:observed, ^reference}

    assert {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
             SubscriptionsFacade.process_due_subscription_renewal_for_system(subscription.id)

    assert_receive {:observed, ^reference}
    pending = Repo.get!(Subscription, subscription.id)
    assert pending.status == :active
    assert pending.dunning_attempt_count == subscription.dunning_attempt_count
    assert pending.current_period_end_at == subscription.current_period_end_at

    configure_renewal(ctx, "success")
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:observed, ^reference}
    refute_received {:posted, _}
    renewed = Repo.get!(Subscription, subscription.id)
    assert renewed.status == :active
    assert renewed.dunning_attempt_count == subscription.dunning_attempt_count
    assert DateTime.after?(renewed.current_period_end_at, subscription.current_period_end_at)
    settled = collection_for(subscription)
    assert settled.id == collection.id
    assert settled.financial_outcome == :verified_success
    assert settled.reservation_generation_id == collection.reservation_generation_id
  end

  @tag :physical
  test "a claim committed after checkout fails prevents dunning under the settlement locks",
       ctx do
    {subscription, job} = due_paystack(ctx)
    amount = ctx.intent.amount_received_minor + ctx.rule.shipping_cost_minor
    configure_renewal(Map.put(ctx, :charge_amount, amount), "pending")
    {winner, first} = pause_worker(job, :renewal_charge_dispatch_check)

    ctx.rule
    |> Ash.Changeset.for_update(:update, %{active: false}, context: %{system?: true})
    |> Ash.update!(domain: Store.Shipping, authorize?: false)

    {loser, second} = pause_worker(job, :renewal_failure_settlement_start)
    send(winner, :resume)
    assert_receive {:DOWN, ^first, :process, ^winner, :normal}, 5000
    assert_receive {:finished, {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}}}
    assert_receive {:posted, %{"reference" => reference}}
    assert_receive {:observed, ^reference}

    send(loser, :resume)
    assert_receive {:DOWN, ^second, :process, ^loser, :normal}, 5000
    assert_receive {:finished, {:error, %{code: "PAYMENT_OUTCOME_UNRESOLVED"}}}
    refute_received {:posted, _}
    pending = Repo.get!(Subscription, subscription.id)
    assert pending.status == :active
    assert pending.dunning_attempt_count == subscription.dunning_attempt_count
    assert Repo.get_by!(RenewalAttempt, subscription_id: subscription.id).status == :processing
    assert collection_for(subscription).financial_outcome == :unresolved
  end

  test "ambiguous verification after the claim only retries GET and leaves dunning unchanged",
       ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "pending")
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:posted, %{"reference" => reference}}
    assert_receive {:observed, ^reference}
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:observed, ^reference}
    refute_received {:posted, _}
    current = Repo.get!(Subscription, subscription.id)
    assert current.current_period_end_at == subscription.current_period_end_at
    assert current.dunning_attempt_count == subscription.dunning_attempt_count
    assert current.status == :active
  end

  test "worker resumes after payment application without submitting or verifying again", ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "pending")
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:posted, %{"reference" => reference}}
    assert_receive {:observed, ^reference}
    collection = collection_for(subscription)
    configure_renewal(ctx, "success")

    assert {:ok, result} =
             PaymentsFacade.observe_payment_intent_for_system(%ObservePaymentIntentInput{
               payment_intent_id: collection.payment_intent_id
             })

    assert_receive {:observed, ^reference}

    assert {:ok, %{outcome: :authoritative_success}} =
             PaymentsFacade.apply_observed_payment_outcome_for_system(result)

    assert Repo.get!(Subscription, subscription.id).current_period_end_at ==
             subscription.current_period_end_at

    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)

    assert DateTime.after?(
             Repo.get!(Subscription, subscription.id).current_period_end_at,
             subscription.current_period_end_at
           )

    refute_received {:posted, _}
    refute_received {:observed, _}
  end

  test "selection requires the owner's active verified purchase and binds renewal", %{
    intent: intent,
    owner: owner,
    email: email
  } do
    assert PaystackPurchaseBinding.options_for_owner(owner) == []
    paid = apply_purchase(intent, owner, email)
    assert {:ok, _} = PaystackPurchaseBinding.for_activation(paid, owner)
    assert_receive :verified

    assert :ok =
             EnsureSubscriptionsForPaidOrderWorker.perform(%Oban.Job{
               args: %{"order_id" => paid.order_id}
             })

    subscription = Repo.get_by!(Subscription, source_order_id: paid.order_id)

    assert [%{purchase_intent_id: id, stored_payment_method_id: method_id, order_ref: order_ref}] =
             PaystackPurchaseBinding.options_for_owner(owner)

    assert id == intent.id
    assert method_id == subscription.stored_payment_method_id
    assert is_binary(order_ref)
    assert {:ok, selected} = PaystackPurchaseBinding.selection_for_owner(owner, id)
    assert selected.stored_payment_method_id == method_id
    assert {:error, _} = PaystackPurchaseBinding.selection_for_owner(Ash.UUIDv7.generate(), id)
    assert {:error, _} = PaystackPurchaseBinding.selection_for_owner(owner, "invalid")
    selected_subscription = Map.put(subscription, :paystack_purchase_intent_id, id)

    frozen = %{
      paid
      | provider_customer_ref: selected.provider_customer_ref,
        provider_payment_method_ref: selected.provider_payment_method_ref
    }

    assert {:ok, authorization} =
             PaystackPurchaseBinding.for_renewal(selected_subscription, frozen)

    assert authorization.provider_customer_email == email

    assert {:error, _} =
             PaystackPurchaseBinding.for_renewal(selected_subscription, %{
               frozen
               | provider_customer_ref: "CUS_wrong"
             })

    assert {:error, _} =
             PaystackPurchaseBinding.for_renewal(
               Map.put(
                 selected_subscription,
                 :paystack_purchase_intent_id,
                 Ash.UUIDv7.generate()
               ),
               frozen
             )

    method = Repo.get!(StoredPaymentMethod, method_id)

    method
    |> Ash.Changeset.for_update(:mark_revoked, %{}, context: %{system?: true})
    |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})

    assert PaystackPurchaseBinding.options_for_owner(owner) == []
    assert {:error, _} = PaystackPurchaseBinding.selection_for_owner(owner, id)
    assert {:error, _} = PaystackPurchaseBinding.for_renewal(selected_subscription, frozen)
  end

  @endpoint StoreWeb.Endpoint
  test "the signed-in owner selects a paid purchase by its public order reference", ctx do
    import Phoenix.ConnTest, only: [get: 2]
    import Phoenix.LiveViewTest

    {subscription, _} = due_paystack(ctx)

    selected =
      another_paid_purchase(ctx, ctx.actor, "selected@example.test", "AUTH_selected", 876_130)

    order = Repo.get!(Store.Orders.Order, selected.order_id)
    actor = Store.TestFixtures.sign_in_user!(ctx.email)

    conn =
      Phoenix.ConnTest.build_conn()
      |> Phoenix.ConnTest.init_test_session(%{})
      |> Helpers.store_in_session(actor)

    {:ok, view, html} = live(conn, "/account/subscriptions/#{subscription.id}")
    assert html =~ order.order_ref
    refute html =~ "selected@example.test"
    refute html =~ "AUTH_selected"
    refute html =~ "CUS_fixture"

    html =
      view
      |> form("form[phx-submit=select_paystack_card]",
        select_paystack_card: %{purchase_intent_id: selected.id}
      )
      |> render_submit()

    assert html =~ "Card selected for future renewals"
    assert Repo.get!(Subscription, subscription.id).paystack_purchase_intent_id == selected.id
    refute_received {:posted, _}
  end

  test "an obsolete payment method failure cannot start dunning after selection", ctx do
    {subscription, job} = due_paystack(ctx)

    selected =
      another_paid_purchase(ctx, ctx.actor, "selected@example.test", "AUTH_selected", 876_130)

    revoke!(subscription)
    {pid, monitor} = pause_worker(job, :renewal_failure_settlement_start)
    assert {:ok, _} = select_card(ctx.actor, subscription, selected)
    send(pid, :resume)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5000
    assert_receive {:finished, {:error, %{code: "STALE_RECORD"}}}
    current = Repo.get!(Subscription, subscription.id)
    assert current.status == :active
    assert current.dunning_attempt_count == subscription.dunning_attempt_count
    refute_received {:posted, _}
  end

  test "restarting after a claim and selection verifies only the original purchase", ctx do
    {subscription, job} = due_paystack(ctx)

    selected =
      another_paid_purchase(ctx, ctx.actor, "selected@example.test", "AUTH_selected", 876_130)

    configure_renewal(ctx, "pending")
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:posted, %{"reference" => reference}}
    assert_receive {:observed, ^reference}
    original = collection_for(subscription)
    assert {:ok, _} = select_card(ctx.actor, subscription, selected)
    configure_renewal(ctx, "success")
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:observed, ^reference}
    settled = collection_for(subscription)
    assert settled.id == original.id
    assert settled.payment_intent_id == original.payment_intent_id
    assert settled.paystack_purchase_intent_id == ctx.intent.id
    assert settled.financial_outcome == :verified_success
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
    refute_received {:posted, _}
  end

  test "replacement cannot redirect failed verification or suppress a later success", ctx do
    {subscription, job} = due_paystack(ctx)

    selected =
      another_paid_purchase(ctx, ctx.actor, "selected@example.test", "AUTH_selected", 876_130)

    configure_renewal(ctx, "failed")
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:posted, %{"reference" => reference, "amount" => amount}}
    assert_receive {:observed, ^reference}
    original = collection_for(subscription)
    assert {:ok, _} = select_card(ctx.actor, subscription, selected)
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:observed, ^reference}

    receipt = renewal_receipt(reference, amount, 876_124)

    configure_renewal(
      Map.merge(ctx, %{authorization: "AUTH_selected", email: "selected@example.test"}),
      "success"
    )

    assert {:error, %{code: "PAYMENT_EVENT_UNVERIFIED"}} =
             Store.Payments.process_payment_webhook_receipt(receipt, context: %{system?: true})

    assert_receive {:observed, ^reference}
    current = Repo.get!(Subscription, subscription.id)
    assert current.current_period_end_at == subscription.current_period_end_at
    assert current.dunning_attempt_count == subscription.dunning_attempt_count
    assert current.paystack_purchase_intent_id == selected.id
    assert excess_rows(original.renewal_attempt_id) == []

    configure_renewal(ctx, "success")

    assert :ok =
             Store.Payments.process_payment_webhook_receipt(receipt, context: %{system?: true})

    assert_receive {:observed, ^reference}
    settled = collection_for(subscription)
    assert settled.id == original.id
    assert settled.paystack_purchase_intent_id == ctx.intent.id
    assert settled.financial_outcome == :verified_success

    assert DateTime.after?(
             Repo.get!(Subscription, subscription.id).current_period_end_at,
             subscription.current_period_end_at
           )

    refute_received {:posted, _}
  end

  for {winner, extra} <- [{876_124, 876_125}, {876_125, 876_124}] do
    @tag winner: winner, extra: extra
    test "after replacement the first verified success #{winner} wins despite callback replay",
         ctx do
      {subscription, job} = due_paystack(ctx)

      selected =
        another_paid_purchase(ctx, ctx.actor, "selected@example.test", "AUTH_selected", 876_130)

      configure_renewal(ctx, "pending")
      assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
      assert_receive {:posted, %{"reference" => reference, "amount" => amount}}
      assert_receive {:observed, ^reference}
      original = collection_for(subscription)
      assert {:ok, _} = select_card(ctx.actor, subscription, selected)
      verify_callback(ctx, reference, amount, ctx.winner)
      extended = Repo.get!(Subscription, subscription.id).current_period_end_at
      assert DateTime.after?(extended, subscription.current_period_end_at)
      assert excess_rows(original.renewal_attempt_id) == []

      for id <- [ctx.extra, ctx.winner, ctx.extra],
          do: verify_callback(ctx, reference, amount, id)

      renewal = Repo.get!(RenewalAttempt, original.renewal_attempt_id)
      application = Repo.get_by!(PaymentApplication, order_id: renewal.order_id)
      assert application.payment_intent_id == original.payment_intent_id
      assert [[extra_id, renewal_id, application_id, _, ^amount, "ZAR"]] = excess_rows(renewal.id)

      assert {extra_id, renewal_id, application_id} ==
               {to_string(ctx.extra), renewal.id, application.id}

      assert collection_for(subscription).id == original.id
      assert Repo.get!(Subscription, subscription.id).current_period_end_at == extended
      refute_received {:posted, _}
    end
  end

  defp verify_callback(ctx, reference, amount, id) do
    configure_renewal(Map.put(ctx, :transaction_id, id), "success")
    receipt = renewal_receipt(reference, amount, id)

    assert :ok =
             Store.Payments.process_payment_webhook_receipt(receipt, context: %{system?: true})

    assert_receive {:observed, ^reference}
  end

  @tag real_connections: true, race_order: :selection
  test "a claim waits for committed card selection on another connection", ctx do
    selection_first(ctx)
  end

  test "selection before claim charges the explicitly selected paid purchase", ctx do
    selection_first(ctx)
  end

  defp selection_first(ctx) do
    {subscription, job} = due_paystack(ctx)

    selected =
      another_paid_purchase(ctx, ctx.actor, "selected@example.test", "AUTH_selected", 876_130)

    configure_renewal(
      Map.merge(ctx, %{authorization: "AUTH_selected", email: "selected@example.test"}),
      "success"
    )

    {pid, monitor} = pause_selection_race(job, :renewal_charge_dispatch_check, ctx)

    if ctx[:real_connections] do
      assert_receive {:worker_backend, worker}

      assert {:ok, :ok} =
               Repo.transaction(fn ->
                 holder = backend_pid()
                 refute holder == worker
                 assert {:ok, changed} = select_card(ctx.actor, subscription, selected)
                 assert changed.paystack_purchase_intent_id == selected.id
                 send(pid, :resume)
                 await_blocker(holder, worker, 200)
                 refute_received {:posted, _}
                 refute_received {:observed, _}
                 :ok
               end)
    else
      assert {:ok, changed} = select_card(ctx.actor, subscription, selected)
      assert changed.paystack_purchase_intent_id == selected.id
      refute_received {:posted, _}
      refute_received {:observed, _}
      send(pid, :resume)
    end

    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5000
    assert_receive {:finished, :ok}

    assert_receive {:posted,
                    %{"authorization_code" => "AUTH_selected", "email" => "selected@example.test"}}

    assert collection_for(subscription).paystack_purchase_intent_id == selected.id
    refute_received {:posted, _}
  end

  @tag real_connections: true, race_order: :claim
  test "a committed claim survives selection on another connection", ctx do
    claim_first(ctx)
  end

  test "selection after claim preserves its card, payer and reference and applies to a later renewal",
       ctx do
    claim_first(ctx)
  end

  defp claim_first(ctx) do
    {subscription, job} = due_paystack(ctx)

    selected =
      another_paid_purchase(ctx, ctx.actor, "selected@example.test", "AUTH_selected", 876_130)

    configure_renewal(ctx, "success")
    {pid, monitor} = pause_selection_race(job, :paystack_claim_committed, ctx)

    if ctx[:real_connections] do
      assert_receive {:worker_backend, worker}
      refute backend_pid() == worker
    end

    collection = collection_for(subscription)
    reference = Repo.get!(PaymentIntent, collection.payment_intent_id).provider_request_reference
    assert collection.paystack_purchase_intent_id == ctx.intent.id
    assert {:ok, changed} = select_card(ctx.actor, subscription, selected)
    assert changed.paystack_purchase_intent_id == selected.id
    refute_received {:posted, _}
    refute_received {:observed, _}
    send(pid, :resume)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5000
    assert_receive {:finished, :ok}

    assert_receive {:posted,
                    %{
                      "reference" => ^reference,
                      "authorization_code" => "AUTH_fixture",
                      "email" => email
                    }}

    assert email == ctx.email
    assert collection_for(subscription).paystack_purchase_intent_id == ctx.intent.id
    refute_received {:posted, _}

    Repo.query!(
      "UPDATE subscriptions SET next_renewal_at=now()-interval '1 second' WHERE id=$1::text::uuid",
      [subscription.id]
    )

    configure_renewal(
      Map.merge(ctx, %{
        transaction_id: 876_131,
        authorization: "AUTH_selected",
        email: "selected@example.test"
      }),
      "success"
    )

    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)

    assert_receive {:posted,
                    %{"authorization_code" => "AUTH_selected", "email" => "selected@example.test"}}

    refute_received {:posted, _}
  end

  test "selection rejects stale forms, foreign purchases and revoked cards without dispatch",
       ctx do
    {subscription, _job} = due_paystack(ctx)

    selected =
      another_paid_purchase(ctx, ctx.actor, "selected@example.test", "AUTH_selected", 876_130)

    foreign = Fixtures.create_customer!("foreign_card")

    foreign_intent =
      another_paid_purchase(ctx, foreign, "foreign@example.test", "AUTH_foreign", 876_132)

    for _ <- 1..3, do: assert_received(:verified)
    assert {:ok, unchanged} = select_card(ctx.actor, subscription, ctx.intent)

    assert unchanged.payment_method_setup_generation ==
             subscription.payment_method_setup_generation

    assert {:error, _} = select_card(ctx.actor, subscription, foreign_intent)
    assert {:error, _} = select_card(foreign, subscription, selected)
    assert {:ok, changed} = select_card(ctx.actor, subscription, selected)
    assert {:error, _} = select_card(ctx.actor, subscription, ctx.intent)
    # Replaying the same stale form cannot change the selected purchase or advance its generation.
    assert {:ok, _} = select_card(ctx.actor, subscription, selected)
    current = Repo.get!(Subscription, subscription.id)
    assert current.paystack_purchase_intent_id == selected.id
    assert current.payment_method_setup_generation == changed.payment_method_setup_generation
    revoke!(current)
    assert {:ok, restored} = select_card(ctx.actor, current, ctx.intent)
    assert {:error, _} = select_card(ctx.actor, restored, selected)
    assert Repo.get!(Subscription, subscription.id).paystack_purchase_intent_id == ctx.intent.id
    refute_received {:posted, _}
    refute_received :verified
  end

  defp select_card(actor, subscription, intent) do
    {:ok, input} =
      SelectPaystackCardInput.new(%{
        purchase_intent_id: intent.id,
        expected_generation: subscription.payment_method_setup_generation
      })

    SubscriptionsFacade.select_paystack_card_for_user(actor, subscription.id, input)
  end

  defp another_paid_purchase(ctx, actor, email, authorization, transaction_id) do
    %{order: order} =
      Fixtures.create_paid_order_with_subscription_line!(actor.id, ctx.variant, ctx.plan, %{
        create_payment_intent?: false
      })

    intent =
      PaymentIntent
      |> Ash.Changeset.for_create(
        :create,
        %{
          order_id: order.id,
          provider: :paystack,
          currency: "ZAR",
          amount_received_minor: ctx.plan.amount_minor,
          provider_request_reference: "checkout-" <> String.replace(order.id, "-", "")
        },
        context: %{system?: true}
      )
      |> Ash.create!(domain: Store.Payments, authorize?: false)

    paid = apply_purchase(intent, actor.id, email, authorization, transaction_id)

    assert :ok =
             EnsureSubscriptionsForPaidOrderWorker.perform(%Oban.Job{
               args: %{"order_id" => paid.order_id}
             })

    paid
  end

  test "revocation after preflight but before the claim prevents submission", ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "success")
    {pid, monitor} = pause_worker(job, :renewal_charge_dispatch_check)
    revoke!(subscription)
    send(pid, :resume)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5000
    assert_receive {:finished, {:error, _}}
    refute_received {:posted, _}
    assert collection_for(subscription).dispatch_state == :not_started
  end

  test "an already claimed renewal can settle after revocation", ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "success")
    {pid, monitor} = pause_worker(job, :paystack_claim_committed)
    assert collection_for(subscription).dispatch_state == :may_have_been_reached
    revoke!(subscription)
    send(pid, :resume)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5000
    assert_receive {:finished, :ok}
    assert_receive {:posted, _}
    assert collection_for(subscription).financial_outcome == :verified_success

    assert Repo.get!(StoredPaymentMethod, subscription.stored_payment_method_id).status ==
             :revoked

    assert DateTime.after?(
             Repo.get!(Subscription, subscription.id).current_period_end_at,
             subscription.current_period_end_at
           )

    refute_received {:posted, _}
  end

  test "a second worker can only verify while the claimant is paused before POST", ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "pending")
    {pid, monitor} = pause_worker(job, :paystack_claim_committed)
    collection = collection_for(subscription)
    reference = Repo.get!(PaymentIntent, collection.payment_intent_id).provider_request_reference
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:observed, ^reference}
    refute_received {:posted, _}
    send(pid, :resume)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 5000
    assert_receive {:posted, %{"reference" => ^reference}}
    assert_receive {:observed, ^reference}
    refute_received {:posted, _}
  end

  test "death between commit and POST leaves a verification-only collection", ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "pending")
    {pid, monitor} = pause_worker(job, :paystack_claim_committed)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5000
    collection = collection_for(subscription)
    assert collection.dispatch_state == :may_have_been_reached
    reference = Repo.get!(PaymentIntent, collection.payment_intent_id).provider_request_reference
    assert {:error, _} = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:observed, ^reference}
    refute_received {:posted, _}
    assert collection_for(subscription).financial_outcome == :unresolved
  end

  test "an unreadable binding rolls back the claim and allows later repair", ctx do
    {subscription, job} = due_paystack(ctx)
    configure_renewal(ctx, "success")
    key = Application.fetch_env!(:store, :paystack_credential_key)
    Application.delete_env(:store, :paystack_credential_key)

    assert {:error, %{code: "PAYMENT_EVENT_UNVERIFIED"}} =
             ProcessSubscriptionRenewalWorker.perform(job)

    assert collection_for(subscription).dispatch_state == :not_started
    refute_received {:posted, _}
    Application.put_env(:store, :paystack_credential_key, key)
    assert :ok = ProcessSubscriptionRenewalWorker.perform(job)
    assert_receive {:posted, _}
    refute_received {:posted, _}
  end

  defp collection_for(subscription) do
    attempt = Repo.get_by!(RenewalAttempt, subscription_id: subscription.id)
    Repo.get_by!(RenewalCollectionAttempt, renewal_attempt_id: attempt.id)
  end

  defp excess_rows(renewal_attempt_id) do
    Repo.query!(
      """
      SELECT provider_transaction_id, renewal_attempt_id::text, payment_application_id::text,
             payment_attempt_id::text, amount_minor, currency
      FROM paystack_renewal_excesses WHERE renewal_attempt_id = $1::text::uuid
      """,
      [renewal_attempt_id]
    ).rows
  end

  defp revoke!(subscription) do
    method = Repo.get!(StoredPaymentMethod, subscription.stored_payment_method_id)

    assert {:ok, _} =
             method
             |> Ash.Changeset.for_update(:mark_revoked, %{}, context: %{system?: true})
             |> Ash.update(
               domain: Store.Subscriptions,
               authorize?: false,
               context: %{system?: true}
             )
  end

  defp backend_pid do
    [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
    pid
  end

  defp await_blocker(_holder, _worker, 0), do: flunk("claim did not block on selection")

  defp await_blocker(holder, worker, remaining) do
    unless Repo.query!("SELECT $1::integer = ANY(pg_blocking_pids($2::integer))", [holder, worker]).rows ==
             [[true]] do
      Process.sleep(10)
      await_blocker(holder, worker, remaining - 1)
    end
  end

  defp pause_selection_race(job, event, ctx) do
    pause_worker(job, event, :subscriptions, ctx[:real_connections])
  end

  defp run_worker(parent, job, true) do
    Repo.checkout(fn ->
      send(parent, {:worker_backend, backend_pid()})
      run_worker(parent, job, false)
    end)
  end

  defp run_worker(parent, job, _) do
    send(parent, {:finished, ProcessSubscriptionRenewalWorker.perform(job)})
  end

  defp pause_worker(job, event, domain \\ :subscriptions, committed? \\ false) do
    parent = self()

    {pid, monitor} =
      spawn_monitor(fn ->
        receive do
          :run -> run_worker(parent, job, committed?)
        end
      end)

    id = make_ref()

    :ok =
      :telemetry.attach(id, [:store, domain, event], &__MODULE__.pause/4, {parent, pid})

    on_exit(fn ->
      :telemetry.detach(id)
      Process.exit(pid, :kill)
    end)

    send(pid, :run)
    assert_receive {:paused, ^pid}, 5000
    {pid, monitor}
  end

  def pause(_event, _measurements, _metadata, {parent, pid}) when pid == self() do
    send(parent, {:paused, pid})

    receive do
      :resume -> :ok
    after
      10_000 -> exit(:timeout)
    end
  end

  def pause(_, _, _, _), do: :ok

  defp activated_paystack(%{intent: intent, owner: owner, email: email}) do
    paid = apply_purchase(intent, owner, email)

    assert :ok =
             EnsureSubscriptionsForPaidOrderWorker.perform(%Oban.Job{
               args: %{"order_id" => paid.order_id}
             })

    subscription = Repo.get_by!(Subscription, source_order_id: paid.order_id)

    for flag <- [:paystack_subscription_test_mode, :paystack_renewal_test_mode] do
      previous = Application.get_env(:store, flag, false)
      Application.put_env(:store, flag, true)
      on_exit(fn -> Application.put_env(:store, flag, previous) end)
    end

    subscription
  end

  defp due_paystack(ctx) do
    subscription = activated_paystack(ctx)

    Repo.query!(
      "UPDATE subscriptions SET next_renewal_at=now()-interval '1 second' WHERE id=$1::text::uuid",
      [subscription.id]
    )

    {subscription, %Oban.Job{args: %{"subscription_id" => subscription.id}}}
  end

  defp configure_renewal(ctx, status) do
    parent = self()

    plug = fn
      %{method: "POST", request_path: "/transaction/charge_authorization"} = conn ->
        refute Repo.in_transaction?()
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(parent, {:posted, Jason.decode!(body)})
        Plug.Conn.send_resp(conn, 504, "")

      %{method: "GET", request_path: "/transaction/verify/" <> reference} = conn ->
        send(parent, {:observed, reference})

        data = %{
          id: Map.get(ctx, :transaction_id, 876_124),
          reference: reference,
          domain: "test",
          currency: "ZAR",
          amount: Map.get(ctx, :charge_amount, ctx.intent.amount_received_minor),
          status: status,
          channel: "card",
          customer: %{customer_code: "CUS_fixture", email: ctx.email},
          authorization: %{
            channel: "card",
            reusable: true,
            authorization_code: Map.get(ctx, :authorization, "AUTH_fixture")
          }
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

  defp apply_purchase(
         intent,
         owner,
         email,
         authorization \\ "AUTH_fixture",
         transaction_id \\ 876_123
       ) do
    assert :ok = PaystackPurchaseBinding.reserve_for_system(intent, owner, email)
    configure(intent, email, authorization, transaction_id)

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

  defp configure(intent, email, authorization \\ "AUTH_fixture", transaction_id \\ 876_123) do
    parent = self()

    plug = fn %{method: "GET", request_path: "/transaction/verify/" <> reference} = conn ->
      send(parent, :verified)

      data = %{
        id: transaction_id,
        reference: reference,
        domain: "test",
        currency: "ZAR",
        amount: intent.amount_received_minor,
        status: "success",
        channel: "card",
        customer: %{customer_code: "CUS_fixture", email: email},
        authorization: %{channel: "card", reusable: true, authorization_code: authorization}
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
