defmodule Store.Workers.JC365ActivationHandoffTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Oban.{Engine, Job}
  alias Oban.Queues.Executor
  alias Store.{DirectRepo, Repo}
  alias Store.Payments.{PaidHandoffs, PaymentIntent}
  alias Store.SubscriptionsFixtures, as: Fixtures
  alias Store.Workers.EnsureSubscriptionsForPaidOrderWorker

  @moduletag :real_connections
  @worker "Store.Workers.EnsureSubscriptionsForPaidOrderWorker"

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)

    assert [["store_blueprint_test", observer]] =
             Repo.query!("SELECT current_database(), pg_backend_pid()").rows

    %{observer: observer}
  end

  test "a committed subscription handoff survives process death and replay", %{observer: observer} do
    customer = Fixtures.create_customer!("jc365_activation")
    %{product: product, variant: variant} = Fixtures.create_subscription_sellable!()
    plan = Fixtures.create_subscription_plan!()
    Fixtures.attach_variant_plan!(variant.id, plan.id)

    source =
      Fixtures.create_paid_order_with_subscription_line!(customer.id, variant, plan, %{
        provider_customer_ref: "cus_jc365_#{customer.id}",
        provider_billing_ref: "pm_jc365_#{customer.id}",
        create_payment_application?: false
      })

    fixture = Map.merge(source, %{customer: customer, product: product, plan: plan})
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> cleanup!(fixture) end) end)
    intent = Repo.get_by!(PaymentIntent, order_id: source.order.id)
    handler = {__MODULE__, source.order.id}

    :ok =
      :telemetry.attach(
        handler,
        [:store, :payments, :paid_handoffs_committed],
        &__MODULE__.barrier/4,
        {self(), source.order.id, intent.id}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    {pid, ref} =
      spawn_monitor(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Sandbox.unboxed_run(DirectRepo, fn ->
            Store.Payments.apply_payment_success_once(intent)
          end)
        end)
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    assert_receive {:committed, ^pid, backend}, 10_000
    refute backend == observer

    assert [[intent_id, "paid", "succeeded", 0, nil]] =
             Repo.query!(
               """
               SELECT a.payment_intent_id::text, o.state::text, i.state::text, h.attempts, h.dispatched_at
               FROM payment_applications a JOIN orders o ON o.id=a.order_id
               JOIN payment_intents i ON i.id=a.payment_intent_id
               JOIN paid_handoffs h ON h.payment_application_id=a.id AND h.kind='subscription'
               WHERE a.order_id=$1::text::uuid
               """,
               [source.order.id]
             ).rows

    assert intent_id == intent.id
    assert jobs(source.order.id) == []
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    :ok = :telemetry.detach(handler)

    {recovery_backend, {:ok, recovered}} =
      in_process(fn ->
        PaidHandoffs.recover_for_system(order_id: source.order.id)
      end)

    refute recovery_backend == observer
    assert recovered > 0
    assert [[job_id]] = jobs(source.order.id)
    queue = "jc365_activation_#{job_id}"

    assert %{num_rows: 1} =
             Repo.query!("UPDATE oban_jobs SET queue=$1 WHERE id=$2", [queue, job_id])

    {worker_backend, :success} =
      in_process(fn ->
        conf = Oban.config()
        assert {:ok, meta} = Engine.init(conf, queue: queue, limit: 1)
        assert {:ok, {_, [%Job{id: ^job_id} = job]}} = Engine.fetch_jobs(conf, meta, %{})
        conf |> Executor.new(job, safe: false, ack: true) |> Executor.call() |> Map.fetch!(:state)
      end)

    refute worker_backend == observer
    assert Repo.get!(Job, job_id).state == "completed"

    {_backend, {:ok, %{applied?: false}}} =
      in_process(fn -> Store.Payments.apply_payment_success_once(intent) end)

    {_backend, :ok} =
      in_process(fn ->
        EnsureSubscriptionsForPaidOrderWorker.perform(Repo.get!(Job, job_id))
      end)

    assert [[1, 1, ^intent_id]] =
             Repo.query!(
               """
               SELECT (SELECT count(*) FROM subscriptions WHERE source_order_id=$1::text::uuid),
                      count(*), min(a.payment_intent_id::text)
               FROM payment_applications a
               WHERE a.order_id=$1::text::uuid
                 AND EXISTS (SELECT 1 FROM subscriptions WHERE source_order_id=a.order_id
                             AND source_order_line_item_id=$2::text::uuid)
               """,
               [source.order.id, source.line_item.id]
             ).rows

    assert [[^job_id]] = jobs(source.order.id)
  end

  def barrier(
        _,
        _,
        %{order_id: order_id, payment_intent_id: intent_id},
        {parent, order_id, intent_id}
      ) do
    send(parent, {:committed, self(), backend()})

    receive do
      :release -> :ok
    after
      15_000 -> raise "paid handoff barrier timed out"
    end
  end

  def barrier(_, _, _, _), do: :ok

  defp backend, do: Repo.query!("SELECT pg_backend_pid()").rows |> hd() |> hd()

  defp in_process(fun) do
    Task.async(fn -> Sandbox.unboxed_run(Repo, fn -> run_with_direct_repo(fun) end) end)
    |> Task.await(20_000)
  end

  defp run_with_direct_repo(fun) do
    Sandbox.unboxed_run(DirectRepo, fn -> {backend(), fun.()} end)
  end

  defp jobs(id),
    do:
      Repo.query!("SELECT id FROM oban_jobs WHERE worker=$1 AND args->>'order_id'=$2", [
        @worker,
        id
      ]).rows

  defp cleanup!(fixture) do
    id = fixture.order.id
    user_id = fixture.customer.id

    assert {:ok, :cleaned} =
             Repo.transaction(fn ->
               Repo.query!(
                 "DELETE FROM oban_jobs WHERE args->>'order_id'=$1 OR args->>'email_outbox_id' IN (SELECT id::text FROM email_outboxes WHERE order_id=$1::text::uuid)",
                 [id]
               )

               Repo.query!("DELETE FROM email_outboxes WHERE order_id=$1::text::uuid", [id])

               Repo.query!(
                 "DELETE FROM entitlement_grants WHERE source_id IN (SELECT id FROM subscriptions WHERE source_order_id=$1::text::uuid)",
                 [id]
               )

               Repo.query!(
                 "DELETE FROM access_effects WHERE subscription_id IN (SELECT id FROM subscriptions WHERE source_order_id=$1::text::uuid)",
                 [id]
               )

               Repo.query!(
                 "DELETE FROM subscription_items WHERE subscription_id IN (SELECT id FROM subscriptions WHERE source_order_id=$1::text::uuid)",
                 [id]
               )

               Repo.query!("DELETE FROM subscriptions WHERE source_order_id=$1::text::uuid", [id])
               Repo.query!("DELETE FROM payment_applications WHERE order_id=$1::text::uuid", [id])

               Repo.query!(
                 "DELETE FROM payment_outcome_certifications WHERE payment_intent_id IN (SELECT id FROM payment_intents WHERE order_id=$1::text::uuid)",
                 [id]
               )

               Repo.query!(
                 "DELETE FROM payment_attempts WHERE payment_intent_id IN (SELECT id FROM payment_intents WHERE order_id=$1::text::uuid)",
                 [id]
               )

               Repo.query!("DELETE FROM payment_intents WHERE order_id=$1::text::uuid", [id])
               Repo.query!("DELETE FROM order_line_items WHERE order_id=$1::text::uuid", [id])
               Repo.query!("DELETE FROM orders WHERE id=$1::text::uuid", [id])

               Repo.query!("DELETE FROM stored_payment_methods WHERE user_id=$1::text::uuid", [
                 user_id
               ])

               Repo.query!(
                 "DELETE FROM variant_subscription_plans WHERE subscription_plan_id=$1::text::uuid",
                 [fixture.plan.id]
               )

               Repo.query!(
                 "DELETE FROM plan_revisions WHERE subscription_plan_id=$1::text::uuid",
                 [fixture.plan.id]
               )

               Repo.query!("DELETE FROM subscription_plans WHERE id=$1::text::uuid", [
                 fixture.plan.id
               ])

               Repo.query!("SET CONSTRAINTS products_default_variant_id_fkey DEFERRED")
               Repo.query!("DELETE FROM products WHERE id=$1::text::uuid", [fixture.product.id])

               Repo.query!("DELETE FROM tokens WHERE subject=$1", [
                 AshAuthentication.user_to_subject(%Store.Accounts.User{id: user_id})
               ])

               Repo.query!("DELETE FROM users WHERE id=$1::text::uuid", [user_id])
               :cleaned
             end)
  end
end
