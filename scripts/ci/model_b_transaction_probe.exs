# Installed only inside the private DEV/TEST fixture. No runtime CLI or caller input.
:ok = :logger.set_primary_config(:level, :none)
Code.require_file("membership_transaction_proof.ex", __DIR__)

defmodule RollbackProbe do
  @moduledoc false
  alias Store.MembershipTransactionProof, as: Proof
  alias Store.Orders.MembershipAcceptanceManifest.Proposal
  alias Store.Orders.MembershipWriterBoundary
  alias Store.Repo

  @writer "model_b_allocation_writer"
  @database "model_b_role_proof"
  @order "01940000-0000-7000-8000-000000000001"
  @revision "01940000-0000-7000-8000-000000000002"
  @occurrence "01940000-0000-7000-8000-000000000003"
  @rate "01940000-0000-7000-8000-000000000004"

  def run! do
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

      case Repo.transaction(&run_transaction!/0, timeout: 10_000) do
        {:error, {:verified, paths}} ->
          {:verified, paths}

        {:error, :manifest_lock_timeout} ->
          {:manifest_lock_timeout, MembershipWriterBoundary.runtime_evidence!()}
      end
    after
      Repo.put_dynamic_repo(previous)
      Supervisor.stop(pool, :normal, 2000)
      false = Process.alive?(pool)
    end
  end

  defp run_transaction! do
    %{command: :set} = Repo.query!("SET TRANSACTION ISOLATION LEVEL READ COMMITTED, READ WRITE")
    Proof.budgets!()
    identity = attest!()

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

    {:ok, ^identity} = Proof.exercise!(proposal, @rate, "JC274ZERO")
    ^identity = attest!()
    Repo.rollback({:verified, MembershipWriterBoundary.runtime_evidence!()})
  end

  defp attest! do
    %{rows: [[pid, xid]], connection_id: pid} =
      Repo.query!("""
      SELECT pg_backend_pid(), pg_current_xact_id()::text
      FROM pg_roles r WHERE r.rolname=current_user AND rolcanlogin
        AND current_user = 'model_b_allocation_writer' AND current_user = session_user
        AND current_database()='model_b_role_proof' AND NOT EXISTS
          (SELECT FROM pg_auth_members WHERE member=r.oid)
        AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls)
        AND NOT pg_has_role(current_user, 'model_b_owner', 'MEMBER')
        AND NOT pg_has_role(current_user, 'model_b_migrator', 'MEMBER')
        AND current_setting('default_transaction_read_only')='on'
        AND current_setting('transaction_read_only')='off'
        AND current_setting('transaction_isolation')='read committed'
        AND current_setting('lock_timeout')='1s'
        AND current_setting('statement_timeout')='5s'
        AND current_setting('idle_in_transaction_session_timeout')='5s'
        AND current_setting('transaction_timeout')='10s'
      """)

    {pid, xid}
  end
end

try do
  for app <- [:ecto_sql, :postgrex, :ash] do
    {:ok, _} = Application.ensure_all_started(app)
  end

  case RollbackProbe.run!() do
    {:verified, paths} ->
      IO.puts(Jason.encode!(%{status: "WRITER_ROLLBACK_VERIFIED", executable_paths: paths}))

    {:manifest_lock_timeout, paths} ->
      IO.puts(Jason.encode!(%{status: "MANIFEST_LOCK_TIMEOUT", executable_paths: paths}))
      System.halt(43)
  end
rescue
  error in Postgrex.Error ->
    if error.postgres[:pg_code] in ["57014", "25P03", "25P04", "55P03"], do: System.halt(44)
    System.halt(1)
catch
  _, _ -> System.halt(1)
end
