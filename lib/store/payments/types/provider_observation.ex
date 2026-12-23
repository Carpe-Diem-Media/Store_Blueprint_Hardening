defmodule Store.Payments.Types.ProviderObservation do
  @moduledoc """
  Immutable, provider-independent facts returned by a provider read or delivered
  through a verified provider event.
  """

  @enforce_keys [
    :provider,
    :provider_reference,
    :provider_reference_kind,
    :observation_source,
    :normalized_outcome,
    :raw_provider_status,
    :amount_minor,
    :currency,
    :observed_at
  ]
  defstruct [
    :provider,
    :provider_reference,
    :provider_reference_kind,
    :provider_transaction_id,
    :local_payment_intent_id,
    :observation_source,
    :normalized_outcome,
    :raw_provider_status,
    :amount_minor,
    :currency,
    :provider_environment,
    :provider_occurred_at,
    :observed_at,
    :provider_customer_ref,
    :provider_payment_method_ref,
    :provider_event_id,
    :evidence_sha256,
    :metadata
  ]

  @type outcome ::
          :unresolved
          | :requires_action
          | :failure_observation
          | :authoritative_success
          | :reversal_observation
          | :unknown_or_contradictory

  @type source :: :direct_response | :webhook | :verification | :reconciliation | :operator

  @type t :: %__MODULE__{
          provider: atom() | String.t(),
          provider_reference: String.t(),
          provider_reference_kind:
            :payment_intent | :checkout_session | :setup_intent | :transaction_reference | nil,
          provider_transaction_id: String.t() | nil,
          local_payment_intent_id: String.t() | nil,
          observation_source: source(),
          normalized_outcome: outcome(),
          raw_provider_status: String.t(),
          amount_minor: non_neg_integer() | nil,
          currency: String.t() | nil,
          provider_environment: String.t() | nil,
          provider_occurred_at: DateTime.t() | nil,
          observed_at: DateTime.t(),
          provider_customer_ref: String.t() | nil,
          provider_payment_method_ref: String.t() | nil,
          provider_event_id: String.t() | nil,
          evidence_sha256: String.t() | nil,
          metadata: map() | nil
        }

  @spec validate_target(map(), t(), keyword()) :: :eligible | {:error, atom()}
  def validate_target(payment_intent, %__MODULE__{} = observation, opts \\ []) do
    with :ok <- validate_identity(payment_intent, observation),
         :ok <- validate_amount(payment_intent, observation),
         :ok <- validate_currency(payment_intent, observation),
         :ok <- validate_environment(observation, opts),
         :ok <- validate_outcome(observation) do
      :eligible
    end
  end

  @spec validate_identity(map(), t()) :: :ok | {:error, atom()}
  def validate_identity(payment_intent, %__MODULE__{} = observation) do
    with :ok <- validate_provider(payment_intent, observation),
         :ok <- validate_reference(payment_intent, observation) do
      validate_transaction(payment_intent, observation)
    end
  end

  defp validate_provider(payment_intent, observation) do
    if normalize_provider(Map.get(payment_intent, :provider)) ==
         normalize_provider(observation.provider),
       do: :ok,
       else: {:error, :provider_mismatch}
  end

  defp validate_reference(payment_intent, observation) do
    {expected_reference, expected_kind} = provider_identity(payment_intent)

    cond do
      not is_binary(expected_reference) or expected_reference != observation.provider_reference ->
        {:error, :provider_reference_mismatch}

      expected_kind != observation.provider_reference_kind ->
        {:error, :provider_reference_kind_mismatch}

      true ->
        :ok
    end
  end

  defp validate_transaction(payment_intent, observation) do
    expected_transaction = Map.get(payment_intent, :provider_payment_id)

    cond do
      observation.observation_source == :direct_response and
          is_nil(observation.provider_transaction_id) ->
        {:error, :provider_transaction_unverified}

      is_nil(expected_transaction) ->
        :ok

      is_nil(observation.provider_transaction_id) ->
        {:error, :provider_transaction_unverified}

      expected_transaction == observation.provider_transaction_id ->
        :ok

      true ->
        {:error, :provider_transaction_mismatch}
    end
  end

  defp validate_amount(payment_intent, observation) do
    expected_amount = Map.get(payment_intent, :amount_received_minor)

    if is_integer(observation.amount_minor) and observation.amount_minor == expected_amount,
      do: :ok,
      else: {:error, :amount_mismatch}
  end

  defp validate_currency(payment_intent, observation) do
    expected_currency = Map.get(payment_intent, :currency) |> to_string() |> String.upcase()

    if is_binary(observation.currency) and
         String.upcase(observation.currency) == expected_currency,
       do: :ok,
       else: {:error, :currency_mismatch}
  end

  defp validate_environment(observation, opts) do
    expected = Keyword.get(opts, :provider_environment)
    environment_required? = normalize_provider(observation.provider) == "stripe"

    cond do
      is_nil(expected) and (environment_required? or is_binary(observation.provider_environment)) ->
        {:error, :environment_unverified}

      is_nil(expected) ->
        :ok

      is_nil(observation.provider_environment) ->
        {:error, :environment_unverified}

      expected == observation.provider_environment ->
        :ok

      true ->
        {:error, :environment_mismatch}
    end
  end

  # Paystack verifies by reference. The numeric transaction ID is a separate check.
  defp provider_identity(%{provider: provider, provider_request_reference: reference})
       when provider in [:paystack, "paystack"] and is_binary(reference) and reference != "",
       do: {reference, :transaction_reference}

  defp provider_identity(payment_intent) do
    case {Map.get(payment_intent, :purpose), Map.get(payment_intent, :provider_payment_id),
          Map.get(payment_intent, :provider_session_id),
          Map.get(payment_intent, :provider_request_reference)} do
      {:subscription_payment_method_update, reference, _session, _request_reference}
      when is_binary(reference) ->
        {reference, :setup_intent}

      {_purpose, reference, _session, _request_reference} when is_binary(reference) ->
        {reference, :payment_intent}

      {_purpose, _reference, session, _request_reference} when is_binary(session) ->
        {session, :checkout_session}

      {_purpose, _reference, _session, request_reference} when is_binary(request_reference) ->
        {request_reference, :transaction_reference}

      _ ->
        {nil, nil}
    end
  end

  defp validate_outcome(%__MODULE__{normalized_outcome: :authoritative_success}), do: :ok
  defp validate_outcome(_observation), do: {:error, :observation_not_authoritative_success}

  defp normalize_provider(provider) when is_atom(provider), do: Atom.to_string(provider)
  defp normalize_provider(provider) when is_binary(provider), do: String.downcase(provider)
  defp normalize_provider(_provider), do: nil
end
