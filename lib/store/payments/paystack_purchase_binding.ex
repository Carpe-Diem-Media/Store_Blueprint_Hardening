defmodule Store.Payments.PaystackPurchaseBinding do
  @moduledoc """
  Freezes the payer before initialization and replaces the encrypted email with
  the verified authorization for the exact paid subscription purchase.
  """
  alias Store.Payments.{LateSubscriptionBinding, PaymentIntent, PaystackCredential, Providers}
  alias Store.Payments.Providers.Paystack
  alias Store.Repo
  alias Store.Support.Errors.Error

  def reserve_for_system(%PaymentIntent{provider: :paystack, id: id}, owner, email) do
    with {:ok, encrypted} <- PaystackCredential.seal_email(email, owner, id),
         %{rows: [[saved]]} <-
           Repo.query!(
             """
             INSERT INTO paystack_purchase_bindings AS b (payment_intent_id,user_id,encrypted_email)
             SELECT i.id,o.user_id,$3 FROM payment_intents i JOIN orders o ON o.id=i.order_id
             WHERE i.id=$1::text::uuid AND o.user_id=$2::text::uuid AND i.provider='paystack'
               AND i.provider_request_reference='checkout-' || replace(o.id::text,'-','')
               AND i.currency='ZAR' AND i.amount_received_minor>0 AND i.state='created'
               AND EXISTS (SELECT 1 FROM order_line_items l WHERE l.order_id=o.id AND l.subscription_plan_id_snapshot IS NOT NULL)
             ON CONFLICT (payment_intent_id) DO UPDATE SET encrypted_email=b.encrypted_email
               WHERE b.user_id=excluded.user_id AND b.encrypted_authorization IS NULL
             RETURNING encrypted_email
             """,
             [id, owner, encrypted]
           ),
         {:ok, ^email} <- PaystackCredential.open_email(saved, owner, id) do
      :ok
    else
      _ -> unverified()
    end
  end

  def for_activation(%PaymentIntent{provider: :paystack} = intent, owner) do
    with %{rows: [[email, encrypted, transaction_id]]} <- purchase(intent, owner),
         {:ok, authorization} <- resolve(intent, owner, email, encrypted, transaction_id) do
      {:ok,
       %{
         intent
         | provider_customer_ref: authorization.provider_customer_ref,
           provider_payment_method_ref:
             PaystackCredential.method_ref(authorization.provider_payment_method_ref)
       }}
    else
      _ -> unverified()
    end
  end

  def for_activation(intent, _owner), do: {:ok, intent}

  # Limit the amount of credential material opened for an options request.
  @options_limit 100

  def options_for_owner(user_id) do
    if valid_id?(user_id) do
      methods = active_methods(user_id)

      for row <- eligible_purchases(user_id, nil),
          {:ok, option, _authorization} <- [bind_purchase(row, user_id, methods)],
          do: option
    else
      []
    end
  end

  def selection_for_owner(user_id, purchase_intent_id) do
    with true <- valid_id?(user_id) and valid_id?(purchase_intent_id),
         [row] <- eligible_purchases(user_id, purchase_intent_id),
         {:ok, option, authorization} <- bind_purchase(row, user_id, active_methods(user_id)) do
      {:ok,
       %{
         stored_payment_method_id: option.stored_payment_method_id,
         provider_customer_ref: authorization.provider_customer_ref,
         provider_payment_method_ref:
           PaystackCredential.method_ref(authorization.provider_payment_method_ref)
       }}
    else
      _ -> unverified()
    end
  end

  defp valid_id?(id), do: match?({:ok, _}, Ecto.UUID.cast(id))

  defp eligible_purchases(owner, intent_id) do
    Repo.query!(
      """
      SELECT i.id::text, o.order_ref, b.encrypted_authorization
      FROM paystack_purchase_bindings b
      JOIN payment_intents i ON i.id=b.payment_intent_id
      JOIN orders o ON o.id=i.order_id AND o.user_id=b.user_id
      JOIN payment_applications p ON p.order_id=o.id AND p.payment_intent_id=i.id
        AND p.application_key='paid_apply:order:' || o.id::text
      WHERE b.user_id=$1::text::uuid AND ($2::text IS NULL OR i.id=$2::text::uuid)
        AND b.encrypted_authorization IS NOT NULL AND b.transaction_id IS NOT NULL
        AND o.state='paid' AND i.state='succeeded' AND i.provider='paystack'
        AND i.currency='ZAR' AND i.amount_received_minor>0
        AND i.provider_request_reference='checkout-' || replace(o.id::text,'-','')
        AND (i.provider_payment_id IS NULL OR i.provider_payment_id=b.transaction_id)
        AND EXISTS (SELECT 1 FROM order_line_items l WHERE l.order_id=o.id
                    AND l.subscription_plan_id_snapshot IS NOT NULL)
        AND EXISTS (SELECT 1 FROM payment_attempts a WHERE a.payment_intent_id=i.id
                    AND a.provider='paystack' AND a.provider_environment='test'
                    AND a.observation_source='verification' AND a.outcome='authoritative_success'
                    AND a.provider_reference=i.provider_request_reference
                    AND a.provider_transaction_id=b.transaction_id
                    AND a.currency=i.currency AND a.amount_minor=i.amount_received_minor)
      ORDER BY i.id DESC
      LIMIT $3
      """,
      [owner, intent_id, if(intent_id, do: 2, else: @options_limit)]
    ).rows
  end

  defp active_methods(owner) do
    Repo.query!(
      """
      SELECT id::text, provider_customer_ref, provider_payment_method_ref
      FROM stored_payment_methods
      WHERE user_id=$1::text::uuid AND provider='paystack' AND status='active'
      """,
      [owner]
    ).rows
    |> Map.new(fn [id, customer, method] -> {{customer, method}, id} end)
  end

  defp bind_purchase([id, order_ref, encrypted], owner, methods) do
    with {:ok, authorization} <- PaystackCredential.open(encrypted, owner, id),
         customer when is_binary(customer) and customer != "" <-
           authorization.provider_customer_ref,
         method when is_binary(method) and method != "" <-
           authorization.provider_payment_method_ref,
         email when is_binary(email) and email != "" <- authorization.provider_customer_email,
         method_id when is_binary(method_id) <-
           Map.get(methods, {customer, PaystackCredential.method_ref(method)}) do
      {:ok, %{purchase_intent_id: id, order_ref: order_ref, stored_payment_method_id: method_id},
       authorization}
    else
      _ -> :error
    end
  end

  # Called under the subscription and method locks. Never fall back to a new
  # account email or another purchase when the original binding is unavailable.
  def for_renewal(subscription, %PaymentIntent{provider: :paystack} = intent) do
    source = Map.get(subscription, :paystack_purchase_intent_id)

    with {:ok, authorization} <- renewal_authorization(subscription, source, intent.id),
         true <- authorization.provider_customer_ref == intent.provider_customer_ref,
         true <-
           PaystackCredential.method_ref(authorization.provider_payment_method_ref) ==
             intent.provider_payment_method_ref do
      {:ok, authorization}
    else
      _ -> unverified()
    end
  end

  defp renewal_authorization(subscription, nil, renewal_id) do
    case Repo.query!(
           """
           SELECT b.payment_intent_id::text, b.encrypted_authorization
           FROM payment_applications a
           JOIN payment_intents i ON i.id=a.payment_intent_id AND i.order_id=a.order_id
           JOIN paystack_purchase_bindings b ON b.payment_intent_id=a.payment_intent_id
           WHERE a.order_id=$1::text::uuid AND b.user_id=$2::text::uuid
             AND a.application_key='paid_apply:order:' || a.order_id::text
             AND b.encrypted_authorization IS NOT NULL
           """,
           [subscription.source_order_id, subscription.user_id]
         ) do
      %{rows: [[source_id, encrypted]]} ->
        PaystackCredential.open(encrypted, subscription.user_id, source_id)

      %{rows: []} ->
        replacement_authorization(subscription, renewal_id)

      _ ->
        :error
    end
  end

  defp renewal_authorization(subscription, source, _renewal_id) do
    with true <- valid_id?(source),
         [row] <- eligible_purchases(subscription.user_id, source),
         {:ok, option, authorization} <-
           bind_purchase(row, subscription.user_id, active_methods(subscription.user_id)),
         true <- option.stored_payment_method_id == subscription.stored_payment_method_id do
      {:ok, authorization}
    else
      _ -> :error
    end
  end

  defp replacement_authorization(subscription, renewal_id) do
    case Repo.query!(
           """
           SELECT k.paystack_purchase_intent_id::text,l.transaction_id,l.binding_id::text
           FROM renewal_collection_attempts k
           JOIN renewal_attempts r ON r.id=k.renewal_attempt_id AND r.subscription_id=$2::text::uuid
           JOIN late_renewal_claims l ON l.collection_id=k.id
           JOIN late_subscription_starts s ON s.id=l.start_id AND s.replacement_line_id=$3::text::uuid
           WHERE k.payment_intent_id=$1::text::uuid
           """,
           [renewal_id, subscription.id, subscription.source_order_line_item_id]
         ).rows do
      [[intent, transaction, binding]] ->
        LateSubscriptionBinding.authorization_locked(
          subscription.user_id,
          %{intent_id: intent, transaction: transaction},
          binding
        )

      _ ->
        :error
    end
  end

  defp purchase(intent, owner) do
    Repo.query!(
      """
      SELECT DISTINCT b.encrypted_email,b.encrypted_authorization,a.provider_transaction_id
      FROM paystack_purchase_bindings b
      JOIN payment_intents i ON i.id=b.payment_intent_id
      JOIN orders o ON o.id=i.order_id AND o.user_id=b.user_id
      JOIN payment_applications p ON p.order_id=o.id AND p.payment_intent_id=i.id
      AND p.application_key='paid_apply:order:' || o.id::text
      JOIN payment_attempts a ON a.payment_intent_id=i.id
      WHERE i.id=$1::text::uuid AND b.user_id=$2::text::uuid AND o.state='paid'
        AND i.state='succeeded' AND i.provider='paystack' AND i.currency='ZAR'
        AND i.provider_request_reference=$3 AND i.amount_received_minor=$4 AND o.id=$5::text::uuid
        AND a.provider='paystack' AND a.provider_environment='test' AND a.observation_source='verification'
        AND a.outcome='authoritative_success' AND a.provider_reference=i.provider_request_reference
        AND a.currency=i.currency AND a.amount_minor=i.amount_received_minor
        AND (i.provider_payment_id IS NULL OR i.provider_payment_id=a.provider_transaction_id)
        AND (b.transaction_id IS NULL OR b.transaction_id=a.provider_transaction_id)
      LIMIT 2
      """,
      [
        intent.id,
        owner,
        intent.provider_request_reference,
        intent.amount_received_minor,
        intent.order_id
      ]
    )
  end

  defp resolve(intent, owner, nil, encrypted, _transaction_id),
    do: PaystackCredential.open(encrypted, owner, intent.id)

  defp resolve(intent, owner, snapshot, nil, transaction_id) do
    with :ok <- Providers.ensure_enabled_provider(:paystack),
         {:ok, email} <- PaystackCredential.open_email(snapshot, owner, intent.id),
         {:ok, authorization} <-
           Paystack.verify_purchase_authorization(
             %{
               provider_request_reference: intent.provider_request_reference,
               provider_transaction_id: transaction_id,
               amount_minor: intent.amount_received_minor,
               currency: intent.currency,
               customer_email: email
             },
             []
           ),
         {:ok, sealed} <- PaystackCredential.seal(authorization, owner, intent.id),
         %{rows: [[stored]]} <-
           Repo.query!(
             """
             UPDATE paystack_purchase_bindings
             SET encrypted_authorization=coalesce(encrypted_authorization,$3),
                 encrypted_email=NULL,transaction_id=$4
             WHERE payment_intent_id=$1::text::uuid AND user_id=$2::text::uuid
               AND (transaction_id IS NULL OR transaction_id=$4)
             RETURNING encrypted_authorization
             """,
             [intent.id, owner, sealed, transaction_id]
           ),
         {:ok, ^authorization} <- PaystackCredential.open(stored, owner, intent.id) do
      {:ok, authorization}
    else
      _ -> :error
    end
  end

  defp unverified,
    do:
      {:error,
       Error.new("PAYMENT_EVENT_UNVERIFIED", "Paystack purchase authorization unavailable")}
end
