defmodule StoreWeb.JC371ReceiptHandoffTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  import Ecto.Query, only: [from: 2]
  alias Ecto.Adapters.SQL.Sandbox
  alias Oban.Engine
  alias Oban.Queues.Executor
  alias Store.DirectRepo
  alias Store.Orders.Order
  alias Store.Payments.PaymentIntent
  alias Store.Payments.WebhookReceipt
  alias Store.Payments.WebhookRecovery
  alias Store.Repo
  alias Store.TestSupport.StripeAPIStub
  alias Store.Workers.ProcessWebhookReceiptWorker

  @endpoint StoreWeb.Endpoint
  @moduletag :real_connections

  setup do
    suffix = Ash.UUIDv7.generate() |> String.replace("-", "")
    event = "evt_jc371_" <> suffix
    fault = "jc371_" <> suffix

    :ok = Sandbox.checkout(Repo, sandbox: false)

    assert %{rows: [["store_blueprint_test", observer]]} =
             Repo.query!("SELECT current_database(), pg_backend_pid()")

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        drop_fault!(fault)

        receipt = Repo.get_by(WebhookReceipt, provider_event_id: event, provider: :stripe)

        Repo.query!(
          """
          DELETE FROM oban_jobs WHERE args->>'webhook_receipt_id' IN
            (SELECT id::text FROM webhook_receipts WHERE provider_event_id = $1 AND provider = 'stripe')
          """,
          [event]
        )

        Repo.query!(
          "DELETE FROM webhook_receipts WHERE provider_event_id = $1 AND provider = 'stripe'",
          [event]
        )

        refute Repo.get_by(WebhookReceipt, provider_event_id: event)
        if receipt, do: assert(jobs(receipt.id) == [])
      end)
    end)

    %{event: event, fault: fault, observer: observer, body: body(event)}
  end

  test "a rejected insert leaves committed evidence and Stripe redelivery repairs the missing job",
       ctx do
    install_fault!(ctx)
    assert {backend, response} = submit(ctx.body)
    refute backend == ctx.observer
    assert response.status >= 400
    receipt = evidence!(ctx)
    assert jobs(receipt.id) == []

    assert [[1, true]] ==
             Repo.query!(
               "SELECT recovery_attempts, recovery_due_at > now() FROM webhook_receipts WHERE id=$1::text::uuid",
               [receipt.id]
             ).rows

    drop_fault!(ctx.fault)
    assert_duplicate_repairs_gap!(ctx, receipt)
  end

  test "death after receipt commit and before enqueue leaves the same gap", ctx do
    handler = {__MODULE__, ctx.event}

    :ok =
      :telemetry.attach(
        handler,
        [:store, :payments, :webhook_received],
        &__MODULE__.barrier/4,
        {self(), ctx.event}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    {pid, ref} = spawn_monitor(fn -> ingress(ctx.body) end)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    assert_receive {:committed, ^pid, backend, receipt_id}, 10_000
    refute backend == ctx.observer
    receipt = evidence!(ctx)
    assert receipt.id == receipt_id
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    :ok = :telemetry.detach(handler)
    assert jobs(receipt.id) == []
    assert_duplicate_repairs_gap!(ctx, receipt)
  end

  test "death after enqueue and before HTTP acknowledgement retains the same job", ctx do
    handler = {__MODULE__, ctx.event, :enqueued}

    :ok =
      :telemetry.attach(
        handler,
        [:store, :payments, :webhook_enqueued],
        &__MODULE__.barrier/4,
        {self(), ctx.event}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    {pid, ref} = spawn_monitor(fn -> ingress(ctx.body) end)
    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    assert_receive {:committed, ^pid, backend, receipt_id}, 10_000
    refute backend == ctx.observer
    receipt = evidence!(ctx)
    assert receipt.id == receipt_id
    assert [[job_id]] = jobs(receipt.id)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    :ok = :telemetry.detach(handler)

    {backend, response} = submit(ctx.body)
    refute backend == ctx.observer
    assert json_response(response, 202)["data"]["webhook_receipt_id"] == receipt.id
    assert [[^job_id]] = jobs(receipt.id)
    assert_original_evidence!(ctx, receipt)
  end

  test "recovery enqueues a due receipt left without a job", ctx do
    install_fault!(ctx)
    {_backend, response} = submit(ctx.body)
    assert response.status >= 400
    receipt = evidence!(ctx)
    assert jobs(receipt.id) == []

    assert [[1, true]] ==
             Repo.query!(
               "SELECT recovery_attempts, recovery_due_at > now() FROM webhook_receipts WHERE id=$1::text::uuid",
               [receipt.id]
             ).rows

    drop_fault!(ctx.fault)

    observer = self()
    id = receipt.id

    Repo.query!(
      "UPDATE webhook_receipts SET recovery_due_at = '2000-01-01' WHERE id = $1::text::uuid",
      [id]
    )

    {:ok, tasks} =
      Repo.transaction(fn ->
        Repo.query!("SELECT id FROM webhook_receipts WHERE id = $1::text::uuid FOR UPDATE", [id])
        workers = Enum.map(1..2, fn _ -> Task.async(fn -> sweep(observer, id) end) end)
        assert_receive {:sweeper, first}, 5_000
        assert_receive {:sweeper, second}, 5_000
        assert first != second
        await_blocked([first, second], System.monotonic_time(:millisecond) + 5_000)
        workers
      end)

    assert [{:ok, 0}, {:ok, 1}] == Enum.sort(Task.await_many(tasks, 10_000))
    assert [[_job_id]] = jobs(receipt.id)
    assert_original_evidence!(ctx, receipt)
  end

  test "recovery restores a stale executing job", ctx do
    {_backend, response} = submit(ctx.body)
    assert json_response(response, 202)["data"]["webhook_receipt_id"]
    receipt = evidence!(ctx)
    assert [[job_id]] = jobs(receipt.id)

    Repo.query!(
      "UPDATE oban_jobs SET state = 'executing', attempted_at = $1 WHERE id = $2",
      [DateTime.add(DateTime.utc_now(), -3600, :second), job_id]
    )

    Repo.query!(
      "UPDATE webhook_receipts SET recovery_due_at = $1 WHERE id = $2::text::uuid",
      [DateTime.add(DateTime.utc_now(), -60, :second), receipt.id]
    )

    assert {:ok, _count} =
             Sandbox.unboxed_run(DirectRepo, fn ->
               WebhookRecovery.recover_for_system(receipt_id: receipt.id)
             end)

    assert %{rows: rows} =
             Repo.query!(
               "SELECT id, state FROM oban_jobs WHERE args->>'webhook_receipt_id' = $1 AND state IN ('available', 'scheduled', 'retryable')",
               [receipt.id]
             )

    assert length(rows) == 1
    assert_original_evidence!(ctx, receipt)
  end

  test "concurrent signed redelivery repairs a real payment receipt and applies it once", ctx do
    fixture = payment_fixture!(ctx)
    raw = payment_body(ctx.event, fixture.intent)
    parent = self()
    :ok = StripeAPIStub.setup_default()

    StripeAPIStub.stub_observation(fn conn ->
      send(parent, {:provider_request, conn.method, conn.request_path})
      Plug.Conn.send_resp(conn, 500, "unexpected provider request")
    end)

    install_fault!(ctx)
    {_backend, response} = submit(raw)
    assert response.status >= 400
    receipt = Repo.get_by!(WebhookReceipt, provider_event_id: ctx.event, provider: :stripe)
    assert jobs(receipt.id) == []

    assert [[1, true]] ==
             Repo.query!(
               "SELECT recovery_attempts, recovery_due_at > now() FROM webhook_receipts WHERE id=$1::text::uuid",
               [receipt.id]
             ).rows

    drop_fault!(ctx.fault)
    assert_duplicate_repairs_gap!(%{ctx | body: raw}, receipt)
    assert :ok = run_worker(receipt.id)
    assert :ok = run_worker(receipt.id)
    assert_paid_once!(fixture)

    assert Repo.get_by!(WebhookReceipt, provider_event_id: ctx.event).processing_status ==
             "processed"

    refute_received {:provider_request, "POST", _}
  end

  for boundary <- [
        :claimed,
        :webhook_evidence_recorded,
        :webhook_outcome_applied,
        :webhook_processed
      ] do
    test "death after #{boundary} preserves one application after recovery", ctx do
      crash_and_recover!(ctx, unquote(boundary))
    end
  end

  defp sweep(observer, id) do
    Sandbox.unboxed_run(Repo, fn ->
      send(observer, {:sweeper, backend()})
      WebhookRecovery.recover_for_system(receipt_id: id, limit: 1)
    end)
  end

  defp await_blocked(backends, deadline) do
    case Repo.query!(
           "SELECT count(*) FROM unnest($1::int[]) AS p(pid) WHERE cardinality(pg_blocking_pids(pid)) > 0",
           [backends]
         ).rows do
      [[2]] ->
        :ok

      _ ->
        assert System.monotonic_time(:millisecond) < deadline
        Process.sleep(10)
        await_blocked(backends, deadline)
    end
  end

  defp crash_and_recover!(ctx, boundary) do
    fixture = payment_fixture!(ctx)
    raw = payment_body(ctx.event, fixture.intent)
    parent = self()
    :ok = StripeAPIStub.setup_default()

    StripeAPIStub.stub_observation(fn conn ->
      send(parent, {:provider_request, conn.method, conn.request_path})
      Plug.Conn.send_resp(conn, 500, "unexpected provider request")
    end)

    install_fault!(ctx)
    {_backend, response} = submit(raw)
    assert response.status >= 400
    receipt = Repo.get_by!(WebhookReceipt, provider_event_id: ctx.event, provider: :stripe)
    assert receipt.raw_body == raw
    assert receipt.processing_status == "new"
    receipt_id = receipt.id
    assert jobs(receipt_id) == []
    drop_fault!(ctx.fault)

    Repo.query!("UPDATE webhook_receipts SET recovery_due_at = $1 WHERE id = $2::text::uuid", [
      DateTime.add(DateTime.utc_now(), -60, :second),
      receipt_id
    ])

    assert {:ok, count} = WebhookRecovery.recover_for_system(receipt_id: receipt.id)
    assert count >= 1
    assert [[job_id]] = jobs(receipt_id)

    handler = {__MODULE__, ctx.event, boundary}

    :ok =
      :telemetry.attach(
        handler,
        [:store, :payments, boundary],
        &__MODULE__.barrier/4,
        {self(), ctx.event}
      )

    on_exit(fn -> :telemetry.detach(handler) end)

    {pid, ref} =
      spawn_monitor(fn ->
        Sandbox.unboxed_run(Repo, fn ->
          claim_and_perform(ctx, parent, boundary, job_id, receipt_id)
        end)
      end)

    on_exit(fn -> if Process.alive?(pid), do: Process.exit(pid, :kill) end)
    assert_receive {:committed, ^pid, worker_backend, ^receipt_id}, 10_000
    refute worker_backend == ctx.observer

    if boundary in [:webhook_outcome_applied, :webhook_processed] do
      assert_paid_once!(fixture)
      expected = if boundary == :webhook_processed, do: "processed", else: "processing"
      assert Repo.get!(WebhookReceipt, receipt_id).processing_status == expected
    else
      assert [[0]] ==
               Repo.query!(
                 "SELECT count(*) FROM payment_applications WHERE order_id=$1::text::uuid",
                 [fixture.order.id]
               ).rows

      if boundary == :webhook_evidence_recorded do
        assert [[1]] ==
                 Repo.query!(
                   "SELECT count(*) FROM payment_attempts WHERE payment_intent_id=$1::text::uuid AND provider_event_id=$2",
                   [fixture.intent.id, ctx.event]
                 ).rows
      end
    end

    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    :ok = :telemetry.detach(handler)

    Repo.query!("UPDATE oban_jobs SET attempted_at = now() - interval '1 hour' WHERE id=$1", [
      job_id
    ])

    assert {:ok, _} = WebhookRecovery.recover_for_system(receipt_id: receipt_id, limit: 1)
    assert Repo.get!(Oban.Job, job_id).state == "retryable"
    assert :success = restart_persisted_job(job_id)

    assert %Oban.Job{state: "completed", attempt: 2, completed_at: %DateTime{}} =
             Repo.get!(Oban.Job, job_id)

    assert [[^job_id]] = jobs(receipt_id)
    assert_paid_once!(fixture)
    current = Repo.get!(WebhookReceipt, receipt_id)
    assert current.processing_status == "processed"
    assert current.payload_sha256 == receipt.payload_sha256
    assert current.verified_at == receipt.verified_at
    assert current.provider_event_id == ctx.event
    refute_received {:provider_request, "POST", _}
  end

  defp restart_persisted_job(job_id) do
    # Scope the producer to this fixture so it cannot claim another test's work.
    queue = "jc371_#{job_id}"

    assert %{num_rows: 1} =
             Repo.query!("UPDATE oban_jobs SET queue=$1 WHERE id=$2 AND state='retryable'", [
               queue,
               job_id
             ])

    Task.async(fn ->
      Sandbox.unboxed_run(Repo, fn -> execute_recovered_job(queue, job_id) end)
    end)
    |> Task.await(15_000)
  end

  defp execute_recovered_job(queue, job_id) do
    Sandbox.unboxed_run(DirectRepo, fn ->
      conf = Oban.config()
      query = from j in Oban.Job, where: j.id == ^job_id
      assert {:ok, [%{id: ^job_id}]} = Engine.stage_jobs(conf, query, limit: 1)
      assert {:ok, meta} = Engine.init(conf, queue: queue, limit: 1)

      assert {:ok, {_, [%Oban.Job{id: ^job_id, attempt: 2} = job]}} =
               Engine.fetch_jobs(conf, meta, %{})

      conf |> Executor.new(job, safe: false, ack: true) |> Executor.call() |> Map.fetch!(:state)
    end)
  end

  defp claim_and_perform(ctx, parent, boundary, job_id, receipt_id) do
    assert %{num_rows: 1} =
             Repo.query!(
               "UPDATE oban_jobs SET state = 'executing', attempt = attempt + 1, attempted_at = now() WHERE id = $1 AND state = 'available'",
               [job_id]
             )

    if boundary == :claimed do
      barrier(
        [],
        %{},
        %{provider_event_id: ctx.event, receipt_id: receipt_id},
        {parent, ctx.event}
      )
    end

    perform_receipt(receipt_id)
  end

  def barrier(_, _, %{provider_event_id: event, receipt_id: id}, {parent, event}) do
    send(parent, {:committed, self(), backend(), id})

    receive do
      :release -> :ok
    after
      15_000 -> raise "receipt barrier timed out"
    end
  end

  def barrier(_, _, _, _), do: :ok

  defp assert_duplicate_repairs_gap!(ctx, receipt) do
    handler = {__MODULE__, ctx.event, :redelivery}

    :ok =
      :telemetry.attach(
        handler,
        [:store, :payments, :webhook_received],
        &__MODULE__.barrier/4,
        {self(), ctx.event}
      )

    on_exit(fn -> :telemetry.detach(handler) end)
    tasks = Enum.map(1..2, fn _ -> Task.async(fn -> ingress(ctx.body) end) end)

    on_exit(fn -> Enum.each(tasks, &stop_task/1) end)

    [first, second] = tasks
    receipt_id = receipt.id
    assert_receive {:committed, first_pid, first_backend, ^receipt_id}, 10_000
    assert_receive {:committed, second_pid, second_backend, ^receipt_id}, 10_000
    assert MapSet.new([first_pid, second_pid]) == MapSet.new([first.pid, second.pid])
    assert first_backend != second_backend
    refute first_backend == ctx.observer
    refute second_backend == ctx.observer
    send(first_pid, :release)
    send(second_pid, :release)
    results = Enum.map(tasks, &Task.await(&1, 15_000))
    :ok = :telemetry.detach(handler)

    Enum.each(results, fn {backend, response} ->
      refute backend == ctx.observer
      assert json_response(response, 202)["data"]["webhook_receipt_id"] == receipt.id
    end)

    assert_original_evidence!(ctx, receipt)
    assert [[_job_id]] = jobs(receipt.id)
  end

  defp stop_task(task) do
    if Process.alive?(task.pid), do: Process.exit(task.pid, :kill)
  end

  defp assert_original_evidence!(ctx, receipt) do
    current = evidence!(ctx)
    assert current.id == receipt.id
    assert current.raw_body == receipt.raw_body
    assert current.payload_sha256 == receipt.payload_sha256
    assert current.headers == receipt.headers
    assert current.verified_at == receipt.verified_at
  end

  defp evidence!(ctx) do
    receipt = Repo.get_by!(WebhookReceipt, provider_event_id: ctx.event, provider: :stripe)
    assert receipt.verification_status == "verified"
    assert %DateTime{} = receipt.verified_at
    assert receipt.processing_status == "new"
    assert receipt.payload_sha256 == Base.encode16(:crypto.hash(:sha256, ctx.body), case: :lower)
    assert receipt.raw_body == ctx.body
    receipt
  end

  defp jobs(id) do
    Repo.query!("SELECT id FROM oban_jobs WHERE args->>'webhook_receipt_id' = $1", [id]).rows
  end

  defp submit(raw), do: Task.async(fn -> ingress(raw) end) |> Task.await(15_000)

  defp payment_fixture!(ctx) do
    user = Store.TestFixtures.register_user!(email: "#{ctx.event}@example.test")

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        Repo.query!("DELETE FROM tokens WHERE subject = $1", [
          AshAuthentication.user_to_subject(user)
        ])

        cleanup_payment_fixture!(ctx.event, user.id)
      end)
    end)

    order =
      Order
      |> Ash.Changeset.for_create(:create, %{user_id: user.id})
      |> Ash.create!(domain: Store.Orders, authorize?: false)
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

    intent =
      PaymentIntent
      |> Ash.Changeset.for_create(:create, %{
        order_id: order.id,
        amount_received_minor: 1_000,
        currency: "USD",
        provider: :stripe
      })
      |> Ash.create!(domain: Store.Payments, authorize?: false)
      |> Ash.Changeset.for_update(:submit, %{}, context: %{system?: true})
      |> Ash.update!(domain: Store.Payments, authorize?: false, context: %{system?: true})

    %{order: order, intent: intent}
  end

  defp cleanup_payment_fixture!(event, user_id) do
    order_ids =
      Repo.query!("SELECT id::text FROM orders WHERE user_id = $1::text::uuid", [user_id]).rows
      |> Enum.map(&hd/1)

    Enum.each(order_ids, fn order_id ->
      Repo.query!(
        "DELETE FROM oban_jobs WHERE args->>'order_id' = $1 OR args->>'email_outbox_id' IN (SELECT id::text FROM email_outboxes WHERE order_id = $1::text::uuid)",
        [order_id]
      )

      Enum.each(["email_outboxes", "fulfillment_orders", "payment_applications"], fn table ->
        Repo.query!("DELETE FROM #{table} WHERE order_id = $1::text::uuid", [order_id])
      end)

      Repo.query!(
        "DELETE FROM payment_outcome_certifications WHERE payment_intent_id IN (SELECT id FROM payment_intents WHERE order_id = $1::text::uuid)",
        [order_id]
      )

      Repo.query!(
        "DELETE FROM payment_attempts WHERE payment_intent_id IN (SELECT id FROM payment_intents WHERE order_id = $1::text::uuid)",
        [order_id]
      )

      Repo.query!("DELETE FROM payment_intents WHERE order_id = $1::text::uuid", [order_id])
      Repo.query!("DELETE FROM orders WHERE id = $1::text::uuid", [order_id])
    end)

    Repo.query!(
      "DELETE FROM provider_events WHERE provider = 'stripe' AND provider_event_id = $1",
      [event]
    )

    Repo.query!("DELETE FROM users WHERE id = $1::text::uuid", [user_id])

    assert %{rows: [[0]]} =
             Repo.query!("SELECT count(*) FROM users WHERE id = $1::text::uuid", [user_id])
  end

  defp payment_body(event, intent) do
    Jason.encode!(%{
      id: event,
      created: 1_700_000_000,
      livemode: false,
      type: "payment_intent.succeeded",
      data: %{
        object: %{
          id: intent.provider_payment_id || intent.id,
          amount_received: 1_000,
          currency: "usd",
          livemode: false,
          status: "succeeded",
          metadata: %{local_intent_id: intent.id}
        }
      }
    })
  end

  defp run_worker(receipt_id) do
    Task.async(fn -> Sandbox.unboxed_run(Repo, fn -> perform_receipt(receipt_id) end) end)
    |> Task.await(15_000)
  end

  defp perform_receipt(receipt_id) do
    Sandbox.unboxed_run(DirectRepo, fn ->
      ProcessWebhookReceiptWorker.perform(%Oban.Job{args: %{"webhook_receipt_id" => receipt_id}})
    end)
  end

  defp assert_paid_once!(fixture) do
    assert %{rows: [[order_id, intent_id]]} =
             Repo.query!(
               "SELECT order_id::text, payment_intent_id::text FROM payment_applications WHERE order_id = $1::text::uuid",
               [fixture.order.id]
             )

    assert order_id == fixture.order.id
    assert intent_id == fixture.intent.id
  end

  defp ingress(raw) do
    Sandbox.unboxed_run(Repo, fn ->
      Sandbox.unboxed_run(DirectRepo, fn ->
        conn =
          build_conn()
          |> put_req_header("content-type", "application/json")
          |> put_req_header("stripe-signature", signature(raw))
          |> post("/api/webhooks/stripe", raw)

        {backend(), conn}
      end)
    end)
  end

  defp backend do
    %{rows: [[id]]} = Repo.query!("SELECT pg_backend_pid()")
    id
  end

  defp body(event) do
    Jason.encode!(%{
      id: event,
      type: "payment_intent.succeeded",
      data: %{
        object: %{
          id: Ash.UUIDv7.generate(),
          amount_received: 1000,
          currency: "usd",
          metadata: %{}
        }
      }
    })
  end

  defp signature(body) do
    key =
      Application.fetch_env!(:store, :payments)
      |> Keyword.fetch!(:stripe)
      |> Keyword.fetch!(:webhook_secret)

    timestamp = System.system_time(:second)
    digest = :crypto.mac(:hmac, :sha256, key, "#{timestamp}.#{body}")
    "t=#{timestamp},v1=" <> Base.encode16(digest, case: :lower)
  end

  defp install_fault!(%{fault: name, event: event}) do
    Repo.query!("""
    CREATE FUNCTION public.#{name}() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.worker = 'Store.Workers.ProcessWebhookReceiptWorker' AND EXISTS (
        SELECT 1 FROM webhook_receipts WHERE id::text = NEW.args->>'webhook_receipt_id'
        AND provider = 'stripe' AND provider_event_id = '#{event}'
      ) THEN NEW.max_attempts := 0;
      END IF;
      RETURN NEW;
    END;
    $$;
    """)

    Repo.query!(
      "CREATE TRIGGER #{name} BEFORE INSERT ON oban_jobs FOR EACH ROW EXECUTE FUNCTION public.#{name}()"
    )
  end

  defp drop_fault!(name) do
    Repo.query!("DROP TRIGGER IF EXISTS #{name} ON oban_jobs")
    Repo.query!("DROP FUNCTION IF EXISTS public.#{name}()")

    assert %{rows: [[true]]} =
             Repo.query!("SELECT to_regprocedure($1::text) IS NULL", ["public.#{name}()"])
  end
end
