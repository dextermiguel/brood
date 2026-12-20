defmodule Brood.Help do
  @moduledoc false
  # Renders `Brood.help/0,1` from a module's docs chunk. Takes the module as an
  # argument so the rendering is exercised against any compiled module.

  @doc "Grouped one-line overview of `module`'s documented public functions."
  def overview(module, groups) do
    grouped =
      module
      |> entries()
      |> Enum.reject(& &1.hidden)
      |> Enum.group_by(&group(&1.name, groups))

    sections =
      (Enum.map(groups, &elem(&1, 0)) ++ ["Other"])
      |> Enum.flat_map(fn title ->
        case Map.get(grouped, title) do
          nil -> []
          members -> [section(title, members)]
        end
      end)

    Enum.join(
      [
        "#{inspect(module)} REPL API — #{inspect(module)}.help(:name) shows full docs." | sections
      ],
      "\n\n"
    )
  end

  @doc """
  Full docs for `module` functions named by an atom, a string (`"name"`,
  `"name/arity"`, optionally prefixed with the module), or `{name, arity}`.
  """
  def lookup(module, {name, arity}) when is_integer(arity),
    do: find(module, normalize(module, name), arity)

  def lookup(module, name) when is_atom(name) or is_binary(name) do
    name = normalize(module, name)

    case Regex.run(~r/^(.+)\/(\d+)$/, name) do
      [_, base, arity] -> find(module, base, String.to_integer(arity))
      nil -> find(module, name, nil)
    end
  end

  defp normalize(module, name),
    do: name |> to_string() |> String.trim() |> String.replace_prefix(inspect(module) <> ".", "")

  defp find(module, name, arity) do
    prefix = inspect(module)

    case Enum.filter(
           entries(module),
           &(&1.name == name and (arity == nil or arity in &1.arities))
         ) do
      [] ->
        label = if arity, do: "#{name}/#{arity}", else: name
        {:error, "No exported #{prefix}.#{label}. Run #{prefix}.help() to list the API."}

      matches ->
        Enum.map_join(matches, "\n\n", fn entry ->
          signatures = Enum.map_join(entry.signatures, "\n", &"#{prefix}.#{&1}")
          signatures <> "\n\n" <> String.trim(entry.doc || "(no documentation)")
        end)
    end
  end

  defp section(title, members) do
    lines =
      members
      |> Enum.group_by(& &1.name)
      |> Enum.sort_by(fn {name, _} -> name end)
      |> Enum.map(fn {name, defs} ->
        label =
          "#{name}/" <> (defs |> Enum.flat_map(& &1.arities) |> Enum.sort() |> Enum.join(","))

        case Enum.find_value(defs, &summary(&1.doc)) do
          nil -> "  " <> label
          summary -> "  #{label} — #{summary}"
        end
      end)

    Enum.join([title <> ":" | lines], "\n")
  end

  defp group(name, groups) do
    Enum.find_value(groups, "Other", fn {title, names} ->
      if name in Enum.map(names, &Atom.to_string/1), do: title
    end)
  end

  defp summary(nil), do: nil

  defp summary(doc) do
    doc
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> String.split(~r/(?<=[.!?])\s(?=[A-Z`])/, parts: 2)
    |> hd()
    |> case do
      "" -> nil
      summary -> summary
    end
  end

  # One entry per exported definition, covering every arity its default
  # arguments generate. Without a docs chunk (stripped release builds) the
  # export list still answers, just without summaries.
  defp entries(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _, _, _, _, _, docs} ->
        for {{:function, name, arity}, _, signatures, doc, meta} <- docs do
          %{
            name: Atom.to_string(name),
            arities: Enum.to_list((arity - Map.get(meta, :defaults, 0))..arity//1),
            signatures: signatures,
            doc: doc_text(doc),
            hidden: doc == :hidden
          }
        end

      _ ->
        for {name, arity} <- module.__info__(:functions) do
          %{
            name: Atom.to_string(name),
            arities: [arity],
            signatures: ["#{name}/#{arity}"],
            doc: nil,
            hidden: false
          }
        end
    end
  end

  defp doc_text(%{"en" => doc}), do: doc
  defp doc_text(_doc), do: nil
end
