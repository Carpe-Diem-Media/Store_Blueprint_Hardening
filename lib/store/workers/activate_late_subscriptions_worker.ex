defmodule Store.Workers.ActivateLateSubscriptionsWorker do
  @moduledoc "Revisits due and interrupted replacement starts independently of renewals."
  use Oban.Worker, queue: :subscriptions, max_attempts: 3, unique: [period: 55]

  alias Store.Subscriptions.Facade

  @impl Oban.Worker
  def perform(%Oban.Job{}), do: Facade.activate_due_replacements_for_system()
end
