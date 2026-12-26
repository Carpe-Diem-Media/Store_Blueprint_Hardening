defmodule Store.Workers.RecoverPaystackCheckoutWorker do
  @moduledoc "Polls one interrupted checkout without retrying initialization."
  use Oban.Worker,
    queue: :paystack_checkout_recovery,
    max_attempts: 3,
    unique: [period: :infinity, states: [:scheduled, :available, :executing, :retryable]]

  alias Store.Payments
  alias Store.Payments.Inputs.ObservePaymentIntentInput

  @poll_seconds 60

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"payment_intent_id" => id}}) do
    input = %ObservePaymentIntentInput{payment_intent_id: id}

    case Payments.recover_paystack_checkout_for_system(input) do
      {:unresolved, deadline} ->
        if DateTime.before?(DateTime.add(DateTime.utc_now(), @poll_seconds, :second), deadline),
          do: {:snooze, @poll_seconds},
          else: :ok

      result ->
        result
    end
  end
end
