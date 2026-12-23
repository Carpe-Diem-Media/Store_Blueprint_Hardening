defmodule Store.Repo.Migrations.PaidHandoffs do
  use Ecto.Migration

  def change do
    create table(:paid_handoffs, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")

      add :payment_application_id,
          references(:payment_applications, type: :uuid, on_delete: :delete_all), null: false

      add :kind, :text, null: false
      add :attempts, :integer, null: false, default: 0

      add :next_attempt_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('utc', now())")

      add :dispatched_at, :utc_datetime_usec
      add :exhausted_at, :utc_datetime_usec
    end

    create unique_index(:paid_handoffs, [:payment_application_id, :kind])

    create constraint(:paid_handoffs, :paid_handoffs_kind,
             check: "kind IN ('subscription', 'fulfillment', 'receipt')"
           )

    create index(:paid_handoffs, [:next_attempt_at, :id],
             where: "dispatched_at IS NULL AND exhausted_at IS NULL"
           )
  end
end
