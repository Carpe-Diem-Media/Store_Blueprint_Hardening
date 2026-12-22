defmodule Store.Workers.JC370RenewalRetryTest do
  use Store.DataCase, async: false
  use Oban.Testing, repo: Store.DirectRepo

  import Ash.Expr
  require Ash.Query

  alias Oban.Queues.Executor
  alias Store.DirectRepo
  alias Store.Payments.{PaymentIntent, WebhookReceipt}
  alias Store.Subscriptions.{Facade, RenewalAttempt, Subscription}
  alias Store.Subscriptions.Inputs.StartSubscriptionPaymentMethodUpdateInput
  alias Store.SubscriptionsFixtures
  alias Store.TestSupport.StripeAPIStub

  alias Store.Workers.{
    ProcessSubscriptionRenewalWorker,
    ProcessWebhookReceiptWorker,
    RunDueSubscriptionRenewalsWorker
  }

  setup context do
    StripeAPIStub.setup_default(context)
    StripeAPIStub.stub_unexpected!("JC370 retry regression must not call the provider")
    :ok
  end

  for hours <- [1, 24] do
    test "after an early noop the same occurrence is executable at the #{hours} hour deadline" do
      fixture = fixture!([unquote(hours), 72, 120])
      job = insert_job!(fixture.args)

      assert %{state: :failure, result: {:error, %{code: "PAYMENT_METHOD_REQUIRED"}}} =
               execute!(job)

      failed = subscription!(fixture.subscription.id)
      deadline = failed.next_retry_at
      assert deadline == DateTime.add(failed.past_due_since_at, unquote(hours), :hour)
      assert %{state: :success, result: :ok} = execute!(DirectRepo.get!(Oban.Job, job.id))
      assert DirectRepo.get!(Oban.Job, job.id).state == "completed"
      assert subscription!(failed.id).next_retry_at == deadline

      tick!(DateTime.add(deadline, -1, :second))
      assert [%Oban.Job{state: "completed"}] = jobs(fixture.args)

      tick!(deadline)
      tick!(deadline)
      assert [completed, retry] = jobs(fixture.args)
      assert completed.id == job.id
      assert completed.state == "completed"
      assert retry.id != job.id
      assert retry.args == fixture.args
      assert retry.state in ["available", "scheduled"]
      assert retry.attempt == 0
      assert subscription!(failed.id).next_retry_at == deadline
      assert subscription!(failed.id).dunning_attempt_count == 1
      assert collection_count(failed.id) == 0
    end
  end

  test "completed rows at different retention ages do not prevent a scheduled retry" do
    reference = DateTime.utc_now() |> DateTime.truncate(:second)

    for age <- [86_340, 86_400, 90_000] do
      fixture = fixture!([1, 24, 72])
      timestamp = DateTime.add(reference, -age, :second)

      assert {:ok, retained} =
               fixture.args
               |> ProcessSubscriptionRenewalWorker.new(
                 state: "completed",
                 inserted_at: timestamp,
                 scheduled_at: timestamp,
                 completed_at: timestamp
               )
               |> Oban.insert()

      tick!(DateTime.utc_now())
      tick!(DateTime.utc_now())
      assert [completed, retry] = jobs(fixture.args)
      assert completed.id == retained.id
      assert completed.state == "completed"
      assert DateTime.diff(reference, completed.scheduled_at, :second) == age
      assert retry.args == fixture.args
      assert retry.state in ["available", "scheduled"]
      assert retry.attempt == 0
      assert collection_count(fixture.subscription.id) == 0
    end
  end

  test "verified payment method repair enqueues the same occurrence despite a completed job" do
    fixture = fixture!([1, 24, 72])
    job = insert_job!(fixture.args)
    assert %{state: :failure} = execute!(job)
    assert %{state: :success} = execute!(DirectRepo.get!(Oban.Job, job.id))
    assert DirectRepo.get!(Oban.Job, job.id).state == "completed"
    failed = subscription!(fixture.subscription.id)
    assert DateTime.compare(failed.next_retry_at, DateTime.utc_now()) == :gt
    method_ref = "pm_jc370_repaired_#{failed.id}"

    StripeAPIStub.stub_setup_intent(fn conn, params ->
      StripeAPIStub.json_response(conn, StripeAPIStub.setup_intent_response(params))
    end)

    {:ok, input} =
      StartSubscriptionPaymentMethodUpdateInput.new(%{"subscription_id" => failed.id})

    assert {:ok, started} =
             Facade.start_subscription_payment_method_update_for_user(
               fixture.customer,
               failed.id,
               input
             )

    intent = payment_intent!(started.payment_intent_id)
    assert is_integer(intent.subscription_setup_generation)
    assert intent.subscription_setup_generation > 0
    assert intent.provider_payment_id

    assert intent.payment_intent_key ==
             "pm-update:v2:#{failed.id}:#{intent.subscription_setup_generation}"

    assert intent.subscription_setup_generation ==
             subscription!(failed.id).payment_method_setup_generation

    StripeAPIStub.stub_unexpected!("unexpected provider request after setup creation")
    succeed_setup!(intent, method_ref, "evt_jc370_payment_repair_#{failed.id}")
    assert %DateTime{} = payment_intent!(intent.id).setup_binding_applied_at
    repaired = subscription!(failed.id)
    assert repaired.provider_billing_ref == method_ref
    assert is_binary(repaired.stored_payment_method_id)
    assert repaired.status == :past_due
    assert repaired.dunning_attempt_count == 1
    assert is_nil(repaired.retry_suppressed_at)
    assert DateTime.compare(repaired.next_retry_at, failed.next_retry_at) == :lt
    deadline = repaired.next_retry_at
    assert [_, %Oban.Job{state: "available"} = immediate] = jobs(fixture.args)
    assert :ok = Facade.handle_payment_method_update_succeeded_for_system(intent.id)

    tick!(DateTime.utc_now())
    tick!(DateTime.utc_now())
    assert [completed, retry] = jobs(fixture.args)
    assert retry.id == immediate.id
    assert completed.id == job.id
    assert completed.state == "completed"
    assert retry.args == fixture.args
    assert retry.state in ["available", "scheduled"]
    assert retry.attempt == 0
    assert subscription!(failed.id).next_retry_at == deadline
    assert collection_count(failed.id) == 0
  end

  test "an exhausted technical attempt permits a due replacement without duplicating ticks" do
    fixture = fixture!([0, 24, 72])
    job = insert_job!(fixture.args)

    assert {1, _} =
             DirectRepo.update_all(from(j in Oban.Job, where: j.id == ^job.id), set: [attempt: 4])

    assert %{state: :exhausted, result: {:error, %{code: "PAYMENT_METHOD_REQUIRED"}}} =
             execute!(DirectRepo.get!(Oban.Job, job.id))

    discarded = DirectRepo.get!(Oban.Job, job.id)
    assert discarded.state == "discarded"
    assert discarded.attempt == 5
    assert discarded.max_attempts == 5
    assert length(discarded.errors) == 1
    assert %DateTime{} = discarded.discarded_at
    failed = subscription!(fixture.subscription.id)
    assert failed.status == :past_due
    assert failed.dunning_attempt_count == 1
    assert is_nil(failed.ended_at)
    assert %DateTime{} = failed.failed_payment_boundary_at

    assert [%RenewalAttempt{status: :failed, failure_code: "PAYMENT_METHOD_REQUIRED"}] =
             attempts!(failed.id)

    deadline = failed.next_retry_at

    tick!(DateTime.utc_now())
    tick!(DateTime.utc_now())
    assert [discarded, retry] = jobs(fixture.args)
    assert discarded.id == job.id
    assert retry.state in ["available", "scheduled"]
    assert retry.args == fixture.args
    assert retry.attempt == 0
    assert subscription!(failed.id).next_retry_at == deadline
    assert collection_count(failed.id) == 0
  end

  defp tick!(now) do
    assert :ok =
             RunDueSubscriptionRenewalsWorker.perform(%Oban.Job{
               args: %{"limit" => 500, "now" => DateTime.to_iso8601(now)}
             })
  end

  defp fixture!(retry_schedule) do
    customer = SubscriptionsFixtures.create_customer!("jc370_retry")
    %{variant: variant} = SubscriptionsFixtures.create_subscription_sellable!()

    plan =
      SubscriptionsFixtures.create_subscription_plan!(%{retry_schedule_hours: retry_schedule})

    SubscriptionsFixtures.attach_variant_plan!(variant.id, plan.id)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    created =
      SubscriptionsFixtures.create_subscription_fixture!(customer.id, variant, plan, %{
        provider: :stripe,
        provider_customer_ref: "cus_jc370_#{customer.id}",
        next_renewal_at: DateTime.add(now, -1, :second)
      })

    assert {:ok, due_jobs} = Facade.list_due_renewal_jobs_for_system(now: now, limit: 500)
    due = Enum.find(due_jobs, &(&1.subscription_id == created.subscription.id))
    assert due
    args = %{"subscription_id" => created.subscription.id, "renewal_key" => due.renewal_key}
    Map.merge(created, %{customer: customer, plan: plan, args: args})
  end

  defp insert_job!(args) do
    assert {:ok, job} = args |> ProcessSubscriptionRenewalWorker.new() |> Oban.insert()
    refute job.conflict?
    job
  end

  defp execute!(job) do
    attempted_at = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    # Prepare only this identified row as fetched. The actual executor performs
    # the production worker and engine acknowledgement; no producer is running.
    assert {1, _} =
             DirectRepo.update_all(
               from(j in Oban.Job,
                 where: j.id == ^job.id and j.state in ["available", "scheduled", "retryable"]
               ),
               set: [state: "executing", attempted_at: attempted_at],
               inc: [attempt: 1]
             )

    conf = Oban.config()
    assert conf.repo == DirectRepo
    assert conf.engine == Oban.Engines.Basic
    executing = DirectRepo.get!(Oban.Job, job.id)
    conf |> Executor.new(executing, safe: false, ack: true) |> Executor.call()
  end

  defp jobs(args) do
    worker = Oban.Worker.to_string(ProcessSubscriptionRenewalWorker)

    DirectRepo.all(
      from(j in Oban.Job, where: j.worker == ^worker and j.args == ^args, order_by: j.id)
    )
  end

  defp subscription!(id) do
    Subscription
    |> Ash.Query.filter(expr(id == ^id))
    |> Ash.read_one!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})
  end

  defp attempts!(id) do
    RenewalAttempt
    |> Ash.Query.filter(expr(subscription_id == ^id))
    |> Ash.read!(domain: Store.Subscriptions, authorize?: false, context: %{system?: true})
  end

  defp collection_count(id) do
    [[count]] =
      Repo.query!(
        "SELECT count(*) FROM renewal_collection_attempts c JOIN renewal_attempts a ON a.id=c.renewal_attempt_id WHERE a.subscription_id=$1",
        [Ecto.UUID.dump!(id)]
      ).rows

    count
  end

  defp succeed_setup!(intent, method_ref, event_id) do
    receipt =
      WebhookReceipt
      |> Ash.Changeset.for_create(:ingest, %{
        provider: "stripe",
        provider_event_id: event_id,
        event_type: "setup_intent.succeeded",
        verification_status: "verified",
        processing_status: "new",
        raw_body: setup_success_body(intent, method_ref, event_id),
        headers: %{"content-type" => ["application/json"]}
      })
      |> Ash.create!(domain: Store.Payments, authorize?: false)

    assert :ok =
             ProcessWebhookReceiptWorker.perform(%Oban.Job{
               args: %{"webhook_receipt_id" => receipt.id}
             })
  end

  defp setup_success_body(intent, method_ref, event_id) do
    Jason.encode!(%{
      "id" => event_id,
      "created" => 1_700_000_000,
      "livemode" => false,
      "type" => "setup_intent.succeeded",
      "data" => %{
        "object" => %{
          "id" => intent.provider_payment_id,
          "livemode" => false,
          "status" => "succeeded",
          "currency" => String.downcase(intent.currency),
          "customer" => intent.provider_customer_ref,
          "payment_method" => method_ref,
          "metadata" => %{
            "local_intent_id" => intent.id,
            "subscription_id" => intent.subscription_id,
            "currency" => intent.currency
          }
        }
      }
    })
  end

  defp payment_intent!(id) do
    PaymentIntent
    |> Ash.Query.filter(expr(id == ^id))
    |> Ash.read_one!(domain: Store.Payments, authorize?: false, context: %{system?: true})
  end
end
