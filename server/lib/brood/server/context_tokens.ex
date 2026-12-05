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
    [tool[:tool], tool[:call_id], tool[:code], tool[:output], tool[:status]]
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.length/1)
    |> Enum.sum()
  end

  def estimate_chars(%{text: text}) when is_binary(text), do: String.length(text)
  def estimate_chars(_), do: 0

  defp message_tokens(%{role: "tool"} = tool),
    do: div(estimate_chars(tool), @code_chars_per_token)

  defp message_tokens(%{role: role} = message) when role in @provider_roles,
    do: div(estimate_chars(message), @chars_per_token) + attachment_tokens(message)

  defp message_tokens(_), do: 0

  defp attachment_tokens(message) do
    message
    |> Brood.Server.Attachments.from_message()
    |> length()
    |> Kernel.*(Brood.Server.Attachments.image_token_estimate())
  end
end
