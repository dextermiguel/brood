defmodule Brood.Server.PermissionContext do
  @moduledoc false

  # TypeSafe needs enough user intent to distinguish requested coding work
  # from an agent-initiated side effect, plus the agent's own prior tool calls
  # so a continuing sanctioned workflow is recognizable as one. It never
  # receives tool output, local audit rows, attachments, or an unbounded
  # transcript.
  @max_messages 20
  @max_message_chars 4_096
  @max_tool_code_chars 400
  @max_total_chars 24_000

  @doc "Builds an immutable authorization snapshot for one owning agent."
  def snapshot(agent_id, messages) when is_binary(agent_id) and agent_id != "" do
    %{agent_id: agent_id, conversation: project(messages)}
  end

  @doc "Extends a snapshot with newly injected user messages."
  def extend(%{agent_id: agent_id, conversation: conversation}, messages) do
    snapshot(agent_id, conversation ++ project(messages))
  end

  @doc "Validates an externally supplied snapshot against the REPL owner."
  def validate(nil, _agent_id), do: {:ok, []}

  def validate(%{agent_id: agent_id, conversation: conversation}, agent_id)
      when is_binary(agent_id) and agent_id != "",
      do: {:ok, project(conversation)}

  def validate(_snapshot, _agent_id), do: {:error, :invalid_authorization_context}

  @doc """
  Returns a bounded chronological projection of user and assistant text plus
  compact records of the agent's own prior tool calls (description, status,
  truncated code - never output).
  """
  def project(messages) when is_list(messages) do
    messages
    |> Enum.flat_map(&project_message/1)
    |> Enum.reverse()
    |> Enum.take(@max_messages)
    |> Enum.reduce({[], @max_total_chars}, &take_message/2)
    |> elem(0)
  end

  def project(_messages), do: []

  defp project_message(message) when is_map(message) do
    role = field(message, :role)
    text = field(message, :text)

    cond do
      role in ["user", "assistant"] and is_binary(text) and String.trim(text) != "" ->
        [%{"role" => role, "text" => text}]

      role == "tool" ->
        code = field(message, :code)

        entry =
          %{"role" => "tool"}
          |> put_present("description", field(message, :description))
          |> put_present("status", field(message, :status))
          |> put_present(
            "code",
            if(is_binary(code), do: String.slice(code, 0, @max_tool_code_chars))
          )

        if map_size(entry) == 1, do: [], else: [entry]

      true ->
        []
    end
  end

  defp project_message(_message), do: []

  defp take_message(_message, {messages, 0}), do: {messages, 0}

  defp take_message(%{"text" => text} = message, {messages, remaining}) do
    text = String.slice(text, 0, Enum.min([String.length(text), @max_message_chars, remaining]))
    {[Map.put(message, "text", text) | messages], remaining - String.length(text)}
  end

  defp take_message(%{"code" => code} = message, {messages, remaining}) when is_binary(code) do
    code =
      String.slice(code, 0, Enum.min([String.length(code), @max_tool_code_chars, remaining]))

    {[Map.put(message, "code", code) | messages], remaining - String.length(code)}
  end

  defp take_message(message, {messages, remaining}), do: {[message | messages], remaining}

  defp field(map, key), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
