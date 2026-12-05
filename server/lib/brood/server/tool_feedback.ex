defmodule Brood.Server.ToolFeedback do
  @moduledoc false

  def complete(output, callback, event) when is_binary(output) and is_function(callback, 1) do
    feedback = callback.(Map.put(event, :output, output))
    append(output, feedback)
  end

  def append(output, feedback) when is_binary(output) and is_map(feedback) do
    call_id = feedback[:call_id]
    tokens = feedback[:result_tokens_estimate] || 0

    if is_binary(call_id) and call_id != "" do
      todo_attr =
        case feedback[:todos] do
          %{completed: done, total: total}
          when is_integer(done) and is_integer(total) and total > 0 ->
            " todos=\"#{done}/#{total}\""

          _ ->
            ""
        end

      stale_note =
        if feedback[:todos_stale] == true do
          case feedback[:todos] do
            %{open: open} when is_integer(open) and open > 0 ->
              "\n[todo] #{open} open item(s) untouched this turn — update with Brood.todo_start/1 or Brood.todo_complete/1"

            _ ->
              ""
          end
        else
          ""
        end

      badge =
        "<tool-context call_id=#{inspect(call_id)} tokens=#{tokens}#{todo_attr} />#{stale_note}"

      case output do
        "" -> badge
        _ -> output <> "\n\n" <> badge
      end
    else
      output
    end
  end

  def append(output, _feedback), do: output
end
