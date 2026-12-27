defmodule Store.Subscriptions.Jc247CAcceptanceMatrixTest do
  use Store.DataCase, async: false
  use Oban.Testing, repo: Store.DirectRepo

  import Ash.Expr
  require Ash.Query

  alias Store.Comms.EmailOutbox
  alias Store.Entitlements.EntitlementGrant
  alias Store.Repo
  alias Store.Subscriptions.AccessEffect
  alias Store.Subscriptions.Facade
  alias Store.Subscriptions.Inputs.EstablishAccessEffectInput
  alias Store.Subscriptions.RenewalAttempt
  alias Store.Subscriptions.Subscription
  alias Store.SubscriptionsFixtures
  alias Store.TestFixtures

  test "remove-immediately cancels active with exact F2 convergence",
    do: assert_remove_immediately!(:active)

  test "remove-immediately cancels past_due with dunning history and exact F2 convergence",
    do: assert_remove_immediately!(:past_due)

  test "remove-immediately cancels suspended with dunning history and exact F2 convergence",
    do: assert_remove_immediately!(:suspended)

  test "keep-until-period-end pair target converges through the funded end for active",
    do: assert_keep_pair!(:active)

  test "keep-until-period-end pair target converges through the funded end for past_due",
    do: assert_keep_pair!(:past_due)

  test "keep-until-period-end pair target converges through the funded end for suspended",
    do: assert_keep_pair!(:suspended)

  test "keep-until-period-end preserves the accepted nil/nil target for active",
    do: assert_keep_nil_nil!(:active)

  test "keep-until-period-end preserves the accepted nil/nil target for past_due",
    do: assert_keep_nil_nil!(:past_due)

  test "keep-until-period-end preserves the accepted nil/nil target for suspended",
    do: assert_keep_nil_nil!(:suspended)

  test "keep policy outside the funded interval uses exact F2 convergence" do
    fixture =
      create_cancel_fixture!("keep_outside", :active, :keep_until_period_end,
        interval_unit: :day,
        interval_count: 1,
        started_at: DateTime.add(DateTime.utc_now(), -10 * 86_400, :second)
      )

    _grant = issue_source_grant!(fixture)
    assert DateTime.compare(fixture.source.current_period_end_at, DateTime.utc_now()) == :lt

    assert {:ok, canceled} = cancel(fixture, :user)
    assert [effect] = access_effects!(canceled.id)
    assert effect.status == :applied
    assert effect.disposition == :non_effective
    assert effect.entitlement_kind == nil
    assert effect.entitlement_scope_key == nil
    assert effect.valid_from_at == nil
    assert effect.valid_until_at == nil
    assert effect.plan_revision_id == fixture.revision.id

    assert [%EntitlementGrant{status: :revoked, revoked_reason: "canceled_now"}] =
             grants_for_source!(canceled.id)
  end

  test "pending is rejected without changing the source or establishing a policy effect" do
    fixture = create_cancel_fixture!("pending", :active, :remove_immediately)

    Repo.query!("UPDATE subscriptions SET status = 'pending' WHERE id = $1", [
      Ecto.UUID.dump!(fixture.source.id)
    ])

    assert {:error, _reason} = cancel(fixture, :user)
    assert fetch_subscription!(fixture.source.id).status == :pending
    assert access_effects!(fixture.source.id) == []
    assert grants_for_source!(fixture.source.id) == []
  end

  test "cancel-now replay leaves the source version and policy effect unchanged" do
    fixture = create_cancel_fixture!("replay", :active, :remove_immediately)
    assert {:ok, canceled} = cancel(fixture, :user)
    effects = access_effects!(canceled.id)

    assert {:ok, replayed} = cancel(fixture, :user)
    assert replayed.status == :canceled
    assert replayed.aggregate_version == canceled.aggregate_version
    assert access_effects!(canceled.id) == effects
  end

  test "schedule and rescind intent replays preserve the current access target" do
    fixture = create_cancel_fixture!("schedule_neutrality", :active, :remove_immediately)
    grant = issue_source_grant!(fixture)

    assert access_effects!(fixture.source.id) == []

    assert {:ok, scheduled} =
             Facade.cancel_subscription_for_user(
               fixture.customer,
               fixture.subscription_id,
               :period_end
             )

    assert scheduled.status == :active
    assert scheduled.current_plan_revision_id == fixture.revision.id
    assert scheduled.current_period_start_at == fixture.source.current_period_start_at
    assert scheduled.current_period_end_at == fixture.source.current_period_end_at
    assert scheduled.cancel_at_period_end
    assert access_effects!(scheduled.id) == []
    assert_active_grant_unchanged!(grant)

    assert {:ok, scheduled_replay} =
             Facade.cancel_subscription_for_user(
               fixture.customer,
               fixture.subscription_id,
               :period_end
             )

    assert scheduled_replay.status == :active
    assert scheduled_replay.current_plan_revision_id == fixture.revision.id
    assert scheduled_replay.cancel_at_period_end
    assert access_effects!(scheduled_replay.id) == []
    assert_active_grant_unchanged!(grant)

    assert {:ok, rescinded} =
             Facade.rescind_cancellation_for_user(
               fixture.customer,
               fixture.subscription_id,
               scheduled.aggregate_version
             )

    assert rescinded.status == :active
    assert rescinded.current_plan_revision_id == fixture.revision.id
    refute rescinded.cancel_at_period_end
    assert access_effects!(rescinded.id) == []
    assert_active_grant_unchanged!(grant)

    assert {:error, _reason} =
             Facade.rescind_cancellation_for_user(
               fixture.customer,
               fixture.subscription_id,
               scheduled.aggregate_version
             )

    assert fetch_subscription!(rescinded.id).status == :active
    assert access_effects!(rescinded.id) == []
    assert_active_grant_unchanged!(grant)
  end

  test "schedule history and pinned rescission distinguish replacement at the same boundary" do
    fixture = create_cancel_fixture!("schedule_history", :active, :remove_immediately)
    id = fixture.subscription_id
    actor = fixture.customer

    assert {:ok, first} = Facade.cancel_subscription_for_user(actor, id, :period_end)
    assert {:ok, version_a} = Facade.cancellation_instruction_version_for_user(actor, id)
    other = SubscriptionsFixtures.create_customer!("other_schedule_owner")
    assert {:error, _} = Facade.cancellation_instruction_version_for_user(other, id)
    assert {:error, _} = Facade.rescind_cancellation_for_user(other, id, version_a)
    assert {:ok, _} = Facade.rescind_cancellation_for_user(actor, id, version_a)
    assert {:error, _} = Facade.rescind_cancellation_for_user(actor, id, version_a)
    assert {:ok, second} = Facade.cancel_subscription_for_user(actor, id, :period_end)
    assert first.cancel_at_period_end_at == second.cancel_at_period_end_at
    assert {:ok, version_b} = Facade.cancellation_instruction_version_for_user(actor, id)
    refute version_a == version_b

    assert {:error, %{code: "STALE_RECORD"}} =
             Facade.rescind_cancellation_for_user(actor, id, version_a)

    assert {:error, %{code: "VALIDATION_ERROR"}} =
             Facade.cancel_subscription_for_user(actor, id, :rescind_period_end)

    assert fetch_subscription!(id).cancel_at_period_end

    {:ok, uuid} = Ecto.UUID.dump(id)

    for statement <- [
          "UPDATE subscription_cancellation_events SET event = 'terminated' WHERE subscription_id = $1",
          "DELETE FROM subscription_cancellation_events WHERE subscription_id = $1"
        ] do
      assert {:error, %Postgrex.Error{postgres: %{code: :check_violation}}} =
               Repo.query(statement, [uuid], mode: :savepoint)
    end

    assert %{rows: [["scheduled"], ["rescinded"], ["scheduled"]]} =
             Repo.query!(
               "SELECT event FROM subscription_cancellation_events WHERE subscription_id = $1 ORDER BY aggregate_version",
               [uuid]
             )
  end

  test "a pre-history pending cancellation can be rescinded without inventing its schedule" do
    fixture = create_cancel_fixture!("legacy_schedule", :active, :remove_immediately)
    id = Ecto.UUID.dump!(fixture.subscription_id)

    Repo.query!(
      "UPDATE subscriptions SET cancel_at_period_end = true, cancel_at_period_end_at = current_period_end_at WHERE id = $1",
      [id]
    )

    assert {:ok, 0} =
             Facade.cancellation_instruction_version_for_user(
               fixture.customer,
               fixture.subscription_id
             )

    assert {:ok, _} =
             Facade.rescind_cancellation_for_user(fixture.customer, fixture.subscription_id, 0)

    assert %{rows: [["rescinded"]]} =
             Repo.query!(
               "SELECT event FROM subscription_cancellation_events WHERE subscription_id = $1",
               [id]
             )
  end

  test "stale rescission cannot withdraw a replacement schedule with the same boundary" do
    fixture = create_cancel_fixture!("stale_schedule", :active, :remove_immediately)
    id = fixture.subscription_id
    actor = fixture.customer
    assert {:ok, first} = Facade.cancel_subscription_for_user(actor, id, :period_end)
    owner = self()
    handler = {__MODULE__, make_ref()}

    task =
      Task.async(fn ->
        pid = self()

        :ok =
          :telemetry.attach(
            handler,
            [:store, :subscriptions, :contract_change, :before_persist],
            fn _, _, metadata, _ ->
              if self() == pid and metadata.subscription_id == id and
                   metadata.intent_kind == :materialized do
                send(owner, :rescission_paused)

                receive do
                  :resume_rescission -> :ok
                after
                  10_000 -> raise "rescission barrier timed out"
                end
              end
            end,
            nil
          )

        try do
          Facade.rescind_cancellation_for_user(actor, id, first.aggregate_version)
        after
          :telemetry.detach(handler)
        end
      end)

    assert_receive :rescission_paused, 10_000
    assert {:ok, _} = Facade.rescind_cancellation_for_user(actor, id, first.aggregate_version)
    assert {:ok, replacement} = Facade.cancel_subscription_for_user(actor, id, :period_end)
    assert replacement.cancel_at_period_end_at == first.cancel_at_period_end_at
    send(task.pid, :resume_rescission)
    assert {:error, %{code: "STALE_RECORD"}} = Task.await(task, 10_000)
    assert fetch_subscription!(id).cancel_at_period_end
  end

  test "terminal cancellation is recorded after its schedule" do
    fixture = create_cancel_fixture!("terminal_history", :active, :remove_immediately)

    assert {:ok, scheduled} =
             Facade.cancel_subscription_for_user(
               fixture.customer,
               fixture.subscription_id,
               :period_end
             )

    assert {:ok, %{canceled_count: 1}} =
             Facade.run_due_scheduled_cancellations_for_system(
               now: DateTime.add(scheduled.cancel_at_period_end_at, 1, :microsecond)
             )

    assert {:error, _} =
             Facade.rescind_cancellation_for_user(
               fixture.customer,
               fixture.subscription_id,
               scheduled.aggregate_version
             )

    {:ok, uuid} = Ecto.UUID.dump(fixture.subscription_id)

    assert %{rows: [["scheduled"], ["terminated"]]} =
             Repo.query!(
               "SELECT event FROM subscription_cancellation_events WHERE subscription_id = $1 ORDER BY aggregate_version",
               [uuid]
             )
  end

  test "funded non-membership suppresses email after mutable Plan changes to membership" do
    fixture =
      create_cancel_fixture!("immutable_email", :active, :remove_immediately,
        entitlement_kind: nil,
        entitlement_scope_key: nil
      )

    grant =
      issue_source_grant!(fixture,
        kind: :digital_library,
        scope_key: "library:funded"
      )

    assert grant.status == :active
    assert fixture.revision.entitlement_kind == nil
    assert fixture.revision.entitlement_scope_key == nil

    update_plan!(fixture.plan, %{
      entitlement_kind: :membership_access,
      entitlement_scope_key: "membership:mutable"
    })

    assert {:ok, canceled} = cancel(fixture, :user)
    assert [effect] = access_effects!(canceled.id)
    assert effect.disposition == :non_effective
    assert effect.status == :applied
    assert effect.plan_revision_id == fixture.revision.id

    assert %EntitlementGrant{status: :revoked, revoked_reason: "canceled_now"} =
             fetch_grant!(grant.id)

    assert access_ended_count(canceled.id) == 0
  end

  test "F2 noop never queues a new access-ended message",
    do: assert_f2_email_suppressed!(:noop)

  test "F2 superseded never queues a new access-ended message",
    do: assert_f2_email_suppressed!(:superseded)

  test "F2 error never queues a new access-ended message",
    do: assert_f2_email_suppressed!(:error)

  test "F2 applied_projection_pending still permits the membership email" do
    fixture = create_cancel_fixture!("email_projection_pending", :active, :remove_immediately)
    _grant = issue_source_grant!(fixture)
    constraint = add_projection_pending_constraint!()

    on_exit(fn ->
      Repo.query!("ALTER TABLE access_effects DROP CONSTRAINT IF EXISTS #{constraint}")
    end)

    assert {:ok, canceled} = cancel(fixture, :user)
    assert [effect] = access_effects!(canceled.id)
    assert effect.status == :applied
    assert is_nil(effect.projection_delivered_at)
    assert access_ended_count(canceled.id) == 1
  end

  test "scheduled boundary permits membership email when F2 projection is pending" do
    fixture = create_cancel_fixture!("boundary_projection_pending", :active, :remove_immediately)
    _grant = issue_source_grant!(fixture)
    assert {:ok, scheduled} = schedule_at_period_end(fixture)
    constraint = add_projection_pending_constraint!()

    on_exit(fn ->
      Repo.query!("ALTER TABLE access_effects DROP CONSTRAINT IF EXISTS #{constraint}")
    end)

    assert {:ok, %{due_count: 1, canceled_count: 1, failed_count: 0}} =
             Facade.run_due_scheduled_cancellations_for_system(
               now: DateTime.add(scheduled.current_period_end_at, 1, :second)
             )

    canceled = fetch_subscription!(scheduled.id)
    assert canceled.canceled_reason == "canceled_period_end"

    assert [
             %AccessEffect{
               status: :applied,
               disposition: :non_effective,
               projection_delivered_at: nil
             }
           ] =
             access_effects!(canceled.id)

    assert access_ended_count(canceled.id) == 1
  end

  test "scheduled boundary suppresses email unless exact F2 applies" do
    for outcome <- [:noop, :superseded, :error] do
      fixture =
        create_cancel_fixture!("boundary_email_#{outcome}", :active, :remove_immediately)

      _grant = issue_source_grant!(fixture)
      assert {:ok, scheduled} = schedule_at_period_end(fixture)
      install_f2_outcome!(fixture, outcome)

      assert {:ok, %{due_count: 1, canceled_count: 1}} =
               Facade.run_due_scheduled_cancellations_for_system(
                 now: DateTime.add(scheduled.current_period_end_at, 1, :second)
               )

      canceled = fetch_subscription!(scheduled.id)
      assert canceled.status == :canceled
      assert canceled.canceled_reason == "canceled_period_end"
      assert access_ended_count(canceled.id) == 0
    end
  end

  test "scheduled boundary email uses funded revision membership, not mutable Plan" do
    fixture =
      create_cancel_fixture!("boundary_immutable_email", :active, :remove_immediately,
        entitlement_kind: nil,
        entitlement_scope_key: nil
      )

    assert fixture.revision.entitlement_kind == nil

    update_plan!(fixture.plan, %{
      entitlement_kind: :membership_access,
      entitlement_scope_key: "membership:mutable_boundary"
    })

    assert {:ok, scheduled} = schedule_at_period_end(fixture)

    assert {:ok, %{due_count: 1, canceled_count: 1, failed_count: 0}} =
             Facade.run_due_scheduled_cancellations_for_system(
               now: DateTime.add(scheduled.current_period_end_at, 1, :second)
             )

    canceled = fetch_subscription!(scheduled.id)
    assert canceled.status == :canceled
    assert canceled.current_plan_revision_id == fixture.revision.id

    assert [%AccessEffect{status: :applied, disposition: :non_effective}] =
             access_effects!(canceled.id)

    assert access_ended_count(canceled.id) == 0
  end

  test "historical effects cannot replace the exact cancel-now effect used by F2" do
    fixture = create_cancel_fixture!("historical_effect", :active, :remove_immediately)
    _grant = issue_source_grant!(fixture)
    historical = establish_historical_effect!(fixture)
    assert {:ok, canceled} = cancel(fixture, :user)

    assert [old, current] = access_effects!(canceled.id)
    assert old.id == historical.id
    assert old.status == :superseded
    assert old.source_version < current.source_version
    assert current.status == :applied
    assert current.disposition == :non_effective

    assert [%EntitlementGrant{status: :revoked, revoked_reason: "canceled_now"}] =
             grants_for_source!(canceled.id)
  end

  defp assert_remove_immediately!(source_state) do
    fixture =
      create_cancel_fixture!("remove_#{source_state}", source_state, :remove_immediately)

    grant = issue_source_grant!(fixture)
    attempt = seed_dunning_attempt!(fixture)

    assert {:ok, canceled} = cancel(fixture, :user)
    assert canceled.status == :canceled
    assert canceled.canceled_reason == "user_request"
    assert %DateTime{} = canceled.canceled_at
    assert canceled.current_plan_revision_id == fixture.revision.id
    assert canceled.current_period_start_at == fixture.source.current_period_start_at
    assert canceled.current_period_end_at == fixture.source.current_period_end_at
    assert is_nil(canceled.current_dunning_renewal_attempt_id)

    assert [effect] = access_effects!(canceled.id)
    assert effect.status == :applied
    assert effect.disposition == :non_effective
    assert effect.entitlement_kind == nil
    assert effect.entitlement_scope_key == nil
    assert effect.valid_from_at == nil
    assert effect.valid_until_at == nil
    assert effect.plan_revision_id == fixture.revision.id
    assert effect.source_order_line_item_id == fixture.source.source_order_line_item_id
    assert effect.contract_change_id == fixture.source.current_contract_change_id
    assert effect.source_version == canceled.aggregate_version

    assert %EntitlementGrant{status: :revoked, revoked_reason: "canceled_now"} =
             fetch_grant!(grant.id)

    if attempt, do: assert(fetch_attempt!(attempt.id).id == attempt.id)
    assert access_ended_count(canceled.id) == 1
  end

  defp assert_keep_pair!(source_state) do
    fixture =
      create_cancel_fixture!("keep_pair_#{source_state}", source_state, :keep_until_period_end)

    bounds = {fixture.source.current_period_start_at, fixture.source.current_period_end_at}
    attempt = seed_dunning_attempt!(fixture)

    assert {:ok, canceled} = cancel(fixture, :admin)
    assert canceled.status == :canceled
    assert canceled.canceled_reason == "user_request"
    assert %DateTime{} = canceled.canceled_at
    assert canceled.current_plan_revision_id == fixture.revision.id
    assert {canceled.current_period_start_at, canceled.current_period_end_at} == bounds
    assert is_nil(canceled.current_dunning_renewal_attempt_id)

    assert [effect] = access_effects!(canceled.id)
    assert effect.status == :applied
    assert effect.disposition == :effective
    assert effect.entitlement_kind == fixture.revision.entitlement_kind
    assert effect.entitlement_scope_key == fixture.revision.entitlement_scope_key
    assert effect.valid_from_at == elem(bounds, 0)
    assert effect.valid_until_at == elem(bounds, 1)
    assert effect.plan_revision_id == fixture.revision.id

    assert [%EntitlementGrant{status: :active, kind: :membership_access} = grant] =
             grants_for_source!(canceled.id)

    assert grant.scope_key == fixture.revision.entitlement_scope_key
    assert grant.valid_from_at == elem(bounds, 0)
    assert grant.valid_to_at == elem(bounds, 1)
    assert access_ended_count(canceled.id) == 0
    if attempt, do: assert(fetch_attempt!(attempt.id).id == attempt.id)
  end

  defp assert_keep_nil_nil!(source_state) do
    fixture =
      create_cancel_fixture!("keep_empty_#{source_state}", source_state, :keep_until_period_end,
        entitlement_kind: nil,
        entitlement_scope_key: nil
      )

    period_start = fixture.source.current_period_start_at
    period_end = fixture.source.current_period_end_at
    attempt = seed_dunning_attempt!(fixture)
    source_before_cancel = fetch_subscription!(fixture.source.id)

    assert DateTime.compare(period_start, period_end) == :lt
    assert fixture.revision.entitlement_kind == nil
    assert fixture.revision.entitlement_scope_key == nil

    if attempt do
      assert source_before_cancel.current_dunning_renewal_attempt_id == attempt.id
      assert fetch_attempt!(attempt.id).status == :failed
    else
      assert is_nil(source_before_cancel.current_dunning_renewal_attempt_id)
    end

    assert {:ok, canceled} = cancel(fixture, :user)
    assert canceled.status == :canceled
    assert canceled.canceled_reason == "user_request"
    assert %DateTime{} = canceled.canceled_at
    assert DateTime.compare(canceled.canceled_at, period_start) in [:eq, :gt]
    assert DateTime.compare(canceled.canceled_at, period_end) == :lt
    assert canceled.current_plan_revision_id == fixture.revision.id
    assert canceled.current_period_start_at == period_start
    assert canceled.current_period_end_at == period_end
    assert is_nil(canceled.current_dunning_renewal_attempt_id)

    assert [effect] = access_effects!(canceled.id)
    assert effect.status == :applied
    assert effect.disposition == :effective
    assert effect.plan_revision_id == fixture.revision.id
    assert effect.entitlement_kind == nil
    assert effect.entitlement_scope_key == nil
    assert effect.valid_from_at == nil
    assert effect.valid_until_at == period_end

    assert [] ==
             Enum.filter(grants_for_source!(canceled.id), fn grant ->
               grant.source_kind == :subscription and grant.status == :active
             end)

    assert access_ended_count(canceled.id) == 0

    if attempt do
      assert fetch_attempt!(attempt.id).id == attempt.id
      assert fetch_attempt!(attempt.id).status == :failed
    end

    assert {:ok, replayed} = cancel(fixture, :user)
    assert replayed.aggregate_version == canceled.aggregate_version
    assert access_effects!(canceled.id) == [effect]
  end

  defp assert_f2_email_suppressed!(outcome) do
    fixture = create_cancel_fixture!("email_#{outcome}", :active, :remove_immediately)
    _grant = issue_source_grant!(fixture)
    install_f2_outcome!(fixture, outcome)

    assert fixture.revision.entitlement_kind == :membership_access
    assert {:ok, canceled} = cancel(fixture, :user)
    assert canceled.status == :canceled
    assert access_ended_count(canceled.id) == 0

    case outcome do
      :noop ->
        assert [%AccessEffect{status: :applied}] = access_effects!(canceled.id)

      :superseded ->
        assert [
                 %AccessEffect{status: :superseded, source_version: old_version},
                 %AccessEffect{status: :required, source_version: new_version}
               ] = access_effects!(canceled.id)

        assert new_version > old_version

      :error ->
        assert [%AccessEffect{status: :failed_retryable}] = access_effects!(canceled.id)
        assert [%EntitlementGrant{status: :active}] = grants_for_source!(canceled.id)
    end
  end

  defp create_cancel_fixture!(label, source_state, policy, opts \\ []) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    unique = "jc247_c_#{label}_#{Ecto.UUID.generate()}"
    customer = SubscriptionsFixtures.create_customer!(unique)
    %{variant: variant} = SubscriptionsFixtures.create_subscription_sellable!()

    plan =
      SubscriptionsFixtures.create_subscription_plan!(%{
        interval_unit: Keyword.get(opts, :interval_unit, :month),
        interval_count: Keyword.get(opts, :interval_count, 1),
        access_on_cancel: policy,
        entitlement_kind: Keyword.get(opts, :entitlement_kind, :membership_access),
        entitlement_scope_key: Keyword.get(opts, :entitlement_scope_key, "membership:#{unique}")
      })

    SubscriptionsFixtures.attach_variant_plan!(variant.id, plan.id)

    fixture =
      SubscriptionsFixtures.create_subscription_fixture!(customer.id, variant, plan, %{
        started_at: Keyword.get(opts, :started_at, DateTime.add(now, -10 * 86_400, :second)),
        provider_billing_ref: "pm_#{unique}"
      })

    source = set_source_state!(fixture.subscription, source_state, now)
    TestFixtures.assign_role!(customer, :admin)
    actor = customer

    %{
      actor: actor,
      customer: customer,
      line_item: fixture.line_item,
      plan: plan,
      revision: fixture.revision,
      source: source,
      subscription_id: source.id,
      variant: variant
    }
  end

  defp set_source_state!(subscription, :active, _now), do: subscription

  defp set_source_state!(subscription, source_state, now)
       when source_state in [:past_due, :suspended] do
    past_due =
      subscription
      |> Ash.Changeset.for_update(
        :mark_past_due_transition,
        %{
          billing_status_reason: "payment_failed",
          past_due_since_at: now,
          failed_payment_boundary_at: now
        },
        context: %{system?: true}
      )
      |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})

    if source_state == :suspended do
      past_due
      |> Ash.Changeset.for_update(:mark_suspended_transition, %{}, context: %{system?: true})
      |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})
    else
      past_due
    end
  end

  defp seed_dunning_attempt!(%{source: %Subscription{status: status}} = fixture)
       when status in [:past_due, :suspended] do
    attempt =
      RenewalAttempt
      |> Ash.Changeset.for_create(
        :create_or_reuse,
        %{
          subscription_id: fixture.source.id,
          period_start_at: fixture.source.current_period_end_at,
          period_end_at: DateTime.add(fixture.source.current_period_end_at, 86_400, :second),
          plan_revision_id: fixture.revision.id,
          variant_id: fixture.variant.id,
          quantity: fixture.source.quantity,
          amount_minor: fixture.source.renewal_amount_minor,
          currency: fixture.source.renewal_currency,
          expected_subscription_version: fixture.source.aggregate_version,
          charged_contract_version: 1,
          charged_contract_snapshot: charged_contract_snapshot(fixture),
          renewal_key: "jc247-c-#{fixture.source.id}",
          status: :failed,
          failure_code: "PAYMENT_FAILED"
        },
        context: %{system?: true}
      )
      |> Ash.create!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})

    Repo.query!(
      "UPDATE subscriptions SET current_dunning_renewal_attempt_id = $2 WHERE id = $1",
      [
        Ecto.UUID.dump!(fixture.source.id),
        Ecto.UUID.dump!(attempt.id)
      ]
    )

    attempt
  end

  defp seed_dunning_attempt!(_fixture), do: nil

  defp charged_contract_snapshot(fixture) do
    revision = fixture.revision

    %{
      "version" => 1,
      "subscription_plan_key" => fixture.plan.key,
      "interval_unit" => Atom.to_string(revision.interval_unit),
      "interval_count" => revision.interval_count,
      "trial_days" => revision.trial_days,
      "anchor_mode" => Atom.to_string(revision.anchor_mode),
      "anchor_day_of_month" => revision.anchor_day_of_month,
      "billing_timezone" => revision.billing_timezone,
      "term_mode" => Atom.to_string(revision.term_mode),
      "term_cycles" => revision.term_cycles,
      "term_end_at" => nil,
      "access_on_past_due" => Atom.to_string(revision.access_on_past_due),
      "access_on_cancel" => Atom.to_string(revision.access_on_cancel),
      "grace_period_days" => revision.grace_period_days,
      "max_retry_attempts" => revision.max_retry_attempts,
      "retry_schedule_hours" => revision.retry_schedule_hours,
      "entitlement_kind" =>
        if(is_nil(revision.entitlement_kind),
          do: nil,
          else: Atom.to_string(revision.entitlement_kind)
        ),
      "entitlement_scope_key" => revision.entitlement_scope_key
    }
  end

  defp cancel(fixture, :user),
    do: Facade.cancel_subscription_for_user(fixture.customer, fixture.subscription_id, :now)

  defp cancel(fixture, :admin),
    do: Facade.cancel_subscription_for_admin(fixture.actor, fixture.subscription_id, :now)

  defp schedule_at_period_end(fixture),
    do:
      Facade.cancel_subscription_for_user(
        fixture.customer,
        fixture.subscription_id,
        :period_end
      )

  defp assert_active_grant_unchanged!(grant) do
    current = fetch_grant!(grant.id)

    assert current.status == :active
    assert current.revoked_reason == nil
    assert current.kind == grant.kind
    assert current.scope_key == grant.scope_key
    assert current.valid_from_at == grant.valid_from_at
    assert current.valid_to_at == grant.valid_to_at
  end

  defp issue_source_grant!(fixture, overrides \\ []) do
    EntitlementGrant
    |> Ash.Changeset.for_create(
      :issue,
      %{
        user_id: fixture.source.user_id,
        kind: Keyword.get(overrides, :kind, fixture.revision.entitlement_kind),
        scope_key: Keyword.get(overrides, :scope_key, fixture.revision.entitlement_scope_key),
        source_kind: :subscription,
        source_id: fixture.source.id,
        status: :active,
        valid_from_at: fixture.source.current_period_start_at,
        valid_to_at: fixture.source.current_period_end_at
      },
      context: %{system?: true}
    )
    |> Ash.create!(domain: Store.Entitlements, authorize?: false, context: %{system?: true})
  end

  defp update_plan!(plan, attrs) do
    plan
    |> Ash.Changeset.for_update(:update, attrs, context: %{system?: true})
    |> Ash.update!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})
  end

  defp access_effects!(subscription_id) do
    AccessEffect
    |> Ash.Query.filter(expr(subscription_id == ^subscription_id))
    |> Ash.Query.sort(source_version: :asc)
    |> Ash.read!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})
  end

  defp grants_for_source!(subscription_id) do
    EntitlementGrant
    |> Ash.Query.filter(expr(source_kind == :subscription and source_id == ^subscription_id))
    |> Ash.read!(domain: Store.Entitlements, authorize?: false, context: %{system?: true})
  end

  defp fetch_grant!(grant_id),
    do: Ash.get!(EntitlementGrant, grant_id, domain: Store.Entitlements, authorize?: false)

  defp fetch_attempt!(attempt_id),
    do: Ash.get!(RenewalAttempt, attempt_id, domain: Store.Subscriptions, authorize?: false)

  defp fetch_subscription!(subscription_id),
    do: Ash.get!(Subscription, subscription_id, domain: Store.Subscriptions, authorize?: false)

  defp access_ended_count(subscription_id) do
    EmailOutbox
    |> Ash.Query.filter(
      expr(subscription_id == ^subscription_id and template_kind == :access_ended)
    )
    |> Ash.count!(domain: Store.Comms, authorize?: false, context: %{system?: true})
  end

  defp add_projection_pending_constraint! do
    constraint = "jc247_c_projection_#{System.unique_integer([:positive])}"

    Repo.query!("""
    ALTER TABLE access_effects
    ADD CONSTRAINT #{constraint}
    CHECK (projection_delivered_at IS NULL)
    NOT VALID
    """)

    constraint
  end

  defp establish_historical_effect!(fixture) do
    attrs = %{
      subscription_id: fixture.source.id,
      source_version: max(fixture.source.aggregate_version, 1),
      disposition: :non_effective,
      entitlement_kind: nil,
      entitlement_scope_key: nil,
      valid_from_at: nil,
      valid_until_at: nil,
      source_order_line_item_id: fixture.source.source_order_line_item_id,
      contract_change_id: fixture.source.current_contract_change_id,
      plan_revision_id: fixture.revision.id
    }

    {:ok, input} = EstablishAccessEffectInput.new(attrs)
    {:ok, effect} = Facade.establish_access_effect_for_system(input)
    effect
  end

  defp install_f2_outcome!(fixture, :error) do
    constraint = "jc247_c_f2_error_#{System.unique_integer([:positive])}"

    Repo.query!("""
    ALTER TABLE entitlement_grants
    ADD CONSTRAINT #{constraint}
    CHECK (source_id <> '#{fixture.source.id}'::uuid OR status <> 'revoked')
    NOT VALID
    """)

    on_exit(fn ->
      Repo.query!("ALTER TABLE entitlement_grants DROP CONSTRAINT IF EXISTS #{constraint}")
    end)
  end

  defp install_f2_outcome!(fixture, :noop) do
    function = "jc247_c_mark_applied_#{System.unique_integer([:positive])}"
    trigger = "#{function}_trigger"

    Repo.query!("""
    CREATE FUNCTION #{function}() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      UPDATE access_effects SET status = 'applied' WHERE id = NEW.id;
      RETURN NEW;
    END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER #{trigger}
    AFTER INSERT ON access_effects
    FOR EACH ROW WHEN (NEW.subscription_id = '#{fixture.source.id}'::uuid)
    EXECUTE FUNCTION #{function}()
    """)

    on_exit(fn ->
      Repo.query!("DROP TRIGGER IF EXISTS #{trigger} ON access_effects")
      Repo.query!("DROP FUNCTION IF EXISTS #{function}()")
    end)
  end

  defp install_f2_outcome!(fixture, :superseded) do
    function = "jc247_c_add_newer_effect_#{System.unique_integer([:positive])}"
    trigger = "#{function}_trigger"

    Repo.query!("""
    CREATE FUNCTION #{function}() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      UPDATE subscriptions
      SET aggregate_version = NEW.source_version + 1
      WHERE id = NEW.subscription_id;

      INSERT INTO access_effects (
        id, subscription_id, source_version, status, disposition,
        entitlement_kind, entitlement_scope_key, valid_from_at, valid_until_at,
        source_order_line_item_id, contract_change_id, plan_revision_id,
        target_fingerprint, inserted_at, updated_at
      ) VALUES (
        current_setting('store.jc247_c_newer_effect_id')::uuid,
        NEW.subscription_id, NEW.source_version + 1, 'required', NEW.disposition,
        NEW.entitlement_kind, NEW.entitlement_scope_key, NEW.valid_from_at, NEW.valid_until_at,
        NEW.source_order_line_item_id, NEW.contract_change_id, NEW.plan_revision_id,
        NEW.target_fingerprint, now(), now()
      );
      RETURN NEW;
    END;
    $$
    """)

    Repo.query!("""
    CREATE TRIGGER #{trigger}
    AFTER INSERT ON access_effects
    FOR EACH ROW WHEN (
      NEW.subscription_id = '#{fixture.source.id}'::uuid
      AND NEW.id <> current_setting('store.jc247_c_newer_effect_id')::uuid
    )
    EXECUTE FUNCTION #{function}()
    """)

    Repo.query!("SELECT set_config('store.jc247_c_newer_effect_id', $1, false)", [
      Ash.UUIDv7.generate()
    ])

    on_exit(fn ->
      Repo.query!("DROP TRIGGER IF EXISTS #{trigger} ON access_effects")
      Repo.query!("DROP FUNCTION IF EXISTS #{function}()")
      Repo.query!("SELECT set_config('store.jc247_c_newer_effect_id', '', false)")
    end)
  end
end
