defmodule StoreWeb.JC371ReceiptHandoffTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Plug.Conn

  alias Ecto.Adapters.SQL.Sandbox
  alias Store.DirectRepo
  alias Store.Payments.WebhookReceipt
  alias Store.Repo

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
      end)
    end)

    %{event: event, fault: fault, observer: observer, body: body(event)}
  end

  test "a rejected insert leaves committed evidence and Stripe redelivery skips the missing job",
       ctx do
    install_fault!(ctx)
    assert {backend, response} = submit(ctx.body)
    refute backend == ctx.observer
    assert response.status >= 400
    receipt = evidence!(ctx)
    assert jobs(receipt.id) == []
    drop_fault!(ctx.fault)
    assert_duplicate_gap!(ctx, receipt)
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
    assert_receive {:committed, ^pid, backend, receipt_id}, 10_000
    refute backend == ctx.observer
    receipt = evidence!(ctx)
    assert receipt.id == receipt_id
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 5_000
    :ok = :telemetry.detach(handler)
    assert jobs(receipt.id) == []
    assert_duplicate_gap!(ctx, receipt)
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

  defp assert_duplicate_gap!(ctx, receipt) do
    {backend, response} = submit(ctx.body)
    refute backend == ctx.observer
    assert json_response(response, 202)["data"]["webhook_receipt_id"] == receipt.id
    assert evidence!(ctx) == receipt
    assert jobs(receipt.id) == []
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
