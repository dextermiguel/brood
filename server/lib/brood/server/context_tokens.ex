defmodule Brood.Server.ContextTokens do
  @moduledoc false

  @chars_per_token 4
  @code_chars_per_token 2
  @provider_roles ["user", "assistant", "tool"]

  def chars_per_token, do: @chars_per_token
  def code_chars_per_token, do: @code_chars_per_token

  def estimate(messages) when is_list(messages) do
    messages
    |> Enum.map(&message_tokens/1)
    |> Enum.sum()
  end

  def estimate_chars(%{role: "tool"} = tool) do
    {output_chars, _inline_images} = tool_output_metrics(tool[:output])
    tool_non_output_chars(tool) + output_chars
  end

  def estimate_chars(%{text: text}) when is_binary(text), do: String.length(text)
  def estimate_chars(_), do: 0

  defp message_tokens(%{role: "tool"} = tool) do
    {output_chars, inline_images} = tool_output_metrics(tool[:output])
    image_count = max(inline_images, length(Brood.Server.Attachments.from_message(tool)))

    div(tool_non_output_chars(tool) + output_chars, @code_chars_per_token) +
      image_count * Brood.Server.Attachments.image_token_estimate()
  end

  defp message_tokens(%{role: role} = message) when role in @provider_roles,
    do: div(estimate_chars(message), @chars_per_token) + attachment_tokens(message)

  defp message_tokens(_), do: 0

  defp tool_non_output_chars(tool) do
    [tool[:tool], tool[:call_id], tool[:code], tool[:status]]
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.length/1)
    |> Enum.sum()
  end

  defp tool_output_metrics(output) when is_binary(output) do
    # Legacy or raw MCP tool results can serialize image blocks inline (possibly
    # nested inside a text block). Counting base64 bytes as code characters
    # inflates a 1 MiB PNG to ~500k tokens and triggers false auto-compaction.
    case Brood.Server.McpImages.sanitize(output) do
      {:stripped, _cleaned, %{chars: chars, images: images}} -> {chars, images}
      :unchanged -> {String.length(output), 0}
    end
  end

  defp tool_output_metrics(_), do: {0, 0}

  defp attachment_tokens(message) do
    message
    |> Brood.Server.Attachments.from_message()
    |> length()
    |> Kernel.*(Brood.Server.Attachments.image_token_estimate())
  end
end
