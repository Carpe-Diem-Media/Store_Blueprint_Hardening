defmodule Store.Payments.PaidHandoffsTest do
  use Store.DataCase, async: false
  use Oban.Testing, repo: Store.Repo

  alias Store.Orders.{Order, PaymentApplication}
  alias Store.Payments.{PaidHandoffs, PaymentIntent}
  alias Store.Subscriptions.Subscription
  alias Store.SubscriptionsFixtures, as: Fixtures
  alias Store.Workers.{DeliverEmailOutboxWorker, EnsureSubscriptionsForPaidOrderWorker}

  test "payment and replay dispatch one activation and receipt for a subscription-only order" do
    {order, intent} = subscription_order!(false)
    assert {:ok, %{applied?: true}} = Store.Payments.apply_payment_success_once(intent)
    assert {:ok, %{applied?: false}} = Store.Payments.apply_payment_success_once(intent)
    assert [["receipt", 1, true, false], ["subscription", 1, true, false]] == handoffs(order.id)
    assert {:ok, 0} = PaidHandoffs.recover_for_system(order_id: order.id)

    assert [job] =
             all_enqueued(
               worker: EnsureSubscriptionsForPaidOrderWorker,
               args: %{order_id: order.id}
             )

    assert :ok = EnsureSubscriptionsForPaidOrderWorker.perform(job)
    assert :ok = EnsureSubscriptionsForPaidOrderWorker.perform(job)
    assert Repo.get_by!(Subscription, source_order_id: order.id).source_order_id == order.id
    assert Repo.get_by!(PaymentApplication, order_id: order.id).payment_intent_id == intent.id

    assert [[id]] =
             Repo.query!("SELECT id::text FROM email_outboxes WHERE order_id=$1::text::uuid", [
               order.id
             ]).rows

    assert [receipt] =
             all_enqueued(worker: DeliverEmailOutboxWorker, args: %{email_outbox_id: id})

    Repo.query!(
      "UPDATE email_outboxes SET state='processing', processing_started_at=now() WHERE id=$1::text::uuid",
      [id]
    )

    assert {:snooze, 900} = DeliverEmailOutboxWorker.perform(receipt)

    Repo.query!(
      "UPDATE email_outboxes SET processing_started_at=now()-interval '16 minutes' WHERE id=$1::text::uuid",
      [id]
    )

    assert {:ok, %{reclaimed_count: 0}} =
             Store.Comms.reclaim_stale_processing_for_system(outbox_id: id)

    assert :ok = DeliverEmailOutboxWorker.perform(receipt)
    assert {:discard, _} = DeliverEmailOutboxWorker.perform(receipt)
  end

  test "bounded recovery dispatches separate obligations and leaves completed work alone" do
    {order, intent} = subscription_order!(true)

    assert :ok =
             PaidHandoffs.record_for_system(
               %{applied?: true, order: order, payment_intent: intent},
               :none
             )

    assert {:ok, 1} = PaidHandoffs.recover_for_system(order_id: order.id, limit: 1)
    assert {:ok, 1} = PaidHandoffs.recover_for_system(order_id: order.id, limit: 1)
    assert {:ok, 0} = PaidHandoffs.recover_for_system(order_id: order.id, limit: 1)
    assert [["receipt", 1, true, false], ["subscription", 1, true, false]] == handoffs(order.id)
  end

  test "an undeliverable receipt backs off and exhausts visibly" do
    order =
      Order
      |> Ash.Changeset.for_create(:create, %{})
      |> Ash.create!(domain: Store.Orders, authorize?: false)

    intent =
      PaymentIntent
      |> Ash.Changeset.for_create(:create, %{order_id: order.id, provider: :stripe})
      |> Ash.create!(domain: Store.Payments, authorize?: false)

    # Model an existing obligation whose recipient is no longer available.
    Repo.query!(
      "INSERT INTO payment_applications (id,order_id,payment_intent_id,application_key,applied_at,inserted_at,updated_at) VALUES(uuid_generate_v7(),$1::text::uuid,$2::text::uuid,$3,now(),now(),now())",
      [order.id, intent.id, "paid_apply:order:#{order.id}"]
    )

    Repo.query!(
      "INSERT INTO paid_handoffs(payment_application_id,kind) SELECT id,'receipt' FROM payment_applications WHERE order_id=$1::text::uuid",
      [order.id]
    )

    assert {:ok, 0} = PaidHandoffs.recover_for_system(order_id: order.id)
    assert {:ok, 0} = PaidHandoffs.recover_for_system(order_id: order.id)
    assert [["receipt", 1, false, false]] == handoffs(order.id)

    Repo.query!(
      "UPDATE paid_handoffs SET attempts=5, next_attempt_at=now() WHERE payment_application_id IN (SELECT id FROM payment_applications WHERE order_id=$1::text::uuid)",
      [order.id]
    )

    assert {:ok, 0} = PaidHandoffs.recover_for_system(order_id: order.id)
    assert [["receipt", 6, false, true]] == handoffs(order.id)
  end

  defp subscription_order!(applied?) do
    customer = Fixtures.create_customer!("jc365")
    %{variant: variant} = Fixtures.create_subscription_sellable!()
    plan = Fixtures.create_subscription_plan!()
    Fixtures.attach_variant_plan!(variant.id, plan.id)

    %{order: order} =
      Fixtures.create_paid_order_with_subscription_line!(customer.id, variant, plan, %{
        provider_customer_ref: "cus_jc365",
        provider_billing_ref: "pm_jc365",
        create_payment_application?: applied?
      })

    {order, Repo.get_by!(PaymentIntent, order_id: order.id)}
  end

  defp handoffs(id) do
    Repo.query!(
      "SELECT kind, attempts, dispatched_at IS NOT NULL, exhausted_at IS NOT NULL FROM paid_handoffs h JOIN payment_applications a ON a.id=h.payment_application_id WHERE a.order_id=$1::text::uuid ORDER BY kind",
      [id]
    ).rows
  end
end
