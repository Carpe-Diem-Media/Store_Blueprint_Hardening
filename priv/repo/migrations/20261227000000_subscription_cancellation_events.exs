defmodule Store.Repo.Migrations.SubscriptionCancellationEvents do
  use Ecto.Migration

  def change do
    create table(:subscription_cancellation_events, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")

      add :subscription_id, references(:subscriptions, type: :uuid, on_delete: :delete_all),
        null: false

      add :aggregate_version, :bigint, null: false
      add :event, :text, null: false
      add :boundary_at, :utc_datetime_usec
      add :renewal_attempt_id, :uuid

      add :inserted_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
    end

    create unique_index(:subscription_cancellation_events, [:subscription_id, :aggregate_version],
             name: :subscription_cancellation_events_version_index
           )

    create constraint(
             :subscription_cancellation_events,
             :subscription_cancellation_events_kind_check,
             check: "event IN ('scheduled', 'rescinded', 'terminated')"
           )

    execute(
      """
      CREATE FUNCTION store_guard_subscription_cancellation_event() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'DELETE' AND NOT EXISTS (SELECT 1 FROM subscriptions WHERE id = OLD.subscription_id) THEN
          RETURN OLD;
        END IF;
        RAISE EXCEPTION 'Subscription cancellation event is immutable' USING ERRCODE = '23514';
      END
      $$
      """,
      "DROP FUNCTION store_guard_subscription_cancellation_event()"
    )

    execute(
      """
      CREATE TRIGGER guard_subscription_cancellation_event BEFORE UPDATE OR DELETE ON subscription_cancellation_events
      FOR EACH ROW EXECUTE FUNCTION store_guard_subscription_cancellation_event()
      """,
      "DROP TRIGGER guard_subscription_cancellation_event ON subscription_cancellation_events"
    )
  end
end
