defmodule StoreWeb.PaymentNotice do
  @moduledoc "Customer guidance for an interrupted checkout on either order surface."
  use StoreWeb, :html

  alias Store.Comms
  alias Store.Orders.PaymentStatus

  attr :status, PaymentStatus, required: true

  def notice(assigns) do
    assigns = assign(assigns, :support, Comms.support_email())

    ~H"""
    <section
      :if={@status.notice}
      id="order-payment-notice"
      role="status"
      aria-atomic="true"
      class="space-y-2 rounded-xl border border-base-content/20 bg-base-200 p-4 text-sm text-base-content shadow-sm"
    >
      <h2 class="text-base font-semibold">
        {heading(@status.notice)}
      </h2>
      <p :if={@status.notice == :review}>
        We received your payment. Our team is reviewing it. <strong>Do not pay again.</strong>
      </p>
      <p :if={@status.notice == :late_partial_refund}>
        We’ve refunded part of the amount paid for this order. Our team is reviewing the remaining balance.
        <strong>Do not pay again.</strong>
      </p>
      <p :if={@status.notice == :late_full_refund}>
        We’ve refunded all verified payments for this cancelled order.
        <strong>Do not pay again.</strong>
      </p>
      <p :if={@status.notice == :expired}>This checkout expired before payment setup completed.</p>
      <p :if={@status.notice == :cancelled}>This order was cancelled.</p>
      <p :if={@status.notice in [:expired, :cancelled]}>
        If you were charged or are unsure, contact support before paying again.
      </p>
      <p>
        Quote order <strong class="break-all font-mono">{@status.order_ref}</strong>
        when you contact us.
      </p>
      <.link
        href={"mailto:" <> @support}
        class="inline-flex min-h-11 max-w-full items-center break-all rounded underline underline-offset-4 hover:decoration-2 focus-visible:outline-2 focus-visible:outline-offset-4 active:opacity-80"
      >
        Contact support at {@support}
      </.link>
    </section>
    """
  end

  defp heading(:review), do: "Payment under review"
  defp heading(:late_partial_refund), do: "Partial refund processed"
  defp heading(:late_full_refund), do: "Refunded in full"
  defp heading(_), do: "Checkout closed"
end
