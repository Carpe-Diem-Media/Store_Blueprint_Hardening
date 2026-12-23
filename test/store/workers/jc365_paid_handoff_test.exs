defmodule Store.Workers.JC365PaidHandoffTest do
  use ExUnit.Case, async: false

  import Ash.Expr
  require Ash.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Oban.{Engine, Job}
  alias Oban.Queues.Executor
  alias Store.Catalog.{Product, Variant}
  alias Store.DirectRepo
  alias Store.Orders.{Order, OrderAdjustment, OrderLineItem}
  alias Store.Payments.{PaidHandoffs, PaymentIntent, WebhookReceipt}
  alias Store.Repo
  alias Store.Workers.ProcessWebhookReceiptWorker

  @moduletag :real_connections
  @worker "Store.Workers.EnsureFulfillmentForPaidOrderWorker"

  setup do
    :ok = Sandbox.checkout(Repo, sandbox: false)

    assert [["store_blueprint_test", observer]] =
             Repo.query!("SELECT current_database(), pg_backend_pid()").rows

    %{observer: observer}
  end

  test "a rejected fulfillment insert leaves paid truth and receipt progress for targeted recovery",
       ctx do
    fixture = fixture!()
    fault = fault_name(fixture.order.id)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> drop_fault!(fault) end) end)
    install_fault!(fault, fixture.order.id)

    {backend, result} = in_process(fn -> process_receipt(fixture.success_receipt.id) end)
    refute backend == ctx.observer
    assert result == :ok
    assert_paid!(fixture)
    assert jobs(fixture.order.id) == []
    assert [[attempts, nil]] = handoff(fixture.order.id, "fulfillment")
    assert attempts > 0
    assert [[_, dispatched]] = handoff(fixture.order.id, "receipt")
    assert dispatched != nil

    assert [[1]] =
             Repo.query!("SELECT count(*) FROM email_outboxes WHERE order_id=$1::text::uuid", [
               fixture.order.id
             ]).rows

    drop_fault!(fault)
    due!(fixture.order.id)
    recover!(fixture.order.id, ctx.observer)
    assert [[_id]] = jobs(fixture.order.id)
    finish_and_replay!(fixture, ctx.observer)
  end

  test "a rejected receipt job rolls back its outbox while fulfillment progresses", ctx do
    fixture = fixture!()
    id = fixture.order.id
    fault = fault_name(id)
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> drop_fault!(fault) end) end)
    install_fault!(fault, id, :receipt)

    {backend, :ok} = in_process(fn -> process_receipt(fixture.success_receipt.id) end)
    refute backend == ctx.observer
    assert_paid!(fixture)
    assert [[_]] = jobs(id)
    assert [[1, nil]] = handoff(id, "receipt")

    assert [[0]] =
             Repo.query!("SELECT count(*) FROM email_outboxes WHERE order_id=$1::text::uuid", [id]).rows

    drop_fault!(fault)
    due!(id)
    recover!(id, ctx.observer)
    finish_and_replay!(fixture, ctx.observer)

    deliver_receipt!(id, ctx.observer)
  end

  test "process death after the paid commit leaves durable handoffs recoverable", ctx do
    fixture = fixture!()
    handler = {__MODULE__, fixture.order.id}

    :ok =
      :telemetry.attach(
        handler,
        [:store, :payments, :paid_handoffs_committed],
        &__MODULE__.barrier/4,
        {self(), fixture.order.id, fixture.payment_intent.id}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    {pid, ref} =
      spawn_monitor(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          Sandbox.unboxed_run(DirectRepo, fn -> process_receipt(fixture.success_receipt.id) end)
        end)
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    assert_receive {:committed, ^pid, backend}, 10_000
    refute backend == ctx.observer
    assert_paid!(fixture)
    assert [[0, nil]] = handoff(fixture.order.id, "fulfillment")
    assert jobs(fixture.order.id) == []
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    :ok = :telemetry.detach(handler)
    due!(fixture.order.id)
    recover!(fixture.order.id, ctx.observer)
    assert [[_id]] = jobs(fixture.order.id)
    finish_and_replay!(fixture, ctx.observer)
  end

  test "a lost executor before and after fulfillment resumes the same job", ctx do
    fixture = fixture!()
    id = fixture.order.id
    {_, :ok} = in_process(fn -> process_receipt(fixture.success_receipt.id) end)
    assert [[job_id]] = jobs(id)
    isolate_job!(job_id)

    for {phase, expected} <- [before_effect: 0, after_effect: 1] do
      kill_executor!(job_id, phase, ctx.observer)
      assert_paid!(fixture)

      assert [[^expected]] =
               Repo.query!(
                 "SELECT count(*) FROM fulfillment_orders WHERE order_id=$1::text::uuid",
                 [id]
               ).rows

      assert {:ok, 0} = PaidHandoffs.rescue_stale_for_system(order_id: id)
      age_job!(job_id)

      {backend, {:ok, 1}} =
        in_process(fn -> PaidHandoffs.rescue_stale_for_system(order_id: id) end)

      refute backend == ctx.observer
      assert Repo.get!(Job, job_id).state == "available"
    end

    finish_and_replay!(fixture, ctx.observer)
    assert Repo.get!(Job, job_id).attempt == 3

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM shipments s JOIN fulfillment_orders f ON f.id=s.fulfillment_order_id WHERE f.order_id=$1::text::uuid",
               [id]
             ).rows
  end

  test "bounded stale recovery preserves exhausted attempts and other work", ctx do
    fixture = fixture!()
    id = fixture.order.id
    {_, :ok} = in_process(fn -> process_receipt(fixture.success_receipt.id) end)
    assert [[job_id]] = jobs(id)
    receipt_id = receipt_job!(id)
    isolate_job!(job_id)
    isolate_job!(receipt_id)
    Repo.query!("UPDATE oban_jobs SET attempt=max_attempts-1 WHERE id=$1", [job_id])
    kill_executor!(job_id, :before_effect, ctx.observer)
    kill_executor!(receipt_id, :before_effect, ctx.observer)
    age_job!(job_id)
    age_job!(receipt_id)
    assert {:ok, 1} = PaidHandoffs.rescue_stale_for_system(order_id: id, limit: 1)
    assert {:ok, 1} = PaidHandoffs.rescue_stale_for_system(order_id: id, limit: 1)
    assert {:ok, 0} = PaidHandoffs.rescue_stale_for_system(order_id: id)
    assert %Job{state: "discarded", discarded_at: at} = Repo.get!(Job, job_id)
    refute is_nil(at)
    deliver_receipt!(id, ctx.observer)
    assert_paid!(fixture)
  end

  for scenario <- [:retry, :exhausted] do
    test "receipt claim crash keeps one job and its budget on #{scenario}", ctx do
      fixture = fixture!()
      id = fixture.order.id
      {_, :ok} = in_process(fn -> process_receipt(fixture.success_receipt.id) end)
      job_id = receipt_job!(id)
      isolate_job!(job_id)
      outbox_id = Repo.get!(Job, job_id).args["email_outbox_id"]
      handler = {__MODULE__, outbox_id}

      :ok =
        :telemetry.attach(
          handler,
          [:store, :comms, :outbox_claimed],
          &__MODULE__.receipt_barrier/4,
          {self(), outbox_id}
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      if unquote(scenario) == :exhausted do
        Repo.query!("UPDATE oban_jobs SET attempt=max_attempts-1 WHERE id=$1", [job_id])
      end

      kill_executor!(job_id, :after_claim, ctx.observer)
      :ok = :telemetry.detach(handler)
      claimed = Repo.get!(Job, job_id)
      age_job!(job_id)

      Repo.query!("UPDATE oban_jobs SET inserted_at=now()-interval '20 minutes' WHERE id=$1", [
        job_id
      ])

      assert {:ok, 0} = PaidHandoffs.rescue_stale_for_system(order_id: id)

      assert %{num_rows: 1} =
               Repo.query!(
                 """
                 UPDATE email_outboxes SET processing_started_at=now()-interval '16 minutes'
                 WHERE id=$1::text::uuid AND state='processing' AND attempt_count=1
                 """,
                 [outbox_id]
               )

      assert_reclaimer_skips!(outbox_id, ctx.observer)

      {backend, {:ok, 1}} =
        in_process(fn -> PaidHandoffs.rescue_stale_for_system(order_id: id) end)

      refute backend == ctx.observer
      assert_reclaimer_skips!(outbox_id, ctx.observer)
      assert receipt_job!(id) == job_id
      recovered = Repo.get!(Job, job_id)
      assert recovered.attempt == claimed.attempt
      assert recovered.max_attempts == claimed.max_attempts
      assert_receipt_outcome!(recovered, ctx.observer)
      assert_paid!(fixture)
    end
  end

  defp assert_reclaimer_skips!(outbox_id, observer) do
    {backend, {:ok, %{reclaimed_count: 0}}} =
      in_process(fn -> Store.Comms.reclaim_stale_processing_for_system(outbox_id: outbox_id) end)

    refute backend == observer
  end

  defp assert_receipt_outcome!(%Job{attempt: n, max_attempts: n} = job, _) do
    assert job.state == "discarded"
    refute is_nil(job.discarded_at)
  end

  defp assert_receipt_outcome!(job, observer) do
    assert job.state == "available"
    execute_job!(job.id, observer)
    assert Repo.get!(Job, job.id).attempt == 2

    assert [["sent", 2]] =
             Repo.query!(
               "SELECT state::text, attempt_count FROM email_outboxes WHERE id=$1::text::uuid",
               [job.args["email_outbox_id"]]
             ).rows
  end

  def receipt_barrier(_, _, %{outbox_id: id}, {parent, id}), do: pause_claim!(parent)
  def receipt_barrier(_, _, _, _), do: :ok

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

  defp fixture! do
    fixture = paid_physical_order_fixture!()
    on_exit(fn -> Sandbox.unboxed_run(Repo, fn -> cleanup!(fixture) end) end)
    fixture
  end

  defp paid_physical_order_fixture! do
    suffix = Ash.UUIDv7.generate()
    user = Store.TestFixtures.register_user!(email: "jc365-#{suffix}@example.test")

    unique = String.replace(suffix, "-", "")

    product =
      Product
      |> Ash.Changeset.for_create(:create_draft, %{
        slug: "jc365-physical-#{unique}",
        title: "JC365 physical #{unique}",
        base_variant_sku: "JC365-PHYSICAL-#{unique}",
        base_variant_currency_code: "USD",
        base_variant_price_minor: 1_000,
        base_variant_stock_on_hand: 4
      })
      |> Ash.create!(domain: Store.Catalog, authorize?: false)
      |> Ash.Changeset.for_update(:publish, %{})
      |> Ash.update!(domain: Store.Catalog, authorize?: false)

    variant =
      Variant
      |> Ash.Query.filter(expr(id == ^product.default_variant_id))
      |> Ash.read!(domain: Store.Catalog, authorize?: false)
      |> List.first()

    order =
      Order
      |> Ash.Changeset.for_create(:create, %{user_id: user.id})
      |> Ash.create!(domain: Store.Orders, authorize?: false)

    line_item =
      OrderLineItem
      |> Ash.Changeset.for_create(:create, %{
        order_id: order.id,
        line_no: 1,
        currency: "USD",
        quantity: 1,
        unit_price_minor: 1_000,
        line_total_minor: 1_000,
        sku_snapshot: variant.sku,
        product_title_snapshot: product.title,
        variant_title_snapshot: "Default",
        variant_id_snapshot: variant.id,
        discount_allocated_minor: 0,
        net_line_total_minor: 1_000
      })
      |> Ash.create!(domain: Store.Orders, authorize?: false)

    # Physical checkout records shipping evidence even when shipping is free.
    OrderAdjustment
    |> Ash.Changeset.for_create(:create, %{
      order_id: order.id,
      sequence_no: 1,
      currency: "USD",
      kind: "shipping",
      amount_minor: 0
    })
    |> Ash.create!(domain: Store.Orders, authorize?: false)

    order =
      order
      |> Ash.Changeset.for_update(
        :finalize_checkout_totals,
        %{
          currency_code: "USD",
          items_subtotal_minor: 1_000,
          shipping_total_minor: 0,
          grand_total_minor: 1_000
        },
        context: %{system?: true}
      )
      |> Ash.update!(domain: Store.Orders, authorize?: false, context: %{system?: true})

    payment_intent =
      PaymentIntent
      |> Ash.Changeset.for_create(:create, %{
        order_id: order.id,
        amount_received_minor: 1_000,
        currency: "USD",
        provider: :stripe
      })
      |> Ash.create!(domain: Store.Payments, authorize?: false)
      |> then(fn intent ->
        intent
        |> Ash.Changeset.for_update(:submit, %{}, context: %{system?: true})
        |> Ash.update!(
          domain: Store.Payments,
          authorize?: false,
          context: %{system?: true}
        )
      end)

    %{
      product: product,
      line_item: line_item,
      order: order,
      payment_intent: payment_intent,
      success_receipt: create_receipt!("evt_jc365_success_#{suffix}", payment_intent),
      replay_receipt: create_receipt!("evt_jc365_replay_#{suffix}", payment_intent)
    }
  end

  defp create_receipt!(event_id, payment_intent) do
    raw_body =
      Jason.encode!(%{
        "id" => event_id,
        "created" => 1_700_000_000,
        "livemode" => false,
        "type" => "payment_intent.succeeded",
        "data" => %{
          "object" => %{
            "id" => payment_intent.provider_payment_id || payment_intent.id,
            "amount_received" => payment_intent.amount_received_minor,
            "currency" => String.downcase(payment_intent.currency),
            "livemode" => false,
            "metadata" => %{"local_intent_id" => payment_intent.id},
            "status" => "succeeded"
          }
        }
      })

    WebhookReceipt
    |> Ash.Changeset.for_create(:ingest, %{
      provider: "stripe",
      provider_event_id: event_id,
      event_type: "payment_intent.succeeded",
      verification_status: "verified",
      processing_status: "new",
      raw_body: raw_body,
      headers: %{"content-type" => ["application/json"]}
    })
    |> Ash.create!(domain: Store.Payments, authorize?: false)
  end

  defp process_receipt(id),
    do: ProcessWebhookReceiptWorker.perform(%Job{args: %{"webhook_receipt_id" => id}})

  defp in_process(fun) do
    Task.async(fn -> Sandbox.unboxed_run(Repo, fn -> run_with_direct_repo(fun) end) end)
    |> Task.await(20_000)
  end

  defp run_with_direct_repo(fun) do
    Sandbox.unboxed_run(DirectRepo, fn -> {backend(), fun.()} end)
  end

  defp backend, do: Repo.query!("SELECT pg_backend_pid()").rows |> hd() |> hd()

  defp recover!(id, observer) do
    {backend, result} = in_process(fn -> PaidHandoffs.recover_for_system(order_id: id) end)
    refute backend == observer
    assert {:ok, count} = result
    assert count > 0
  end

  defp due!(order_id) do
    Repo.query!(
      """
      UPDATE paid_handoffs SET next_attempt_at = now() - interval '1 minute'
      WHERE payment_application_id IN (SELECT id FROM payment_applications WHERE order_id = $1::text::uuid)
        AND dispatched_at IS NULL AND exhausted_at IS NULL
      """,
      [order_id]
    )
  end

  defp handoff(order_id, kind) do
    Repo.query!(
      """
      SELECT h.attempts, h.dispatched_at FROM paid_handoffs h
      JOIN payment_applications a ON a.id = h.payment_application_id
      WHERE a.order_id = $1::text::uuid AND h.kind = $2
      """,
      [order_id, kind]
    ).rows
  end

  defp jobs(order_id),
    do:
      Repo.query!("SELECT id FROM oban_jobs WHERE worker = $1 AND args->>'order_id' = $2", [
        @worker,
        order_id
      ]).rows

  defp assert_paid!(fixture) do
    assert [[order_id, intent_id, "paid", "succeeded"]] =
             Repo.query!(
               """
                 SELECT a.order_id::text, a.payment_intent_id::text, o.state::text, i.state::text
                 FROM payment_applications a JOIN orders o ON o.id = a.order_id
                 JOIN payment_intents i ON i.id = a.payment_intent_id
                 WHERE a.order_id = $1::text::uuid
               """,
               [fixture.order.id]
             ).rows

    assert order_id == fixture.order.id
    assert intent_id == fixture.payment_intent.id
  end

  defp isolate_job!(job_id) do
    assert %{num_rows: 1} =
             Repo.query!("UPDATE oban_jobs SET queue=$1 WHERE id=$2", ["jc365_#{job_id}", job_id])
  end

  defp fetch_job!(job_id) do
    conf = Oban.config()
    assert {:ok, meta} = Engine.init(conf, queue: "jc365_#{job_id}", limit: 1)
    assert {:ok, {_, [%Job{id: ^job_id} = job]}} = Engine.fetch_jobs(conf, meta, %{})
    job
  end

  defp kill_executor!(job_id, phase, observer) do
    parent = self()

    pause = fn -> pause_executor!(parent, job_id, phase) end

    {pid, ref} =
      spawn_monitor(fn ->
        Sandbox.unboxed_run(Repo, fn -> run_with_direct_repo(pause) end)
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    assert_receive {:claimed, ^pid, backend}, 10_000
    refute backend == observer
    assert Repo.get!(Job, job_id).state == "executing"
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
  end

  defp pause_executor!(parent, job_id, phase) do
    job = fetch_job!(job_id)

    if phase in [:after_effect, :after_claim] do
      assert %{state: :success} =
               Oban.config()
               |> Executor.new(job, safe: false, ack: false)
               |> Executor.call()
    end

    pause_claim!(parent)
  end

  defp pause_claim!(parent) do
    send(parent, {:claimed, self(), backend()})

    receive do
      :release -> :ok
    after
      15_000 -> raise "executor barrier timed out"
    end
  end

  defp age_job!(job_id) do
    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE oban_jobs SET attempted_at=now()-interval '16 minutes' WHERE id=$1 AND state='executing'",
               [job_id]
             )
  end

  defp receipt_job!(id) do
    assert [[job_id]] =
             Repo.query!(
               """
               SELECT j.id FROM email_outboxes o
               LEFT JOIN oban_jobs j ON j.args->>'email_outbox_id'=o.id::text
                 AND j.worker='Store.Workers.DeliverEmailOutboxWorker'
               WHERE o.order_id=$1::text::uuid
               """,
               [id]
             ).rows

    assert is_integer(job_id)
    job_id
  end

  defp deliver_receipt!(id, observer) do
    execute_job!(receipt_job!(id), observer)

    assert [["sent", 1]] =
             Repo.query!(
               "SELECT state::text, attempt_count FROM email_outboxes WHERE order_id=$1::text::uuid",
               [id]
             ).rows
  end

  defp execute_job!(job_id, observer) do
    isolate_job!(job_id)

    {backend, state} =
      in_process(fn ->
        job = fetch_job!(job_id)

        Oban.config()
        |> Executor.new(job, safe: false, ack: true)
        |> Executor.call()
        |> Map.fetch!(:state)
      end)

    refute backend == observer
    assert state == :success
    assert Repo.get!(Job, job_id).state == "completed"
  end

  defp finish_and_replay!(fixture, observer) do
    assert [[job_id]] = jobs(fixture.order.id)
    execute_job!(job_id, observer)
    {_backend, :ok} = in_process(fn -> process_receipt(fixture.replay_receipt.id) end)
    assert_paid!(fixture)
    assert [[^job_id]] = jobs(fixture.order.id)

    assert [[line_id, variant_id, 1, title]] =
             Repo.query!(
               """
                 SELECT i.order_line_item_id::text, i.variant_id::text, i.quantity, i.product_title_snapshot
                 FROM fulfillment_orders f JOIN fulfillment_items i ON i.fulfillment_order_id = f.id
                 WHERE f.order_id = $1::text::uuid
               """,
               [fixture.order.id]
             ).rows

    assert line_id == fixture.line_item.id
    assert variant_id == fixture.line_item.variant_id_snapshot
    assert title == fixture.product.title

    assert [[1]] =
             Repo.query!(
               "SELECT count(*) FROM fulfillment_orders WHERE order_id=$1::text::uuid",
               [fixture.order.id]
             ).rows
  end

  defp fault_name(id), do: "jc365_" <> String.replace(id, "-", "")

  defp install_fault!(name, order_id, kind \\ :fulfillment) do
    condition =
      case kind do
        :fulfillment ->
          "NEW.worker = '#{@worker}' AND NEW.args->>'order_id' = '#{order_id}'"

        :receipt ->
          """
          NEW.worker = 'Store.Workers.DeliverEmailOutboxWorker' AND EXISTS (
            SELECT 1 FROM email_outboxes WHERE id::text=NEW.args->>'email_outbox_id'
              AND order_id='#{order_id}'::uuid
          )
          """
      end

    Repo.query!("""
    CREATE FUNCTION public.#{name}() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF #{condition} THEN
        NEW.max_attempts := 0;
      END IF;
      RETURN NEW;
    END; $$
    """)

    Repo.query!(
      "CREATE TRIGGER #{name} BEFORE INSERT ON oban_jobs FOR EACH ROW EXECUTE FUNCTION public.#{name}()"
    )
  end

  defp drop_fault!(name) do
    Repo.query!("DROP TRIGGER IF EXISTS #{name} ON oban_jobs")
    Repo.query!("DROP FUNCTION IF EXISTS public.#{name}()")

    assert [[true]] =
             Repo.query!("SELECT to_regprocedure($1::text) IS NULL", ["public.#{name}()"]).rows
  end

  defp cleanup!(fixture) do
    order_id = fixture.order.id
    user_id = fixture.order.user_id

    Repo.transaction(fn ->
      Repo.query!(
        "DELETE FROM oban_jobs WHERE args->>'order_id'=$1 OR args->>'email_outbox_id' IN (SELECT id::text FROM email_outboxes WHERE order_id=$1::text::uuid) OR args->>'webhook_receipt_id' = ANY($2::text[])",
        [order_id, [fixture.success_receipt.id, fixture.replay_receipt.id]]
      )

      Repo.query!("DELETE FROM email_outboxes WHERE order_id=$1::text::uuid", [order_id])

      Repo.query!(
        "DELETE FROM fulfillment_items WHERE fulfillment_order_id IN (SELECT id FROM fulfillment_orders WHERE order_id=$1::text::uuid)",
        [order_id]
      )

      Repo.query!("DELETE FROM fulfillment_orders WHERE order_id=$1::text::uuid", [order_id])
      Repo.query!("DELETE FROM payment_applications WHERE order_id=$1::text::uuid", [order_id])

      Repo.query!(
        "DELETE FROM payment_outcome_certifications WHERE payment_intent_id=$1::text::uuid",
        [fixture.payment_intent.id]
      )

      Repo.query!("DELETE FROM payment_attempts WHERE payment_intent_id=$1::text::uuid", [
        fixture.payment_intent.id
      ])

      Repo.query!("DELETE FROM payment_intents WHERE id=$1::text::uuid", [
        fixture.payment_intent.id
      ])

      Repo.query!("DELETE FROM order_adjustments WHERE order_id=$1::text::uuid", [order_id])
      Repo.query!("DELETE FROM order_line_items WHERE order_id=$1::text::uuid", [order_id])
      Repo.query!("DELETE FROM orders WHERE id=$1::text::uuid", [order_id])

      Repo.query!("DELETE FROM webhook_receipts WHERE id::text = ANY($1::text[])", [
        [fixture.success_receipt.id, fixture.replay_receipt.id]
      ])

      Repo.query!(
        "DELETE FROM provider_events WHERE provider='stripe' AND provider_event_id = ANY($1::text[])",
        [[fixture.success_receipt.provider_event_id, fixture.replay_receipt.provider_event_id]]
      )

      Repo.query!("SET CONSTRAINTS products_default_variant_id_fkey DEFERRED")
      Repo.query!("DELETE FROM products WHERE id=$1::text::uuid", [fixture.product.id])

      Repo.query!("DELETE FROM tokens WHERE subject=$1", [
        AshAuthentication.user_to_subject(%Store.Accounts.User{id: user_id})
      ])

      Repo.query!("DELETE FROM users WHERE id=$1::text::uuid", [user_id])
    end)
    |> then(fn result -> assert {:ok, _} = result end)

    assert [[0]] =
             Repo.query!("SELECT count(*) FROM orders WHERE id=$1::text::uuid", [order_id]).rows
  end
end
