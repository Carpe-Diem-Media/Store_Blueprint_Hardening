defmodule Store.Payments.LateRefundDispatch do
  @moduledoc """
  One explicit Test Mode submission per late reservation. A lost claim or
  ambiguous response leaves only reference lookup authority.
  """
  alias Store.Orders
  alias Store.Payments.{LateRefundReservations, Providers}
  alias Store.Payments.Providers.Paystack
  alias Store.Payments.Providers.Paystack.RefundRequest
  alias Store.Repo
  alias Store.Support.AshNotifications

  @due "d.status = 'pending' AND d.attempts < 10 AND d.next_attempt_at <= timezone('utc', now())"

  def integration do
    with true <- Application.get_env(:store, :paystack_late_refund_test_mode, false) == true,
         id when is_integer(id) and id in 1..9_223_372_036_854_775_807 <-
           Application.get_env(:store, :paystack_refund_integration_id),
         :ok <- Providers.ensure_enabled_provider(:paystack),
         :ok <- Paystack.validate_refund_credentials() do
      id
    else
      _ -> nil
    end
  end

  def record(id, integration, charge, amount) do
    %{num_rows: 1} =
      Repo.query!(
        """
        INSERT INTO late_refund_dispatches (reservation_id, integration_id, transaction_id, amount_minor)
        VALUES ($1::text::uuid, $2, $3, $4)
        """,
        [id, integration, charge.transaction, amount]
      )

    :ok
  end

  def run_for_system(reservation_id \\ nil) do
    if Repo.in_transaction?(), do: raise("late refund dispatch requires an independent commit")

    if account = integration() do
      due =
        Repo.query!(
          """
          SELECT d.reservation_id::text FROM late_refund_dispatches d
          WHERE #{@due} AND d.integration_id = $1
            AND ($2::text IS NULL OR d.reservation_id = $2::text::uuid)
          ORDER BY d.next_attempt_at, d.reservation_id LIMIT 10
          """,
          [account, reservation_id]
        )

      Enum.each(due.rows, fn [id] -> process(id, account) end)
    end

    :ok
  end

  # A single autocommitted conditional UPDATE arbitrates competing sweepers.
  # The increment is durable before any HTTP, including on worker death.
  defp process(id, account) do
    claim =
      Repo.query!(
        """
        UPDATE late_refund_dispatches d SET attempts = d.attempts + 1,
          next_attempt_at = timezone('utc', now()) + interval '1 minute' * (1 << d.attempts)
        WHERE d.reservation_id = $1::text::uuid AND d.integration_id = $2 AND #{@due}
        RETURNING d.transaction_id, d.amount_minor, d.provider_refund_id, d.attempts
        """,
        [id, account]
      )

    with [[transaction, amount, bound, attempt]] <- claim.rows,
         ^account <- integration(),
         request = %RefundRequest{
           refund_id: id,
           integration_id: account,
           transaction_id: String.to_integer(transaction),
           amount_minor: amount,
           currency: "ZAR",
           provider_refund_id: bound && String.to_integer(bound)
         },
         :ok <- submit_once(request, attempt),
         {:ok, observation} <- Paystack.lookup_refund(request, []) do
      apply_observation(request, observation)
    end
  end

  defp submit_once(request, 1) do
    with {:ok, :verify_by_reference} <- Paystack.submit_refund(request, []), do: :ok
  end

  defp submit_once(_, _), do: :ok

  defp apply_observation(request, observation) do
    with {:ok, {notifications, order_id}} <-
           Repo.transaction(fn -> reconcile(request, observation) end),
         :ok <-
           AshNotifications.notify_post_commit(notifications,
             context: %{flow: :late_refund, reservation_id: request.refund_id}
           ) do
      if order_id,
        do: Orders.notify_late_checkout_change(order_id, :cancelled, :late_refund_settled)
    end
  rescue
    # A provider ID already bound to a different reservation cannot settle this one.
    error in Postgrex.Error ->
      if error.postgres[:constraint] == "late_refund_provider_identity",
        do: :ok,
        else: reraise(error, __STACKTRACE__)
  end

  defp reconcile(request, observation) do
    id = request.refund_id

    [[attempt_id, order_id]] =
      Repo.query!(
        "SELECT payment_attempt_id::text, order_id::text FROM late_refund_reservations WHERE id=$1::text::uuid",
        [id]
      ).rows

    {:ok, _} = LateRefundReservations.lock_charge(attempt_id)
    provider_id = Integer.to_string(observation.provider_refund_id)

    # Pin the first exact identity, including pending results. Concurrent or
    # reordered reads cannot change that identity or a terminal outcome.
    result =
      Repo.query!(
        """
        UPDATE late_refund_dispatches SET provider_refund_id = $2
        WHERE reservation_id = $1::text::uuid AND status = 'pending'
          AND (provider_refund_id IS NULL OR provider_refund_id = $2)
        """,
        [id, provider_id]
      )

    case {result.num_rows, observation.status} do
      {1, "processed"} ->
        {finish(request, "processed", -request.amount_minor, "LATE_REFUND_SETTLED"), order_id}

      {1, "failed"} ->
        {finish(request, "failed", 0, "LATE_REFUND_RELEASED"), nil}

      _ ->
        {[], nil}
    end
  end

  defp finish(request, status, adjustment, action) do
    %{num_rows: 1} =
      Repo.query!(
        """
        UPDATE late_refund_dispatches SET status = $2, adjustment_minor = $3,
          completed_at = timezone('utc', clock_timestamp())
        WHERE reservation_id = $1::text::uuid AND status = 'pending'
        """,
        [request.refund_id, status, adjustment]
      )

    LateRefundReservations.audit!(request.refund_id, nil, action, nil, %{
      amount_minor: request.amount_minor,
      currency: request.currency,
      adjustment_minor: adjustment
    })
  end
end
