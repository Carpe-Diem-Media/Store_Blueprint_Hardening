defmodule Store.Orders.MembershipWriterBoundary do
  @moduledoc """
  Read-only DEV/TEST attestation for the isolated Model B writer login.

  The protected OS launcher supplies the authority; this module does not grant
  it. The identity probe uses a temporary direct connection. The allocation action
  separately verifies its active transaction on the isolated writer pool.
  """

  @behaviour Postgrex.SimpleConnection

  alias Store.Repo

  @credentials "/opt/store-membership-writer/credentials.json"
  @writer "model_b_allocation_writer"
  @sql """
  SELECT current_user, session_user,
         pg_has_role(current_user, 'model_b_owner', 'MEMBER'),
         pg_has_role(current_user, 'model_b_migrator', 'MEMBER'),
         (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls),
         (SELECT count(*) FROM pg_auth_members WHERE member = r.oid)
  FROM pg_roles r WHERE r.rolname = current_user AND rolcanlogin
    AND current_database() = 'model_b_role_proof'
    AND current_setting('transaction_read_only') = 'on'
  """

  @transaction_sql """
  SELECT pg_backend_pid(), pg_current_xact_id()::text, current_setting('transaction_read_only')
  FROM pg_catalog.pg_roles r WHERE r.rolname=current_user AND rolcanlogin
    AND current_user = 'model_b_allocation_writer' AND current_user = session_user
    AND current_database()='model_b_role_proof' AND NOT EXISTS
      (SELECT FROM pg_catalog.pg_auth_members WHERE member=r.oid)
    AND NOT (rolsuper OR rolcreaterole OR rolcreatedb OR rolreplication OR rolbypassrls)
    AND NOT pg_has_role(current_user, 'model_b_owner', 'MEMBER')
    AND NOT pg_has_role(current_user, 'model_b_migrator', 'MEMBER')
    AND current_setting('default_transaction_read_only')='on'
    AND current_setting('transaction_isolation')='read committed'
    AND current_setting('lock_timeout')='1s'
    AND current_setting('statement_timeout')='5s'
    AND current_setting('idle_in_transaction_session_timeout')='5s'
    AND current_setting('transaction_timeout')='10s'
  """

  @doc false
  def transaction_identity do
    with pool when is_pid(pool) <- Repo.get_dynamic_repo(),
         [^pool] <- Ecto.Repo.all_running(),
         true <- Repo.in_transaction?(),
         %{rows: [[backend, xid, access]], connection_id: backend} <-
           Repo.query!(@transaction_sql, [], log: false) do
      assert_isolated!()
      {:ok, {backend, xid}, Map.fetch!(%{"on" => :read_only, "off" => :read_write}, access)}
    else
      _ -> :denied
    end
  end

  @doc false
  @spec valid_identity?(term()) :: boolean()
  def valid_identity?([@writer, @writer, "f", "f", "f", "0"]), do: true
  def valid_identity?(_), do: false

  @doc "Attests the restricted login and closes its direct database session."
  @spec probe() :: {:ok, [String.t()]} | {:error, :missing_password | :invalid_password}
  def probe do
    assert_isolated!()
    credentials = @credentials |> File.read!() |> Jason.decode!()

    case Map.fetch(credentials, "password") do
      :error -> {:error, :missing_password}
      {:ok, password} when is_binary(password) -> attest(credentials, password)
    end
  end

  defp attest(%{"database" => "model_b_role_proof", "host" => host, "port" => port}, password) do
    {:ok, _} = Application.ensure_all_started(:postgrex)
    assert_isolated!()
    # This dedicated VM must never emit connection errors or retry an invalid login.
    :ok = :logger.set_primary_config(:level, :none)
    Process.flag(:trap_exit, true)

    opts = [
      hostname: host,
      port: port,
      database: "model_b_role_proof",
      username: @writer,
      password: password,
      parameters: [default_transaction_read_only: "on"],
      timeout: 5_000,
      connect_timeout: 5_000,
      sync_connect: true,
      auto_reconnect: false
    ]

    case Postgrex.SimpleConnection.start_link(__MODULE__, self(), opts) do
      {:error, %Postgrex.Error{postgres: %{pg_code: "28P01"}}} ->
        {:error, :invalid_password}

      {:ok, connection} ->
        try do
          receive do
            {^connection, [%Postgrex.Result{rows: [row]}]} ->
              true = valid_identity?(row)
              {:ok, runtime_evidence!()}
          after
            5_000 -> raise "identity query failed"
          end
        after
          :gen_statem.stop(connection)
        end
    end
  end

  @impl true
  def init(caller), do: {:ok, caller}

  @impl true
  def notify(_channel, _payload, _state), do: :ok

  @impl true
  def handle_connect(caller), do: {:query, @sql, caller}

  @impl true
  def handle_result(result, caller) do
    send(caller, {self(), result})
    {:noreply, caller}
  end

  @doc false
  def runtime_evidence! do
    assert_isolated!()
    assert_no_listeners!()
    executable_maps!()
  end

  # Linux exposes the whole network namespace here. Filter by the dedicated
  # writer UID so the Docker resolver and the outbound Postgrex socket are allowed.
  defp assert_no_listeners! do
    [_, uid] = Regex.run(~r/^Uid:\s+(\d+)/m, File.read!("/proc/self/status"))

    tables = [{"tcp", "0A"}, {"tcp6", "0A"}, {"udp", "07"}, {"udp6", "07"}]

    Enum.each(tables, fn {table, listening} ->
      [_header | rows] = File.read!("/proc/net/" <> table) |> String.split("\n", trim: true)

      Enum.each(rows, &assert_socket!(&1, uid, listening))
    end)
  end

  defp assert_socket!(row, uid, listening) do
    [_, _, _, state, _, _, _, owner | _] = String.split(row)
    if owner == uid and state == listening, do: raise("writer listener detected")
  end

  defp executable_maps! do
    "/proc/self/maps"
    |> File.stream!()
    |> Enum.flat_map(&executable_path/1)
    |> Enum.uniq()
  end

  defp executable_path(line) do
    case String.split(line, ~r/\s+/, parts: 6, trim: true) do
      [_range, permissions, _offset, _device, _inode, path] ->
        path = String.trim(path)

        if String.contains?(permissions, "x") and String.starts_with?(path, "/"),
          do: [path],
          else: []

      _ ->
        []
    end
  end

  defp assert_isolated! do
    :nonode@nohost = node()
    false = Node.alive?()
    nil = Process.whereis(Store.Repo)
    nil = Process.whereis(Store.DirectRepo)
    nil = Process.whereis(StoreWeb.Endpoint)
    apps = Application.started_applications() |> Enum.map(&elem(&1, 0))
    false = Enum.any?([:store, :phoenix, :oban], &(&1 in apps))
    :ok
  end
end
