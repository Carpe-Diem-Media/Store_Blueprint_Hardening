defmodule Store.Accounts.LateRefundStepUp do
  @moduledoc """
  Separate password proofs for late refunds and physical replacements in one authenticated session.
  Only the signed session supplies the token and proof. Never accept either from form fields.
  """
  alias AshAuthentication.{Info, Jwt}
  alias AshAuthentication.TokenResource.Actions
  alias Store.Accounts.{Token, User}
  alias Store.Admin.Authorization
  alias Store.Support.{RateLimit, Time}

  @derive {Inspect, only: []}
  defstruct [:user_id, :jti, :clock_id, :step_up_at_mono_usec]

  # Distinct type and timestamp key prevent use as refund or general step-up proof.
  defmodule Replacement do
    @moduledoc false
    @derive {Inspect, only: []}
    defstruct [:user_id, :jti, :clock_id, :confirmed_at]
  end

  defmodule Input do
    @moduledoc false
    @derive {Inspect, only: []}
    defstruct [:password, :session_token]
  end

  def initialize_clock do
    :persistent_term.put(__MODULE__, Ash.UUIDv7.generate())
  end

  def issue_replacement(actor, input) do
    with {:ok, jti} <- verify(actor, input) do
      {:ok,
       %Replacement{
         user_id: actor.id,
         jti: jti,
         clock_id: :persistent_term.get(__MODULE__),
         confirmed_at: Time.now_mono_usec()
       }}
    end
  end

  def issue(actor, input) do
    with {:ok, jti} <- verify(actor, input) do
      {:ok,
       %__MODULE__{
         user_id: actor.id,
         jti: jti,
         clock_id: :persistent_term.get(__MODULE__),
         step_up_at_mono_usec: Time.now_mono_usec()
       }}
    end
  end

  # The browser pipeline loads the current account from the token on this request.
  # Verify the configured hash directly without running a sign-in or issuing a token.
  defp verify(%User{} = actor, %Input{password: password, session_token: token}) do
    with true <- Authorization.has_any_role?(actor, [:admin, :super_admin]),
         :ok <- throttle(actor.id),
         true <- is_binary(password) and byte_size(password) in 1..4096,
         false <- String.contains?(password, <<0>>),
         strategy = Info.strategy!(User, :password),
         hash when is_binary(hash) <- Map.get(actor, strategy.hashed_password_field),
         true <- strategy.hash_provider.valid?(password, hash),
         {:ok, jti} <- session_id(actor, token),
         true <- active?(actor, jti),
         true <- Authorization.has_any_role?(actor, [:admin, :super_admin]) do
      {:ok, jti}
    else
      :limited -> :limited
      _ -> :error
    end
  end

  defp verify(_, _), do: :error

  defp throttle(id) do
    case RateLimit.allow?(:late_refund_password, id, 5, 60) do
      {:ok, :allow} -> :ok
      _ -> :limited
    end
  end

  def bind(%User{id: id} = actor, %{user_id: id, jti: jti} = proof, token)
      when is_struct(proof, __MODULE__) or is_struct(proof, Replacement) do
    if session_id(actor, token) == {:ok, jti}, do: proof
  end

  def bind(_, _, _), do: nil

  # The token has already been authenticated by AshAuthentication on POST and mount.
  defp session_id(actor, token) when is_binary(token) do
    subject = AshAuthentication.user_to_subject(actor)

    case Jwt.peek(token) do
      {:ok, %{"sub" => ^subject, "jti" => jti}} when is_binary(jti) -> {:ok, jti}
      _ -> :error
    end
  end

  defp session_id(_, _), do: :error

  def replacement_context(%User{id: id} = actor, %Replacement{user_id: id} = proof) do
    trusted_context(actor, proof, proof.confirmed_at)
  end

  def replacement_context(_, _), do: %{}

  def context(%User{id: id} = actor, %__MODULE__{user_id: id} = proof) do
    trusted_context(actor, proof, proof.step_up_at_mono_usec)
  end

  def context(_, _), do: %{}

  defp trusted_context(actor, proof, timestamp) do
    if proof.clock_id == :persistent_term.get(__MODULE__) and active?(actor, proof.jti) do
      %{step_up_at_mono_usec: timestamp}
    else
      %{}
    end
  end

  # Open sockets can outlive logout. The library filters by purpose and expiry.
  defp active?(actor, jti) do
    subject = AshAuthentication.user_to_subject(actor)

    match?(
      {:ok, [%{subject: ^subject}]},
      Actions.get_token(Token, %{"jti" => jti, "purpose" => "user"})
    )
  end
end
