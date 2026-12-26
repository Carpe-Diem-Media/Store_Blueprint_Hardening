defmodule Store.Payments.LateRefundReservations do
  @moduledoc "Staff approvals against verified, unapplied charges. Only explicit new submissions create work."

  alias Store.Accounts.LateRefundStepUp
  alias Store.Admin.{AuditLog, Authorization}
  alias Store.Payments.Inputs.ReserveLateRefundInput
  alias Store.Payments.LateRefundDispatch
  alias Store.Repo
  alias Store.Support.AshNotifications
  alias Store.Support.Errors.Error
  alias Store.Support.Governance.Checks.StepUpRecent

  def authorize(actor, %{late_refund_step_up: proof}) do
    authorize(actor, LateRefundStepUp.context(actor, proof))
  end

  def authorize(actor, context) do
    cond do
      not Authorization.has_any_role?(actor, [:admin, :super_admin]) ->
        {:error, Error.new("FORBIDDEN", "Administrator access required")}

      not is_map(context) or
          not StepUpRecent.match?(actor, Map.take(context, [:step_up_at_mono_usec]), []) ->
        {:error,
         Error.new("STEP_UP_REQUIRED", "Reauthentication required", %{
           required_window_minutes: 15,
           step_up_last_at_utc: nil
         })}

      true ->
        :ok
    end
  end

  def reserve(actor, %ReserveLateRefundInput{} = input, context) do
    with :ok <- authorize(actor, context),
         {:ok, input} <- ReserveLateRefundInput.validate(input),
         {:ok, {result, notifications}} <-
           Repo.transaction(fn ->
             reserve_locked(actor, input, context)
           end),
         :ok <-
           AshNotifications.notify_post_commit(notifications,
             context: %{flow: :late_refund_reservation, reservation_id: result.id}
           ) do
      {:ok, result}
    end
  end

  defp reserve_locked(actor, input, context) do
    # Match checkout application lock order. Read the register and balance in a
    # new statement after waiting, so concurrent commits are visible.
    with {:ok, intent_id} <- lock_charge(input.payment_attempt_id),
         :ok <- authorize(actor, context),
         {:ok, charge} <- verified_charge(intent_id, input.payment_attempt_id) do
      case replay(input, actor.id, charge) do
        nil -> approve(input, actor.id, charge)
        existing -> existing
      end
    else
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  @doc false
  def lock_charge(attempt_id) do
    result =
      Repo.query!(
        """
        SELECT i.id::text FROM payment_attempts a
        JOIN payment_intents i ON i.id = a.payment_intent_id
        JOIN orders o ON o.id = i.order_id
        WHERE a.id = $1::text::uuid FOR UPDATE OF o
        """,
        [attempt_id]
      )

    case result.rows do
      [[intent_id]] ->
        %{num_rows: 1} =
          Repo.query!("SELECT id FROM payment_intents WHERE id = $1::text::uuid FOR UPDATE", [
            intent_id
          ])

        {:ok, intent_id}

      [] ->
        not_allowed()
    end
  end

  @doc false
  def verified_charge(intent_id, attempt_id) do
    # A later certified observation of the same transaction identifies the
    # same balance, even when DISTINCT ON selects a different attempt.
    result =
      Repo.query!(
        """
        SELECT v.order_id::text, v.provider_transaction_id, v.amount_minor,
               v.amount_minor - COALESCE((
                 SELECT l.amount_minor FROM late_checkout_allocations l
                 WHERE l.payment_intent_id = v.payment_intent_id
                   AND l.provider_transaction_id = v.provider_transaction_id
               ), 0) - COALESCE((
                 SELECT SUM(r.amount_minor)::bigint FROM late_refund_reservations r
                 LEFT JOIN late_refund_dispatches d ON d.reservation_id = r.id
                 WHERE d.status IS DISTINCT FROM 'failed' AND r.payment_intent_id = v.payment_intent_id
                   AND r.provider_transaction_id = v.provider_transaction_id
               ), 0)
        FROM paystack_late_checkouts v
        JOIN orders o ON o.id = v.order_id AND o.state = 'cancelled'
        JOIN payment_attempts a ON a.payment_intent_id = v.payment_intent_id
          AND a.provider_transaction_id = v.provider_transaction_id
        JOIN payment_outcome_certifications c ON c.payment_attempt_id = a.id
          AND c.payment_intent_id = a.payment_intent_id AND c.financial_outcome = 'verified_success'
        WHERE v.payment_intent_id = $1::text::uuid AND a.id = $2::text::uuid
          AND v.provenance = 'setup_expired' AND a.provider = 'paystack'
          AND a.provider_environment = 'test' AND a.observation_source = 'verification'
          AND a.provider_reference_kind = 'transaction_reference' AND a.provider_reference = v.provider_reference
          AND a.raw_provider_status = 'success' AND a.outcome = 'authoritative_success'
          AND a.currency = 'ZAR' AND a.amount_minor = v.amount_minor
        """,
        [intent_id, attempt_id]
      )

    case result.rows do
      [[order_id, transaction, gross, available]] ->
        {:ok,
         %{
           order_id: order_id,
           intent_id: intent_id,
           transaction: transaction,
           gross: gross,
           available: available
         }}

      [] ->
        not_allowed()
    end
  end

  defp not_allowed,
    do:
      {:error,
       Error.new(
         "REFUND_NOT_ALLOWED",
         "A verified charge on an expired, cancelled checkout is required"
       )}

  defp replay(input, actor_id, charge) do
    result =
      Repo.query!(
        """
        SELECT id::text, actor_id::text, payment_intent_id::text, provider_transaction_id,
               amount_minor, available_before_minor, reason,
               (SELECT d.integration_id FROM late_refund_dispatches d WHERE d.reservation_id = r.id)
        FROM late_refund_reservations r WHERE request_id = $1::text::uuid
        """,
        [input.request_id]
      )

    fingerprint = [
      actor_id,
      charge.intent_id,
      charge.transaction,
      input.amount_minor,
      input.expected_available_minor,
      input.reason,
      input.submission_integration_id
    ]

    case result.rows do
      [] ->
        nil

      [[id | ^fingerprint]] ->
        {%{id: id, replayed?: true}, []}

      [_] ->
        Repo.rollback(Error.new("IDEMPOTENCY_KEY_REUSE_MISMATCH", "Approval request changed"))
    end
  end

  defp approve(input, actor_id, charge) do
    cond do
      input.submit? and LateRefundDispatch.integration() != input.submission_integration_id ->
        Repo.rollback(
          Error.new("REFUND_NOT_ALLOWED", "Test Mode submission is unavailable or changed")
        )

      input.expected_available_minor != charge.available ->
        Repo.rollback(Error.new("STALE_RECORD", "The available balance changed"))

      input.amount_minor > charge.available ->
        Repo.rollback(
          Error.new("REFUND_EXCEEDS_REFUNDABLE", "Amount exceeds the available balance")
        )

      true ->
        insert(input, actor_id, charge)
    end
  end

  defp insert(input, actor_id, charge) do
    result =
      Repo.query!(
        """
        INSERT INTO late_refund_reservations
          (request_id, actor_id, order_id, payment_intent_id, payment_attempt_id, provider_transaction_id,
           currency, gross_minor, available_before_minor, amount_minor, reason, customer_confirmed)
        VALUES ($1::text::uuid, $2::text::uuid, $3::text::uuid, $4::text::uuid, $5::text::uuid,
                $6, 'ZAR', $7, $8, $9, $10, true)
        ON CONFLICT (request_id) DO NOTHING RETURNING id::text
        """,
        [
          input.request_id,
          actor_id,
          charge.order_id,
          charge.intent_id,
          input.payment_attempt_id,
          charge.transaction,
          charge.gross,
          charge.available,
          input.amount_minor,
          input.reason
        ],
        log: false
      )

    case result.rows do
      [[id]] ->
        if input.submit? do
          :ok =
            LateRefundDispatch.record(
              id,
              input.submission_integration_id,
              charge,
              input.amount_minor
            )
        end

        notifications =
          audit!(id, actor_id, "LATE_REFUND_RESERVED", input.request_id, %{
            amount_minor: input.amount_minor,
            currency: input.currency,
            submission_approved: input.submit?
          })

        {%{id: id, replayed?: false}, notifications}

      [] ->
        replay(input, actor_id, charge)
    end
  end

  @doc false
  def audit!(id, actor_id, action, request_id, meta, resource \\ "late_refund_reservations") do
    attrs = %{
      action: action,
      actor_id: actor_id,
      record_id: id,
      resource: resource,
      request_id: request_id,
      meta: meta
    }

    AuditLog
    |> Ash.Changeset.for_create(:create, attrs, context: %{system?: true})
    |> Ash.create(
      domain: Store.Admin,
      authorize?: false,
      return_notifications?: true,
      context: %{system?: true}
    )
    |> case do
      {:ok, _, notifications} ->
        notifications

      {:error, _} ->
        Repo.rollback(Error.new("INTERNAL_ERROR", "Unable to audit late checkout decision"))
    end
  end
end
