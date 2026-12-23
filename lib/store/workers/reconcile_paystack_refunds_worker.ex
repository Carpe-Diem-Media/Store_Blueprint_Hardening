defmodule Store.Workers.ReconcilePaystackRefundsWorker do
  @moduledoc false
  use Oban.Worker, queue: :refunds, max_attempts: 3, unique: [period: 55]

  alias Store.Payments.PaystackRefundDispatch

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: PaystackRefundDispatch.run_for_system()
end
