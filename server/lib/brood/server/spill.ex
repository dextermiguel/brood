defmodule Brood.Server.Spill do
  @moduledoc false

  # Caps model-facing text while preserving the full content on disk. Text
  # within budget is returned untouched; oversized text is written whole to a
  # per-agent outputs file and the returned head ends with a marker naming
  # that path, so nothing is ever silently lost to truncation.
  def bound(text, agent_id, prefix, max_chars)
      when is_binary(text) and is_binary(prefix) and is_integer(max_chars) do
    if String.length(text) <= max_chars do
      text
    else
      path = spill_path(agent_id, prefix)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)

      String.slice(text, 0, max_chars) <>
        "\n[... output truncated at #{max_chars} chars; full output: #{path}]"
    end
  end

  defp spill_path(agent_id, prefix) do
    Path.join([
      Brood.Server.Paths.state_dir(),
      "agents",
      agent_id || "agent",
      "outputs",
      "#{prefix}-#{System.system_time(:millisecond)}-#{System.unique_integer([:positive])}.log"
    ])
  end
end
