defmodule Store.Repo.Migrations.LateDigitalApproval do
  use Ecto.Migration

  def change do
    alter table(:late_checkout_allocations) do
      add :digital_approval, :map
    end
  end
end
