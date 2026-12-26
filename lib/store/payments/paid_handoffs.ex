defmodule Store.Payments.PaidHandoffs do
  @moduledoc """
  Records required post-payment work with the payment application. A handoff
  completes when the job commits, not when the downstream worker finishes.
  """
  require Logger

  alias Store.Repo
  alias Store.Subscriptions.Facade, as: Subscriptions
  alias Store.Support.AshNotifications
  alias Store.Workers.{EnsureFulfillmentForPaidOrderWorker, EnsureSubscriptionsForPaidOrderWorker}

  @max_attempts 6
  @due "h.dispatched_at IS NULL AND h.exhausted_at IS NULL AND h.next_attempt_at <= timezone('utc', now())"

  def record_for_system(%{applied?: false}, _lookup), do: :ok

  def record_for_system(%{applied?: true, order: order, payment_intent: intent}, lookup) do
    # Freeze routing while the paid order and payment intent are locked.
    with {:ok, fulfillment?} <- fulfillment_required?(order),
         {:ok, subscription?} <- subscription_required?(order.id, lookup) do
      kinds =
        for {kind, true} <- [
              {"fulfillment", fulfillment?},
              {"subscription", subscription?},
              {"receipt", is_binary(order.user_id)}
            ],
            do: kind

      %{num_rows: count} =
        Repo.query!(
          """
          INSERT INTO paid_handoffs (payment_application_id, kind)
          SELECT a.id, k.kind FROM payment_applications a CROSS JOIN unnest($3::text[]) AS k(kind)
          WHERE a.order_id=$1::text::uuid AND a.payment_intent_id=$2::text::uuid
          """,
          [order.id, intent.id, kinds]
        )

      true = count == length(kinds)
      :ok
    end
  end

  defp fulfillment_required?(%{billing_country_code: country}) when is_binary(country),
    do: {:ok, false}

  defp fulfillment_required?(order) do
    with {:ok, only?} <- Subscriptions.order_is_subscription_only_for_system(order.id),
         do: {:ok, not only?}
  end

  defp subscription_required?(id, :none),
    do: Subscriptions.order_has_subscription_lines_for_system(id)

  defp subscription_required?(_, :scheduled_replacement), do: {:ok, false}
  defp subscription_required?(_, {:ok, _}), do: {:ok, false}

  def dispatch_after_commit(%{applied?: false}), do: :ok

  def dispatch_after_commit(%{applied?: true, order: order, payment_intent: intent}) do
    :telemetry.execute([:store, :payments, :paid_handoffs_committed], %{count: 1}, %{
      order_id: order.id,
      payment_intent_id: intent.id
    })

    {:ok, _} = recover_for_system(order_id: order.id)
    :ok
  end

  def recover_for_system(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50) |> max(1) |> min(100)

    %{rows: rows} = due_handoffs(Keyword.get(opts, :order_id), limit)
    {:ok, Enum.count(rows, &dispatch/1)}
  end

  # As in Oban Basic rescue, keep the original job, arguments and attempt budget.
  # Only the periodic sweep runs this query. Checkout dispatch stays order-local.
  def rescue_stale_for_system(opts \\ []) do
    limit = Keyword.get(opts, :limit, 50) |> max(1) |> min(100)

    result =
      Repo.query!(
        """
        WITH stale AS (
          SELECT j.id FROM oban_jobs j
          WHERE j.state = 'executing'
            AND j.attempted_at < timezone('utc', now()) - interval '15 minutes'
            AND (
              (j.worker IN ('Store.Workers.EnsureFulfillmentForPaidOrderWorker',
                            'Store.Workers.EnsureSubscriptionsForPaidOrderWorker',
                            'Store.Digital.Workers.IssueGrantsForPaidOrderWorker',
                            'Store.Workers.ReconcilePaidSubscriptionRenewalWorker')
               AND ($2::text IS NULL OR j.args->>'order_id' = $2))
              OR (j.worker = 'Store.Workers.DeliverEmailOutboxWorker' AND EXISTS (
                SELECT 1 FROM email_outboxes o
                JOIN payment_applications a ON a.order_id = o.order_id
                JOIN paid_handoffs h ON h.payment_application_id = a.id
                WHERE h.kind = 'receipt' AND h.dispatched_at IS NOT NULL
                  AND (o.state <> 'processing' OR
                       o.processing_started_at < timezone('utc', now()) - interval '15 minutes')
                  AND o.id = (j.args->>'email_outbox_id')::uuid AND o.template_kind = 'order_receipt'
                  AND ($2::text IS NULL OR o.order_id = $2::text::uuid)
              ))
            )
          ORDER BY j.attempted_at, j.id LIMIT $1 FOR UPDATE OF j SKIP LOCKED
        )
        UPDATE oban_jobs j SET
          state = CASE WHEN attempt < max_attempts THEN 'available' ELSE 'discarded' END::oban_job_state,
          discarded_at = CASE WHEN attempt >= max_attempts THEN timezone('utc',now()) END
        FROM stale WHERE j.id = stale.id
        RETURNING j.id, j.state::text
        """,
        [limit, Keyword.get(opts, :order_id)]
      )

    for [id, "discarded"] <- result.rows do
      Logger.warning("Paid order worker exhausted job_id=#{id}")
    end

    {:ok, result.num_rows}
  end

  defp due_handoffs(nil, limit) do
    Repo.query!(
      """
      SELECT h.id::text, h.attempts FROM paid_handoffs h
      WHERE #{@due} ORDER BY h.next_attempt_at, h.id LIMIT $1
      """,
      [limit]
    )
  end

  defp due_handoffs(order_id, limit) do
    Repo.query!(
      """
      SELECT h.id::text, h.attempts FROM paid_handoffs h
      WHERE h.payment_application_id = (
        SELECT id FROM payment_applications WHERE order_id=$1::text::uuid
      ) AND #{@due}
      ORDER BY h.next_attempt_at, h.id LIMIT $2
      """,
      [order_id, limit]
    )
  end

  defp dispatch([id, attempts]) do
    case Repo.transaction(fn -> dispatch_locked(id, attempts) end) do
      {:ok, :skipped} ->
        false

      {:ok, {:dispatched, notifications}} ->
        :ok =
          AshNotifications.notify_post_commit(notifications,
            context: %{flow: :paid_handoff, handoff_id: id}
          )

        true

      {:error, _} ->
        record_failure(id, attempts)
        false
    end
  end

  defp dispatch_locked(id, attempts) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT h.kind, a.order_id::text
        FROM paid_handoffs h JOIN payment_applications a ON a.id=h.payment_application_id
        WHERE h.id=$1::text::uuid AND h.attempts=$2 AND #{@due}
        FOR UPDATE OF h SKIP LOCKED
        """,
        [id, attempts]
      )

    case rows do
      [] ->
        :skipped

      [[kind, order_id]] ->
        case enqueue(kind, order_id) do
          {:ok, notifications} ->
            %{num_rows: 1} =
              Repo.query!(
                "UPDATE paid_handoffs SET dispatched_at=timezone('utc',now()), attempts=attempts+1 WHERE id=$1::text::uuid",
                [id]
              )

            {:dispatched, notifications}

          :error ->
            Repo.rollback(:enqueue_failed)
        end
    end
  end

  defp enqueue("receipt", order_id) do
    case Store.Comms.enqueue_order_receipt_for_system(order_id, transactional?: true) do
      {:ok, _, notifications} -> {:ok, notifications}
      {:error, _} -> :error
    end
  end

  defp enqueue(kind, order_id) do
    worker =
      case kind do
        "fulfillment" -> EnsureFulfillmentForPaidOrderWorker
        "subscription" -> EnsureSubscriptionsForPaidOrderWorker
      end

    multi = Oban.insert(Ecto.Multi.new(), :job, worker.new(%{"order_id" => order_id}))

    case Repo.transaction(multi) do
      {:ok, %{job: %Oban.Job{id: id}}} when is_integer(id) -> {:ok, []}
      _ -> :error
    end
  end

  # The insert transaction has rolled back. Never overwrite another dispatcher's progress.
  defp record_failure(id, attempts) do
    result =
      Repo.query!(
        """
        UPDATE paid_handoffs h SET attempts=attempts+1,
          next_attempt_at=timezone('utc',now()) + interval '1 minute' * (1 << attempts),
          exhausted_at=CASE WHEN attempts+1 >= $3 THEN timezone('utc',now()) END
        WHERE h.id=$1::text::uuid AND h.attempts=$2 AND #{@due}
        """,
        [id, attempts, @max_attempts]
      )

    if result.num_rows == 1 do
      Logger.warning(
        "Paid handoff failed id=#{id} attempt=#{attempts + 1} exhausted=#{attempts + 1 >= @max_attempts}"
      )
    end
  end
end
