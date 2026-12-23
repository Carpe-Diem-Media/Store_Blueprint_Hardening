defmodule Store.Repo.Migrations.WebhookReceiptRecovery do
  use Ecto.Migration

  def change do
    alter table(:webhook_receipts) do
      add :ingress_route, :text, null: false, default: "webhook"

      add :recovery_due_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('utc', now())")

      add :recovery_attempts, :integer, null: false, default: 0
      add :recovery_exhausted_at, :utc_datetime_usec
    end

    create index(:webhook_receipts, [:recovery_due_at, :id],
             name: :webhook_receipts_due_recovery,
             where:
               "verification_status = 'verified' AND processing_status IN ('new','processing','failed') AND recovery_exhausted_at IS NULL"
           )

    create index(:oban_jobs, ["(args->>'webhook_receipt_id')", :state],
             name: :oban_webhook_receipt_work,
             where:
               "worker IN ('Store.Workers.ProcessWebhookReceiptWorker','Store.Workers.ProcessRefundWebhookReceiptWorker')"
           )
  end
end
