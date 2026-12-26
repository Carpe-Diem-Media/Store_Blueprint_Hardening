defmodule Store.Payments.PaystackRefundObservation do
  @moduledoc """
  Reconciles signed Test Mode notifications for submitted one-time refunds.
  Only an exact provider read can supply the financial outcome.
  """
  alias Store.Payments.Providers.Paystack
  alias Store.Payments.Providers.Paystack.RefundRequest
  alias Store.Payments.{Refund, ReplacementRefund, WebhookReceipt}
  alias Store.Repo
  alias Store.Support.Errors.Error
  alias Store.Support.ID.UUIDv7

  def observe(%WebhookReceipt{
        provider: :paystack,
        verification_status: "verified",
        ingress_route: "webhook",
        event_type: type,
        provider_event_id: event_id,
        payload_sha256: hash,
        raw_body: body
      })
      when is_binary(hash) and is_binary(body) do
    with {:ok, %{"data" => data} = payload} <- Jason.decode(body),
         {:ok, %{event_type: ^type, provider_event_id: ^event_id, amount_minor: amount}} <-
           Paystack.normalize_webhook(Map.put(payload, :signed_body_sha256, hash)),
         "refund-" <> hex <- data["refund_reference"],
         {:ok, <<_::128>> = raw_id} <- Base.decode16(hex, case: :lower),
         %Refund{
           provider: :paystack,
           currency: "ZAR",
           requested_amount_minor: ^amount,
           state: state
         } = refund
         when state in [:submitted, :succeeded, :failed] <-
           Repo.get(Refund, UUIDv7.encode!(raw_id)),
         {:ok, route} <- ReplacementRefund.route(refund),
         {:ok, transaction_id} <-
           purchase_transaction(refund, data["transaction_reference"], route),
         {:ok, bound_id} <- numeric_id(refund.provider_refund_id),
         true <- matches_dispatch?(refund.id, transaction_id, data["integration"], route),
         request = %RefundRequest{
           refund_id: refund.id,
           amount_minor: amount,
           currency: "ZAR",
           transaction_id: transaction_id,
           integration_id: data["integration"],
           provider_refund_id: bound_id
         },
         {:ok, observation} <- Paystack.lookup_refund(request, []),
         {:ok, outcome} <- terminal(observation.status) do
      {:ok, refund, outcome, Integer.to_string(observation.provider_refund_id)}
    else
      {:error, %Error{} = error} -> {:error, error}
      _ -> unresolved()
    end
  end

  def observe(_), do: unresolved()

  # Manually submitted refunds predate the dispatch table. For a Store
  # dispatch the notification must agree with the frozen purchase and account.
  defp matches_dispatch?(id, transaction, integration, route) do
    case Repo.query!(
           "SELECT transaction_id, integration_id FROM paystack_refund_dispatches WHERE refund_id=$1::text::uuid",
           [id]
         ).rows do
      [] -> route == :ordinary
      [[^transaction, ^integration]] -> true
      _ -> false
    end
  end

  defp terminal("processed"), do: {:ok, "refund.succeeded"}
  defp terminal("failed"), do: {:ok, "refund.failed"}
  defp terminal(_), do: unresolved()

  defp numeric_id(value) when is_binary(value) do
    case Integer.parse(value) do
      {id, ""} when id > 0 -> if Integer.to_string(id) == value, do: {:ok, id}, else: unresolved()
      _ -> unresolved()
    end
  end

  defp numeric_id(_), do: unresolved()

  def purchase_transaction(refund, reference) do
    with {:ok, route} <- ReplacementRefund.route(refund) do
      purchase_transaction(refund, reference, route)
    end
  end

  defp purchase_transaction(refund, reference, %{
         reference: reference,
         transaction_id: id,
         gross: gross
       })
       when refund.requested_amount_minor <= gross, do: {:ok, id}

  defp purchase_transaction(_, _, %{}), do: unresolved()

  # An application binds the order and intent. Repeated verification is safe
  # only when the successful evidence agrees on the original transaction.
  defp purchase_transaction(refund, reference, :ordinary) do
    result =
      Repo.query!(
        """
        SELECT DISTINCT e.provider_transaction_id
        FROM payment_applications a
        JOIN payment_intents i ON i.id = a.payment_intent_id AND i.order_id = a.order_id
        JOIN payment_attempts e ON e.payment_intent_id = i.id
        JOIN payment_outcome_certifications c ON c.payment_attempt_id = e.id
          AND c.payment_intent_id = i.id AND c.financial_outcome = 'verified_success'
        WHERE a.order_id = $1::text::uuid AND i.id = $2::text::uuid
          AND a.application_key = 'paid_apply:order:' || a.order_id::text
          AND i.provider = 'paystack' AND i.provider_request_reference = $3
          AND i.currency = 'ZAR' AND i.amount_received_minor >= $4
          AND e.provider = 'paystack' AND e.provider_environment = 'test'
          AND e.observation_source = 'verification' AND e.outcome = 'authoritative_success'
          AND e.provider_reference = i.provider_request_reference
          AND e.amount_minor = i.amount_received_minor AND e.currency = i.currency
          AND NOT EXISTS (SELECT 1 FROM order_line_items l WHERE l.order_id = a.order_id
            AND l.subscription_plan_id_snapshot IS NOT NULL)
        LIMIT 2
        """,
        [refund.order_id, refund.payment_intent_id, reference, refund.requested_amount_minor]
      )

    case result.rows do
      [[id]] -> numeric_id(id)
      _ -> unresolved()
    end
  end

  defp unresolved,
    do:
      {:error, Error.new("PAYMENT_OUTCOME_UNRESOLVED", "Paystack refund requires reconciliation")}
end
