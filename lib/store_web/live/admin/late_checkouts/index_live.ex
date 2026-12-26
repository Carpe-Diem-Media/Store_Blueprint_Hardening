defmodule StoreWeb.Admin.LateCheckouts.IndexLive do
  @moduledoc "Read-only queue of late checkout payments for staff review."
  use StoreWeb, :live_view

  alias Store.Payments.Facade
  alias StoreWeb.Params.Admin.LateCheckoutParams

  @impl true
  def handle_params(params, _uri, socket) do
    with {:ok, query} <- LateCheckoutParams.query(params),
         {:ok, rows} <-
           Facade.list_late_paystack_checkouts_for_admin(socket.assigns.current_user, query) do
      {visible, more} = Enum.split(rows, query.limit - 1)
      next = if more != [], do: List.last(visible)["payment_attempt_id"]

      display =
        Enum.map(
          visible,
          &Map.take(&1, ~w(order_ref amount_minor currency observed_at provenance))
        )

      {:noreply,
       assign(socket, rows: display, order_ref: query.order_ref || "", next: next, error: nil)}
    else
      :error -> queue_error(socket, "Invalid filter or page cursor.")
      {:error, _} -> queue_error(socket, "Unable to load the queue.")
    end
  end

  defp queue_error(socket, message) do
    {:noreply, assign(socket, rows: [], order_ref: "", next: nil, error: message)}
  end

  defp reason("setup_expired"), do: "Checkout expired"
  defp reason("deadline_reached"), do: "Setup deadline reached"
  defp reason("cancellation_unconfirmed"), do: "Cancellation reason unconfirmed"

  defp amount(minor, currency) do
    cents = minor |> rem(100) |> Integer.to_string() |> String.pad_leading(2, "0")
    "#{currency} #{div(minor, 100)}.#{cents}"
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <section id="late-checkouts" class="rounded-xl border border-neutral-700 bg-neutral-900/80 p-6">
        <h1 class="text-2xl font-semibold text-neutral-100">Late payment review</h1>
        <p class="mt-2 text-sm text-neutral-300">Verified checkout payments awaiting staff review.</p>
        <form
          id="late-checkout-filter"
          action={~p"/admin/late-checkouts"}
          method="get"
          class="mt-6 flex flex-wrap items-end gap-3"
        >
          <div class="min-w-0">
            <label for="order-ref" class="block text-sm text-neutral-200">Order reference</label>
            <input
              id="order-ref"
              name="order_ref"
              value={@order_ref}
              maxlength="255"
              class="mt-1 min-h-11 w-full rounded border focus-visible:outline-2 focus-visible:outline-offset-2 border-neutral-600 bg-neutral-950 px-3 py-2 text-neutral-100"
            />
          </div>
          <button
            type="submit"
            class="min-h-11 rounded border border-neutral-500 px-4 py-2 text-neutral-100 hover:bg-neutral-800 focus-visible:outline-2 active:bg-neutral-700"
          >Filter</button>
          <.link
            navigate={~p"/admin/late-checkouts"}
            class="inline-flex min-h-11 items-center px-3 py-2 text-neutral-200 underline hover:decoration-2 focus-visible:outline-2 active:opacity-80"
          >Clear</.link>
        </form>
        <p :if={@error} id="late-checkout-error" role="alert" class="mt-4 text-sm text-red-300">
          {@error}
        </p>
        <p
          :if={!@error && Enum.empty?(@rows)}
          id="late-checkout-empty"
          class="mt-6 text-sm text-neutral-300"
        >
          No late payments found.
        </p>
        <div
          :if={@rows != []}
          tabindex="0"
          role="region"
          aria-label="Late payment records"
          class="mt-6 overflow-x-auto focus-visible:outline-2"
        >
          <table id="late-checkout-list" class="w-full text-left text-sm text-neutral-200">
            <thead>
              <tr>
                <th scope="col" class="p-2">Order reference</th>
                <th scope="col" class="p-2">Amount</th>
                <th scope="col" class="p-2">Observed (UTC)</th>
                <th scope="col" class="p-2">Review reason</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @rows} class="border-t border-neutral-700">
                <th scope="row" class="p-2 font-mono">{row["order_ref"]}</th>
                <td class="whitespace-nowrap p-2 tabular-nums">
                  {amount(row["amount_minor"], row["currency"])}
                </td>
                <td class="whitespace-nowrap p-2">
                  {Calendar.strftime(row["observed_at"], "%Y-%m-%d %H:%M:%S")}
                </td>
                <td class="p-2">{reason(row["provenance"])}</td>
              </tr>
            </tbody>
          </table>
        </div>
        <.link
          :if={@next}
          id="late-checkout-next"
          patch={~p"/admin/late-checkouts?#{%{order_ref: @order_ref, before_id: @next}}"}
          class="mt-4 inline-flex min-h-11 items-center text-neutral-200 underline hover:decoration-2 focus-visible:outline-2 active:opacity-80"
        >Next page</.link>
      </section>
    </Layouts.app>
    """
  end
end
