defmodule Store.Repo.Migrations.LateRenewalClaims do
  use Ecto.Migration

  def change do
    create table(:late_renewal_claims, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")
      add :collection_id, references(:renewal_collection_attempts, type: :uuid), null: false
      add :start_id, references(:late_subscription_starts, type: :uuid), null: false
      add :binding_id, references(:late_subscription_bindings, type: :uuid), null: false
      add :transaction_id, :text, null: false
    end

    create unique_index(:late_renewal_claims, [:collection_id])

    execute(
      """
      CREATE FUNCTION store_guard_late_renewal_claim() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        RAISE EXCEPTION 'Late renewal claim is immutable' USING ERRCODE = '23514';
      END
      $$
      """,
      "DROP FUNCTION store_guard_late_renewal_claim()"
    )

    execute(
      """
      CREATE TRIGGER guard_late_renewal_claim BEFORE UPDATE OR DELETE ON late_renewal_claims
      FOR EACH ROW EXECUTE FUNCTION store_guard_late_renewal_claim()
      """,
      "DROP TRIGGER guard_late_renewal_claim ON late_renewal_claims"
    )
  end
end
