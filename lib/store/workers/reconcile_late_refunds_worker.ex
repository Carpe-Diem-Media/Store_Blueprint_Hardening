defmodule Store.Workers.ReconcileLateRefundsWorker do
  @moduledoc "Poll approved late checkout refunds independently of paid-order refunds."
  use Oban.Worker, queue: :refunds, max_attempts: 3, unique: [period: 55]

  alias Store.Payments.Facade

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: Facade.reconcile_late_refunds_for_system()
end
