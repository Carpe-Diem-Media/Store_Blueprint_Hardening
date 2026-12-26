defmodule Store.Repo.Migrations.LateSubscriptionActivation do
  use Ecto.Migration

  def change do
    alter table(:late_subscription_starts) do
      add :retry_at, :utc_datetime_usec
      add :activated_at, :utc_datetime_usec
      add :review_reason, :text
    end

    create constraint(:late_subscription_starts, :late_start_outcome,
             check:
               "activated_at IS NULL OR (activated_at >= starts_at AND review_reason IS NULL)"
           )

    create index(:late_subscription_starts, ["COALESCE(retry_at, starts_at)", :id],
             name: :late_subscription_starts_pending,
             where: "activated_at IS NULL AND review_reason IS NULL"
           )
  end
end
