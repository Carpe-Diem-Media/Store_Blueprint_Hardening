defmodule StoreWeb.Live.OrderUpdates do
  @moduledoc "Keep one order subscription per customer view after the access check."

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [connected?: 1]

  alias Store.Orders

  def subscribe(socket, order_id) do
    topic = Orders.order_topic(order_id)
    previous = socket.assigns[:order_topic]

    if connected?(socket) and previous != topic do
      if previous, do: Phoenix.PubSub.unsubscribe(Store.PubSub, previous)
      :ok = Phoenix.PubSub.subscribe(Store.PubSub, topic)
      assign(socket, :order_topic, topic)
    else
      socket
    end
  end
end
