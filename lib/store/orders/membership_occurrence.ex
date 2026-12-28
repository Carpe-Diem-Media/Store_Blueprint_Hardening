defmodule Store.Orders.MembershipOccurrence do
  @moduledoc "Read-only identity and replay of one membership allocation occurrence."

  alias Store.Orders.MembershipAllocationFingerprint
  alias Store.Repo

  defmodule Mapping do
    @moduledoc "The proposed binding of a component to evaluation and order lines."
    @enforce_keys [
      :offer_component_id,
      :component_instance_id,
      :evaluation_line_id,
      :order_line_item_id
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            offer_component_id: String.t(),
            component_instance_id: String.t(),
            evaluation_line_id: String.t(),
            order_line_item_id: String.t()
          }
  end

  @enforce_keys [
    :order_id,
    :occurrence_key,
    :offer_revision_id,
    :offer_fingerprint,
    :target_fingerprint,
    :allocation_rule_version,
    :mappings
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          order_id: String.t(),
          occurrence_key: String.t(),
          offer_revision_id: String.t(),
          offer_fingerprint: String.t(),
          target_fingerprint: String.t(),
          allocation_rule_version: String.t(),
          mappings: [Mapping.t()]
        }

  @mapping_keys [
    :offer_component_id,
    :component_instance_id,
    :evaluation_line_id,
    :order_line_item_id
  ]
  @set_keys [
    :id,
    :order_id,
    :occurrence_key,
    :offer_revision_id,
    :target_fingerprint,
    :allocation_fingerprint,
    :pricing_fingerprint,
    :allocation_rule_version,
    :currency,
    :source_eligibility_key,
    :source_rule_version,
    :source_adjustment_id,
    :tax_context,
    :accepted_at
  ]
  @row_keys [
    :id,
    :allocation_set_id,
    :offer_component_id,
    :component_instance_id,
    :evaluation_line_id,
    :order_line_item_id,
    :gross_minor,
    :discount_minor,
    :net_minor,
    :tax_minor
  ]

  @doc "Validate the exact typed occurrence and its complete component mappings."
  def validate(%__MODULE__{} = proposal) do
    valid =
      exact_keys?(proposal, __MODULE__) and
        Enum.all?(
          [proposal.order_id, proposal.occurrence_key, proposal.offer_revision_id],
          &uuid_v7?/1
        ) and
        fingerprint?(proposal.offer_fingerprint) and fingerprint?(proposal.target_fingerprint) and
        proposal.allocation_rule_version == "v1" and valid_mappings?(proposal.mappings)

    if valid, do: :ok, else: {:error, :invalid_membership_occurrence}
  end

  def validate(_), do: {:error, :invalid_membership_occurrence}

  @doc "Resolve immutable evidence in the caller's transaction without writing."
  def resolve_for_system(proposal) do
    if Repo.in_transaction?() and validate(proposal) == :ok do
      case lookup(proposal.order_id, [proposal], Ecto.UUID.dump!(proposal.occurrence_key)) do
        {:replay, [{set, rows}]} -> {:ok, set, rows}
        result -> result
      end
    else
      {:error, :invalid_membership_occurrence}
    end
  end

  @doc """
  Resolve all keys for one Order in one statement snapshot. Separate reads
  under READ COMMITTED could misclassify a concurrent batch as a partial replay.
  """
  def resolve_batch_for_system([%__MODULE__{order_id: order} | _] = proposals)
      when is_list(proposals) do
    if Repo.in_transaction?() and
         Enum.all?(proposals, &(validate(&1) == :ok and &1.order_id == order)) and
         length(Enum.uniq_by(proposals, & &1.occurrence_key)) == length(proposals) do
      lookup(order, proposals, nil)
    else
      {:error, :invalid_membership_occurrence}
    end
  end

  def resolve_batch_for_system(_), do: {:error, :invalid_membership_occurrence}

  # A complete batch must account for every sibling, including occurrences
  # omitted by the caller. Single-occurrence consumers still use the exact key.
  defp lookup(order, proposals, key) do
    sql = """
    /* membership_occurrence_replay */
    SELECT to_jsonb(s), r.fingerprint, r.status, r.accepted_at,
           COALESCE((SELECT jsonb_agg(to_jsonb(a) ORDER BY a.component_instance_id) FROM
             (SELECT * FROM public.order_line_component_allocations
              WHERE allocation_set_id = s.id LIMIT 17) a), '[]'::jsonb)
    FROM public.order_line_component_allocation_sets s
    LEFT JOIN public.membership_offer_revisions r ON r.id = s.offer_revision_id
    WHERE s.order_id = $1 AND ($2::uuid IS NULL OR s.occurrence_key = $2)
    """

    case Repo.query(sql, [Ecto.UUID.dump!(order), key], log: false) do
      {:ok, %{rows: []}} ->
        :new

      {:ok, %{rows: records}} when length(records) == length(proposals) ->
        by_key = Map.new(records, fn [set | _] = record -> {set["occurrence_key"], record} end)
        matches = Enum.map(proposals, &match_record(&1, Map.get(by_key, &1.occurrence_key)))
        if :conflict in matches, do: :conflict, else: {:replay, matches}

      {:ok, _partial} ->
        :conflict

      {:error, _} = error ->
        error
    end
  end

  defp match_record(_, nil), do: :conflict

  defp match_record(proposal, [set, offer_fingerprint, status, offer_accepted_at, rows]) do
    set = atom_keys(set, @set_keys)
    rows = Enum.map(rows, &atom_keys(&1, @row_keys))

    if replay_matches?(proposal, set, rows, offer_fingerprint, status, offer_accepted_at),
      do: {set, rows},
      else: :conflict
  end

  @doc false
  def replay_matches?(proposal, set, rows, offer_fingerprint, status, offer_accepted_at) do
    header = Map.put(set, :offer_fingerprint, offer_fingerprint)

    status == "accepted" and not is_nil(offer_accepted_at) and
      accepted_without_discount?(set, rows) and matches_allocation?(proposal, header, rows)
  end

  @doc false
  def matches_allocation?(proposal, header, rows) do
    expected = proposal |> Map.from_struct() |> Map.delete(:mappings)

    Map.take(header, Map.keys(expected)) == expected and
      matching_mappings?(proposal.mappings, rows) and
      MembershipAllocationFingerprint.allocation(header, rows) ==
        {:ok, header.allocation_fingerprint}
  end

  defp accepted_without_discount?(set, rows) do
    not is_nil(set.accepted_at) and is_nil(set.source_adjustment_id) and
      is_nil(set.source_eligibility_key) and is_nil(set.source_rule_version) and
      Enum.all?(rows, &(&1.discount_minor == 0)) and Enum.any?(rows, &(&1.net_minor > 0))
  end

  defp matching_mappings?(mappings, rows) do
    length(mappings) == length(rows) and
      MapSet.new(mappings, &Map.from_struct/1) == MapSet.new(rows, &Map.take(&1, @mapping_keys))
  end

  defp valid_mappings?(mappings) when is_list(mappings) and length(mappings) in 1..16 do
    Enum.all?(mappings, fn mapping ->
      match?(%Mapping{}, mapping) and exact_keys?(mapping, Mapping) and
        Enum.all?(@mapping_keys, &uuid_v7?(Map.get(mapping, &1)))
    end) and unique?(mappings, :offer_component_id) and unique?(mappings, :component_instance_id) and
      consistent?(mappings, :evaluation_line_id, :order_line_item_id) and
      consistent?(mappings, :order_line_item_id, :evaluation_line_id)
  end

  defp valid_mappings?(_), do: false
  defp unique?(rows, key), do: length(Enum.uniq_by(rows, &Map.fetch!(&1, key))) == length(rows)

  defp consistent?(rows, from, to) do
    rows
    |> Enum.group_by(&Map.fetch!(&1, from), &Map.fetch!(&1, to))
    |> Enum.all?(fn {_, values} -> length(Enum.uniq(values)) == 1 end)
  end

  defp exact_keys?(value, module),
    do: Map.keys(value) |> MapSet.new() == Map.keys(struct(module)) |> MapSet.new()

  defp fingerprint?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp uuid_v7?(value) when is_binary(value) do
    case Ecto.UUID.dump(value) do
      {:ok, <<_::48, 7::4, _::12, 2::2, _::62>> = raw} -> Ecto.UUID.load!(raw) == value
      _ -> false
    end
  end

  defp uuid_v7?(_), do: false
  defp atom_keys(map, keys), do: Map.new(keys, &{&1, Map.get(map, Atom.to_string(&1))})
end
