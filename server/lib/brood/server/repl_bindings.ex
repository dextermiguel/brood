defmodule Brood.Server.ReplBindings do
  @moduledoc false

  # An agent inspecting its live REPL is told which bindings it still has,
  # but a bare name says nothing about what the value is, how big it is, or
  # whether it will still be there after a daemon restart. This module turns a
  # raw Keyword binding list into that description. It never evaluates
  # anything: every field is derived from the term itself, so a digest can be
  # computed inside the REPL GenServer without running model-supplied code.

  alias Brood.Server.ReplCheckpoint

  @word_bytes :erlang.system_info(:wordsize)

  @doc """
  Per-binding digest, sorted by name: %{name, shape, bytes, portable?}.

  `bytes` is a heap-size estimate (nil when it cannot be measured) and
  `portable?` says whether the checkpoint codec can serialize the value, i.e.
  whether the binding survives a daemon restart.
  """
  def digest(binding) when is_list(binding) do
    binding
    |> Enum.filter(fn {name, _value} -> is_atom(name) end)
    |> Enum.map(fn {name, value} ->
      %{
        name: Atom.to_string(name),
        shape: shape(value),
        bytes: bytes(value),
        portable?: portable?(value)
      }
    end)
    |> Enum.sort_by(& &1.name)
  end

  @doc "Sorted binding names retained for callers that need only the names."
  def names(binding) when is_list(binding) do
    binding
    |> digest()
    |> Enum.map(& &1.name)
  end

  @doc "One-line rendering of a digest entry, e.g. `report: map(4 keys) ~1.2KB (not portable)`."
  # A caller with only a name (an older transcript, a caller that never held the
  # terms) renders the bare name: "name: unknown" claims a description exists.
  def render(%{name: name} = entry) when not :erlang.is_map_key(:shape, entry), do: name
  def render(%{name: name, shape: nil}), do: name

  def render(%{name: name} = entry) do
    size = entry[:bytes]
    portable? = entry[:portable?]

    [
      "#{name}: #{entry[:shape]}",
      if(is_integer(size), do: format_bytes(size)),
      if(portable? == false, do: "not portable")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  def shape(nil), do: "nil"
  def shape(value) when is_boolean(value), do: "boolean"
  def shape(value) when is_atom(value), do: "atom"
  def shape(value) when is_integer(value), do: "integer"
  def shape(value) when is_float(value), do: "float"

  def shape(value) when is_binary(value) do
    kind = if String.valid?(value), do: "string", else: "binary"
    "#{kind}(#{byte_size(value)} bytes)"
  end

  def shape(value) when is_bitstring(value), do: "bitstring(#{bit_size(value)} bits)"
  def shape(value) when is_function(value), do: "fun/#{fun_arity(value)}"
  def shape(value) when is_pid(value), do: "pid"
  def shape(value) when is_reference(value), do: "reference"
  def shape(value) when is_port(value), do: "port"
  def shape(%module{}), do: "%#{inspect(module)}{}"
  def shape(value) when is_map(value), do: "map(#{map_size(value)} keys)"

  def shape(value) when is_list(value) do
    cond do
      value == [] -> "list(0)"
      Keyword.keyword?(value) -> "keyword(#{length(value)})"
      improper?(value) -> "improper list"
      true -> "list(#{length(value)})"
    end
  end

  def shape(value) when is_tuple(value), do: "tuple(#{tuple_size(value)})"

  @doc """
  Size estimate in bytes, or nil when the term cannot be measured.

  Uses the term's serialized size rather than its heap size: a 4MB binding
  whose payload lives in a refc binary occupies one word on the heap, which
  would report the largest binding in a session as 64 bytes.
  """
  def bytes(value) do
    :erlang.external_size(value)
  rescue
    _ -> heap_bytes(value)
  catch
    _, _ -> heap_bytes(value)
  end

  defp heap_bytes(value) do
    :erts_debug.size(value) * @word_bytes
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  @doc """
  Whether the checkpoint codec can serialize this value.

  Structs, funs, pids, refs and ports are rejected by the codec, so such a
  binding is present in a live session and gone after a restart.
  """
  def portable?(value) do
    ReplCheckpoint.portable?(value)
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  def format_bytes(bytes) when is_integer(bytes) and bytes < 1024, do: "~#{bytes}B"

  def format_bytes(bytes) when is_integer(bytes) and bytes < 1024 * 1024,
    do: "~#{Float.round(bytes / 1024, 1)}KB"

  def format_bytes(bytes) when is_integer(bytes),
    do: "~#{Float.round(bytes / (1024 * 1024), 1)}MB"

  defp fun_arity(value) do
    case Function.info(value, :arity) do
      {:arity, arity} -> arity
      _ -> "?"
    end
  end

  defp improper?([_ | tail]), do: improper?(tail)
  defp improper?([]), do: false
  defp improper?(_tail), do: true
end
