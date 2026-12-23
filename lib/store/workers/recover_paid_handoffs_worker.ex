defmodule Store.Workers.RecoverPaidHandoffsWorker do
  @moduledoc false
  use Oban.Worker, queue: :ops, max_attempts: 3, unique: [period: 55]

  alias Store.Payments.PaidHandoffs

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    with {:ok, _} <- PaidHandoffs.recover_for_system(),
         {:ok, _} <- PaidHandoffs.rescue_stale_for_system(),
         do: :ok
  end
end
