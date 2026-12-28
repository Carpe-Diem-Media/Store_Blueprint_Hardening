defmodule Store.Orders.Actions.AcceptComplete do
  @moduledoc """
  DEV/TEST only. The authorized operator starts the isolated writer and owns
  the outer transaction. No writer implementation ships in the ordinary app.
  """
  use Ash.Resource.Actions.Implementation

  alias Ash.Error.Forbidden
  alias Store.Orders.{MembershipOccurrence, MembershipWriterBoundary}
  alias Store.Repo

  @impl true
  def run(input, _opts, context) do
    with %{authorize?: true, source_context: %{system?: true}} <- context,
         %{occurrences: [proposal]} <- input.arguments,
         true <- input.params == %{occurrences: [proposal]},
         :ok <- MembershipOccurrence.validate(proposal),
         {:ok, identity, access} <- MembershipWriterBoundary.transaction_identity(),
         # The fixture is installed separately and never selected by the caller.
         {:module, fixture} <- Code.ensure_loaded(CommitProof),
         true <- function_exported?(fixture, :accept_complete, 3) do
      fixture.accept_complete(proposal, identity, access)
    else
      _ -> {:error, Forbidden.exception([])}
    end
  rescue
    # Ash wraps raised Postgrex errors. Preserve the fixed timeout category
    # through the outer transaction without returning database diagnostics.
    error in Postgrex.Error ->
      if error.postgres[:pg_code] in ["57014", "25P03", "25P04", "55P03"] do
        Repo.rollback(:writer_transaction_timeout)
      else
        reraise error, __STACKTRACE__
      end
  end
end
