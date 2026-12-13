defmodule Brood.Server.McpImages do
  @moduledoc false
  # MCP tool results can carry image blocks inline as base64:
  #   {"content":[{"type":"text","text":"..."},{"type":"image","data":"<b64>","mimeType":"image/png"}]}
  # Legacy transcripts and raw Codex MCP results sometimes serialize that
  # envelope (possibly nested inside a text block) as a JSON string. Replaying or
  # pricing the base64 as text inflates prompts and token estimates, so these
  # helpers strip inline image payloads while leaving every other JSON intact.

  @max_depth 8
  @url_scheme ~r/\A\s*[A-Za-z][A-Za-z0-9+.\-]*:\/\//
  @base64 ~r/\A[A-Za-z0-9+\/=_\-\r\n]+\z/
  # Short tokens like "placeholder" or "img_12345" are ids, not inline payloads.
  @min_base64_chars 32

  @type stats :: %{chars: non_neg_integer(), images: non_neg_integer()}

  @doc """
  Strips inline MCP image blocks from a serialized MCP content envelope.

  Returns `{:stripped, text, stats}` only when the JSON (or a nested serialized
  envelope inside one of its text blocks) actually contains an inline base64
  image; any other text, including non-MCP JSON with a `"content"` list, is
  `:unchanged`.
  """
  @spec sanitize(term(), String.t()) :: {:stripped, String.t(), stats()} | :unchanged
  def sanitize(text, joiner \\ "\n"), do: sanitize(text, joiner, 0)

  @doc "Like `sanitize/2` but returns the original text when nothing was stripped."
  @spec unwrap(String.t(), String.t()) :: String.t()
  def unwrap(text, joiner \\ "\n") when is_binary(text) do
    case sanitize(text, joiner) do
      {:stripped, cleaned, _stats} -> cleaned
      :unchanged -> text
    end
  end

  @doc """
  Renders an already-decoded MCP content block list to text, replacing inline
  images with nothing (when other text exists) or `[<mime> image]` placeholders.
  """
  @spec render_blocks(list(), String.t()) :: {String.t(), stats()}
  def render_blocks(blocks, joiner \\ "\n") when is_list(blocks),
    do: render_blocks(blocks, joiner, 0)

  @doc "True when `block` is an MCP image block carrying inline (non-URL) data."
  def inline_image?(%{"type" => "image", "data" => data}) when is_binary(data) do
    payload = String.trim(data)

    cond do
      String.starts_with?(payload, "data:image/") -> true
      payload == "" or String.starts_with?(payload, "/") -> false
      Regex.match?(@url_scheme, payload) -> false
      true -> byte_size(payload) >= @min_base64_chars and Regex.match?(@base64, payload)
    end
  end

  def inline_image?(_block), do: false

  @doc "MIME label for an image block, tolerating missing or non-string values."
  def mime(block) when is_map(block) do
    Enum.find([block["mimeType"], block["mime_type"]], &(is_binary(&1) and &1 != "")) ||
      "image"
  end

  defp sanitize(text, joiner, depth) when is_binary(text) and depth < @max_depth do
    trimmed = String.trim_leading(text)

    with true <- String.starts_with?(trimmed, "{"),
         true <- String.contains?(trimmed, ~s("content")),
         # Nested envelopes escape their quotes (`\"image\"`), so match bare.
         true <- String.contains?(trimmed, "image"),
         {:ok, %{"content" => blocks}} when is_list(blocks) <- Jason.decode(trimmed),
         {cleaned, %{images: images} = stats} when images > 0 <-
           render_blocks(blocks, joiner, depth) do
      {:stripped, cleaned, stats}
    else
      _ -> :unchanged
    end
  end

  defp sanitize(_text, _joiner, _depth), do: :unchanged

  defp render_blocks(blocks, joiner, depth) do
    {parts, placeholders, chars, images} =
      Enum.reduce(blocks, {[], [], 0, 0}, fn block, {parts, placeholders, chars, images} ->
        cond do
          inline_image?(block) ->
            {parts, ["[#{mime(block)} image]" | placeholders], chars, images + 1}

          is_map(block) and is_binary(block["text"]) ->
            text = block["text"]

            case sanitize(text, joiner, depth + 1) do
              {:stripped, cleaned, stats} ->
                {prepend_non_empty(parts, cleaned), placeholders, chars + stats.chars,
                 images + stats.images}

              :unchanged ->
                {prepend_non_empty(parts, text), placeholders, chars + String.length(text),
                 images}
            end

          true ->
            rendered = inspect(block)
            {[rendered | parts], placeholders, chars + String.length(rendered), images}
        end
      end)

    text =
      case parts do
        [] -> placeholders |> Enum.reverse() |> Enum.join("\n")
        _ -> parts |> Enum.reverse() |> Enum.join(joiner)
      end

    {text, %{chars: chars, images: images}}
  end

  defp prepend_non_empty(parts, ""), do: parts
  defp prepend_non_empty(parts, text), do: [text | parts]
end
