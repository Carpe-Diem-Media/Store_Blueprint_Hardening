# Installed only inside the private DEV/TEST fixture. No runtime CLI or caller input.
:ok = :logger.set_primary_config(:level, :none)
Code.require_file("membership_transaction_proof.ex", __DIR__)

defmodule TransactionProbe do
  @moduledoc false
  alias Store.MembershipTransactionProof, as: Proof
  alias Store.Orders.MembershipAcceptanceManifest.Proposal
  alias Store.Orders.MembershipWriterBoundary
  alias Store.Repo

  @compile {:no_warn_undefined, CommitProof}
  @writer "model_b_allocation_writer"
  @database "model_b_role_proof"
  @order "01940000-0000-7000-8000-000000000001"
  @revision "01940000-0000-7000-8000-000000000002"
  @occurrence "01940000-0000-7000-8000-000000000003"
  @rate "01940000-0000-7000-8000-000000000004"

  defp run!(mode) do
    :error = Application.fetch_env(:store, Repo)
    :error = Application.fetch_env(:store, Store.DirectRepo)
    Repo = Repo.get_dynamic_repo()
    # after startup, registry must be empty
    [] = Ecto.Repo.all_running()

    %{"database" => @database, "host" => host, "port" => 5432, "password" => password} =
      "/opt/store-membership-writer/credentials.json" |> File.read!() |> Jason.decode!()

    true = is_binary(password) and byte_size(password) > 0
    {:ok, address} = :inet.parse_ipv4_address(String.to_charlist(host))
    {:ok, ^address} = :inet.getaddr(~c"jc381-scram-proof", :inet)

    {:ok, pool} =
      Repo.start_link(
        name: nil,
        pool_size: 1,
        pool_count: 1,
        hostname: host,
        port: 5432,
        username: @writer,
        password: password,
        database: @database,
        parameters: [default_transaction_read_only: "on", transaction_timeout: "10s"],
        connect_timeout: 5000,
        timeout: 5000,
        log: false,
        show_sensitive_data_on_connection_error: false
      )

    previous = Repo.put_dynamic_repo(pool)

    try do
      [^pool] = Ecto.Repo.all_running()

      transaction!(mode)
    after
      Repo.put_dynamic_repo(previous)
      Supervisor.stop(pool, :normal, 2000)
      false = Process.alive?(pool)
    end
  end

  defp transaction!(mode) do
    Repo.transaction(fn -> run_transaction!(mode) end, timeout: 10_000)
  rescue
    error in Postgrex.Error ->
      # Only the deferred trigger after the completed callback qualifies.
      if mode == :deferred and is_list(Process.get(:awaiting_commit)) and
           error.postgres[:pg_code] == "23514" and
           error.postgres[:message] == "unsupported or inconsistent membership tax context" do
        {:error, {:rejected_at_commit, Process.delete(:awaiting_commit)}}
      else
        reraise error, __STACKTRACE__
      end
  end

  defp run_transaction!(mode) do
    access = if mode == :replay, do: "READ ONLY", else: "READ WRITE"
    %{command: :set} = Repo.query!("SET TRANSACTION ISOLATION LEVEL READ COMMITTED, " <> access)
    Proof.budgets!()
    identity = attest!(mode)
    outcome = perform!(mode, identity)
    ^identity = attest!(mode)
    paths = MembershipWriterBoundary.runtime_evidence!()
    if mode == :rollback, do: Repo.rollback({:verified, paths})
    if mode == :deferred, do: Process.put(:awaiting_commit, paths)
    {outcome, paths}
  end

  defp perform!(:replay, _identity) do
    CommitProof.replay!()
    :replay
  end

  defp perform!(:commit, _identity) do
    case CommitProof.submit!(CommitProof.occurrence()) do
      {:ok, %{status: :staged}} -> :commit
      {:ok, %{status: :replay}} -> :retry
    end
  end

  defp perform!(mode, {backend, _} = identity) do
    %{rows: [[fingerprint]]} =
      Repo.query!(
        "SELECT fingerprint FROM public.membership_offer_revisions WHERE id=$1",
        [Ecto.UUID.dump!(@revision)]
      )

    proposal = %Proposal{
      order_id: @order,
      occurrence_key: @occurrence,
      offer_revision_id: @revision,
      offer_fingerprint: fingerprint
    }

    if mode == :rollback do
      {:ok, ^identity} = Proof.exercise!(proposal, @rate, "JC274ZERO")
    else
      occurrence = CommitProof.occurrence()
      true = proposal.offer_fingerprint == occurrence.offer_fingerprint

      :deferred = mode
      :staged = CommitProof.construct!(:deferred, backend, @rate, "JC274ZERO")
    end

    mode
  end

  defp attest!(mode) do
    access = if mode == :replay, do: :read_only, else: :read_write
    {:ok, identity, ^access} = MembershipWriterBoundary.transaction_identity()
    identity
  end

  def main!(mode) do
    for app <- [:ecto_sql, :postgrex, :ash] do
      {:ok, _} = Application.ensure_all_started(app)
    end

    if mode != :rollback do
      Code.require_file("membership_allocation_writer.exs", __DIR__)
      Code.require_file("model_b_commit_proof.exs", __DIR__)
    end

    {status, paths} = result!(mode, run!(mode))

    IO.puts(Jason.encode!(%{status: status, executable_paths: paths}))
    if status == "MANIFEST_LOCK_TIMEOUT", do: System.halt(43)
  rescue
    error in Postgrex.Error ->
      if error.postgres[:pg_code] in ["57014", "25P03", "25P04", "55P03"], do: System.halt(44)
      System.halt(1)
  catch
    _, _ -> System.halt(1)
  end

  defp result!(profile, {:error, :writer_transaction_timeout}) do
    if profile == :commit and Process.delete(:child_lock_timeout) == true do
      IO.puts("CHILD_LOCK_TIMEOUT_55P03")
    end

    System.halt(44)
  end

  defp result!(mode, result) do
    case {mode, result} do
      {:rollback, {:error, {:verified, paths}}} ->
        {"WRITER_ROLLBACK_VERIFIED", paths}

      {_, {:error, :manifest_lock_timeout}} ->
        {"MANIFEST_LOCK_TIMEOUT", MembershipWriterBoundary.runtime_evidence!()}

      {:commit, {:ok, {:commit, paths}}} ->
        {"WRITER_COMMIT_VERIFIED", paths}

      {:commit, {:ok, {:retry, paths}}} ->
        {"WRITER_RETRY_VERIFIED", paths}

      {:replay, {:ok, {:replay, paths}}} ->
        {"WRITER_REPLAY_VERIFIED", paths}

      {:deferred, {:error, {:rejected_at_commit, paths}}} ->
        {"WRITER_DEFERRED_VERIFIED", paths}
    end
  end
end
