defmodule Store.Payments.Providers.Paystack do
  @moduledoc """
  Paystack provider boundary adapter.

  Capabilities are conservative by default and explicit gating prevents
  unsupported recurring behavior from being enabled accidentally.
  """

  @behaviour Store.Payments.Providers.Behaviour

  alias Store.Payments.Providers.Paystack.{Authorization, RefundRequest, Response, Webhook}
  alias Store.Payments.Types.{ProviderObservation, RenewalCollectionChargeRequest}
  alias Store.Support.Errors.Error
  alias Store.Support.HTTP.ReqClient

  @api_url "https://api.paystack.co"
  @environment "test"

  @doc """
  Decodes a Paystack API response into an observation or a customer-safe error.

  Diagnostics contain allowlisted provider values for operator use. A success
  observation still needs Store target validation before payment application.
  Recovery describes the next check for the existing attempt.
  """
  @spec decode_response(Response.operation(), Response.response()) :: Response.result()
  defdelegate decode_response(operation, response), to: Response, as: :decode

  @impl true
  def capabilities do
    %{
      supports_one_time_checkout?: true,
      supports_refunds?: true,
      supports_partial_refunds?: true,
      supports_tokenization?: false,
      supports_merchant_initiated_charges?: false,
      supports_provider_managed_subscriptions?: false,
      supports_same_request_replay?: false,
      supports_transaction_observation?: true,
      supports_request_reference_observation?: true,
      webhook_verification_mode: :offline_hmac,
      supports_webhooks?: true
    }
  end

  @impl true
  def renewal_collection_request_reference(collection_attempt_id)
      when is_binary(collection_attempt_id) do
    case Ecto.UUID.cast(collection_attempt_id) do
      {:ok, uuid} ->
        {:ok, "renewal-" <> String.replace(uuid, "-", "")}

      :error ->
        {:error, Error.new("VALIDATION_ERROR", "renewal collection identity must be a UUID")}
    end
  end

  def renewal_collection_request_reference(_collection_attempt_id) do
    {:error, Error.new("VALIDATION_ERROR", "renewal collection identity must be a UUID")}
  end

  @doc "Returns the provider environment accepted by the sandbox checkout adapter."
  @spec expected_environment() :: {:ok, String.t()}
  def expected_environment, do: {:ok, @environment}

  @doc "Returns whether the explicitly enabled sandbox renewal adapter can dispatch."
  @spec renewal_dispatch_enabled?() :: boolean()
  def renewal_dispatch_enabled? do
    Application.get_env(:store, :paystack_renewal_test_mode, false) == true and
      Application.get_env(:store, :paystack_subscription_test_mode, false) == true and
      match?(
        {:ok, _},
        restricted_key(
          (Application.get_env(:store, :payments, [])[:paystack] || [])[:restricted_key]
        )
      )
  end

  @impl true
  def observe_payment(
        %{provider_reference_kind: :transaction_reference, provider_reference: reference} =
          identity,
        opts
      ) do
    with :ok <- validate_reference(reference),
         {:ok, response, raw} <-
           request(:verify, :get, "/transaction/verify/" <> reference, [], opts),
         {:ok, observation} <- observation(response, reference),
         :ok <- verify_renewal_binding(observation, identity, raw) do
      {:ok, observation}
    end
  end

  def observe_payment(_identity, _opts) do
    {:error,
     Error.new(
       "PAYMENT_PROVIDER_OBSERVATION_UNSUPPORTED",
       "Paystack verification requires a transaction reference"
     )}
  end

  @doc """
  Reads reusable authorization evidence for a known paid checkout. The caller
  supplies the original payer email and independently established transaction
  identity. Ordinary checkout observations never include the credential.
  """
  @spec verify_purchase_authorization(map(), keyword()) ::
          {:ok, Authorization.t()} | {:error, Error.t()}
  def verify_purchase_authorization(
        %{
          provider_request_reference: "checkout-" <> suffix = reference,
          provider_transaction_id: transaction_id,
          amount_minor: amount,
          currency: "ZAR",
          customer_email: email
        },
        opts
      )
      when is_binary(transaction_id) and is_integer(amount) and amount > 0 and is_binary(email) do
    with true <- suffix =~ ~r/\A[0-9a-f]{32}\z/ and transaction_id =~ ~r/\A[1-9][0-9]*\z/,
         {:ok, response, raw} <-
           request(:verify, :get, "/transaction/verify/" <> reference, [], opts),
         {:ok,
          %ProviderObservation{
            normalized_outcome: :authoritative_success,
            provider_transaction_id: ^transaction_id,
            amount_minor: ^amount,
            currency: "ZAR"
          }} <-
           observation(response, reference),
         {:ok, %Authorization{provider_customer_email: ^email} = authorization} <-
           authorization(raw) do
      {:ok, authorization}
    else
      {:error, %Error{}} = error -> error
      _ -> unverified_authorization()
    end
  end

  def verify_purchase_authorization(_, _), do: unverified_authorization()

  defp authorization({:ok, 200, %{"status" => true, "data" => data}}),
    do: Authorization.from_verification(data)

  defp authorization(_), do: :error

  # A renewal must match the method frozen on the payment intent, even if the
  # subscriber has since changed cards. Never copy secrets into observations.
  defp verify_renewal_binding(
         %ProviderObservation{
           provider_reference: "renewal-" <> _,
           normalized_outcome: :authoritative_success
         },
         identity,
         raw
       ) do
    with {:ok, 200, %{"data" => data}} <- raw,
         true <- Authorization.matches_payment?(data, identity) do
      :ok
    else
      _ -> unverified_authorization()
    end
  end

  defp verify_renewal_binding(_, _, _), do: :ok

  defp unverified_authorization do
    {:error,
     Error.new("PAYMENT_EVENT_UNVERIFIED", "Paystack card authorization could not be verified")}
  end

  @impl true
  def classify_payment_finality(%ProviderObservation{
        provider: :paystack,
        provider_environment: @environment,
        observation_source: :verification,
        raw_provider_status: "success",
        normalized_outcome: :authoritative_success
      }),
      do: :authoritative_success

  def classify_payment_finality(%ProviderObservation{
        provider: :paystack,
        provider_environment: @environment,
        observation_source: :verification,
        normalized_outcome: outcome
      })
      when outcome in [:failure_observation, :unresolved],
      do: :non_terminal

  def classify_payment_finality(%ProviderObservation{}), do: :unknown

  @impl true
  def create_intent(%{checkout_mode: :payment} = attrs, opts) do
    with {:ok, payload} <- checkout_payload(attrs),
         {:ok, response, _raw} <-
           request(:initialize, :post, "/transaction/initialize", [json: payload], opts) do
      checkout_result(response, payload.reference)
    end
  end

  def create_intent(_attrs, _opts) do
    {:error,
     Error.new("PAYMENT_PROVIDER_UNSUPPORTED", "Paystack supports one-time checkout only")}
  end

  @doc "Submits once. Even a timeout or duplicate reference requires lookup before settlement."
  def submit_refund(request, opts) do
    with :ok <- refund_enabled(),
         {:ok, payload} <- RefundRequest.payload(request),
         {:ok, _response} <- refund_request(:post, [json: payload], opts) do
      {:ok, :verify_by_reference}
    end
  end

  @doc "Reads the exact refund and returns only its verified identity and provider status."
  def lookup_refund(request, opts) do
    with :ok <- refund_enabled(),
         {:ok, %{reference: reference}} <- RefundRequest.payload(request),
         {:ok, response} <- refund_request(:get, [params: [reference: reference]], opts) do
      RefundRequest.observation(request, reference, response)
    end
  end

  def validate_refund_credentials do
    config = Application.get_env(:store, :payments, [])[:paystack] || []
    with :ok <- refund_enabled(), {:ok, _} <- restricted_key(config[:restricted_key]), do: :ok
  end

  defp refund_enabled do
    if Application.get_env(:store, :paystack_refund_test_mode, false) == true do
      :ok
    else
      {:error, Error.new("PAYMENT_PROVIDER_DISABLED", "Paystack sandbox refunds are disabled")}
    end
  end

  defp refund_request(method, payload, opts) do
    config = Application.get_env(:store, :payments, [])[:paystack] || []

    with {:ok, key} <- restricted_key(config[:restricted_key]) do
      options =
        opts
        |> Keyword.get(:request_options, Keyword.get(config, :request_options, []))
        |> Keyword.take([:plug, :adapter, :receive_timeout])

      {:ok, send_request(method, "/refund", payload, key, options)}
    end
  end

  @impl true
  def charge_off_session(%RenewalCollectionChargeRequest{} = attrs, opts) do
    if renewal_dispatch_enabled?() do
      with {:ok, payload} <- renewal_payload(attrs),
           {:ok, _response, _raw} <-
             request(
               :charge_authorization,
               :post,
               "/transaction/charge_authorization",
               [json: payload],
               Keyword.delete(opts, :restricted_key)
             ) do
        # Even a successful response must be verified by reference by the caller.
        {:ok, %{provider_request_reference: payload.reference}}
      end
    else
      recurring_disabled()
    end
  end

  def charge_off_session(_attrs, _opts), do: recurring_disabled()

  defp recurring_disabled do
    {:error, Error.new("PAYMENT_PROVIDER_DISABLED", "paystack recurring charges are disabled")}
  end

  defp renewal_payload(%RenewalCollectionChargeRequest{} = attrs) do
    with {:ok, reference} <- renewal_collection_request_reference(attrs.collection_attempt_id),
         true <- attrs.provider_request_reference == reference,
         true <-
           attrs.internal_collection_identity ==
             "renewal-collection:" <> attrs.collection_attempt_id,
         true <-
           is_integer(attrs.amount_minor) and attrs.amount_minor > 0 and attrs.currency == "ZAR",
         true <- valid_renewal_code?(attrs.provider_customer_ref, ~r/\ACUS_[a-zA-Z0-9_]+\z/),
         true <- valid_renewal_code?(attrs.provider_credential_ref, ~r/\AAUTH_[a-zA-Z0-9_]+\z/),
         true <-
           is_binary(attrs.provider_customer_email) and
             String.valid?(attrs.provider_customer_email) and
             String.trim(attrs.provider_customer_email) != "" do
      {:ok,
       %{
         amount: attrs.amount_minor,
         currency: "ZAR",
         reference: reference,
         email: attrs.provider_customer_email,
         authorization_code: attrs.provider_credential_ref
       }}
    else
      _ -> {:error, Error.new("VALIDATION_ERROR", "Paystack renewal request is invalid")}
    end
  end

  defp valid_renewal_code?(value, pattern) when is_binary(value), do: Regex.match?(pattern, value)
  defp valid_renewal_code?(_, _), do: false

  @impl true
  defdelegate verify_webhook(headers, raw_body, opts), to: Webhook, as: :verify

  @impl true
  defdelegate normalize_webhook(payload), to: Webhook, as: :normalize

  defp checkout_payload(
         %{
           amount_minor: amount,
           currency: "ZAR",
           provider_request_reference: reference,
           customer_email: email,
           return_url: return_url
         } = attrs
       )
       when is_integer(amount) and amount > 0 and is_binary(email) and byte_size(email) > 0 and
              is_binary(return_url) and byte_size(return_url) > 0 do
    with false <-
           Map.get(attrs, :has_subscription_lines?, false) and
             not Application.get_env(:store, :paystack_subscription_test_mode, false),
         :ok <- validate_reference(reference) do
      {:ok,
       %{
         amount: amount,
         currency: "ZAR",
         reference: reference,
         email: email,
         channels: ["card"],
         callback_url: return_url
       }}
    else
      true ->
        {:error,
         Error.new("PAYMENT_PROVIDER_UNSUPPORTED", "Paystack subscription checkout is disabled")}

      {:error, _} = error ->
        error
    end
  end

  defp checkout_payload(_attrs) do
    {:error,
     Error.new(
       "VALIDATION_ERROR",
       "Paystack checkout requires a positive ZAR amount and payer email"
     )}
  end

  defp checkout_result(%{checkout: %{reference: reference, authorization_url: url}}, reference),
    do: {:ok, %{provider: :paystack, provider_checkout_url: url}}

  defp checkout_result(%{error: %Error{} = error}, _reference), do: {:error, error}

  defp checkout_result(_response, _reference) do
    {:error, Error.new("PAYMENT_OUTCOME_UNRESOLVED", "We are checking the payment status.")}
  end

  defp observation(
         %{transaction: %{reference: reference, environment: @environment} = txn} = result,
         reference
       ) do
    {:ok,
     %ProviderObservation{
       provider: :paystack,
       provider_reference: reference,
       provider_reference_kind: :transaction_reference,
       provider_transaction_id: txn.id,
       observation_source: :verification,
       normalized_outcome: observation_outcome(result.outcome),
       raw_provider_status: provider_status(result.diagnostics.transaction_status),
       amount_minor: txn.amount_minor,
       currency: txn.currency,
       provider_environment: txn.environment,
       observed_at: DateTime.utc_now(),
       metadata: %{
         diagnostics: result.diagnostics,
         feedback: result.error,
         recovery: result.recovery
       }
     }}
  end

  defp observation(%{transaction: _}, _reference) do
    {:error,
     Error.new(
       "PAYMENT_EVENT_UNVERIFIED",
       "Paystack verification returned a different reference or environment"
     )}
  end

  defp observation(%{error: %Error{} = error}, _reference), do: {:error, error}

  defp observation_outcome(:success_observation), do: :authoritative_success
  defp observation_outcome(:failure_observation), do: :failure_observation
  defp observation_outcome(:reversal_observation), do: :reversal_observation
  defp observation_outcome(_outcome), do: :unresolved

  defp provider_status(status) when is_binary(status), do: status
  defp provider_status(_status), do: "unknown"

  defp validate_reference(reference) when is_binary(reference) do
    if reference =~ ~r/\A[A-Za-z0-9][A-Za-z0-9.=-]{0,127}\z/ do
      :ok
    else
      validate_reference(nil)
    end
  end

  defp validate_reference(_reference),
    do: {:error, Error.new("VALIDATION_ERROR", "Paystack transaction reference is invalid")}

  defp request(operation, method, path, payload, opts) do
    config = Keyword.merge(Application.get_env(:store, :payments, [])[:paystack] || [], opts)

    with {:ok, key} <- restricted_key(config[:restricted_key]) do
      started_at = System.monotonic_time()
      raw = send_request(method, path, payload, key, Keyword.get(config, :request_options, []))
      result = decode_response(operation, raw)

      :telemetry.execute(
        [:store, :payments, :paystack, :response],
        %{duration: System.monotonic_time() - started_at},
        Map.merge(result.diagnostics, %{
          operation: operation,
          outcome: result.outcome,
          recovery: result.recovery
        })
      )

      {:ok, result, raw}
    end
  end

  defp send_request(method, path, payload, key, request_options) do
    options =
      Keyword.merge(
        request_options,
        [
          url: @api_url <> path,
          headers: [{"authorization", "Bearer " <> key}],
          retry: false,
          redirect: false
        ] ++ payload
      )

    transport_response(ReqClient.request(method, options))
  end

  defp restricted_key("rk_test_" <> suffix = key) when byte_size(suffix) > 0 do
    if suffix =~ ~r/\A[A-Za-z0-9_-]+\z/, do: {:ok, key}, else: restricted_key(nil)
  end

  defp restricted_key(_key),
    do:
      {:error,
       Error.new("PAYMENT_PROVIDER_DISABLED", "Paystack sandbox credentials are unavailable")}

  defp transport_response({:ok, %{status: status, body: body}}), do: {:ok, status, body}
  defp transport_response({:error, %{reason: :timeout}}), do: {:error, :timeout}
  defp transport_response({:error, _reason}), do: {:error, :connection}
end
