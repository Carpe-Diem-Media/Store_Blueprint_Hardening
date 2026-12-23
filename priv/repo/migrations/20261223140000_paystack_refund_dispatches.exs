defmodule Store.Repo.Migrations.PaystackRefundDispatches do
  use Ecto.Migration

  def change do
    create table(:paystack_refund_dispatches, primary_key: false) do
      add :refund_id, references(:refunds, type: :uuid), primary_key: true
      add :transaction_id, :bigint, null: false
      add :integration_id, :bigint, null: false
      add :amount_minor, :bigint, null: false
      add :attempts, :integer, null: false, default: 0

      add :next_attempt_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('utc', now())")

      add :completed_at, :utc_datetime_usec
    end

    create index(:paystack_refund_dispatches, [:next_attempt_at, :refund_id],
             where: "completed_at IS NULL AND attempts < 10"
           )
  end
end
