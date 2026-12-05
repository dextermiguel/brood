defmodule Brood.Server.Reminder do
  @moduledoc """
  Wraps harness nudges as `<system-reminder>...</system-reminder>` user
  messages: payload-only, ephemeral, self-invalidating scaffolding the model
  acts on but never mentions or answers as if it were the user.

  The wrapper owns only the tag. Delivery stays `role: "user"` and the
  structural ephemerality — a reminder is appended to a provider payload and
  never enters `state.messages`, the JSONL store, or a broadcast — is the
  caller's to preserve. `wrap/1` is idempotent: an already-wrapped body passes
  through unchanged, so double-routing is safe.
  """

  @open "<system-reminder>"
  @close "</system-reminder>"

  @doc "The opening marker, so callers and tests share one source of truth."
  def open, do: @open

  @doc "The closing marker."
  def close, do: @close

  @doc """
  Wraps `body` as a `<system-reminder>` block. Idempotent: a body already
  carrying the markers is returned trimmed but otherwise untouched.
  """
  def wrap(body) when is_binary(body) do
    trimmed = String.trim(body)

    if wrapped?(trimmed) do
      trimmed
    else
      @open <> "\n" <> trimmed <> "\n" <> @close
    end
  end

  @doc """
  A payload-shaped reminder message: `%{role: "user", text: wrap(body)}`. The
  caller maps it through the provider input builder the same way the goal
  suffix does, and must keep it out of the durable transcript.
  """
  def message(body) when is_binary(body), do: %{role: "user", text: wrap(body)}

  @doc "True when `text` already carries both reminder markers."
  def wrapped?(text) when is_binary(text) do
    t = String.trim(text)
    String.starts_with?(t, @open) and String.ends_with?(t, @close)
  end

  def wrapped?(_), do: false
end
