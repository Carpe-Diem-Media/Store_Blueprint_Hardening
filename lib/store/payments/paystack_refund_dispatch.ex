defmodule Store.Payments.PaystackRefundDispatch do
  @moduledoc """
  Durable Test Mode refund work. The first committed claim alone permits a
  POST. Every later attempt reads the same reference, even after a crash.
  """
  require Ash.Query
  alias Store.Payments.{PaystackRefundObservation, Providers, Refund, Refunds, ReplacementRefund}
  alias Store.Payments.Providers.Paystack
  alias Store.Payments.Providers.Paystack.RefundRequest
  alias Store.Repo
  alias Store.Subscriptions.Facade, as: Subscriptions
  alias Store.Support.AshNotifications

  @due "completed_at IS NULL AND attempts < 10 AND next_attempt_at <= timezone('utc', now())"

  # Only a new, stepped-up admin request can opt into dispatch. Replaying an
  # older request or recording cancellation remediation never creates work.
  def record(
        %Refund{provider: :paystack, currency: "ZAR", requested_by_user_id: id} = refund,
        %{provider_request_reference: "checkout-" <> _ = ref},
        true
      )
      when is_binary(id) do
    case integration() do
      nil ->
        :ok

      integration ->
        # First subscription purchases also use checkout references.
        with {:ok, false} <-
               Subscriptions.order_has_subscription_lines_for_system(refund.order_id),
             {:ok, transaction} <- PaystackRefundObservation.purchase_transaction(refund, ref) do
          %{num_rows: 1} =
            Repo.query!(
              """
              INSERT INTO paystack_refund_dispatches (refund_id, transaction_id, integration_id, amount_minor)
              VALUES ($1::text::uuid, $2, $3, $4)
              """,
              [refund.id, transaction, integration, refund.requested_amount_minor]
            )

          :ok
        else
          {:ok, true} -> :ok
          {:error, _} = error -> error
        end
    end
  end

  def record(_, _, _), do: :ok

  defp integration do
    id = Application.get_env(:store, :paystack_refund_integration_id)

    if Application.get_env(:store, :paystack_refund_test_mode) == true and is_integer(id) and
         id > 0,
       do: id
  end

  def run_for_system(refund_id \\ nil) do
    if id = integration() do
      with :ok <- Providers.ensure_enabled_provider(:paystack),
           :ok <- Paystack.validate_refund_credentials() do
        rows =
          Repo.query!(
            """
            SELECT refund_id::text FROM paystack_refund_dispatches WHERE #{@due}
            AND integration_id = $1 AND ($2::text IS NULL OR refund_id = $2::text::uuid) ORDER BY next_attempt_at, refund_id LIMIT 10
            """,
            [id, refund_id]
          ).rows

        Enum.each(rows, &process(hd(&1), id))
      end
    else
      :ok
    end
  end

  defp process(id, integration) do
    with {:ok, {refund, request, submit?, notifications}} <-
           Repo.transaction(fn -> claim(id, integration) end),
         :ok <-
           AshNotifications.notify_post_commit(notifications,
             context: %{flow: :paystack_refund, refund_id: id}
           ),
         :ok <- maybe_submit(request, submit?),
         :ok <- Refunds.reconcile_paystack_for_system(refund, request) do
      Repo.query!(
        "UPDATE paystack_refund_dispatches SET completed_at = timezone('utc', now()) WHERE refund_id=$1::text::uuid",
        [id]
      )
    end
  end

  defp claim(id, integration) do
    case Repo.query!(
           """
           UPDATE paystack_refund_dispatches SET attempts = attempts + 1,
             next_attempt_at = timezone('utc', now()) + interval '1 minute' * (1 << attempts)
           WHERE refund_id = $1::text::uuid AND integration_id = $2 AND #{@due}
           RETURNING transaction_id, amount_minor, attempts
           """,
           [id, integration]
         ).rows do
      [] ->
        :skip

      [[transaction, amount, attempt]] ->
        refund =
          Refund
          |> Ash.Query.filter(id == ^id)
          |> Ash.Query.lock("FOR UPDATE")
          |> Ash.read_one!(domain: Store.Payments, authorize?: false)

        request = %RefundRequest{
          refund_id: id,
          transaction_id: transaction,
          integration_id: integration,
          amount_minor: amount,
          currency: "ZAR"
        }

        case ReplacementRefund.route(refund) do
          {:ok, :ordinary} ->
            prepare(refund, request, attempt)

          {:ok, %{transaction_id: ^transaction, gross: gross}} when amount <= gross ->
            prepare(refund, request, attempt)

          _ ->
            :skip
        end
    end
  end

  defp prepare(%Refund{state: :cancelled} = refund, _, _) do
    %{num_rows: 1} =
      Repo.query!(
        "UPDATE paystack_refund_dispatches SET completed_at = timezone('utc', now()) WHERE refund_id=$1::text::uuid",
        [refund.id]
      )

    :skip
  end

  defp prepare(
         %Refund{
           state: :requested,
           provider: :paystack,
           provider_refund_id: nil,
           requested_amount_minor: amount
         } = refund,
         %{amount_minor: amount} = request,
         1
       ) do
    case refund
         |> Ash.Changeset.for_update(:mark_submitted, %{submitted_at: DateTime.utc_now()},
           context: %{system?: true}
         )
         |> Ash.update(domain: Store.Payments, authorize?: false, return_notifications?: true) do
      {:ok, updated, notifications} -> {updated, request, true, notifications}
      {:error, error} -> Repo.rollback(error)
    end
  end

  defp prepare(
         %Refund{provider: :paystack, state: state, requested_amount_minor: amount} = refund,
         %{amount_minor: amount} = request,
         _
       )
       when state in [:submitted, :failed, :succeeded] do
    bound = if refund.provider_refund_id, do: String.to_integer(refund.provider_refund_id)
    {refund, %{request | provider_refund_id: bound}, false, []}
  end

  defp prepare(_, _, _), do: :skip

  defp maybe_submit(_, false), do: :ok

  defp maybe_submit(request, true) do
    with {:ok, :verify_by_reference} <- Paystack.submit_refund(request, []), do: :ok
  end
end
