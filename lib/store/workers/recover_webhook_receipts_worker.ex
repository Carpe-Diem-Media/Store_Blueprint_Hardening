defmodule Store.Workers.RecoverWebhookReceiptsWorker do
  @moduledoc false
  use Oban.Worker, queue: :ops, max_attempts: 3, unique: [period: 55]

  alias Store.Payments.WebhookRecovery

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    with {:ok, _count} <- WebhookRecovery.recover_for_system(), do: :ok
  end
end
