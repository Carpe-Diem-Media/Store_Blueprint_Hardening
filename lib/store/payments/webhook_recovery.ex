defmodule Store.Payments.WebhookRecovery do
  @moduledoc """
  Reconciles verified receipts with their processing jobs. Ingress and the
  periodic sweep serialize on the receipt, including when no job exists yet.
  """

  alias Store.Payments.{Facade, WebhookReceipt}
  alias Store.Payments.Inputs.WebhookReceiptIngestInput
  alias Store.Repo
  alias Store.Support.Errors.Error
  alias Store.Workers.{ProcessRefundWebhookReceiptWorker, ProcessWebhookReceiptWorker}

  @max_dispatches 5
  @workers "('Store.Workers.ProcessWebhookReceiptWorker','Store.Workers.ProcessRefundWebhookReceiptWorker')"
  @pending """
  r.verification_status = 'verified' AND r.processing_status IN ('new','processing','failed')
  AND r.recovery_exhausted_at IS NULL
  """
  @active """
  EXISTS (SELECT 1 FROM oban_jobs j
          WHERE j.worker IN #{@workers}
            AND j.args->>'webhook_receipt_id' = r.id::text
            AND j.state IN ('available','scheduled','executing','retryable','suspended'))
  """

  def ingest_for_system(%WebhookReceiptIngestInput{} = input, route)
      when route in [:webhook, :callback] do
    # Older Stripe receipts can be keyed by a request key shared by multiple events.
    input = %{
      input
      | ingress_route: Atom.to_string(route),
        idempotency_key: "#{input.provider}:#{input.provider_event_id}"
    }

    with {:ok, %{receipt: receipt} = result} <- existing_or_ingest(input) do
      if receipt.provider == input.provider and
           receipt.provider_event_id == input.provider_event_id and
           receipt.payload_sha256 == input.payload_sha256 and
           receipt.verification_status == "verified" do
        {:ok, result}
      else
        {:error,
         Error.new("PAYMENT_EVENT_UNVERIFIED", "webhook event conflicts with stored evidence")}
      end
    end
  end

  defp existing_or_ingest(input) do
    case Repo.get_by(WebhookReceipt,
           provider: input.provider,
           provider_event_id: input.provider_event_id
         ) do
      nil -> Facade.ingest_webhook_receipt_for_system(input)
      receipt -> {:ok, %{receipt: receipt, duplicate?: true}}
    end
  end

  def enqueue_for_system(%WebhookReceipt{id: id}), do: dispatch(id, :ingress)

  def recover_for_system(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50) |> max(1) |> min(100)
    receipt_id = Keyword.get(opts, :receipt_id)
    _ = rescue_stale_jobs(limit, receipt_id)

    %{rows: ids} =
      Repo.query!(
        """
        SELECT r.id::text FROM webhook_receipts r
        WHERE #{@pending} AND r.recovery_due_at <= timezone('utc', now())
          AND ($2::text IS NULL OR r.id = $2::text::uuid)
          AND NOT #{@active}
        ORDER BY r.recovery_due_at, r.id LIMIT $1
        """,
        [limit, receipt_id]
      )

    count = Enum.count(ids, fn [id] -> match?({:ok, %Oban.Job{}}, dispatch(id, :sweep)) end)
    {:ok, count}
  end

  defp dispatch(id, source) do
    result =
      Repo.transaction(fn ->
        case lock_and_decide(id, source) do
          {:insert, worker} ->
            # These jobs have no Oban uniqueness options. The receipt lock owns
            # deduplication. A rejected insert rolls back only its savepoint,
            # so the retry budget commits even on a database constraint error.
            worker.new(%{"webhook_receipt_id" => id})
            |> Repo.insert(mode: :savepoint)

          decision ->
            decision
        end
      end)

    case result do
      {:ok, {:ok, %Oban.Job{id: job_id} = job}} when is_integer(job_id) -> {:ok, job}
      {:ok, :skip} -> {:ok, :duplicate}
      _ -> unavailable()
    end
  end

  defp lock_and_decide(id, source) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT r.event_type, r.ingress_route, r.recovery_attempts, r.evidence_purged_at IS NOT NULL
        FROM webhook_receipts r WHERE r.id = $1::text::uuid AND #{@pending}
          AND ($2 OR r.recovery_due_at <= timezone('utc', now()))
        FOR UPDATE
        """,
        [id, source == :ingress]
      )

    # A separate statement sees jobs committed while this transaction waited for the lock.
    case rows do
      [] ->
        :skip

      [[type, route, attempts, purged]] ->
        cond do
          active?(id) ->
            :skip

          purged or attempts >= @max_dispatches ->
            _ =
              Repo.query!(
                "UPDATE webhook_receipts SET recovery_exhausted_at = timezone('utc', now()) WHERE id = $1::text::uuid",
                [id]
              )

            :exhausted

          true ->
            _ = record_attempt(id, attempts)
            {:insert, worker(route, type)}
        end
    end
  end

  defp active?(id) do
    Repo.query!("SELECT #{@active} FROM webhook_receipts r WHERE r.id = $1::text::uuid", [id]).rows ==
      [[true]]
  end

  defp record_attempt(id, attempts) do
    Repo.query!(
      """
      UPDATE webhook_receipts r SET recovery_attempts = recovery_attempts + 1,
        recovery_due_at = timezone('utc', now()) + interval '1 minute' * (1 << recovery_attempts)
      WHERE id = $1::text::uuid AND recovery_attempts = $2 AND #{@pending}
      """,
      [id, attempts]
    )
  end

  defp worker("webhook", "refund." <> _), do: ProcessRefundWebhookReceiptWorker
  defp worker("webhook", "charge.refunded"), do: ProcessRefundWebhookReceiptWorker
  defp worker(_, _), do: ProcessWebhookReceiptWorker

  defp unavailable,
    do: {:error, Error.new("PAYMENT_PROCESSING_FAILED", "webhook processing job unavailable")}

  # Only reclaim this pair of workers. Keep the attempt count and let the
  # normal receipt sweep reconcile exhausted or pruned jobs.
  defp rescue_stale_jobs(limit, receipt_id) do
    Repo.query!(
      """
      WITH stale AS (
        SELECT id FROM oban_jobs WHERE worker IN #{@workers} AND state = 'executing'
          AND ($2::text IS NULL OR args->>'webhook_receipt_id' = $2::text)
          AND attempted_at < timezone('utc', now()) - interval '15 minutes'
        ORDER BY attempted_at, id LIMIT $1 FOR UPDATE SKIP LOCKED
      )
      UPDATE oban_jobs j SET
        state = CASE WHEN attempt < max_attempts THEN 'retryable' ELSE 'discarded' END::oban_job_state,
        scheduled_at = timezone('utc', now()),
        discarded_at = CASE WHEN attempt >= max_attempts THEN timezone('utc', now()) END
      FROM stale WHERE stale.id = j.id
      """,
      [limit, receipt_id]
    )
  end
end
