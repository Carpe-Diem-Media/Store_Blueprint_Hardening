defmodule Store.Workers.RescuePaystackCheckoutPollsWorker do
  @moduledoc "Recovers abandoned Paystack verification jobs without contacting the provider."

  use Oban.Worker, queue: :ops, max_attempts: 3, unique: [period: 55]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    with {:ok, _jobs} <- Store.Payments.rescue_paystack_checkout_polls_for_system(), do: :ok
  end
end
