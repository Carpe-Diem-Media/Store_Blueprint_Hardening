defmodule Store.Payments.LateCheckoutReplacement do
  @moduledoc "Allocates one intact certified late charge to a linked replacement."

  alias Store.Accounts.LateRefundStepUp
  alias Store.Digital.Facade, as: DigitalFacade
  alias Store.Orders
  alias Store.Orders.{Order, PaymentApplication, PhysicalReplacement}
  alias Store.Payments.Inputs.{ReplaceLateCheckoutInput, ReplaceLateSubscriptionInput}

  alias Store.Payments.{
    LateRefundReservations,
    LateSubscriptionBinding,
    LateSubscriptionStarts,
    PaidHandoffs
  }

  alias Store.Repo
  alias Store.Subscriptions.MembershipAdmission
  alias Store.Support.AshNotifications
  alias Store.Support.Errors.Error

  @system [domain: Orders, authorize?: false, context: %{system?: true}]

  def authorize(actor, context) do
    proof =
      case context do
        %{late_replacement_step_up: scoped} when not is_map_key(context, :late_refund_step_up) ->
          LateRefundStepUp.replacement_context(actor, scoped)

        %{step_up_at_mono_usec: at}
        when not is_struct(context) and not is_map_key(context, :late_refund_step_up) and
               is_integer(at) ->
          %{step_up_at_mono_usec: at}

        _ ->
          %{}
      end

    LateRefundReservations.authorize(actor, proof)
  end

  def review_digital(actor, %ReplaceLateCheckoutInput{delivery: :digital} = input, context) do
    with :ok <- authorize(actor, context),
         true <- ReplaceLateCheckoutInput.valid_ids?(input) do
      Repo.transact(fn -> review_locked(actor, input, context) end)
    else
      false -> {:error, Error.new("VALIDATION_ERROR", "Invalid digital review request")}
      {:error, _} = error -> error
    end
  end

  defp review_locked(actor, input, context) do
    with {:ok, charge} <- locked_charge(actor, input, context),
         true <- charge.available == charge.gross,
         {:ok, review} <- digital_review(actor, input, charge),
         :ok <- authorize(actor, context) do
      {:ok, review}
    else
      false -> {:error, Error.new("STALE_RECORD", "The full charge is no longer available")}
      {:error, _} = error -> error
    end
  end

  defp digital_review(actor, input, charge) do
    reference = PhysicalReplacement.digital_reference(charge.order_id)

    with {:ok, lines} <- DigitalFacade.replacement_downloads_for_system(charge.order_id) do
      {:ok,
       %{
         "order_ref" => reference,
         "amount_minor" => charge.gross,
         "currency" => "ZAR",
         "actor" => actor.id,
         "attempt" => input.payment_attempt_id,
         "request" => input.request_id,
         "lines" => lines
       }}
    end
  end

  def replace(actor, %ReplaceLateCheckoutInput{} = input, context),
    do: run(actor, input, context, ReplaceLateCheckoutInput.valid?(input))

  def replace_subscription(actor, %ReplaceLateSubscriptionInput{} = input, context),
    do: run(actor, input, context, ReplaceLateSubscriptionInput.valid?(input))

  defp run(actor, input, context, valid?) do
    if Repo.in_transaction?(), do: raise("replacement requires an independent commit")

    with :ok <- authorize(actor, context),
         true <- valid?,
         {:ok, result} <- Repo.transaction(fn -> locked(actor, input, context) end) do
      after_commit(result)
    else
      false ->
        {:error, Error.new("VALIDATION_ERROR", "Confirm customer wishes and availability")}

      {:error, _} = error ->
        error
    end
  end

  defp locked_charge(actor, input, context) do
    with {:ok, intent_id} <- LateRefundReservations.lock_charge(input.payment_attempt_id),
         :ok <- authorize(actor, context) do
      LateRefundReservations.verified_charge(intent_id, input.payment_attempt_id)
    end
  end

  defp locked(actor, input, context) do
    case locked_charge(actor, input, context) do
      {:ok, charge} -> decide(actor, input, charge, context)
      {:error, error} -> Repo.rollback(error)
    end
  end

  defp decide(actor, input, charge, context) do
    fingerprint = [
      actor.id,
      charge.intent_id,
      charge.transaction,
      input.request_id,
      Map.get(input, :digital_approval)
    ]

    result =
      Repo.query!(
        """
        SELECT a.id::text, a.replacement_order_id::text, a.actor_id::text, a.payment_intent_id::text,
               a.provider_transaction_id, a.request_id::text, a.digital_approval
        FROM late_checkout_allocations a
        WHERE a.order_id=$1::text::uuid OR a.request_id=$2::text::uuid
        """,
        [charge.order_id, input.request_id]
      )

    case result.rows do
      [[allocation_id, id | ^fingerprint]] ->
        if LateSubscriptionStarts.replay_matches?(allocation_id, input),
          do: {:replay, id},
          else: conflict!()

      [] when charge.available == charge.gross ->
        apply_charge(actor, input, charge, context)

      [] ->
        Repo.rollback(Error.new("STALE_RECORD", "The full charge is no longer available"))

      _ ->
        conflict!()
    end
  end

  defp copy!(%ReplaceLateCheckoutInput{delivery: :digital}, charge),
    do: PhysicalReplacement.copy_digital_locked!(charge.order_id)

  defp copy!(%ReplaceLateCheckoutInput{delivery: :physical}, charge),
    do: PhysicalReplacement.copy_locked!(charge.order_id)

  defp copy!(%ReplaceLateSubscriptionInput{} = input, charge) do
    with :ok <- MembershipAdmission.replacement(input.user_id, charge.order_id),
         {:ok, _} <-
           LateSubscriptionBinding.verify_locked(input.binding_id, input.user_id, charge) do
      PhysicalReplacement.copy_subscription_locked!(charge.order_id)
    else
      {:error, error} -> Repo.rollback(error)
    end
  end

  defp apply_charge(actor, input, charge, context) do
    {id, items} = copy!(input, charge)

    attrs = %{
      order_id: id,
      payment_intent_id: charge.intent_id,
      application_key: "paid_apply:order:#{id}"
    }

    opts = Keyword.put(@system, :return_notifications?, true)

    with {:ok, variants} <- prepare_delivery(actor, input, charge, id, items),
         {:ok, application, applied} <-
           Ash.create(PaymentApplication, attrs, [action: :apply_once] ++ opts),
         :ok <- consume_inventory(id, variants),
         {:ok, order} <- Ash.get(Order, id, @system),
         {:ok, paid, marked} <- Ash.update(order, %{}, [action: :mark_paid] ++ opts),
         :ok <- authorize(actor, context),
         {allocation_id, audit} = allocate!(actor.id, input, charge, application),
         route = LateSubscriptionStarts.record!(allocation_id, input, length(items)),
         result = %{applied?: true, order: paid, payment_intent: %{id: charge.intent_id}},
         :ok <- PaidHandoffs.record_for_system(result, route),
         :ok <- queue_downloads(id, variants) do
      {result, charge.order_id, variants, applied ++ marked ++ audit}
    else
      {:error, error} -> Repo.rollback(error)
    end
  end

  defp prepare_delivery(
         actor,
         %ReplaceLateCheckoutInput{delivery: :digital} = input,
         charge,
         _,
         _
       ) do
    with {:ok, approval} <- digital_review(actor, input, charge) do
      if approval == input.digital_approval,
        do: {:ok, :digital},
        else: {:error, Error.new("STALE_RECORD", "Review the current downloads and limits again")}
    end
  end

  defp prepare_delivery(_, _, %{order_id: original_id}, id, items) do
    with {:ok, false} <- DigitalFacade.order_has_digital_assets_for_system(original_id),
         {:ok, _} <- Orders.reserve_inventory_for_checkout(id, items, invalidate?: false) do
      {:ok, items |> Enum.map(& &1.variant_id) |> Enum.uniq()}
    else
      {:ok, true} ->
        {:error,
         Error.new("VALIDATION_ERROR", "Digital access requires digital-only replacement")}

      {:error, _} = error ->
        error
    end
  end

  defp queue_downloads(id, :digital) do
    case DigitalFacade.enqueue_paid_order_download_grants_for_system(id) do
      {:ok, %{id: job_id}} when is_integer(job_id) -> :ok
      {:error, _} = error -> error
    end
  end

  defp queue_downloads(_, _), do: :ok

  defp consume_inventory(_, :digital), do: :ok

  defp consume_inventory(id, variants) do
    case Orders.consume_reservations_for_order(id, invalidate?: false) do
      {:ok, %{consumed_count: count}} when count == length(variants) -> :ok
      {:ok, _} -> {:error, Error.new("OUT_OF_STOCK", "Incomplete stock reservation")}
      {:error, _} = error -> error
    end
  end

  defp allocate!(actor_id, input, charge, application) do
    result =
      Repo.query!(
        """
        INSERT INTO late_checkout_allocations
          (request_id, actor_id, order_id, replacement_order_id, payment_application_id,
           payment_intent_id, payment_attempt_id, provider_transaction_id, amount_minor,
           currency, customer_confirmed, availability_confirmed, digital_approval)
        VALUES ($1::text::uuid,$2::text::uuid,$3::text::uuid,$4::text::uuid,$5::text::uuid,
                $6::text::uuid,$7::text::uuid,$8,$9,'ZAR',true,true,$10::jsonb)
        ON CONFLICT (request_id) DO NOTHING RETURNING id::text
        """,
        [
          input.request_id,
          actor_id,
          charge.order_id,
          application.order_id,
          application.id,
          charge.intent_id,
          input.payment_attempt_id,
          charge.transaction,
          charge.gross,
          Map.get(input, :digital_approval)
        ]
      )

    case result.rows do
      [[id]] ->
        notifications =
          LateRefundReservations.audit!(
            id,
            actor_id,
            "LATE_CHECKOUT_ALLOCATED",
            input.request_id,
            %{
              amount_minor: charge.gross,
              currency: "ZAR",
              replacement_order_id: application.order_id
            },
            "late_checkout_allocations"
          )

        {id, notifications}

      [] ->
        conflict!()
    end
  end

  defp conflict! do
    Repo.rollback(
      Error.new(
        "IDEMPOTENCY_KEY_REUSE_MISMATCH",
        "Replacement already allocated or request changed"
      )
    )
  end

  defp after_commit({:replay, id}), do: {:ok, %{order_id: id, replayed?: true}}

  defp after_commit({result, original_id, variants, notifications}) do
    id = result.order.id

    if variants != :digital,
      do: :ok = Orders.invalidate_inventory_availability_for_variants(variants)

    :ok =
      AshNotifications.notify_post_commit(notifications,
        context: %{flow: :late_checkout_replacement, order_id: id}
      )

    :ok = Orders.notify_order_state_change(original_id, :cancelled, :replacement_created)
    :ok = Orders.notify_order_state_change(id, :paid, :payment_succeeded)
    :ok = PaidHandoffs.dispatch_after_commit(result)
    {:ok, %{order_id: id, replayed?: false}}
  end
end
