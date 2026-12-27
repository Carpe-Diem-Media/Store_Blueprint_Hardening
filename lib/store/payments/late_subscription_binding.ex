defmodule Store.Payments.LateSubscriptionBinding do
  @moduledoc """
  Internal Test Mode preparation for a specific certified, unapplied subscription charge.
  A binding records evidence only. It grants no consent, payment or activation authority.
  """
  alias Store.Payments.{LateRefundReservations, PaystackCredential, Providers}
  alias Store.Payments.Providers.Paystack
  alias Store.Repo
  alias Store.Subscriptions.PaymentMethodAuthorityGate
  alias Store.Support.Errors.Error

  defstruct [:user_id, :payment_intent_id, :payment_attempt_id]

  def prepare_for_system(%__MODULE__{} = input), do: prepare(input, fn -> :ok end)

  @doc false
  def prepare(%__MODULE__{} = input, authorize_locked) do
    with false <- Repo.in_transaction?(),
         true <- enabled?(),
         true <-
           Enum.all?(
             [input.user_id, input.payment_intent_id, input.payment_attempt_id],
             &valid_id?/1
           ),
         {:ok, charge, email, stored} <- candidate(input),
         {:ok, authorization} <- resolve(input, charge, email, stored),
         {:ok, id} <-
           Repo.transaction(fn ->
             bind_locked(input, charge, email, authorization, authorize_locked)
           end) do
      {:ok, id}
    else
      _ ->
        {:error,
         Error.new("PAYMENT_EVENT_UNVERIFIED", "Late subscription authorization unavailable")}
    end
  end

  @doc """
  Revalidate prepared evidence inside a caller-owned transaction. The stored
  tuple is mandatory here so this path can never issue a verification GET.
  """
  def lock_for_use(binding_id, owner) do
    with true <- Repo.in_transaction?() and enabled?(),
         [[attempt]] <-
           Repo.query!(
             """
             SELECT payment_attempt_id::text FROM late_subscription_bindings
             WHERE id=$1::text::uuid AND user_id=$2::text::uuid
             """,
             [binding_id, owner]
           ).rows,
         {:ok, intent} <- LateRefundReservations.lock_charge(attempt),
         {:ok, charge} <- LateRefundReservations.verified_charge(intent, attempt) do
      verify_locked(binding_id, owner, charge)
    else
      _ -> {:error, Error.new("STALE_RECORD", "Late subscription binding is unavailable")}
    end
  end

  @doc "Checks prepared evidence for the certified charge under its order and intent locks."
  def verify_locked(binding_id, owner, charge) do
    with true <- Repo.in_transaction?() and enabled?(),
         true <- charge.available == charge.gross,
         [[snapshot, ^binding_id, sealed]] <- purchase(owner, charge),
         {:ok, email} <- PaystackCredential.open_email(snapshot, owner, charge.intent_id),
         {:ok, authorization} <- resolve(%{user_id: owner}, charge, email, {binding_id, sealed}),
         :ok <- method_available(owner, authorization),
         true <- enabled?() do
      {:ok, charge}
    else
      _ -> {:error, Error.new("STALE_RECORD", "Late subscription binding is unavailable")}
    end
  end

  defp valid_id?(id), do: is_binary(id) and match?({:ok, ^id}, Ecto.UUID.cast(id))

  @doc false
  def activation_method_locked(owner, charge, binding_id) do
    with {:ok, auth} <- authorization_locked(owner, charge, binding_id),
         :ok <- method_available(owner, auth),
         true <- enabled?() do
      {:ok, auth.provider_customer_ref,
       PaystackCredential.method_ref(auth.provider_payment_method_ref)}
    else
      _ -> :unavailable
    end
  end

  @doc false
  def authorization_locked(owner, charge, binding_id) do
    with true <- Repo.in_transaction?() and enabled?(),
         [[snapshot, sealed]] <-
           Repo.query!(
             """
             SELECT p.encrypted_email,b.encrypted_authorization
             FROM late_subscription_bindings b JOIN paystack_purchase_bindings p
               ON p.payment_intent_id=b.payment_intent_id AND p.user_id=b.user_id
             WHERE b.id=$1::text::uuid AND b.user_id=$2::text::uuid
               AND b.payment_intent_id=$3::text::uuid AND b.transaction_id=$4
             """,
             [binding_id, owner, charge.intent_id, charge.transaction]
           ).rows,
         {:ok, email} <- PaystackCredential.open_email(snapshot, owner, charge.intent_id),
         {:ok, auth} <- resolve(%{user_id: owner}, charge, email, {binding_id, sealed}) do
      {:ok, auth}
    else
      _ -> :unavailable
    end
  end

  @doc false
  def enabled? do
    Application.get_env(:store, :paystack_subscription_test_mode, false) == true and
      Providers.ensure_enabled_provider(:paystack) == :ok
  end

  defp candidate(%{user_id: owner, payment_intent_id: intent, payment_attempt_id: attempt}) do
    with {:ok, %{available: gross, gross: gross} = charge} <-
           LateRefundReservations.verified_charge(intent, attempt),
         [[snapshot, id, sealed]] <- purchase(owner, charge),
         {:ok, email} <- PaystackCredential.open_email(snapshot, owner, intent) do
      {:ok, charge, email, if(id, do: {id, sealed})}
    else
      _ -> :error
    end
  end

  # Follow the purchased revisions, including retired ones. Reject the entire
  # candidate if any subscription line has lost its original commercial terms.
  defp purchase(owner, charge) do
    Repo.query!(
      """
      SELECT b.encrypted_email, s.id::text, s.encrypted_authorization
      FROM paystack_purchase_bindings b
      JOIN orders o ON o.id=$3::text::uuid AND o.user_id=b.user_id
      LEFT JOIN late_subscription_bindings s ON s.transaction_id=$4
      WHERE b.payment_intent_id=$1::text::uuid AND b.user_id=$2::text::uuid
        AND b.encrypted_email IS NOT NULL AND o.totals_finalized_at IS NOT NULL
        AND (s.id IS NULL OR (s.payment_intent_id=b.payment_intent_id AND s.user_id=b.user_id))
        AND NOT EXISTS (SELECT 1 FROM late_checkout_allocations WHERE order_id=o.id)
        AND EXISTS (SELECT 1 FROM order_line_items WHERE order_id=o.id AND subscription_plan_id_snapshot IS NOT NULL)
        AND NOT EXISTS (
          SELECT 1 FROM order_line_items l
          LEFT JOIN plan_revisions r ON r.id=l.subscription_plan_revision_id_snapshot
            AND r.subscription_plan_id=l.subscription_plan_id_snapshot AND r.status IN ('effective','retired')
            AND r.amount_minor=l.unit_price_minor AND r.currency=l.currency AND r.currency='ZAR'
            AND r.interval_unit=l.subscription_interval_unit_snapshot
            AND r.interval_count=l.subscription_interval_count_snapshot
          WHERE l.order_id=o.id AND l.subscription_plan_id_snapshot IS NOT NULL
            AND (r.id IS NULL OR l.subscription_plan_key_snapshot IS NULL OR l.quantity <= 0)
        )
      """,
      [charge.intent_id, owner, charge.order_id, charge.transaction]
    ).rows
  end

  defp resolve(_input, charge, email, nil) do
    Paystack.verify_purchase_authorization(
      %{
        provider_request_reference: "checkout-" <> String.replace(charge.order_id, "-", ""),
        provider_transaction_id: charge.transaction,
        amount_minor: charge.gross,
        currency: "ZAR",
        customer_email: email
      },
      []
    )
  end

  defp resolve(input, charge, email, {_id, stored}) do
    case PaystackCredential.open_late(stored, input.user_id, charge.intent_id, charge.transaction) do
      {:ok, %{provider_customer_email: ^email} = auth} -> {:ok, auth}
      _ -> :error
    end
  end

  defp bind_locked(input, charge, email, auth, authorize) do
    intent = charge.intent_id

    with {:ok, ^intent} <- LateRefundReservations.lock_charge(input.payment_attempt_id),
         {:ok, ^charge, ^email, stored} <- candidate(input),
         :ok <- method_available(input.user_id, auth),
         true <- enabled?(),
         :ok <- authorize.(),
         {:ok, id} <- persist(input, charge, stored, auth) do
      id
    else
      _ -> Repo.rollback(:unverified)
    end
  end

  # Missing is normal before first activation. Never upsert or reactivate a method here.
  defp method_available(owner, auth) do
    customer = auth.provider_customer_ref
    method = PaystackCredential.method_ref(auth.provider_payment_method_ref)

    with :ok <- PaymentMethodAuthorityGate.lock_binding_for_transaction(owner, :paystack),
         :ok <-
           PaymentMethodAuthorityGate.lock_method_for_transaction(:paystack, customer, method) do
      case Repo.query!(
             """
             SELECT user_id::text, status FROM stored_payment_methods
             WHERE provider='paystack' AND provider_customer_ref=$1 AND provider_payment_method_ref=$2
             """,
             [customer, method]
           ).rows do
        [] -> :ok
        [[^owner, "active"]] -> :ok
        _ -> :error
      end
    end
  end

  defp persist(input, charge, nil, auth) do
    with {:ok, sealed} <-
           PaystackCredential.seal_late(auth, input.user_id, charge.intent_id, charge.transaction),
         [[id]] <-
           Repo.query!(
             """
             INSERT INTO late_subscription_bindings
               (payment_intent_id, payment_attempt_id, user_id, transaction_id, encrypted_authorization)
             VALUES ($1::text::uuid,$2::text::uuid,$3::text::uuid,$4,$5)
             ON CONFLICT DO NOTHING RETURNING id::text
             """,
             [
               charge.intent_id,
               input.payment_attempt_id,
               input.user_id,
               charge.transaction,
               sealed
             ]
           ).rows do
      {:ok, id}
    else
      _ -> :error
    end
  end

  # A competing preparation may have won during the GET. Never overwrite its card.
  defp persist(input, charge, {id, stored}, auth) do
    case PaystackCredential.open_late(stored, input.user_id, charge.intent_id, charge.transaction) do
      {:ok, ^auth} -> {:ok, id}
      _ -> :error
    end
  end
end
