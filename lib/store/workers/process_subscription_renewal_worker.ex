defmodule Store.Workers.ProcessSubscriptionRenewalWorker do
  @moduledoc false

  # A completed technical noop must not block a later business retry.
  # Retained cancelled jobs deduplicate later sweeps. Normal Oban pruning can
  # permit another job; strict rejection still prevents provider submission.
  use Oban.Worker,
    queue: :subscriptions,
    max_attempts: 5,
    unique: [
      period: :infinity,
      fields: [:worker, :args],
      states: [:suspended, :available, :scheduled, :executing, :retryable, :cancelled]
    ]

  alias Store.Subscriptions.Facade, as: SubscriptionsFacade
  alias Store.Support.Errors.Error

  @doc false
  def enqueue(subscription_id, renewal_key, opts \\ []) do
    %{"subscription_id" => subscription_id, "renewal_key" => renewal_key}
    |> new(opts)
    |> Oban.insert()
    |> enqueue_result()
  end

  # Oban Basic may return a conflict with no row when the unique lock is busy.
  @doc false
  def enqueue_result({:ok, %Oban.Job{id: id, conflict?: true, state: state}})
      when is_integer(id) and state in ["cancelled", "suspended"], do: {:ok, :protected}

  def enqueue_result({:ok, %Oban.Job{id: id, state: state, conflict?: conflict?}})
      when is_integer(id) and state in ["available", "scheduled", "executing", "retryable"] do
    if conflict?, do: {:ok, :existing}, else: {:ok, :inserted}
  end

  def enqueue_result({:ok, %Oban.Job{}}),
    do: {:error, Error.new("INTERNAL_ERROR", "renewal job insertion was not confirmed")}

  def enqueue_result({:error, reason}), do: {:error, reason}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"subscription_id" => subscription_id} = args})
      when is_binary(subscription_id) do
    opts =
      case Map.get(args, "renewal_key") do
        renewal_key when is_binary(renewal_key) -> [renewal_key: renewal_key]
        _ -> []
      end

    case SubscriptionsFacade.process_due_subscription_renewal_for_system(
           subscription_id,
           Keyword.put(opts, :oban_renewal?, true)
         ) do
      {:ok, :processed} ->
        :ok

      {:ok, :noop} ->
        :ok

      {:error,
       %{
         code: "RENEWAL_DISPATCH_UNAVAILABLE",
         meta: %{reason: :provider_revocation_fencing_unsupported} = meta
       } = reason}
      when not is_map_key(meta, :cleanup_failure) and not is_map_key(meta, :preflight_failure) ->
        {:cancel, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def perform(_job), do: {:discard, "missing subscription_id"}
end
