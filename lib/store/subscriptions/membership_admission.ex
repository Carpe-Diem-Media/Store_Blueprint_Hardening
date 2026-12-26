defmodule Store.Subscriptions.MembershipAdmission do
  @moduledoc "Serializes membership checkout and late allocation until activation takes over."
  alias Store.Repo
  alias Store.Support.Errors.Error

  # Cart previews are advisory. Checkout, allocation and activation hold this
  # owner gate through commit. Read competing claims after acquiring it.
  def lock_owner(owner) do
    if Repo.in_transaction?() do
      %{num_rows: 1} =
        Repo.query!(
          "SELECT pg_advisory_xact_lock(hashtextextended('store:membership:' || $1::text::uuid::text,0))",
          [owner]
        )

      :ok
    else
      :ok
    end
  end

  def plans(_, []), do: :ok

  def plans(owner, ids) do
    rows =
      Repo.query!(
        """
        SELECT CASE WHEN r.id IS NULL THEN p.entitlement_scope_key ELSE r.entitlement_scope_key END
        FROM subscription_plans p LEFT JOIN plan_revisions r ON r.subscription_plan_id=p.id AND r.status='effective'
        WHERE p.id=ANY($1::text[]::uuid[])
          AND (CASE WHEN r.id IS NULL THEN p.entitlement_kind ELSE r.entitlement_kind END)='membership_access'
        """,
        [ids]
      ).rows

    check(owner, List.flatten(rows), nil)
  end

  def finalize!(order, revisions) do
    keys =
      for %{entitlement_kind: :membership_access, entitlement_scope_key: key} <- revisions,
          do: key

    case check(order.user_id, keys, order.id) do
      :ok -> :ok
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  def replacement(owner, original) do
    keys =
      Repo.query!(
        """
        SELECT r.entitlement_scope_key FROM order_line_items l
        JOIN plan_revisions r ON r.id=l.subscription_plan_revision_id_snapshot
        WHERE l.order_id=$1::text::uuid AND r.entitlement_kind='membership_access'
        """,
        [original]
      ).rows

    check(owner, List.flatten(keys), nil)
  end

  defp check(owner, keys, exclude) do
    tiers = Enum.reject(keys, &(&1 in [nil, ""]))

    cond do
      tiers == [] ->
        :ok

      not is_binary(owner) ->
        {:error, Error.new("VALIDATION_ERROR", "memberships require an authenticated user")}

      length(tiers) != length(Enum.uniq(tiers)) ->
        duplicate()

      true ->
        :ok = lock_owner(owner)
        if claimed?(owner, tiers, exclude), do: duplicate(), else: :ok
    end
  end

  defp duplicate,
    do:
      {:error,
       Error.new(
         "SUBSCRIPTION_DUPLICATE",
         "you already have an active or pending membership for this access tier"
       )}

  # A paid source stops holding the tier as soon as its subscription exists.
  # Read both forms in one snapshot so a terminal subscription releases it.
  defp claimed?(owner, tiers, exclude) do
    Repo.query!(
      """
      SELECT 1 FROM subscriptions s WHERE s.user_id=$1::text::uuid
        AND s.membership_key=ANY($2::text[]) AND s.ended_at IS NULL
        AND s.status IN ('pending','active','past_due','suspended')
      UNION ALL
      SELECT 1 FROM orders o JOIN order_line_items l ON l.order_id=o.id
      JOIN plan_revisions r ON r.id=l.subscription_plan_revision_id_snapshot
      WHERE o.user_id=$1::text::uuid AND o.id IS DISTINCT FROM $3::text::uuid
        AND o.state IN ('pending_payment','pending_provider_setup','paid')
        AND r.entitlement_kind='membership_access' AND r.entitlement_scope_key=ANY($2::text[])
        AND NOT EXISTS (SELECT 1 FROM renewal_attempts a WHERE a.order_id=o.id)
        AND NOT EXISTS (SELECT 1 FROM subscriptions s WHERE s.source_order_line_item_id=l.id)
      UNION ALL
      SELECT 1 FROM checkout_drafts d JOIN orders o ON o.id=d.order_id
      JOIN cart_items i ON i.cart_id=d.cart_id
      -- Match checkout before filtering by tier. An omitted choice needs one active attachment.
      JOIN variant_subscription_plans v ON v.variant_id=i.variant_id AND v.active
        AND (v.subscription_plan_id=i.subscription_plan_id OR
          (i.subscription_plan_id IS NULL AND NOT EXISTS (
            SELECT 1 FROM variant_subscription_plans other
            WHERE other.variant_id=i.variant_id AND other.active AND other.id<>v.id
          )))
      JOIN subscription_plans p ON p.id=v.subscription_plan_id
      LEFT JOIN plan_revisions r ON r.subscription_plan_id=p.id AND r.status='effective'
      WHERE d.user_id=$1::text::uuid AND d.status='open' AND o.id IS DISTINCT FROM $3::text::uuid
        AND o.state='pending_payment' AND o.totals_finalized_at IS NULL
        AND NOT EXISTS (SELECT 1 FROM order_line_items l WHERE l.order_id=o.id)
        AND (CASE WHEN r.id IS NULL THEN p.entitlement_kind ELSE r.entitlement_kind END)='membership_access'
        AND (CASE WHEN r.id IS NULL THEN p.entitlement_scope_key ELSE r.entitlement_scope_key END)=ANY($2::text[])
      LIMIT 1
      """,
      [owner, tiers, exclude]
    ).num_rows == 1
  end
end
