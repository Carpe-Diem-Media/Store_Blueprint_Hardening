defmodule Store.Payments.WebhookRecoveryTest do
  use Store.DataCase, async: false

  alias Store.Payments.Inputs.WebhookReceiptIngestInput
  alias Store.Payments.WebhookRecovery
  alias Store.Repo

  test "bounded batches skip active, processed and unverified receipts and keep original routing" do
    active = receipt()
    {:ok, job} = WebhookRecovery.enqueue_for_system(active)
    set_fields(active, "recovery_due_at = '2000-01-01'")
    done = receipt()
    set_fields(done, "processing_status = 'processed'")
    invalid = receipt()
    set_fields(invalid, "verification_status = 'rejected'")
    refund = receipt(:webhook, "refund.updated")
    callback = receipt(:callback, "refund.updated")
    later = receipt()
    set_fields(later, "recovery_due_at = '2001-01-01'")
    assert {:ok, 2} = WebhookRecovery.recover_for_system(limit: 2)
    assert [[_, "Store.Workers.ProcessRefundWebhookReceiptWorker", "available"]] = jobs(refund)
    assert [[_, "Store.Workers.ProcessWebhookReceiptWorker", "available"]] = jobs(callback)
    assert [] == jobs(later)
    assert {:ok, 1} = WebhookRecovery.recover_for_system(limit: 1)
    assert [[_, _, "available"]] = jobs(later)
    assert [[job.id, job.worker, "available"]] == jobs(active)
    assert [] == jobs(done)
    assert [] == jobs(invalid)
  end

  test "purged evidence and spent dispatch budgets escalate without replacing jobs" do
    purged = receipt()
    set_fields(purged, "evidence_purged_at = now(), raw_body = '[purged]', headers = '{}'")
    exhausted = receipt()
    set_fields(exhausted, "recovery_attempts = 5")
    assert {:ok, 0} = WebhookRecovery.recover_for_system(limit: 2)

    for row <- [purged, exhausted] do
      assert [[true]] =
               Repo.query!(
                 "SELECT recovery_exhausted_at IS NOT NULL FROM webhook_receipts WHERE id=$1::text::uuid",
                 [row.id]
               ).rows

      assert [] == jobs(row)
      assert {:ok, :duplicate} = WebhookRecovery.enqueue_for_system(row)
    end
  end

  test "stale claims retain their attempt budget and spent jobs stop executing" do
    for attempt <- [1, 10] do
      row = receipt()
      {:ok, job} = WebhookRecovery.enqueue_for_system(row)

      Repo.query!(
        "UPDATE oban_jobs SET state='executing', attempted_at=now()-interval '1 hour', attempt=$2 WHERE id=$1",
        [job.id, attempt]
      )

      WebhookRecovery.recover_for_system(limit: 1)
      expected = if attempt == 1, do: "retryable", else: "discarded"
      assert [[job.id, job.worker, expected]] == jobs(row)
      assert Repo.get!(Oban.Job, job.id).attempt == attempt
    end
  end

  defp receipt(route \\ :webhook, type \\ "payment_intent.succeeded") do
    event = "evt_" <> Ash.UUIDv7.generate()
    body = Jason.encode!(%{id: event, type: type})

    {:ok, input} =
      WebhookReceiptIngestInput.new(%{
        provider: :stripe,
        provider_event_id: event,
        event_type: type,
        headers: %{},
        raw_body: body,
        payload_sha256: Base.encode16(:crypto.hash(:sha256, body), case: :lower),
        verification_status: "verified",
        verified_at: DateTime.utc_now()
      })

    {:ok, %{receipt: row}} = WebhookRecovery.ingest_for_system(input, route)
    set_fields(row, "recovery_due_at = '2000-01-01'")
    row
  end

  defp set_fields(row, clause),
    do: Repo.query!("UPDATE webhook_receipts SET #{clause} WHERE id=$1::text::uuid", [row.id])

  defp jobs(row),
    do:
      Repo.query!(
        "SELECT id, worker, state::text FROM oban_jobs WHERE args->>'webhook_receipt_id'=$1",
        [row.id]
      ).rows
end
