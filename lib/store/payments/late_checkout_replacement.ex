defmodule Store.Payments.LateCheckoutReplacement do
  @moduledoc "Allocates one intact certified late charge to a physical or scheduled subscription replacement."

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
        {:error, Error.new("VALIDATION_ERROR", "Confirm customer wishes and stock availability")}

      {:error, _} = error ->
        error
    end
  end

  defp locked(actor, input, context) do
    with {:ok, intent_id} <- LateRefundReservations.lock_charge(input.payment_attempt_id),
         :ok <- authorize(actor, context),
         {:ok, charge} <-
           LateRefundReservations.verified_charge(intent_id, input.payment_attempt_id) do
      decide(actor, input, charge, context)
    else
      {:error, error} -> Repo.rollback(error)
    end
  end

  defp decide(actor, input, charge, context) do
    fingerprint = [actor.id, charge.intent_id, charge.transaction, input.request_id]

    result =
      Repo.query!(
        """
        SELECT id::text, replacement_order_id::text, actor_id::text, payment_intent_id::text,
               provider_transaction_id, request_id::text
        FROM late_checkout_allocations WHERE order_id=$1::text::uuid OR request_id=$2::text::uuid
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

  defp copy!(%ReplaceLateCheckoutInput{}, charge),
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
    variants = items |> Enum.map(& &1.variant_id) |> Enum.uniq()
    count = length(variants)

    attrs = %{
      order_id: id,
      payment_intent_id: charge.intent_id,
      application_key: "paid_apply:order:#{id}"
    }

    opts = Keyword.put(@system, :return_notifications?, true)

    with {:ok, false} <- DigitalFacade.order_has_digital_assets_for_system(charge.order_id),
         {:ok, _} <- Orders.reserve_inventory_for_checkout(id, items, invalidate?: false),
         {:ok, application, applied} <-
           Ash.create(PaymentApplication, attrs, [action: :apply_once] ++ opts),
         {:ok, %{consumed_count: ^count}} <-
           Orders.consume_reservations_for_order(id, invalidate?: false),
         {:ok, order} <- Ash.get(Order, id, @system),
         {:ok, paid, marked} <- Ash.update(order, %{}, [action: :mark_paid] ++ opts),
         :ok <- authorize(actor, context),
         {allocation_id, audit} = allocate!(actor.id, input, charge, application),
         route = LateSubscriptionStarts.record!(allocation_id, input, length(items)),
         result = %{applied?: true, order: paid, payment_intent: %{id: charge.intent_id}},
         :ok <- PaidHandoffs.record_for_system(result, route) do
      {result, charge.order_id, variants, applied ++ marked ++ audit}
    else
      {:ok, true} ->
        Repo.rollback(Error.new("VALIDATION_ERROR", "Digital purchases cannot be replaced"))

      {:ok, %{consumed_count: _}} ->
        Repo.rollback(Error.new("OUT_OF_STOCK", "Incomplete stock reservation"))

      {:error, error} ->
        Repo.rollback(error)
    end
  end

  defp allocate!(actor_id, input, charge, application) do
    result =
      Repo.query!(
        """
        INSERT INTO late_checkout_allocations
          (request_id, actor_id, order_id, replacement_order_id, payment_application_id,
           payment_intent_id, payment_attempt_id, provider_transaction_id, amount_minor,
           currency, customer_confirmed, availability_confirmed)
        VALUES ($1::text::uuid,$2::text::uuid,$3::text::uuid,$4::text::uuid,$5::text::uuid,
                $6::text::uuid,$7::text::uuid,$8,$9,'ZAR',true,true)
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
          charge.gross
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
    :ok = Orders.invalidate_inventory_availability_for_variants(variants)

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
