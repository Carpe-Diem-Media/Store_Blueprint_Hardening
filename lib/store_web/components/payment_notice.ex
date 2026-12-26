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
      <div :if={@status.linked_order_ref} class="space-y-2">
        <p :if={@status.notice == :replaced}>
          This order remains cancelled. We applied your original payment to a replacement order.
        </p>
        <p :if={@status.notice == :replacement}>
          This replacement uses the payment from your cancelled original order.
        </p>
        <p>There was no new charge for the replacement. <strong>Do not pay again.</strong></p>
        <.link
          id="linked-order"
          navigate={~p"/account/orders/#{@status.linked_order_ref}"}
          class="inline-flex min-h-11 items-center rounded font-semibold underline underline-offset-4 hover:decoration-2 focus-visible:outline-2 focus-visible:outline-offset-4"
        >
          {if @status.notice == :replaced, do: "View replacement order", else: "View original order"}
          {@status.linked_order_ref}
        </.link>
        <p :if={@status.replacement_refund == :partial}>
          We’ve refunded part of the replacement order payment.
        </p>
        <p :if={@status.replacement_refund == :full}>
          We’ve refunded the replacement order payment in full.
        </p>
        <p :if={@status.other_payments == :review}>
          Our team is reviewing additional payments for the original order.
        </p>
        <p :if={@status.other_payments == :late_partial_refund}>
          We’ve refunded part of the additional payments. Our team is reviewing the remaining balance.
        </p>
        <p :if={@status.other_payments == :late_full_refund}>
          We’ve refunded all additional payments for the original order.
        </p>
      </div>
      <p :if={@status.notice == :received}>
        This order was cancelled. We received your payment. <strong>Do not pay again.</strong>
        Sign in to the account that placed the order for details.
      </p>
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

  defp heading(:replaced), do: "Replacement order created"
  defp heading(:replacement), do: "Replacement order"
  defp heading(:received), do: "Payment received"
  defp heading(:review), do: "Payment under review"
  defp heading(:late_partial_refund), do: "Partial refund processed"
  defp heading(:late_full_refund), do: "Refunded in full"
  defp heading(_), do: "Checkout closed"
end
