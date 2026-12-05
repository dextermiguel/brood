defmodule Brood.ResultSet do
  @moduledoc """
  An eager, inspect-safe collection returned by Brood APIs.

  The complete item list remains available to `Enum`, while inspection renders
  only metadata and a bounded sample so assigning a result set in the REPL does
  not print the whole collection.
  """

  @kinds [:file, :generic, :grep, :inbox, :search]
  @enforce_keys [:kind, :items, :count]
  defstruct [:kind, :items, :count, meta: %{}]

  @opaque t(item) :: %__MODULE__{
            kind: :file | :generic | :grep | :inbox | :search,
            items: [item],
            count: non_neg_integer(),
            meta: map()
          }

  @spec new([item], keyword()) :: t(item) when item: term()
  def new(items, opts \\ []) when is_list(items) and is_list(opts) do
    kind = Keyword.get(opts, :kind, :generic)
    meta = Keyword.get(opts, :meta, %{})

    if kind not in @kinds, do: raise(ArgumentError, "unknown result-set kind: #{inspect(kind)}")
    if not is_map(meta), do: raise(ArgumentError, "result-set metadata must be a map")

    %__MODULE__{kind: kind, items: items, count: length(items), meta: meta}
  end

  @spec to_list(t(item)) :: [item] when item: term()
  def to_list(%__MODULE__{items: items}), do: items

  @doc false
  def kinds, do: @kinds
end

defimpl Enumerable, for: Brood.ResultSet do
  def count(%Brood.ResultSet{count: count}), do: {:ok, count}
  def member?(_set, _value), do: {:error, __MODULE__}
  def slice(%Brood.ResultSet{count: count, items: items}), do: {:ok, count, fn -> items end}

  def reduce(%Brood.ResultSet{items: items}, accumulator, reducer),
    do: Enumerable.List.reduce(items, accumulator, reducer)
end

defimpl Inspect, for: Brood.ResultSet do
  import Inspect.Algebra

  @sample_size 3

  def inspect(%Brood.ResultSet{} = set, opts) do
    bounded_opts = %{opts | limit: 10, printable_limit: 256}
    sample = Enum.take(set.items, @sample_size)
    omitted = max(set.count - length(sample), 0)

    meta_doc =
      case set.meta do
        meta when map_size(meta) == 0 -> empty()
        meta -> concat([" meta=", to_doc(meta, bounded_opts)])
      end

    omitted_doc = if omitted > 0, do: " … +#{omitted}", else: ""

    concat([
      "#Brood.ResultSet<",
      Atom.to_string(set.kind),
      " count=",
      Integer.to_string(set.count),
      meta_doc,
      " sample=",
      to_doc(sample, bounded_opts),
      omitted_doc,
      ">"
    ])
  end
end
