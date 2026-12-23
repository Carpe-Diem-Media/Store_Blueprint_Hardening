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

    assert [[1, 1]] =
             Repo.query!(
               """
               SELECT count(DISTINCT o.id), count(j.id) FROM email_outboxes o
               LEFT JOIN oban_jobs j ON j.args->>'email_outbox_id'=o.id::text
                 AND j.worker='Store.Workers.DeliverEmailOutboxWorker'
               WHERE o.order_id=$1::text::uuid
               """,
               [id]
             ).rows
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

  defp finish_and_replay!(fixture, observer) do
    assert [[job_id]] = jobs(fixture.order.id)
    queue = "jc365_#{job_id}"

    assert %{num_rows: 1} =
             Repo.query!("UPDATE oban_jobs SET queue=$1 WHERE id=$2", [queue, job_id])

    {backend, state} =
      in_process(fn ->
        conf = Oban.config()
        assert {:ok, meta} = Engine.init(conf, queue: queue, limit: 1)
        assert {:ok, {_, [%Job{id: ^job_id} = job]}} = Engine.fetch_jobs(conf, meta, %{})
        conf |> Executor.new(job, safe: false, ack: true) |> Executor.call() |> Map.fetch!(:state)
      end)

    refute backend == observer
    assert state == :success
    assert Repo.get!(Job, job_id).state == "completed"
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
