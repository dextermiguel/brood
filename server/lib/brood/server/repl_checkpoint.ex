defmodule Brood.Server.ReplCheckpoint do
  @moduledoc false

  alias Brood.Server.Paths

  @version 1
  @filename "repl.json"
  @names_filename "repl_bindings.json"
  @max_file_bytes 8 * 1024 * 1024
  # Headroom for the version/elixir/otp/declarations envelope wrapped around
  # the encoded bindings, so the per-binding budget cannot overshoot the cap.
  @envelope_bytes 64 * 1024
  @max_depth 100
  @max_decode_nodes 100_000
  @max_new_atoms 1_024
  @reserved_bindings [
    :agent_id,
    :project_root,
    :soul_path,
    :skills_path,
    :templates_path,
    :todo_path
  ]

  def load(nil), do: empty()

  def load(agent_id) when is_binary(agent_id) do
    checkpoint_path = path(agent_id)

    with {:ok, %{size: size}} when size <= @max_file_bytes <- File.stat(checkpoint_path),
         {:ok, encoded} <- File.read(checkpoint_path),
         {:ok, checkpoint} when is_map(checkpoint) <- Jason.decode(encoded),
         @version <- checkpoint["version"],
         declarations when is_list(declarations) <- checkpoint["declarations"],
         true <- Enum.all?(declarations, &is_binary/1),
         bindings when is_list(bindings) <- checkpoint["bindings"],
         {:ok, bindings, _budget} <- decode_bindings(bindings, budget()) do
      {:ok, %{bindings: bindings, declarations: declarations}}
    else
      {:error, :enoent} -> empty()
      _ -> {:error, :invalid_checkpoint}
    end
  rescue
    _ -> {:error, :invalid_checkpoint}
  end

  def save(nil, _bindings, _declarations), do: {:ok, %{dropped: []}}

  # Returns {:ok, %{dropped: names}} so the caller can warn the agent about
  # bindings the codec refused *while the session still holds them*, instead of
  # only reporting them missing after the next restart.
  def save(agent_id, bindings, declarations)
      when is_binary(agent_id) and is_list(bindings) and is_list(declarations) do
    # The name manifest is written first and independently of value encoding:
    # a binding that cannot be encoded (or a checkpoint write that fails
    # outright) must still leave a record that the name existed, so the next
    # session can tell the agent which bindings did not survive.
    _ = save_names(agent_id, bindings)

    # Smallest first, and encode only while the budget lasts. Two failures made
    # this necessary, both observed on a live session that had accumulated a
    # few multi-megabyte bindings: encoding ran on every successful eval and
    # cost over a second of pure work each time, and the moment the result
    # exceeded the cap the whole checkpoint was discarded - so one oversized
    # binding silently cost the agent every other binding it held. Ordering by
    # size keeps the greatest number of bindings and drops only the giants,
    # and the running total means a binding too big to fit is never encoded.
    {encoded_bindings, dropped, _budget} =
      bindings
      |> Enum.filter(fn
        {name, _value} -> is_atom(name) and name not in @reserved_bindings
        _entry -> false
      end)
      |> Enum.sort_by(fn {_name, value} -> term_size(value) end)
      |> Enum.reduce({[], [], @max_file_bytes - @envelope_bytes}, fn {name, value},
                                                                     {kept, dropped, budget} ->
        name = Atom.to_string(name)

        with true <- term_size(value) <= budget,
             {:ok, encoded} <- encode_value(value, 0),
             entry = %{"name" => name, "value" => encoded},
             entry_bytes = entry_size(entry),
             true <- entry_bytes <= budget do
          {[entry | kept], dropped, budget - entry_bytes}
        else
          _ -> {kept, [name | dropped], budget}
        end
      end)

    checkpoint = %{
      "version" => @version,
      "elixir_version" => System.version(),
      "otp_release" => System.otp_release(),
      "bindings" => Enum.reverse(encoded_bindings),
      "declarations" => Enum.filter(declarations, &is_binary/1)
    }

    encoded = Jason.encode!(checkpoint)

    dropped = dropped |> Enum.uniq() |> Enum.sort()

    if byte_size(encoded) > @max_file_bytes do
      {:error, :checkpoint_too_large}
    else
      case atomic_write(path(agent_id), encoded) do
        :ok -> {:ok, %{dropped: dropped}}
        other -> other
      end
    end
  end

  # Cheap pre-filter: a term whose own serialized size already exceeds the
  # remaining budget cannot fit once expanded into this codec's JSON, so it is
  # rejected without paying to encode it.
  defp term_size(value) do
    :erlang.external_size(value)
  rescue
    _ -> 0
  catch
    _, _ -> 0
  end

  defp entry_size(entry) do
    entry |> Jason.encode!() |> byte_size()
  rescue
    _ -> @max_file_bytes
  end

  def clear(nil), do: :ok

  def clear(agent_id) when is_binary(agent_id) do
    _ = File.rm(names_path(agent_id))
    normalize_rm(File.rm(path(agent_id)))
  end

  def path(agent_id), do: Path.join([Paths.state_dir(), "agents", agent_id, @filename])

  def names_path(agent_id),
    do: Path.join([Paths.state_dir(), "agents", agent_id, @names_filename])

  @doc """
  Binding names the previous session held, whether or not they were encodable.

  Empty for an agent that never checkpointed, so a fresh session can never
  claim bindings were lost when there were none.
  """
  def previous_names(nil), do: []

  def previous_names(agent_id) when is_binary(agent_id) do
    with {:ok, encoded} <- File.read(names_path(agent_id)),
         {:ok, %{"version" => @version, "names" => names}} <- Jason.decode(encoded),
         true <- is_list(names) do
      Enum.filter(names, &valid_binding_name?/1)
    else
      _ -> []
    end
  rescue
    _ -> []
  end

  defp save_names(agent_id, bindings) do
    names =
      for {name, _value} <- bindings,
          is_atom(name),
          name not in @reserved_bindings,
          do: Atom.to_string(name)

    atomic_write(names_path(agent_id), Jason.encode!(%{"version" => @version, "names" => names}))
  rescue
    _ -> :error
  end

  def portable?(term), do: match?({:ok, _}, encode_value(term, 0))

  defp empty, do: {:ok, %{bindings: [], declarations: []}}

  defp encode_value(_term, depth) when depth > @max_depth, do: :error
  defp encode_value(nil, _depth), do: {:ok, %{"t" => "nil"}}

  defp encode_value(value, _depth) when is_boolean(value),
    do: {:ok, %{"t" => "bool", "v" => value}}

  defp encode_value(value, _depth) when is_integer(value),
    do: {:ok, %{"t" => "int", "v" => Integer.to_string(value)}}

  defp encode_value(value, _depth) when is_float(value),
    do: {:ok, %{"t" => "float", "v" => value}}

  defp encode_value(value, _depth) when is_atom(value),
    do: {:ok, %{"t" => "atom", "v" => Atom.to_string(value)}}

  defp encode_value(value, _depth) when is_binary(value),
    do: {:ok, %{"t" => "binary", "v" => Base.encode64(value)}}

  defp encode_value(value, _depth) when is_bitstring(value) do
    padding = rem(8 - rem(bit_size(value), 8), 8)
    padded = <<value::bitstring, 0::size(padding)>>
    {:ok, %{"t" => "bitstring", "bits" => bit_size(value), "v" => Base.encode64(padded)}}
  end

  defp encode_value(value, depth) when is_list(value) do
    {items, tail} = split_list(value, [])

    with {:ok, items} <- encode_many(items, depth + 1),
         {:ok, tail} <- encode_value(tail, depth + 1) do
      {:ok, %{"t" => "list", "v" => items, "tail" => tail}}
    end
  end

  defp encode_value(value, depth) when is_tuple(value) do
    with {:ok, items} <- value |> Tuple.to_list() |> encode_many(depth + 1) do
      {:ok, %{"t" => "tuple", "v" => items}}
    end
  end

  # Structs (Task, Reference holders, DateTime, ...) are not portable across
  # restarts and have no Enumerable impl; enumerating them here once raised
  # Protocol.UndefinedError and aborted the entire checkpoint, so one stray
  # struct binding disabled checkpointing for the whole agent. Reject the
  # binding; the rest of the checkpoint survives.
  defp encode_value(%_{}, _depth), do: :error

  defp encode_value(value, depth) when is_map(value) do
    value
    |> Enum.reduce_while({:ok, []}, fn {key, item}, {:ok, encoded} ->
      with {:ok, key} <- encode_value(key, depth + 1),
           {:ok, item} <- encode_value(item, depth + 1) do
        {:cont, {:ok, [[key, item] | encoded]}}
      else
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, pairs} -> {:ok, %{"t" => "map", "v" => Enum.reverse(pairs)}}
      :error -> :error
    end
  end

  defp encode_value(_value, _depth), do: :error

  defp encode_many(values, depth) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, encoded} ->
      case encode_value(value, depth) do
        {:ok, item} -> {:cont, {:ok, [item | encoded]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, encoded} -> {:ok, Enum.reverse(encoded)}
      :error -> :error
    end
  end

  defp split_list([], items), do: {Enum.reverse(items), nil}
  defp split_list([head | tail], items), do: split_list(tail, [head | items])
  defp split_list(tail, items), do: {Enum.reverse(items), tail}

  defp decode_bindings(bindings, budget) do
    Enum.reduce_while(bindings, {:ok, [], budget}, fn binding, {:ok, decoded, budget} ->
      with %{"name" => name, "value" => value} <- binding,
           true <- valid_binding_name?(name),
           {:ok, name, budget} <- decode_atom(name, budget),
           {:ok, value, budget} <- decode_value(value, 0, budget) do
        {:cont, {:ok, [{name, value} | decoded], budget}}
      else
        _ -> {:halt, {:error, :invalid_binding}}
      end
    end)
    |> case do
      {:ok, decoded, budget} -> {:ok, Enum.reverse(decoded), budget}
      error -> error
    end
  end

  defp decode_value(_encoded, depth, _budget) when depth > @max_depth,
    do: {:error, :too_deep}

  defp decode_value(_encoded, _depth, %{nodes: 0}), do: {:error, :too_many_nodes}

  defp decode_value(%{"t" => "nil"}, _depth, budget), do: {:ok, nil, spend(budget)}

  defp decode_value(%{"t" => "bool", "v" => value}, _depth, budget) when is_boolean(value),
    do: {:ok, value, spend(budget)}

  defp decode_value(%{"t" => "int", "v" => value}, _depth, budget) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} -> {:ok, integer, spend(budget)}
      _ -> {:error, :invalid_integer}
    end
  end

  defp decode_value(%{"t" => "float", "v" => value}, _depth, budget) when is_float(value),
    do: {:ok, value, spend(budget)}

  defp decode_value(%{"t" => "atom", "v" => value}, _depth, budget) when is_binary(value),
    do: decode_atom(value, spend(budget))

  defp decode_value(%{"t" => "binary", "v" => value}, _depth, budget) when is_binary(value) do
    case Base.decode64(value) do
      {:ok, binary} -> {:ok, binary, spend(budget)}
      :error -> {:error, :invalid_binary}
    end
  end

  defp decode_value(%{"t" => "bitstring", "bits" => bits, "v" => value}, _depth, budget)
       when is_integer(bits) and bits >= 0 and is_binary(value) do
    with {:ok, binary} <- Base.decode64(value),
         true <- bits <= bit_size(binary) do
      <<bitstring::bitstring-size(^bits), _::bitstring>> = binary
      {:ok, bitstring, spend(budget)}
    else
      _ -> {:error, :invalid_bitstring}
    end
  end

  defp decode_value(%{"t" => "tuple", "v" => values}, depth, budget) when is_list(values) do
    with {:ok, values, budget} <- decode_many(values, depth + 1, spend(budget)) do
      {:ok, List.to_tuple(values), budget}
    end
  end

  defp decode_value(%{"t" => "list", "v" => values, "tail" => tail}, depth, budget)
       when is_list(values) do
    with {:ok, values, budget} <- decode_many(values, depth + 1, spend(budget)),
         {:ok, tail, budget} <- decode_value(tail, depth + 1, budget) do
      {:ok, Enum.reduce(Enum.reverse(values), tail, &[&1 | &2]), budget}
    end
  end

  defp decode_value(%{"t" => "map", "v" => pairs}, depth, budget) when is_list(pairs) do
    Enum.reduce_while(pairs, {:ok, %{}, spend(budget)}, fn
      [key, value], {:ok, map, budget} ->
        with {:ok, key, budget} <- decode_value(key, depth + 1, budget),
             {:ok, value, budget} <- decode_value(value, depth + 1, budget) do
          {:cont, {:ok, Map.put(map, key, value), budget}}
        else
          _ -> {:halt, {:error, :invalid_map}}
        end

      _, _acc ->
        {:halt, {:error, :invalid_map}}
    end)
  end

  defp decode_value(_encoded, _depth, _budget), do: {:error, :invalid_value}

  defp decode_many(values, depth, budget) do
    Enum.reduce_while(values, {:ok, [], budget}, fn value, {:ok, decoded, budget} ->
      case decode_value(value, depth, budget) do
        {:ok, value, budget} -> {:cont, {:ok, [value | decoded], budget}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, decoded, budget} -> {:ok, Enum.reverse(decoded), budget}
      error -> error
    end
  end

  defp decode_atom(value, budget) when byte_size(value) <= 255 do
    try do
      {:ok, String.to_existing_atom(value), budget}
    rescue
      ArgumentError ->
        if budget.atoms > 0,
          do: {:ok, String.to_atom(value), %{budget | atoms: budget.atoms - 1}},
          else: {:error, :too_many_atoms}
    end
  end

  defp decode_atom(_value, _budget), do: {:error, :invalid_atom}

  defp valid_binding_name?(name) when is_binary(name),
    do: String.match?(name, ~r/^[a-z_][a-zA-Z0-9_]*$/u)

  defp valid_binding_name?(_name), do: false

  defp budget, do: %{nodes: @max_decode_nodes, atoms: @max_new_atoms}
  defp spend(budget), do: %{budget | nodes: budget.nodes - 1}

  defp atomic_write(destination, encoded) do
    directory = Path.dirname(destination)
    :ok = File.mkdir_p(directory)
    _ = File.chmod(directory, 0o700)
    temporary = destination <> ".tmp-#{System.unique_integer([:positive])}"

    result =
      with {:ok, file} <- File.open(temporary, [:write, :exclusive, :binary]) do
        try do
          with :ok <- IO.binwrite(file, encoded),
               :ok <- :file.sync(file) do
            :ok
          end
        after
          File.close(file)
        end
      end

    with :ok <- result,
         :ok <- File.chmod(temporary, 0o600),
         :ok <- File.rename(temporary, destination) do
      :ok
    else
      {:error, _} = error ->
        File.rm(temporary)
        error
    end
  end

  defp normalize_rm(:ok), do: :ok
  defp normalize_rm({:error, :enoent}), do: :ok
  defp normalize_rm(error), do: error
end
