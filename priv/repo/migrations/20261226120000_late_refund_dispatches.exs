defmodule Store.Repo.Migrations.LateRefundDispatches do
  use Ecto.Migration

  def change do
    create table(:late_refund_dispatches, primary_key: false) do
      add :reservation_id,
          references(:late_refund_reservations, type: :uuid, on_delete: :restrict),
          primary_key: true

      add :integration_id, :bigint, null: false
      add :transaction_id, :text, null: false
      add :amount_minor, :bigint, null: false
      add :attempts, :integer, null: false, default: 0

      add :next_attempt_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('utc', now())")

      add :provider_refund_id, :text
      add :status, :text, null: false, default: "pending"
      add :completed_at, :utc_datetime_usec
      add :adjustment_minor, :bigint
    end

    create unique_index(:late_refund_dispatches, [:integration_id, :provider_refund_id],
             name: :late_refund_provider_identity
           )

    create index(:late_refund_dispatches, [:integration_id, :next_attempt_at, :reservation_id],
             name: :late_refund_due,
             where: "status = 'pending' AND attempts < 10"
           )

    create constraint(:late_refund_dispatches, :late_refund_dispatch_valid,
             check: """
             integration_id > 0 AND amount_minor > 0 AND transaction_id ~ '^[1-9][0-9]*$'
             AND attempts BETWEEN 0 AND 10
             AND (provider_refund_id IS NULL OR provider_refund_id ~ '^[1-9][0-9]*$')
             AND ((status = 'pending' AND completed_at IS NULL AND adjustment_minor IS NULL)
               OR (attempts > 0 AND completed_at IS NOT NULL AND provider_refund_id IS NOT NULL
                   AND adjustment_minor IS NOT NULL AND
                   ((status = 'failed' AND adjustment_minor = 0)
                    OR (status = 'processed' AND adjustment_minor = -amount_minor))))
             """
           )
  end
end
