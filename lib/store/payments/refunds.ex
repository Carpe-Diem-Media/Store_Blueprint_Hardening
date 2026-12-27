defmodule Store.Payments.Refunds do
  @moduledoc """
  Refund orchestration with lock-based bound checks and replay-safe webhook finalization.
  """

  import Ash.Expr
  require Ash.Query
  require Logger

  alias Ecto.Adapters.SQL
  alias Store.Admin.Authorization
  alias Store.Digital.Facade, as: DigitalFacade
  alias Store.Orders.{Order, OrderAdjustment, OrderLineItem, RefundAdjustment}

  alias Store.Payments.{
    PaymentIntent,
    PaystackRefundDispatch,
    PaystackRefundObservation,
    ProviderEvent,
    Providers,
    Refund,
    RefundAttempt,
    ReplacementRefund,
    WebhookReceipt
  }

  alias Store.Payments.Inputs.RenewalCancellationRemediationInput

  alias Store.Repo
  alias Store.Support.AshNotifications
  alias Store.Support.Errors.Error
  alias Store.Support.Governance.Idempotency
  alias Store.Support.ID.BinaryUuidSort
  alias Store.Support.Time

  @step_up_window_minutes 15

  @type request_attrs :: %{
          required(:order_id) => String.t(),
          required(:payment_intent_id) => String.t(),
          required(:requested_amount_minor) => integer(),
          required(:currency) => String.t(),
          required(:provider) => Providers.provider(),
          optional(:reason) => String.t(),
          optional(:idempotency_key) => String.t(),
          optional(:line_item_ids) => [String.t()],
          optional(:scope_kind) => :full_refund | :partial_refund | :shipping_refund | String.t()
        }

  @spec request_refund(request_attrs(), keyword()) ::
          {:ok, Refund.t()} | {:error, Error.t() | term()}
  def request_refund(attrs, opts \\ []) when is_map(attrs) and is_list(opts) do
    actor = Keyword.get(opts, :actor)
    context = Keyword.get(opts, :context, %{})
    authorize? = Keyword.get(opts, :authorize?, true)

    with {:ok, request} <- normalize_request(attrs),
         :ok <- enforce_refund_actor!(actor, context, authorize?) do
      request_refund_transaction(request, actor, context, authorize?)
    end
  end

  @spec request_renewal_cancellation_remediation_for_system(
          RenewalCancellationRemediationInput.t()
        ) :: {:ok, Refund.t()} | {:error, Error.t() | term()}
  def request_renewal_cancellation_remediation_for_system(
        %RenewalCancellationRemediationInput{} = input
      ) do
    with {:ok, payment_intent} <- fetch_payment_intent(input.payment_intent_id),
         :ok <- ensure_matching_order_id(input.order_id, payment_intent.order_id),
         :ok <- ensure_refundable_payment_intent(payment_intent),
         true <- is_integer(payment_intent.amount_received_minor),
         true <- payment_intent.amount_received_minor > 0 do
      request_refund(
        %{
          order_id: input.order_id,
          payment_intent_id: input.payment_intent_id,
          requested_amount_minor: payment_intent.amount_received_minor,
          currency: payment_intent.currency,
          provider: payment_intent.provider,
          reason: "renewal_collected_after_cancellation",
          scope_kind: :full_refund,
          line_item_ids: [],
          idempotency_key:
            "renewal-cancel-remediation:#{input.renewal_attempt_id}:#{input.payment_intent_id}"
        },
        actor: nil,
        context: %{system?: true},
        authorize?: false
      )
    else
      false ->
        {:error,
         Error.new("REFUND_NOT_ALLOWED", "renewal payment does not have a refundable amount")}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp request_refund_transaction(request, actor, context, authorize?) do
    with {:ok, refund, notifications} <-
           Repo.transaction(fn ->
             run_locked_refund_request(request, actor, context, authorize?)
           end)
           |> normalize_transaction_result(),
         :ok <-
           AshNotifications.notify_post_commit(
             notifications,
             context: %{
               flow: :request_refund,
               order_id: request.order_id,
               payment_intent_id: request.payment_intent_id
             }
           ),
         :ok <- maybe_enqueue_refund_requested(refund) do
      {:ok, refund}
    end
  end

  defp run_locked_refund_request(request, actor, context, authorize?) do
    with {:ok, payment_intent} <- lock_payment_intent_for_update(request.payment_intent_id),
         :ok <- ensure_matching_provider(request.provider, payment_intent.provider),
         :ok <- authorize_capture(request, payment_intent, actor, context, authorize?),
         {:ok, order} <- fetch_order(request.order_id),
         :ok <- validate_replacement_scope(request, payment_intent, order),
         :ok <- ensure_matching_currency(request.currency, payment_intent.currency),
         {:ok, existing_refund} <-
           find_refund_by_idempotency_key_for_update(request.idempotency_key),
         :ok <- ensure_existing_refund_or_order_refundable(existing_refund, order),
         {:ok, refund, notifications} <-
           create_or_reuse_refund(
             existing_refund,
             request,
             payment_intent,
             actor,
             context,
             authorize?
           ) do
      {:ok, refund, notifications}
    else
      {:error, %Error{} = error} -> Repo.rollback(error)
      {:error, other} -> Repo.rollback(other)
    end
  end

  defp validate_replacement_scope(_, %{order_id: id}, %{id: id}), do: :ok
  defp validate_replacement_scope(_, _, %{billing_country_code: nil}), do: :ok

  defp validate_replacement_scope(%{scope_kind: :shipping_refund}, _, _),
    do: {:error, Error.new("REFUND_NOT_ALLOWED", "Digital replacements have no shipping charge")}

  # Capture has already matched the allocated gross to the finalized total.
  # Full scope means the entire original base, never just a remaining balance.
  defp validate_replacement_scope(%{scope_kind: :full_refund} = request, _, order) do
    if request.line_item_ids == [] and request.requested_amount_minor == order.grand_total_minor,
      do: :ok,
      else:
        {:error,
         Error.new(
           "REFUND_NOT_ALLOWED",
           "Full refund requires the entire replacement without line targets"
         )}
  end

  defp validate_replacement_scope(%{line_item_ids: []}, _, _), do: :ok

  defp validate_replacement_scope(%{line_item_ids: ids}, _, order) do
    query = OrderLineItem |> Ash.Query.filter(expr(order_id == ^order.id and id in ^ids))

    with {:ok, count} <- Ash.count(query, domain: Store.Orders, authorize?: false) do
      if count == length(ids),
        do: :ok,
        else: {:error, Error.new("REFUND_NOT_ALLOWED", "Select lines from the replacement order")}
    end
  end

  defp authorize_capture(%{order_id: id}, %{order_id: id} = intent, _, _, _),
    do: ensure_refundable_payment_intent(intent)

  defp authorize_capture(%{provider: :paystack} = request, intent, actor, context, true)
       when is_map(context) and not is_struct(context) and
              not is_map_key(context, :late_refund_step_up) do
    order_id = request.order_id

    with {:ok, ^order_id} <- Ecto.UUID.cast(order_id),
         :ok <- enforce_refund_actor!(actor, context, true),
         {:ok, _} <- ReplacementRefund.capture_for_request(request.order_id, intent.id) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, Error.new("VALIDATION_ERROR", "Invalid replacement order ID")}
    end
  end

  defp authorize_capture(request, intent, _, _, _),
    do: ensure_matching_order_id(request.order_id, intent.order_id)

  defp normalize_transaction_result({:ok, {:ok, refund, notifications}})
       when is_list(notifications),
       do: {:ok, refund, notifications}

  defp normalize_transaction_result({:ok, other}) do
    {:error,
     Error.new("INTERNAL_ERROR", "invalid transaction result shape", %{
       result: inspect(other)
     })}
  end

  defp normalize_transaction_result({:error, %Error{} = error}), do: {:error, error}
  defp normalize_transaction_result({:error, other}), do: {:error, other}

  @spec process_refund_webhook_receipt(WebhookReceipt.t(), keyword()) ::
          :ok | {:discard, String.t()} | {:error, term()}
  def process_refund_webhook_receipt(receipt, opts \\ [])

  def process_refund_webhook_receipt(%WebhookReceipt{provider: :paystack} = receipt, _opts) do
    with :ok <- Providers.ensure_enabled_provider(:paystack),
         {:ok, refund, outcome, provider_id} <- PaystackRefundObservation.observe(receipt),
         payload = %{"refund" => %{"id" => provider_id}, "event_type" => outcome},
         {:ok, key} <-
           ingest_provider_event(receipt, payload, receipt.event_type, receipt.provider_event_id),
         {:ok, _attempt} <-
           record_refund_attempt(
             refund,
             payload,
             receipt.provider_event_id,
             key,
             outcome
           ) do
      apply_refund_event(refund, payload, outcome)
    end
  end

  def process_refund_webhook_receipt(%WebhookReceipt{} = receipt, _opts) do
    with :ok <- Providers.ensure_enabled_provider(receipt.provider),
         {:ok, payload} <- decode_webhook_payload(receipt.raw_body),
         {:ok, event_type} <- extract_event_type(payload),
         true <- refund_event?(event_type),
         {:ok, provider_event_id} <- extract_provider_event_id(payload),
         {:ok, provider_event_key} <-
           ingest_provider_event(receipt, payload, event_type, provider_event_id),
         {:ok, refund} <- find_refund_for_event(receipt.provider, payload),
         {:ok, _attempt_or_duplicate} <-
           record_refund_attempt(
             refund,
             payload,
             provider_event_id,
             provider_event_key,
             event_type
           ),
         :ok <- apply_refund_event(refund, payload, event_type) do
      :ok
    else
      false -> {:discard, "not a refund event"}
      {:discard, reason} -> {:discard, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  # Historical receipts may have been acknowledged after success committed without
  # an adjustment. Only the recorded successful attempt can identify the refund.
  def repair_processed_adjustment_for_system(%WebhookReceipt{
        processing_status: "processed",
        verification_status: "verified",
        provider: provider,
        provider_event_id: event_id,
        event_type: type
      })
      when is_binary(event_id) and type in ["refund.succeeded", "charge.refunded"] do
    key = Idempotency.provider_event_key(provider, event_id)

    case find_refund_attempt_by_provider_event_key(key) do
      {:ok,
       %RefundAttempt{
         provider: ^provider,
         provider_event_id: ^event_id,
         outcome: "succeeded",
         refund_id: id
       }} ->
        repair_successful_adjustment(provider, id)

      {:ok, _} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  def repair_processed_adjustment_for_system(%WebhookReceipt{}), do: :ok

  defp repair_successful_adjustment(provider, id) do
    query =
      refunds_for_provider(provider)
      |> Ash.Query.filter(expr(id == ^id and state == :succeeded))
      |> Ash.Query.lock("FOR UPDATE")

    result =
      Repo.transaction(fn ->
        with {:ok, %Refund{} = refund} <-
               Ash.read_one(query, domain: Store.Payments, authorize?: false),
             {:ok, notifications} <- ensure_refund_adjustment(refund) do
          notifications
        else
          {:ok, nil} -> []
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:ok, notifications} <- result do
      AshNotifications.notify_post_commit(notifications,
        context: %{flow: :repair_refund_adjustment, refund_id: id}
      )
    end
  end

  @spec refundable_base_minor(String.t(), integer()) :: {:ok, integer()} | {:error, Error.t()}
  def refundable_base_minor(order_id, captured_amount_minor)
      when is_binary(order_id) and is_integer(captured_amount_minor) do
    case fetch_order(order_id) do
      {:ok, %Order{totals_finalized_at: %DateTime{}, grand_total_minor: grand_total_minor}} ->
        {:ok, min(captured_amount_minor, grand_total_minor)}

      {:ok, %Order{}} ->
        refundable_snapshot_base_minor(order_id, captured_amount_minor)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp refundable_snapshot_base_minor(order_id, captured_amount_minor) do
    with {:ok, line_total} <- sum_order_line_item_net_total(order_id),
         {:ok, adjustment_total} <- sum_order_adjustments(order_id) do
      snapshot_total = line_total + adjustment_total
      {:ok, min(captured_amount_minor, snapshot_total)}
    end
  end

  @spec refundable_remaining_minor(String.t(), String.t(), integer()) ::
          {:ok, integer()} | {:error, Error.t()}
  def refundable_remaining_minor(order_id, payment_intent_id, captured_amount_minor)
      when is_binary(order_id) and is_binary(payment_intent_id) and
             is_integer(captured_amount_minor) do
    with {:ok, base_minor} <- refundable_base_minor(order_id, captured_amount_minor),
         {:ok, successful_refunds_minor} <- sum_successful_refunds(order_id, payment_intent_id) do
      {:ok, base_minor - successful_refunds_minor}
    end
  end

  @spec refundable_request_remaining_minor(String.t(), String.t(), integer()) ::
          {:ok, integer()} | {:error, Error.t()}
  def refundable_request_remaining_minor(order_id, payment_intent_id, captured_amount_minor)
      when is_binary(order_id) and is_binary(payment_intent_id) and
             is_integer(captured_amount_minor) do
    with {:ok, base_minor} <- refundable_base_minor(order_id, captured_amount_minor),
         {:ok, committed_refunds_minor} <- sum_committed_refunds(order_id, payment_intent_id) do
      {:ok, base_minor - committed_refunds_minor}
    end
  end

  defp create_or_reuse_refund(
         %Refund{} = existing_refund,
         request,
         _payment_intent,
         _actor,
         _context,
         _authorize?
       ) do
    request_fingerprint =
      Idempotency.refund_request_fingerprint(
        request.scope_hash,
        request.requested_amount_minor,
        request.currency,
        request.reason,
        request.scope_kind
      )

    existing_fingerprint =
      Idempotency.refund_request_fingerprint(
        existing_refund.scope_hash,
        existing_refund.requested_amount_minor,
        existing_refund.currency,
        existing_refund.reason,
        existing_refund.scope_kind
      )

    if existing_refund.order_id == request.order_id and
         existing_refund.payment_intent_id == request.payment_intent_id and
         existing_refund.provider == request.provider and
         request_fingerprint == existing_fingerprint do
      {:ok, existing_refund, []}
    else
      {:error,
       Error.new(
         "IDEMPOTENCY_KEY_REUSE_MISMATCH",
         "idempotency key reused with different refund payload"
       )}
    end
  end

  defp create_or_reuse_refund(nil, request, payment_intent, actor, context, authorize?) do
    with {:ok, remaining_minor} <-
           refundable_request_remaining_minor(
             request.order_id,
             payment_intent.id,
             payment_intent.amount_received_minor
           ),
         :ok <-
           ensure_requested_amount_within_remaining(
             request.requested_amount_minor,
             remaining_minor
           ) do
      attrs = %{
        order_id: request.order_id,
        payment_intent_id: request.payment_intent_id,
        provider: request.provider,
        requested_amount_minor: request.requested_amount_minor,
        currency: request.currency,
        reason: request.reason,
        scope_hash: request.scope_hash,
        scope_kind: request.scope_kind,
        line_item_ids: request.line_item_ids,
        idempotency_key: request.idempotency_key,
        requested_by_user_id: actor && Map.get(actor, :id),
        requested_at: DateTime.utc_now()
      }

      Refund
      |> Ash.Changeset.for_create(:request, attrs, context: context)
      |> Ash.create(
        domain: Store.Payments,
        actor: actor,
        context: context,
        authorize?: false,
        return_notifications?: true
      )
      |> record_dispatch(payment_intent, authorize?)
    end
  end

  defp record_dispatch({:ok, refund, _notifications} = result, intent, authorize?) do
    with :ok <- PaystackRefundDispatch.record(refund, intent, authorize?), do: result
  end

  defp record_dispatch({:error, _} = error, _, _), do: error

  defp decode_webhook_payload(raw_body) when is_binary(raw_body) do
    case Jason.decode(raw_body) do
      {:ok, payload} -> {:ok, payload}
      _ -> {:discard, "invalid refund webhook payload"}
    end
  end

  defp decode_webhook_payload(_), do: {:discard, "invalid refund webhook payload"}

  defp extract_event_type(payload) do
    case Map.get(payload, "event_type") || Map.get(payload, "type") do
      event_type when is_binary(event_type) -> {:ok, event_type}
      _ -> {:discard, "missing refund event_type"}
    end
  end

  defp refund_event?(event_type) when is_binary(event_type) do
    String.starts_with?(event_type, "refund.") or event_type == "charge.refunded"
  end

  defp extract_provider_event_id(payload) do
    event_id =
      Map.get(payload, "provider_event_id") ||
        Map.get(payload, "event_id") ||
        Map.get(payload, "id")

    case event_id do
      value when is_binary(value) -> {:ok, value}
      _ -> {:discard, "missing provider_event_id"}
    end
  end

  defp ingest_provider_event(receipt, payload, event_type, provider_event_id) do
    attrs = %{
      provider: receipt.provider,
      provider_event_id: provider_event_id,
      provider_event_key: Idempotency.provider_event_key(receipt.provider, provider_event_id),
      event_type: event_type,
      payload_sha256: Idempotency.payload_hash(payload),
      received_at: receipt.received_at
    }

    ProviderEvent
    |> Ash.Changeset.for_create(:ingest, attrs, context: %{system?: true})
    |> Ash.create(domain: Store.Payments, authorize?: false, context: %{system?: true})
    |> case do
      {:ok, event} -> {:ok, event.provider_event_key}
      {:error, reason} -> {:error, reason}
    end
  end

  defp find_refund_for_event(provider, payload) do
    idempotency_key =
      get_in(payload, ["refund", "idempotency_key"]) || Map.get(payload, "idempotency_key")

    provider_refund_id =
      get_in(payload, ["refund", "provider_refund_id"]) || get_in(payload, ["refund", "id"])

    with {:ok, maybe_refund} <- find_refund_by_idempotency_key(provider, idempotency_key) do
      case maybe_refund do
        %Refund{} = refund ->
          {:ok, refund}

        nil ->
          find_refund_by_provider_refund_id(provider, provider_refund_id)
      end
    end
  end

  # Requests created before provider validation may disagree with the captured intent.
  defp refunds_for_provider(provider) do
    Refund
    |> Ash.Query.filter(expr(provider == ^provider and payment_intent.provider == ^provider))
  end

  defp find_refund_by_idempotency_key(_provider, nil), do: {:ok, nil}

  defp find_refund_by_idempotency_key(provider, idempotency_key)
       when is_binary(idempotency_key) do
    refunds_for_provider(provider)
    |> Ash.Query.filter(expr(idempotency_key == ^idempotency_key))
    |> Ash.read_one(domain: Store.Payments, authorize?: false)
  end

  defp find_refund_by_provider_refund_id(_provider, nil),
    do: {:discard, "refund not found for webhook"}

  defp find_refund_by_provider_refund_id(provider, provider_refund_id)
       when is_binary(provider_refund_id) do
    refunds_for_provider(provider)
    |> Ash.Query.filter(expr(provider_refund_id == ^provider_refund_id))
    |> Ash.read_one(domain: Store.Payments, authorize?: false)
    |> case do
      {:ok, nil} -> {:discard, "refund not found for webhook"}
      result -> result
    end
  end

  defp record_refund_attempt(
         refund,
         payload,
         provider_event_id,
         provider_event_key,
         event_type
       ) do
    case find_refund_attempt_by_provider_event_key(provider_event_key) do
      {:ok, %RefundAttempt{} = existing_attempt} ->
        {:ok, existing_attempt}

      {:ok, nil} ->
        with {:ok, sequence_no} <- next_refund_attempt_sequence_no(refund.id) do
          attrs = %{
            refund_id: refund.id,
            provider: refund.provider,
            provider_event_id: provider_event_id,
            provider_event_key: provider_event_key,
            provider_refund_id: get_in(payload, ["refund", "id"]),
            outcome: refund_attempt_outcome(event_type),
            payload_sha256: Idempotency.payload_hash(payload),
            attempted_at: DateTime.utc_now(),
            sequence_no: sequence_no
          }

          RefundAttempt
          |> Ash.Changeset.for_create(:record, attrs, context: %{system?: true})
          |> Ash.create(domain: Store.Payments, authorize?: false, context: %{system?: true})
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp find_refund_attempt_by_provider_event_key(provider_event_key) do
    query = RefundAttempt |> Ash.Query.filter(expr(provider_event_key == ^provider_event_key))

    case Ash.read(query, domain: Store.Payments, authorize?: false) do
      {:ok, [attempt | _]} -> {:ok, attempt}
      {:ok, []} -> {:ok, nil}
      {:error, error} -> {:error, error}
    end
  end

  defp next_refund_attempt_sequence_no(refund_id) do
    query =
      "SELECT COALESCE(MAX(sequence_no), 0)::bigint FROM refund_attempts WHERE refund_id::text = $1"

    case SQL.query(Repo, query, [refund_id]) do
      {:ok, %{rows: [[max_sequence_no]]}} ->
        {:ok, max_sequence_no + 1}

      {:error, _} ->
        {:error, Error.new("INTERNAL_ERROR", "unable to determine refund attempt sequence")}
    end
  end

  defp refund_attempt_outcome(event_type)
       when event_type in ["refund.succeeded", "charge.refunded"],
       do: "succeeded"

  defp refund_attempt_outcome("refund.failed"), do: "failed"
  defp refund_attempt_outcome(_), do: "ignored"

  # A lookup is provider evidence, but it is not a webhook delivery.
  def reconcile_paystack_for_system(
        %Refund{provider: :paystack, id: id} = refund,
        %{refund_id: id} = request
      ) do
    with {:ok, observation} <- Providers.Paystack.lookup_refund(request, []),
         {:ok, bound} <-
           bind_paystack_id(refund, Integer.to_string(observation.provider_refund_id)),
         true <- observation.status in ["processed", "failed"] do
      settle_lookup_for_system(bound, observation.status)
    else
      false -> {:error, Error.new("PAYMENT_OUTCOME_UNRESOLVED", "refund still pending")}
      error -> error
    end
  end

  defp bind_paystack_id(%Refund{provider_refund_id: id} = refund, id), do: {:ok, refund}

  defp bind_paystack_id(%Refund{provider_refund_id: nil} = refund, id) do
    refund
    |> Ash.Changeset.for_update(:bind_paystack_refund, %{provider_refund_id: id},
      context: %{system?: true}
    )
    |> Ash.update(domain: Store.Payments, authorize?: false)
  end

  defp settle_lookup_for_system(%Refund{provider: :paystack} = refund, status)
       when status in ["processed", "failed"] do
    outcome = if status == "processed", do: "refund.succeeded", else: "refund.failed"
    event_id = "lookup:" <> refund.id <> ":" <> status
    key = Idempotency.provider_event_key(:paystack, event_id)
    payload = %{"refund" => %{"id" => refund.provider_refund_id}, "event_type" => outcome}

    with {:ok, _} <- record_refund_attempt(refund, payload, event_id, key, outcome) do
      apply_refund_event(refund, payload, outcome)
    end
  end

  defp apply_refund_event(refund, payload, event_type)
       when event_type in ["refund.succeeded", "charge.refunded", "refund.failed"] do
    target = if event_type == "refund.failed", do: :failed, else: :succeeded

    with {:ok, {updated, route}, notifications} <-
           Repo.transaction(fn -> finalize_refund_locked(refund.id, target, payload) end)
           |> normalize_transaction_result(),
         :ok <-
           AshNotifications.notify_post_commit(notifications,
             context: %{flow: :finalize_refund, refund_id: updated.id}
           ) do
      after_refund_commit(updated, route)
    end
  end

  defp apply_refund_event(_refund, _payload, _event_type), do: :ok

  defp finalize_refund_locked(id, target, payload) do
    query = Refund |> Ash.Query.filter(expr(id == ^id)) |> Ash.Query.lock("FOR UPDATE")

    with {:ok, %Refund{} = current} <-
           Ash.read_one(query, domain: Store.Payments, authorize?: false),
         {:ok, route} <- ReplacementRefund.route(current),
         {:ok, updated, notifications} <- transition_refund(current, target, payload),
         {:ok, adjustment_notifications} <- ensure_refund_adjustment(updated),
         {:ok, order_notifications} <- settle_replacement(updated, route) do
      {:ok, {updated, route}, notifications ++ adjustment_notifications ++ order_notifications}
    else
      {:ok, nil} -> Repo.rollback(Error.new("NOT_FOUND", "refund not found"))
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp transition_refund(%Refund{state: target} = refund, target, _payload), do: {:ok, refund, []}

  defp transition_refund(%Refund{state: state} = refund, target, payload)
       when state in [:requested, :submitted] do
    {action, attrs} =
      case target do
        :succeeded ->
          {:mark_succeeded,
           %{
             provider_refund_id: get_in(payload, ["refund", "id"]) || refund.provider_refund_id,
             finalized_at: DateTime.utc_now()
           }}

        :failed ->
          {:mark_failed, %{finalized_at: DateTime.utc_now()}}
      end

    refund
    |> Ash.Changeset.for_update(action, attrs, context: %{system?: true})
    |> Ash.update(
      domain: Store.Payments,
      authorize?: false,
      context: %{system?: true},
      return_notifications?: true
    )
  end

  defp transition_refund(_, _, _),
    do: {:error, Error.new("PAYMENT_OUTCOME_UNRESOLVED", "conflicting refund outcome")}

  defp settle_replacement(_, :ordinary), do: {:ok, []}
  defp settle_replacement(%Refund{state: :failed}, _), do: {:ok, []}

  defp settle_replacement(refund, %{gross: gross}) do
    # Different partial refunds can complete concurrently. Read the successful
    # total in a new statement after locking their common replacement.
    query =
      Order
      |> Ash.Query.filter(expr(id == ^refund.order_id))
      |> Ash.Query.lock("FOR NO KEY UPDATE")

    with {:ok, order} <- Ash.read_one(query, domain: Store.Orders, authorize?: false),
         {:ok, remaining} <- refundable_remaining_minor(order.id, refund.payment_intent_id, gross),
         {:ok, settled, notifications} <- finish_replacement(order, remaining),
         :ok <- revoke_replacement_grants(refund, settled) do
      {:ok, notifications}
    end
  end

  defp finish_replacement(%Order{state: :paid} = order, 0) do
    order
    |> Ash.Changeset.for_update(:mark_refunded, %{}, context: %{system?: true})
    |> Ash.update(domain: Store.Orders, authorize?: false, return_notifications?: true)
  end

  defp finish_replacement(order, _), do: {:ok, order, []}

  defp revoke_replacement_grants(_, %Order{billing_country_code: nil}), do: :ok

  defp revoke_replacement_grants(refund, order) do
    with {:ok, _} <- DigitalFacade.apply_locked_refund_revocation_for_system(refund, order),
         do: :ok
  end

  defp after_refund_commit(%Refund{state: :failed}, _), do: :ok

  defp after_refund_commit(%Refund{state: :succeeded} = refund, %{original_id: original_id}) do
    :ok = Store.Orders.notify_late_checkout_change(original_id, :cancelled, :replacement_refund)
    maybe_enqueue_refund_processed(refund)
  end

  defp after_refund_commit(%Refund{state: :succeeded} = refund, :ordinary) do
    with :ok <- maybe_mark_order_refunded(refund.order_id, refund.payment_intent_id),
         :ok <- maybe_apply_digital_revocation(refund) do
      maybe_enqueue_refund_processed(refund)
    end
  end

  defp ensure_refund_adjustment(%Refund{state: :failed}), do: {:ok, []}

  # Replay also repairs successes committed before adjustments became atomic.
  defp ensure_refund_adjustment(%Refund{state: :succeeded} = refund) do
    query = RefundAdjustment |> Ash.Query.filter(expr(refund_id == ^refund.id))

    case Ash.read_one(query, domain: Store.Orders, authorize?: false, context: %{system?: true}) do
      {:ok, %RefundAdjustment{}} -> {:ok, []}
      {:ok, nil} -> create_refund_adjustment(refund)
      {:error, reason} -> {:error, reason}
    end
  end

  defp create_refund_adjustment(refund) do
    attrs = %{
      order_id: refund.order_id,
      refund_id: refund.id,
      currency: refund.currency,
      kind: "refund",
      amount_minor: -refund.requested_amount_minor,
      reason: refund.reason
    }

    RefundAdjustment
    |> Ash.Changeset.for_create(:create, attrs, context: %{system?: true})
    |> Ash.create(
      domain: Store.Orders,
      authorize?: false,
      context: %{system?: true},
      return_notifications?: true
    )
    |> case do
      {:ok, _adjustment, notifications} -> {:ok, notifications}
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_mark_order_refunded(order_id, payment_intent_id) do
    with {:ok, payment_intent} <- fetch_payment_intent(payment_intent_id),
         {:ok, order} <- fetch_order(order_id),
         {:ok, remaining_minor} <-
           refundable_remaining_minor(
             order_id,
             payment_intent_id,
             payment_intent.amount_received_minor
           ) do
      maybe_transition_order_refunded(order, remaining_minor)
    end
  end

  defp maybe_transition_order_refunded(%Order{state: :refunded}, _remaining_minor), do: :ok

  defp maybe_transition_order_refunded(%Order{state: state}, _remaining_minor)
       when state != :paid, do: :ok

  defp maybe_transition_order_refunded(%Order{}, remaining_minor) when remaining_minor > 0,
    do: :ok

  defp maybe_transition_order_refunded(%Order{} = order, _remaining_minor) do
    order
    |> Ash.Changeset.for_update(:mark_refunded, %{}, context: %{system?: true})
    |> Ash.update(domain: Store.Orders, authorize?: false, context: %{system?: true})
    |> case do
      {:ok, _updated_order} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_order(order_id) do
    query = Order |> Ash.Query.filter(expr(id == ^order_id))

    case Ash.read(query, domain: Store.Orders, authorize?: false) do
      {:ok, [order | _]} -> {:ok, order}
      {:ok, []} -> {:error, Error.new("REFUND_NOT_ALLOWED", "order not found for refund")}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_payment_intent(payment_intent_id) do
    query = PaymentIntent |> Ash.Query.filter(expr(id == ^payment_intent_id))

    case Ash.read(query, domain: Store.Payments, authorize?: false) do
      {:ok, [payment_intent | _]} ->
        {:ok, payment_intent}

      {:ok, []} ->
        {:error, Error.new("REFUND_NOT_ALLOWED", "payment intent not found for refund")}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp enforce_refund_actor!(_actor, _context, false), do: :ok

  defp enforce_refund_actor!(actor, context, true) do
    cond do
      Authorization.has_any_role?(actor, [:super_admin, :admin]) == false ->
        {:error, Error.new("FORBIDDEN", "forbidden")}

      step_up_recent?(context, @step_up_window_minutes) == false ->
        {:error,
         Error.new("STEP_UP_REQUIRED", "step-up required", %{
           required_window_minutes: @step_up_window_minutes,
           step_up_last_at_utc: nil
         })}

      true ->
        :ok
    end
  end

  defp step_up_recent?(context, window_minutes) do
    window_usec = Time.minutes_to_usec(window_minutes)

    case Map.get(context, :step_up_at_mono_usec) do
      value when is_integer(value) ->
        Time.within_window_usec?(value, window_usec)

      value when is_binary(value) ->
        case Integer.parse(value) do
          {parsed_value, ""} -> Time.within_window_usec?(parsed_value, window_usec)
          _ -> false
        end

      _ ->
        false
    end
  end

  defp normalize_request(attrs) do
    fields = extract_request_fields(attrs)

    with {:ok, provider} <- normalize_provider(fields.provider),
         :ok <- Providers.ensure_enabled_provider(provider),
         normalized_fields <- Map.put(fields, :provider, provider),
         :ok <- validate_request_fields(normalized_fields) do
      {:ok, finalize_request_fields(normalized_fields)}
    end
  end

  defp extract_request_fields(attrs) do
    %{
      order_id: attr(attrs, :order_id),
      payment_intent_id: attr(attrs, :payment_intent_id),
      requested_amount_minor: attr(attrs, :requested_amount_minor),
      currency: attr(attrs, :currency),
      reason: attr(attrs, :reason, "unspecified"),
      provider: attr(attrs, :provider),
      provided_idempotency_key: attr(attrs, :idempotency_key),
      line_item_ids: attr(attrs, :line_item_ids, []),
      scope_kind: attr(attrs, :scope_kind, :partial_refund)
    }
  end

  defp validate_request_fields(fields) do
    [
      require_binary(fields.order_id, "order_id is required"),
      require_binary(fields.payment_intent_id, "payment_intent_id is required"),
      require_positive_integer(
        fields.requested_amount_minor,
        "requested_amount_minor must be positive"
      ),
      require_binary(fields.currency, "currency is required"),
      require_binary(fields.reason, "reason must be a string"),
      require_list(fields.line_item_ids, "line_item_ids must be a list"),
      validate_scope_kind(fields.scope_kind),
      validate_line_item_ids(fields.line_item_ids)
    ]
    |> Enum.find(:ok, &(&1 != :ok))
  end

  defp finalize_request_fields(fields) do
    normalized_line_item_ids = normalize_line_item_ids(fields.line_item_ids)
    scope_kind = normalize_scope_kind(fields.scope_kind)
    scope_hash = Idempotency.refund_scope_hash(normalized_line_item_ids)

    deterministic_idempotency_key =
      Idempotency.refund_idempotency_key(
        fields.order_id,
        fields.requested_amount_minor,
        fields.reason,
        scope_hash
      )

    idempotency_key =
      if is_binary(fields.provided_idempotency_key) do
        fields.provided_idempotency_key
      else
        deterministic_idempotency_key
      end

    %{
      order_id: fields.order_id,
      payment_intent_id: fields.payment_intent_id,
      requested_amount_minor: fields.requested_amount_minor,
      currency: fields.currency,
      reason: fields.reason,
      provider: fields.provider,
      scope_hash: scope_hash,
      scope_kind: scope_kind,
      line_item_ids: normalized_line_item_ids,
      idempotency_key: idempotency_key
    }
  end

  defp validate_scope_kind(scope_kind)
       when scope_kind in [:full_refund, :partial_refund, :shipping_refund],
       do: :ok

  defp validate_scope_kind(scope_kind) when is_binary(scope_kind) do
    case String.trim(scope_kind) do
      "full_refund" -> :ok
      "partial_refund" -> :ok
      "shipping_refund" -> :ok
      _ -> {:error, Error.new("VALIDATION_ERROR", "scope_kind is invalid")}
    end
  end

  defp validate_scope_kind(_scope_kind),
    do: {:error, Error.new("VALIDATION_ERROR", "scope_kind is invalid")}

  defp normalize_provider(nil) do
    {:error,
     Error.new(
       "PAYMENT_PROVIDER_SELECTION_REQUIRED",
       "payment provider selection is required"
     )}
  end

  defp normalize_provider(provider_input) do
    case Providers.normalize_provider(provider_input) do
      :unknown ->
        {:error, Error.new("PAYMENT_PROVIDER_UNSUPPORTED", "payment provider is unsupported")}

      known ->
        if Providers.known_provider?(known) do
          {:ok, known}
        else
          {:error, Error.new("PAYMENT_PROVIDER_UNSUPPORTED", "payment provider is unsupported")}
        end
    end
  end

  defp validate_line_item_ids(line_item_ids) when is_list(line_item_ids) do
    case Enum.find(line_item_ids, &(not valid_uuid?(&1))) do
      nil -> :ok
      _invalid -> {:error, Error.new("VALIDATION_ERROR", "line_item_ids must contain UUIDs")}
    end
  end

  defp validate_line_item_ids(_line_item_ids),
    do: {:error, Error.new("VALIDATION_ERROR", "line_item_ids must contain UUIDs")}

  defp normalize_scope_kind(scope_kind)
       when scope_kind in [:full_refund, :partial_refund, :shipping_refund],
       do: scope_kind

  defp normalize_scope_kind(scope_kind) when is_binary(scope_kind) do
    case String.trim(scope_kind) do
      "full_refund" -> :full_refund
      "partial_refund" -> :partial_refund
      "shipping_refund" -> :shipping_refund
      _ -> :partial_refund
    end
  end

  defp normalize_scope_kind(_scope_kind), do: :partial_refund

  defp normalize_line_item_ids(line_item_ids) when is_list(line_item_ids) do
    line_item_ids
    |> Enum.filter(&valid_uuid?/1)
    |> BinaryUuidSort.sort_uuids()
    |> Enum.uniq()
  end

  defp normalize_line_item_ids(_line_item_ids), do: []

  defp valid_uuid?(value) when is_binary(value), do: match?({:ok, _}, Ecto.UUID.cast(value))
  defp valid_uuid?(_value), do: false

  defp require_binary(value, _message) when is_binary(value), do: :ok

  defp require_binary(_value, message) do
    {:error, Error.new("VALIDATION_ERROR", message)}
  end

  defp require_positive_integer(value, _message) when is_integer(value) and value > 0, do: :ok

  defp require_positive_integer(_value, message) do
    {:error, Error.new("VALIDATION_ERROR", message)}
  end

  defp require_list(value, _message) when is_list(value), do: :ok

  defp require_list(_value, message) do
    {:error, Error.new("VALIDATION_ERROR", message)}
  end

  defp attr(attrs, key, default \\ nil) do
    Map.get(attrs, key, Map.get(attrs, Atom.to_string(key), default))
  end

  defp lock_payment_intent_for_update(payment_intent_id) do
    query = """
    SELECT id::text, state, amount_received_minor, currency, order_id::text, provider, provider_request_reference
    FROM payment_intents
    WHERE id::text = $1
    FOR UPDATE
    """

    case SQL.query(Repo, query, [payment_intent_id]) do
      {:ok,
       %{rows: [[id, state, amount_received_minor, currency, order_id, provider, reference]]}} ->
        {:ok,
         %{
           id: id,
           state: state,
           provider: Providers.normalize_provider(provider),
           provider_request_reference: reference,
           amount_received_minor: amount_received_minor || 0,
           currency: currency,
           order_id: order_id
         }}

      {:ok, %{rows: []}} ->
        {:error, Error.new("REFUND_NOT_ALLOWED", "payment intent not found")}

      {:error, _reason} ->
        {:error, Error.new("INTERNAL_ERROR", "unable to lock payment intent")}
    end
  end

  defp ensure_refundable_payment_intent(%{state: "succeeded"}), do: :ok
  defp ensure_refundable_payment_intent(%{state: :succeeded}), do: :ok

  defp ensure_refundable_payment_intent(_payment_intent) do
    {:error, Error.new("REFUND_NOT_ALLOWED", "refund requires succeeded payment intent")}
  end

  defp ensure_matching_provider(provider, provider), do: :ok

  defp ensure_matching_provider(_, _) do
    {:error, Error.new("REFUND_NOT_ALLOWED", "refund provider must match payment intent")}
  end

  defp ensure_matching_order_id(order_id, order_id), do: :ok

  defp ensure_matching_order_id(_requested_order_id, _payment_order_id) do
    {:error, Error.new("REFUND_NOT_ALLOWED", "payment intent is not attached to requested order")}
  end

  defp ensure_matching_currency(currency, currency), do: :ok

  defp ensure_matching_currency(_requested_currency, _payment_currency) do
    {:error, Error.new("CURRENCY_MISMATCH", "refund currency must match payment intent currency")}
  end

  defp ensure_order_state_allows_refund(%Order{state: :paid}), do: :ok

  defp ensure_order_state_allows_refund(_order) do
    {:error, Error.new("REFUND_NOT_ALLOWED", "refund requires paid order state")}
  end

  defp ensure_existing_refund_or_order_refundable(%Refund{}, _order), do: :ok

  defp ensure_existing_refund_or_order_refundable(nil, order),
    do: ensure_order_state_allows_refund(order)

  defp find_refund_by_idempotency_key_for_update(idempotency_key) do
    query = """
    SELECT id::text
    FROM refunds
    WHERE idempotency_key = $1
    FOR UPDATE
    """

    case SQL.query(Repo, query, [idempotency_key]) do
      {:ok, %{rows: [[refund_id]]}} ->
        query = Refund |> Ash.Query.filter(expr(id == ^refund_id))

        case Ash.read(query, domain: Store.Payments, authorize?: false) do
          {:ok, [refund | _]} -> {:ok, refund}
          {:ok, []} -> {:ok, nil}
          {:error, error} -> {:error, error}
        end

      {:ok, %{rows: []}} ->
        {:ok, nil}

      {:error, _reason} ->
        {:error, Error.new("INTERNAL_ERROR", "unable to read existing refund")}
    end
  end

  defp ensure_requested_amount_within_remaining(requested_amount_minor, remaining_minor)
       when requested_amount_minor <= remaining_minor do
    :ok
  end

  defp ensure_requested_amount_within_remaining(_requested_amount_minor, _remaining_minor) do
    {:error, Error.new("REFUND_EXCEEDS_REFUNDABLE", "refund amount exceeds refundable remaining")}
  end

  defp sum_order_line_item_net_total(order_id) do
    query = OrderLineItem |> Ash.Query.filter(expr(order_id == ^order_id))

    case Ash.read(query, domain: Store.Orders, authorize?: false) do
      {:ok, line_items} ->
        total =
          Enum.reduce(line_items, 0, fn line_item, acc ->
            acc + (line_item.net_line_total_minor || 0)
          end)

        {:ok, total}

      {:error, _reason} ->
        {:error,
         Error.new("INTERNAL_ERROR", "unable to read order line items for refund calculation")}
    end
  end

  defp sum_order_adjustments(order_id) do
    query = OrderAdjustment |> Ash.Query.filter(expr(order_id == ^order_id))

    case Ash.read(query, domain: Store.Orders, authorize?: false) do
      {:ok, adjustments} ->
        total =
          Enum.reduce(adjustments, 0, fn adjustment, acc ->
            acc + (adjustment.amount_minor || 0)
          end)

        {:ok, total}

      {:error, _reason} ->
        {:error,
         Error.new("INTERNAL_ERROR", "unable to read order adjustments for refund calculation")}
    end
  end

  defp sum_successful_refunds(order_id, payment_intent_id) do
    query =
      Refund
      |> Ash.Query.filter(
        expr(
          order_id == ^order_id and payment_intent_id == ^payment_intent_id and
            state == :succeeded
        )
      )

    case Ash.read(query, domain: Store.Payments, authorize?: false) do
      {:ok, refunds} ->
        total = Enum.reduce(refunds, 0, fn refund, acc -> acc + refund.requested_amount_minor end)
        {:ok, total}

      {:error, _reason} ->
        {:error, Error.new("INTERNAL_ERROR", "unable to read successful refunds")}
    end
  end

  defp sum_committed_refunds(order_id, payment_intent_id) do
    query =
      Refund
      |> Ash.Query.filter(
        expr(
          order_id == ^order_id and payment_intent_id == ^payment_intent_id and
            state in [:requested, :submitted, :succeeded]
        )
      )

    case Ash.read(query, domain: Store.Payments, authorize?: false) do
      {:ok, refunds} ->
        total = Enum.reduce(refunds, 0, fn refund, acc -> acc + refund.requested_amount_minor end)
        {:ok, total}

      {:error, _reason} ->
        {:error, Error.new("INTERNAL_ERROR", "unable to read committed refunds")}
    end
  end

  defp maybe_enqueue_refund_requested(%Refund{} = refund) do
    case Store.Comms.enqueue_refund_requested_for_system(refund.id) do
      {:ok, _outbox} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "refund_requested_enqueue_failed refund_id=#{refund.id} reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  defp maybe_enqueue_refund_processed(%Refund{} = refund) do
    case Store.Comms.enqueue_refund_processed_for_system(refund.id) do
      {:ok, _outbox} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "refund_processed_enqueue_failed refund_id=#{refund.id} reason=#{inspect(reason)}"
        )

        :ok
    end
  end

  defp maybe_apply_digital_revocation(%Refund{} = refund) do
    case DigitalFacade.apply_refund_revocation_for_system(refund) do
      {:ok, _result} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "refund_digital_revocation_failed refund_id=#{refund.id} reason=#{inspect(reason)}"
        )

        {:error, reason}
    end
  end
end
