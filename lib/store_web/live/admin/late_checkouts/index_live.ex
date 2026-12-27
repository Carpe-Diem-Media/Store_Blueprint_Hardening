defmodule StoreWeb.Admin.LateCheckouts.IndexLive do
  @moduledoc "Staff review of late checkout payments, refunds and replacements."
  use StoreWeb, :live_view

  alias Store.Accounts.LateRefundStepUp
  alias Store.Payments.Facade
  alias Store.Payments.Inputs.{ReplaceLateCheckoutInput, ReplaceLateSubscriptionInput}
  alias Store.Payments.LateSubscriptionPreparation
  alias StoreWeb.Params.Admin.LateCheckoutParams

  @impl true
  def mount(_params, session, socket) do
    proof =
      LateRefundStepUp.bind(
        socket.assigns.current_user,
        session["late_refund_step_up"],
        session["user_token"]
      )

    replacement =
      LateRefundStepUp.bind(
        socket.assigns.current_user,
        session["late_replacement_step_up"],
        session["user_token"]
      )

    {:ok, assign(socket, refund_proof: proof, replacement_proof: replacement)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    case LateCheckoutParams.query(params) do
      {:ok, query} -> load_page(socket, query)
      :error -> queue_error(socket, "Invalid filter or page cursor.")
    end
  end

  defp load_page(socket, query) do
    actor = socket.assigns.current_user

    case Facade.list_late_paystack_checkouts_for_admin(actor, query) do
      {:ok, rows} ->
        {visible, more} = Enum.split(rows, query.limit - 1)
        next = if more != [], do: List.last(visible)["payment_attempt_id"]
        access = Facade.late_refund_access_for_admin(actor, proof(socket))

        replacement_access =
          Facade.late_replacement_access_for_admin(actor, replacement_proof(socket))

        display = Enum.map(visible, &display_row(&1, access, replacement_access))

        {:noreply,
         assign(socket,
           rows: display,
           preparation: nil,
           digital_review: nil,
           order_ref: query.order_ref || "",
           next: next,
           query: query,
           error: nil,
           needs_replacement_proof:
             match?({:error, %{code: "STEP_UP_REQUIRED"}}, replacement_access) and
               Enum.any?(
                 visible,
                 &(&1["replacement_eligible"] || &1["subscription_eligible"] ||
                     &1["digital_eligible"])
               ),
           needs_proof: match?({:error, %{code: "STEP_UP_REQUIRED"}}, access)
         )}

      {:error, _} ->
        queue_error(socket, "Unable to load the queue.")
    end
  end

  defp display_row(row, access, replacement_access) do
    visible =
      Map.take(
        row,
        ~w(order_ref replacement_ref payment_attempt_id outstanding_minor allocated_minor reserved_minor available_minor settled_minor local_minor failed_minor manual_review submission_integration_id currency observed_at provenance)
      )

    visible =
      cond do
        replacement_access != :ok ->
          visible

        row["replacement_eligible"] ->
          Map.put(visible, "replacement_request_id", Ash.UUIDv7.generate())

        row["digital_eligible"] ->
          Map.put(visible, "digital_review_id", Ash.UUIDv7.generate())

        row["subscription_eligible"] ->
          Map.put(visible, "prepare_id", Ash.UUIDv7.generate())

        true ->
          visible
      end

    if access == :ok and row["provenance"] == "setup_expired" and row["available_minor"] > 0 do
      Map.put(visible, "request_id", Ash.UUIDv7.generate())
    else
      visible
    end
  end

  defp proof(socket), do: %{late_refund_step_up: socket.assigns.refund_proof}

  defp replacement_proof(socket),
    do: %{late_replacement_step_up: socket.assigns.replacement_proof}

  @impl true
  def handle_event("review_downloads", params, socket) do
    with key when is_binary(key) <- params["request_id"],
         %{} = row <- Enum.find(socket.assigns.rows, &(&1["digital_review_id"] == key)),
         input = %ReplaceLateCheckoutInput{
           delivery: :digital,
           request_id: Ash.UUIDv7.generate(),
           payment_attempt_id: row["payment_attempt_id"]
         },
         {:ok, approval} <-
           Facade.review_late_digital_for_admin(
             socket.assigns.current_user,
             input,
             replacement_proof(socket)
           ) do
      review = %{input: %{input | digital_approval: approval}, observed_at: row["observed_at"]}
      {:noreply, assign(socket, preparation: nil, digital_review: review)}
    else
      reason -> digital_error(socket, reason)
    end
  end

  def handle_event("approve_downloads", params, socket) do
    with %{input: reviewed} <- socket.assigns.digital_review,
         {:ok, input} <- LateCheckoutParams.digital_approval(params, reviewed),
         {:ok, _} <-
           Facade.replace_late_checkout_for_admin(
             socket.assigns.current_user,
             input,
             replacement_proof(socket)
           ) do
      socket
      |> put_flash(
        :info,
        "Paid replacement created for #{input.digital_approval["order_ref"]}. Downloads queued. No new charge was made."
      )
      |> load_page(socket.assigns.query)
    else
      reason -> digital_error(socket, reason)
    end
  end

  def handle_event("prepare_subscription", params, socket) do
    with key when is_binary(key) <- params["request_id"],
         %{} = row <- Enum.find(socket.assigns.rows, &(&1["prepare_id"] == key)),
         input = %LateSubscriptionPreparation{payment_attempt_id: row["payment_attempt_id"]},
         {:ok, lines} <-
           Facade.prepare_late_subscription_for_admin(
             socket.assigns.current_user,
             input,
             replacement_proof(socket)
           ) do
      {:noreply, assign_review(socket, row, lines)}
    else
      _ -> preparation_error(socket)
    end
  end

  def handle_event("record_consent", params, socket) do
    with %{lines: lines} = preparation <- socket.assigns.preparation,
         index when is_integer(index) <-
           Enum.find_index(lines, &(&1.input.request_id == params["request_id"])),
         line = Enum.at(lines, index),
         {:ok, input} <- LateCheckoutParams.consent(params, line.input),
         {:ok, receipt} <-
           Facade.record_late_subscription_consent_for_admin(
             socket.assigns.current_user,
             input,
             replacement_proof(socket)
           ) do
      next = %{line.input | supersedes_id: receipt.id, request_id: Ash.UUIDv7.generate()}
      updated = %{line | input: next, current_start: input.starts_at, other_charge?: false}
      lines = List.replace_at(lines, index, updated)

      {:noreply,
       socket
       |> assign_review(preparation.row, lines)
       |> put_flash(
         :info,
         "Consent recorded for line #{line.number}. No replacement was created."
       )}
    else
      :error -> consent_error(socket)
      {:error, %{code: "VALIDATION_ERROR"}} -> consent_error(socket)
      _ -> preparation_error(socket)
    end
  end

  def handle_event("approve_subscription", params, socket) do
    with %{approval: %ReplaceLateSubscriptionInput{request_id: key} = pending, row: row} <-
           socket.assigns.preparation,
         ^key <- params["request_id"],
         input = LateCheckoutParams.subscription_approval(params, pending),
         true <- input.customer_confirmed? and input.availability_confirmed?,
         {:ok, _} <-
           Facade.replace_late_subscription_for_admin(
             socket.assigns.current_user,
             input,
             replacement_proof(socket)
           ) do
      socket
      |> put_flash(
        :info,
        "Paid replacement created for #{row["order_ref"]}. Starts scheduled. No new charge was made."
      )
      |> load_page(socket.assigns.query)
    else
      false ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Confirm customer approval and availability for the entire replacement."
         )}

      {:error, %{code: "OUT_OF_STOCK"}} ->
        socket
        |> put_flash(
          :error,
          "Insufficient stock. Check availability with the customer before preparing again."
        )
        |> load_page(socket.assigns.query)

      _ ->
        preparation_error(socket)
    end
  end

  def handle_event("replace_checkout", params, socket) do
    with key when is_binary(key) <- params["request_id"],
         %{} = row <- Enum.find(socket.assigns.rows, &(&1["replacement_request_id"] == key)),
         input = LateCheckoutParams.replacement(params, row),
         {:ok, _} <-
           Facade.replace_late_checkout_for_admin(
             socket.assigns.current_user,
             input,
             replacement_proof(socket)
           ) do
      socket
      |> put_flash(:info, "Replacement created for #{row["order_ref"]}. No new charge was made.")
      |> load_page(socket.assigns.query)
    else
      {:error, %{code: "OUT_OF_STOCK"}} ->
        socket
        |> put_flash(:error, "Insufficient stock. Check availability with the customer.")
        |> load_page(socket.assigns.query)

      _ ->
        socket
        |> put_flash(
          :error,
          "Replacement unavailable. Check your access, both confirmations and the latest balance."
        )
        |> load_page(socket.assigns.query)
    end
  end

  def handle_event("reserve_refund", params, socket) do
    with key when is_binary(key) <- params["request_id"],
         %{} = row <- Enum.find(socket.assigns.rows, &(&1["request_id"] == key)),
         {:ok, input} <- LateCheckoutParams.reservation(params, row),
         {:ok, _} <-
           Facade.reserve_late_refund_for_admin(socket.assigns.current_user, input, proof(socket)) do
      message =
        if input.submit?,
          do: "Test Mode refund approved for submission. Check the settlement status below.",
          else: "Refund reserved. No funds have been sent."

      socket
      |> put_flash(:info, message)
      |> load_page(socket.assigns.query)
    else
      {:error, %{code: code}}
      when code in ["STALE_RECORD", "REFUND_NOT_ALLOWED", "FORBIDDEN", "STEP_UP_REQUIRED"] ->
        socket
        |> put_flash(:error, "Approval unavailable. Check your access and the latest balance.")
        |> load_page(socket.assigns.query)

      _ ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Check the amount, reason and both confirmations. Reload if the payment has changed."
         )}
    end
  end

  defp digital_error(socket, reason) do
    guidance =
      case reason do
        {:error, %{code: "DIGITAL_GRANT_DENIED"}} ->
          "A file is unavailable. Verify the original content in Digital Assets before reviewing again."

        {:error, %{code: "STALE_RECORD"}} ->
          "Check the payment balance. Review the files and limits again. If they changed, confirm the new terms with the customer before proceeding."

        :error ->
          "Review the files again and confirm all three checks on the current form."

        _ ->
          "Check replacement access and the latest payment status before reviewing again."
      end

    socket
    |> put_flash(:error, "Digital approval paused. " <> guidance)
    |> load_page(socket.assigns.query)
  end

  defp assign_review(socket, row, lines) do
    approval = ReplaceLateSubscriptionInput.from_review(row["payment_attempt_id"], lines)

    assign(socket,
      digital_review: nil,
      preparation: %{row: row, lines: lines, approval: approval}
    )
  end

  defp consent_error(socket) do
    {:noreply,
     put_flash(socket, :error, "Enter a future UTC start and check all four confirmations.")}
  end

  defp preparation_error(socket) do
    socket
    |> put_flash(
      :error,
      "Subscription review unavailable. Check access, payment and current consent before preparing again."
    )
    |> load_page(socket.assigns.query)
  end

  defp queue_error(socket, message) do
    {:noreply,
     assign(socket,
       rows: [],
       preparation: nil,
       digital_review: nil,
       needs_replacement_proof: false,
       needs_proof: false,
       order_ref: "",
       next: nil,
       error: message
     )}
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
        <p class="mt-2 text-sm text-neutral-300">
          Reserved amounts remain outstanding until Paystack verifies settlement. A verified failure makes the amount available again.
        </p>
        <.password_form
          :if={@needs_proof}
          id="refund-step-up"
          action={~p"/admin/late-checkouts/step-up"}
          description="Unlock refund reservations for 15 minutes. Each reservation still needs your approval."
          label="Confirm password"
        />
        <.password_form
          :if={@needs_replacement_proof}
          id="replacement-step-up"
          action={~p"/admin/late-checkouts/replacement-step-up"}
          description="Unlock physical and digital replacements and subscription consent for 15 minutes. Review each payment separately."
          label="Confirm for replacements"
        />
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
        <.digital_review :if={@digital_review} review={@digital_review} />
        <.subscription_review :if={@preparation} review={@preparation} />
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
                <th scope="col" class="p-2">Outstanding</th>
                <th scope="col" class="p-2">Reserved</th>
                <th scope="col" class="p-2">Available</th>
                <th scope="col" class="p-2">Settled</th>
                <th scope="col" class="p-2">Observed (UTC)</th>
                <th scope="col" class="p-2">Review reason</th>
              </tr>
            </thead>
            <tbody>
              <tr :for={row <- @rows} class="border-t border-neutral-700">
                <th scope="row" class="p-2 font-mono">{row["order_ref"]}</th>
                <td class="whitespace-nowrap p-2 tabular-nums">
                  {amount(row["outstanding_minor"], row["currency"])}
                </td>
                <td class="whitespace-nowrap p-2">
                  {amount(row["reserved_minor"], row["currency"])}
                </td>
                <td class="whitespace-nowrap p-2 tabular-nums">
                  {amount(row["available_minor"], row["currency"])}
                </td>
                <td class="whitespace-nowrap p-2">
                  {amount(row["settled_minor"], row["currency"])}
                </td>
                <td class="whitespace-nowrap p-2">
                  {Calendar.strftime(row["observed_at"], "%Y-%m-%d %H:%M:%S.%f")}
                </td>
                <td class="p-2">
                  {reason(row["provenance"])}
                  <p :if={row["allocated_minor"] > 0}>
                    Applied to replacement: {amount(row["allocated_minor"], row["currency"])}
                  </p>
                  <p :if={row["local_minor"] > 0}>
                    Local only: {amount(row["local_minor"], row["currency"])}
                  </p>
                  <p :if={row["reserved_minor"] > row["local_minor"]}>Test Mode settlement pending</p>
                  <p :if={row["failed_minor"] > 0}>Failed refunds released</p>
                  <p :if={row["manual_review"]} class="text-amber-200">
                    Manual review required. Do not resubmit.
                  </p>
                  <p :if={row["replacement_ref"]}>Replacement {row["replacement_ref"]}</p>
                  <button
                    :if={row["digital_review_id"]}
                    type="button"
                    phx-click="review_downloads"
                    phx-value-request_id={row["digital_review_id"]}
                    phx-disable-with="Checking downloads…"
                    class="min-h-11 py-2 underline hover:decoration-2 focus-visible:outline-2 active:opacity-80"
                  >
                    Review downloads
                  </button>
                  <button
                    :if={row["prepare_id"]}
                    type="button"
                    phx-click="prepare_subscription"
                    phx-value-request_id={row["prepare_id"]}
                    phx-disable-with="Verifying payment…"
                    class="min-h-11 py-2 underline hover:decoration-2 focus-visible:outline-2 active:opacity-80"
                  >
                    Prepare subscription
                  </button>
                  <.replacement :if={row["replacement_request_id"]} row={row} />
                  <.approval :if={row["request_id"]} row={row} />
                </td>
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

  defp password_form(assigns) do
    ~H"""
    <form
      id={@id}
      method="post"
      action={@action}
      class="mt-5 rounded-lg border border-neutral-600 bg-neutral-950 p-4 text-sm text-neutral-200"
    >
      <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
      <h2 class="font-semibold text-neutral-100">Confirm your password</h2>
      <p class="mt-1">
        {@description}
      </p>
      <div class="mt-3 flex flex-wrap items-end gap-3">
        <label class="w-full max-w-xs">
          Current account password
          <input
            type="password"
            name="password"
            autocomplete="current-password"
            required
            class="mt-1 block min-h-11 w-full rounded border border-neutral-500 bg-neutral-900 px-3 focus-visible:outline-2 focus-visible:outline-offset-2"
          />
        </label>
        <button
          type="submit"
          class="min-h-11 rounded bg-neutral-100 px-4 font-medium text-neutral-950 hover:bg-white focus-visible:outline-2 focus-visible:outline-offset-2 active:bg-neutral-300"
        >{@label}</button>
      </div>
      <p class="mt-2 text-neutral-300">
        If your account has no password, ask another authorized administrator to review the charge.
      </p>
    </form>
    """
  end

  defp term({"until_canceled", _, _}), do: "Until cancelled"
  defp term({"fixed_cycles", cycles, _}), do: "Fixed term of #{cycles} billing cycles"
  defp term({"fixed_end_at", _, stop}), do: "Ends #{utc(stop)}"

  defp anchor(unit, {"fixed_day_of_month", day}) when unit in [:month, :year],
    do: "Billing falls on day #{day} or the last day of a shorter month."

  defp anchor(_, _), do: "Billing follows the agreed start."

  defp utc(time), do: Calendar.strftime(time, "%Y-%m-%d %H:%M:%S.%f UTC")
  defp cadence(1, unit), do: "every #{unit}"
  defp cadence(count, unit), do: "every #{count} #{unit}s"

  defp recurring_terms(assigns) do
    ~H"""
    <p class="tabular-nums">
      Quantity {@line.input.quantity} × {amount(
        @line.input.unit_amount_minor,
        @line.input.currency
      )} per unit <strong>{cadence(@line.input.interval_count, @line.input.interval_unit)}</strong>. {term(
        @line.term
      )}. {anchor(@line.input.interval_unit, @line.anchor)} Billing timezone {@line.input.billing_timezone}.
    </p>
    """
  end

  defp expiry(nil), do: "No grant expiry"
  defp expiry(1), do: "Expires 1 day after grant issuance"
  defp expiry(days), do: "Expires #{days} days after grant issuance"
  defp link_cap(nil), do: "No signed link cap"
  defp link_cap(1), do: "1 signed link"
  defp link_cap(count), do: "#{count} signed links"

  defp digital_review(assigns) do
    assigns = assign(assigns, :approval, assigns.review.input.digital_approval)

    ~H"""
    <section
      id={"digital-review-#{@review.input.request_id}"}
      tabindex="-1"
      phx-mounted={JS.focus()}
      class="mt-6 rounded-lg border border-neutral-600 bg-neutral-950 p-4 text-sm text-neutral-200 shadow-lg focus-visible:outline-2"
    >
      <h2 class="text-lg font-semibold">Digital replacement · {@approval["order_ref"]}</h2>
      <p class="mt-1 tabular-nums">
        Test Mode payment of {amount(@approval["amount_minor"], @approval["currency"])} observed {utc(
          @review.observed_at
        )}.
      </p>
      <div
        :for={line <- @approval["lines"]}
        class="mt-4 border-t border-neutral-700 pt-3 wrap-anywhere"
      >
        <h3 class="font-semibold">Item {line["line"]} · {line["title"]} × {line["quantity"]}</h3>
        <ul class="mt-2 space-y-2">
          <li :for={file <- line["assets"]} class="grid gap-1 sm:grid-cols-2 sm:gap-4">
            <div>
              <p class="font-medium text-neutral-100">{file["title"]}</p>
              <p class="text-neutral-300">{file["key"]} · {file["type"]} · {file["bytes"]} bytes</p>
            </div>
            <div>
              <p>{expiry(file["ttl_days"])}</p>
              <p>{link_cap(file["max_downloads"])}</p>
            </div>
          </li>
        </ul>
      </div>
      <p class="mt-4 text-neutral-300">
        Verify each file in Digital Assets using its catalog key. Each authorized link counts, even if the response is lost. A link can be reused until it expires. Store cannot count completed transfers.
      </p>
      <form
        id={"approve-downloads-#{@review.input.request_id}"}
        phx-submit="approve_downloads"
        class="mt-4 grid gap-2"
      >
        <input type="hidden" name="request_id" value={@review.input.request_id} />
        <p>
          Use this payment to create a paid replacement and queue downloads for the original customer.
          The original order stays cancelled. No new checkout or charge. Changes to files or limits pause delivery.
        </p>
        <label
          :for={
            {name, label} <- [
              {"customer_confirmed", "The original customer wants this replacement."},
              {"availability_confirmed", "I verified every file is available."},
              {"content_confirmed",
               "I checked the contents of every file and verified the limits shown."}
            ]
          }
          class="flex items-start gap-2 py-1"
        >
          <input
            type="checkbox"
            name={name}
            value="true"
            required
            class="mt-1 focus-visible:outline-2"
          />{label}
        </label>
        <button
          type="submit"
          phx-disable-with="Creating replacement…"
          class="min-h-11 justify-self-start rounded bg-neutral-100 px-4 py-2 font-medium text-neutral-950 hover:bg-white focus-visible:outline-2 focus-visible:outline-offset-2 active:bg-neutral-300"
        >
          Create paid digital replacement
        </button>
      </form>
    </section>
    """
  end

  defp subscription_review(assigns) do
    ~H"""
    <section
      id={"subscription-review-#{@review.row["prepare_id"]}"}
      tabindex="-1"
      phx-mounted={JS.focus()}
      class="mt-6 rounded-lg border border-neutral-600 bg-neutral-950 p-4 text-sm text-neutral-200 shadow-lg focus-visible:outline-2"
    >
      <h2 class="text-lg font-semibold">Subscription consent · {@review.row["order_ref"]}</h2>
      <p class="mt-1 tabular-nums">
        Test Mode payment of {amount(@review.row["available_minor"], @review.row["currency"])} observed {utc(
          @review.row["observed_at"]
        )}.
      </p>
      <p class="my-3">
        Confirm each line with the customer. Recording consent leaves the original order cancelled. It creates no replacement, stock hold, access or charge.
      </p>
      <form
        :for={line <- @review.lines}
        id={"consent-#{line.input.request_id}"}
        method="post"
        phx-submit="record_consent"
        class="border-t border-neutral-700 py-4"
      >
        <input type="hidden" name="request_id" value={line.input.request_id} />
        <fieldset class="grid min-w-0 gap-3">
          <legend class="mb-2 break-words font-semibold">
            Line {line.number} · {line.title} {line.variant} · Revision {line.version}
          </legend>
          <.recurring_terms line={line} />
          <p :if={line.current_start} class="text-amber-200">
            Current agreement starts {utc(line.current_start)}.
            <span :if={line.other_charge?}>This agreement is for a different payment.</span>
            Saving a revision supersedes that agreement.
          </p>
          <label class="grid min-w-0 gap-1">
            Agreed start in UTC
            <input
              type="datetime-local"
              name="starts_at"
              required
              class="min-h-11 min-w-0 max-w-full justify-self-start rounded border border-neutral-500 bg-neutral-900 px-2 focus-visible:outline-2"
            />
          </label>
          <label
            :for={
              {name, label} <- [
                {"customer_confirmed", "The original customer wants this replacement."},
                {"availability_confirmed", "I verified availability for this quantity."},
                {"recurring_confirmed",
                 "The customer agreed to the recurring price, quantity and billing schedule."},
                {"start_confirmed", "The customer confirmed this exact UTC start."}
              ]
            }
            class="flex items-start gap-2 py-1"
          >
            <input
              type="checkbox"
              name={name}
              value="true"
              required
              class="mt-1 focus-visible:outline-2"
            />{label}
          </label>
          <button
            type="submit"
            phx-disable-with="Saving…"
            class="min-h-11 justify-self-start rounded bg-neutral-100 px-4 font-medium text-neutral-950 hover:bg-white focus-visible:outline-2 focus-visible:outline-offset-2 active:bg-neutral-300"
          >
            {if line.current_start, do: "Revise consent", else: "Record consent"}
          </button>
        </fieldset>
      </form>
      <p :if={!@review.approval} class="border-t border-neutral-700 pt-4 text-neutral-300">
        To approve a replacement, save a future start for every line on this payment.
      </p>
      <.subscription_approval :if={@review.approval} review={@review} />
    </section>
    """
  end

  defp subscription_approval(assigns) do
    ~H"""
    <form
      id={"approve-subscription-#{@review.approval.request_id}"}
      method="post"
      phx-submit="approve_subscription"
      class="grid min-w-0 gap-4 border-t border-neutral-600 pt-5"
    >
      <input type="hidden" name="request_id" value={@review.approval.request_id} />
      <h3 class="text-lg font-semibold">
        Approve subscription replacement · {@review.row["order_ref"]}
      </h3>
      <p>Only the saved agreements below will apply. Save any changes before approval.</p>
      <ul class="divide-y divide-neutral-700 rounded-lg border border-neutral-700 bg-neutral-900 px-3 shadow-inner">
        <li :for={line <- @review.lines} class="break-words py-3 tabular-nums">
          <strong>Line {line.number} · {line.title} {line.variant} · Revision {line.version}</strong>
          <p>Starts {utc(line.current_start)}</p>
          <.recurring_terms line={line} />
        </li>
      </ul>
      <p>
        Apply the full Test Mode payment of
        <strong>{amount(@review.row["available_minor"], @review.row["currency"])}</strong>
        observed {utc(@review.row["observed_at"])} to a new paid order. Approval consumes stock and schedules activation.
        The original stays cancelled. No new checkout or debit is needed.
      </p>
      <p>
        Access cannot begin before each agreed start. This payment covers the first period only.
        Automatic renewal is off by default. Only unchanged plans that run until cancellation can renew.
        Test Mode billing and replacement renewals must both be enabled at activation and collection.
        Enabling them after activation cannot add a missing renewal date.
      </p>
      <label class="flex items-start gap-2 py-1">
        <input
          type="checkbox"
          name="final_customer_confirmed"
          value="true"
          required
          class="mt-1 focus-visible:outline-2"
        /> The customer approves all items, recurring terms and start times shown above.
      </label>
      <label class="flex items-start gap-2 py-1">
        <input
          type="checkbox"
          name="final_availability_confirmed"
          value="true"
          required
          class="mt-1 focus-visible:outline-2"
        /> I rechecked availability for every item and quantity.
      </label>
      <button
        type="submit"
        phx-disable-with="Creating replacement…"
        class="min-h-11 justify-self-start rounded bg-neutral-100 px-4 py-2 font-medium text-neutral-950 hover:bg-white focus-visible:outline-2 focus-visible:outline-offset-2 active:bg-neutral-300"
      >
        Create paid subscription replacement
      </button>
    </form>
    """
  end

  defp replacement(assigns) do
    ~H"""
    <details class="mt-2 min-w-52">
      <summary class="cursor-pointer py-3 underline hover:decoration-2 focus-visible:outline-2">
        Replace physical order
      </summary>
      <form
        id={"replace-#{@row["replacement_request_id"]}"}
        method="post"
        phx-submit="replace_checkout"
        class="grid w-64 gap-3 py-3"
      >
        <input type="hidden" name="request_id" value={@row["replacement_request_id"]} />
        <p>
          Order {@row["order_ref"]} stays cancelled. Apply this payment of
          <strong>{amount(@row["available_minor"], @row["currency"])}</strong>
          to a new paid order on the original terms.
        </p>
        <p>Approval uses stock and starts fulfillment without a new checkout or debit.</p>
        <label class="flex items-start gap-2">
          <input
            type="checkbox"
            name="customer_confirmed"
            value="true"
            required
            class="mt-1 focus-visible:outline-2"
          /> The customer confirmed they want this replacement.
        </label>
        <label class="flex items-start gap-2">
          <input
            type="checkbox"
            name="availability_confirmed"
            value="true"
            required
            class="mt-1 focus-visible:outline-2"
          /> I confirmed availability for all items.
        </label>
        <button
          type="submit"
          class="min-h-11 rounded bg-neutral-100 px-4 font-medium text-neutral-950 hover:bg-white focus-visible:outline-2 focus-visible:outline-offset-2 active:bg-neutral-300"
        >
          Create paid replacement
        </button>
      </form>
    </details>
    """
  end

  defp approval(assigns) do
    ~H"""
    <details class="mt-2 min-w-52">
      <summary class="cursor-pointer py-3 underline hover:decoration-2 focus-visible:outline-2">
        Reserve refund
      </summary>
      <form
        id={"reserve-#{@row["request_id"]}"}
        method="post"
        phx-submit="reserve_refund"
        class="grid w-64 gap-3 py-3"
      >
        <input type="hidden" name="request_id" value={@row["request_id"]} />
        <label>
          Amount in ZAR cents
          <input
            type="number"
            min="1"
            max={@row["available_minor"]}
            step="1"
            required
            name="amount_minor"
            class="mt-1 block min-h-11 w-full rounded border border-neutral-500 bg-neutral-950 p-2 focus-visible:outline-2"
          />
        </label>
        <label>
          Reason (omit personal and card details) <textarea
            required
            name="reservation_reason"
            maxlength="500"
            class="mt-1 block w-full rounded border border-neutral-500 bg-neutral-950 p-2 focus-visible:outline-2"
          ></textarea>
        </label>
        <label>
          <input type="checkbox" required name="customer_confirmed" value="true" />
          I contacted the customer and confirmed they want this refund.
        </label>
        <label>
          <input type="checkbox" required name="confirmed" value="true" />
          I approve reserving this amount for this charge.
          <span :if={!@row["submission_integration_id"]}>Local only. No funds will be sent.</span>
        </label>
        <label
          :if={@row["submission_integration_id"]}
          class="rounded border border-amber-400 p-3 text-amber-100"
        >
          <input type="checkbox" required name="submit_refund" value="true" />
          I authorize Store to submit this refund to Paystack Test Mode and verify settlement.
        </label>
        <button
          type="submit"
          phx-disable-with="Reserving…"
          class="min-h-11 rounded bg-neutral-100 p-2 font-medium text-neutral-950 hover:bg-white focus-visible:outline-2 focus-visible:outline-offset-2 active:bg-neutral-300"
        >{if @row["submission_integration_id"],
          do: "Approve Test Mode submission",
          else: "Confirm reservation"}</button>
      </form>
    </details>
    """
  end
end
