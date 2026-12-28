defmodule Store.Orders.Facade do
  @moduledoc """
  Order reads and the protected DEV/TEST membership acceptance boundary.
  """

  import Ash.Expr
  require Ash.Query

  alias Store.Fulfillment.Facade, as: FulfillmentFacade
  alias Store.Orders.{MembershipOccurrence, Order, OrderLineComponentAllocationSet}
  alias Store.Orders.{OrderAdjustment, OrderLineItem, PaymentStatus}
  alias Store.Orders.Queries.{OrderIndexQuery, OrderShowQuery}
  alias Store.Support.Errors.Error
  alias Store.Support.Errors.Normalize

  @doc """
  Submit the fixed synthetic occurrence within the protected writer transaction.
  A staged result is provisional until the caller's outer COMMIT succeeds.
  """
  @spec accept_complete_for_system([MembershipOccurrence.t()]) :: {:ok, map()} | {:error, term()}
  def accept_complete_for_system([%MembershipOccurrence{} = proposal] = occurrences) do
    with :ok <- MembershipOccurrence.validate(proposal) do
      OrderLineComponentAllocationSet
      |> Ash.ActionInput.for_action(:accept_complete, %{occurrences: occurrences},
        domain: Store.Orders,
        context: %{system?: true}
      )
      |> Ash.run_action(domain: Store.Orders, authorize?: true)
    end
  end

  def accept_complete_for_system(_), do: {:error, :invalid_membership_occurrence}

  @spec list_orders_for_user(map(), OrderIndexQuery.t()) ::
          {:ok, Ash.Page.Keyset.t()} | {:error, term()}
  def list_orders_for_user(actor, %OrderIndexQuery{} = query) when is_map(actor) do
    ash_query =
      Order
      |> Ash.Query.for_read(:read_for_user, %{}, actor: actor)
      |> Ash.Query.page(order_page_opts(query))

    case Ash.read(ash_query, domain: Store.Orders, actor: actor) do
      {:ok, %Ash.Page.Keyset{} = orders} -> {:ok, orders}
      {:error, error} -> {:error, Normalize.normalize(error)}
    end
  end

  @spec list_orders_for_admin(map(), OrderIndexQuery.t()) ::
          {:ok, Ash.Page.Keyset.t()} | {:error, term()}
  def list_orders_for_admin(actor, %OrderIndexQuery{} = query) when is_map(actor) do
    ash_query =
      Order
      |> Ash.Query.for_read(:read_for_admin, %{}, actor: actor)
      |> Ash.Query.page(order_page_opts(query))

    case Ash.read(ash_query, domain: Store.Orders, actor: actor) do
      {:ok, %Ash.Page.Keyset{} = orders} -> {:ok, orders}
      {:error, error} -> {:error, Normalize.normalize(error)}
    end
  end

  @spec get_order_for_user(map(), OrderShowQuery.t()) :: {:ok, Order.t() | nil} | {:error, term()}
  def get_order_for_user(actor, %OrderShowQuery{id: id}) when is_map(actor) do
    ash_query = Ash.Query.for_read(Order, :get_for_user, %{id: id}, actor: actor)

    case Ash.read_one(ash_query, domain: Store.Orders, actor: actor) do
      {:ok, order} -> {:ok, order}
      {:error, error} -> {:error, Normalize.normalize(error)}
    end
  end

  @spec get_payment_status_for_user(map(), OrderShowQuery.t()) ::
          {:ok, PaymentStatus.t() | nil} | {:error, term()}
  def get_payment_status_for_user(actor, %OrderShowQuery{} = query) do
    with {:ok, %Order{} = order} <- get_order_for_user(actor, query) do
      {:ok, PaymentStatus.from_order(order, actor)}
    end
  end

  @spec get_order_for_admin(map(), OrderShowQuery.t()) ::
          {:ok, Order.t() | nil} | {:error, term()}
  def get_order_for_admin(actor, %OrderShowQuery{id: id}) when is_map(actor) do
    ash_query = Ash.Query.for_read(Order, :get_for_admin, %{id: id}, actor: actor)

    case Ash.read_one(ash_query, domain: Store.Orders, actor: actor) do
      {:ok, order} -> {:ok, order}
      {:error, error} -> {:error, Normalize.normalize(error)}
    end
  end

  @spec get_order_detail_for_user(map(), String.t()) :: {:ok, map() | nil} | {:error, term()}
  def get_order_detail_for_user(actor, order_ref) when is_map(actor) and is_binary(order_ref) do
    order_query =
      Ash.Query.for_read(Order, :get_for_user_by_ref, %{order_ref: order_ref}, actor: actor)

    with {:ok, order} <- Ash.read_one(order_query, domain: Store.Orders, actor: actor),
         {:ok, detail} <- enrich_order_detail(order, actor) do
      {:ok, detail}
    else
      {:error, error} -> {:error, Normalize.normalize(error)}
    end
  end

  def get_order_detail_for_user(_actor, _order_ref),
    do: {:error, Error.new("VALIDATION_ERROR", "order_ref must be a string")}

  defp enrich_order_detail(nil, _actor), do: {:ok, nil}

  defp enrich_order_detail(%Order{} = order, actor) do
    line_items_query =
      OrderLineItem
      |> Ash.Query.filter(expr(order_id == ^order.id))
      |> Ash.Query.sort(line_no: :asc)

    adjustments_query =
      OrderAdjustment
      |> Ash.Query.filter(expr(order_id == ^order.id))
      |> Ash.Query.sort(sequence_no: :asc)

    with {:ok, line_items} <- Ash.read(line_items_query, domain: Store.Orders, actor: actor),
         {:ok, adjustments} <- Ash.read(adjustments_query, domain: Store.Orders, actor: actor),
         {:ok, fulfillment_order} <-
           FulfillmentFacade.get_fulfillment_by_order_id_for_system(order.id) do
      {:ok,
       %{
         order: order,
         line_items: line_items,
         adjustments: adjustments,
         fulfillment_order: fulfillment_order,
         shipments: (fulfillment_order && Map.get(fulfillment_order, :shipments, [])) || [],
         fulfillment_items: (fulfillment_order && Map.get(fulfillment_order, :items, [])) || []
       }}
    end
  end

  defp order_page_opts(%OrderIndexQuery{} = query) do
    [limit: query.limit]
    |> maybe_put_page_cursor(:after, query.after)
    |> maybe_put_page_cursor(:before, query.before)
  end

  defp maybe_put_page_cursor(opts, _key, nil), do: opts
  defp maybe_put_page_cursor(opts, key, value), do: Keyword.put(opts, key, value)
end
