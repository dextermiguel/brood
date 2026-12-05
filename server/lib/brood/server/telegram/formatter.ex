defmodule Brood.Server.Telegram.Formatter do
  @moduledoc false

  @limit 4_000
  @allowed_schemes ["http", "https", "mailto", "tg"]

  def render_chunks(markdown, options \\ []) when is_binary(markdown) do
    limit = Keyword.get(options, :limit, @limit)

    html =
      case EarmarkParser.as_ast(markdown) do
        {:ok, ast, _warnings} -> render_blocks(ast)
        {:error, _ast, _warnings} -> escape(markdown)
      end

    split_balanced(if(html == "", do: " ", else: html), limit)
  end

  defp render_blocks(nodes) do
    nodes
    |> Enum.map(&render_block/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp render_block({tag, _attrs, children, _meta}) when tag in ~w(h1 h2 h3 h4 h5 h6) do
    "<b>" <> render_inline(children) <> "</b>"
  end

  defp render_block({"p", _attrs, children, _meta}), do: render_inline(children)

  defp render_block({"ul", _attrs, children, _meta}) do
    children
    |> Enum.map(fn {"li", _, content, _} -> "• " <> render_list_item(content) end)
    |> Enum.join("\n")
  end

  defp render_block({"ol", attrs, children, _meta}) do
    start = attrs |> attr("start") |> parse_start()

    children
    |> Enum.with_index(start)
    |> Enum.map(fn {{"li", _, content, _}, index} ->
      "#{index}. " <> render_list_item(content)
    end)
    |> Enum.join("\n")
  end

  defp render_block({"blockquote", _attrs, children, _meta}) do
    "<blockquote>" <> render_nested_blocks(children) <> "</blockquote>"
  end

  defp render_block({"pre", _attrs, [{"code", attrs, children, _code_meta}], _pre_meta}) do
    language = attrs |> attr("class") |> safe_language()
    class = if language == "", do: "", else: ~s( class="language-#{language}")
    code = children |> plain_text() |> ensure_trailing_newline() |> escape()
    "<pre><code#{class}>#{code}</code></pre>"
  end

  defp render_block({"hr", _attrs, _children, _meta}), do: "────────"

  defp render_block({tag, _attrs, children, %{verbatim: true}}) do
    escape("<#{tag}>") <> render_inline(children) <> escape("</#{tag}>")
  end

  defp render_block(node), do: render_inline([node])

  defp render_inline(nodes), do: Enum.map_join(nodes, &render_inline_node/1)

  defp render_inline_node(text) when is_binary(text), do: escape(text)
  defp render_inline_node({"strong", _, children, _}), do: wrap("b", children)
  defp render_inline_node({"b", _, children, _}), do: wrap("b", children)
  defp render_inline_node({"em", _, children, _}), do: wrap("i", children)
  defp render_inline_node({"i", _, children, _}), do: wrap("i", children)
  defp render_inline_node({"del", _, children, _}), do: wrap("s", children)
  defp render_inline_node({"s", _, children, _}), do: wrap("s", children)

  defp render_inline_node({"code", _, children, _}),
    do: "<code>" <> escape(plain_text(children)) <> "</code>"

  defp render_inline_node({"br", _, _, _}), do: "\n"

  defp render_inline_node({"a", attrs, children, _meta}) do
    label = render_inline(children)

    case safe_href(attr(attrs, "href")) do
      nil -> label
      href -> ~s(<a href="#{escape(href)}">#{label}</a>)
    end
  end

  defp render_inline_node({"img", attrs, _children, _meta}) do
    alt = attr(attrs, "alt") || "image"

    case safe_href(attr(attrs, "src")) do
      nil -> escape(alt)
      href -> ~s(<a href="#{escape(href)}">#{escape(alt)}</a>)
    end
  end

  defp render_inline_node({tag, _attrs, children, %{verbatim: true}}) do
    escape("<#{tag}>") <> render_inline(children) <> escape("</#{tag}>")
  end

  defp render_inline_node({_tag, _attrs, children, _meta}), do: render_inline(children)
  defp render_inline_node(_), do: ""

  defp render_nested_blocks(children) do
    children
    |> Enum.map(fn
      {"p", _, content, _} -> render_inline(content)
      node -> render_block(node)
    end)
    |> Enum.join("\n")
  end

  defp render_list_item(children) do
    children
    |> Enum.map(fn
      {tag, _, _, _} = node when tag in ["ul", "ol"] -> "\n" <> render_block(node)
      node -> render_inline_node(node)
    end)
    |> Enum.join()
  end

  defp wrap(tag, children), do: "<#{tag}>" <> render_inline(children) <> "</#{tag}>"

  defp plain_text(nodes) do
    Enum.map_join(nodes, fn
      text when is_binary(text) -> text
      {_tag, _attrs, children, _meta} -> plain_text(children)
      _ -> ""
    end)
  end

  defp safe_href(nil), do: nil

  defp safe_href(href) when byte_size(href) <= 2_048 do
    case URI.parse(href) do
      %URI{scheme: scheme} when scheme in @allowed_schemes -> href
      _ -> nil
    end
  end

  defp safe_href(_href), do: nil

  defp safe_language(nil), do: ""
  defp safe_language(value), do: String.replace(value, ~r/[^A-Za-z0-9_+.-]/u, "")

  defp parse_start(nil), do: 1

  defp parse_start(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> 1
    end
  end

  defp attr(attrs, name) do
    case List.keyfind(attrs, name, 0) do
      {^name, value} -> value
      nil -> nil
    end
  end

  defp ensure_trailing_newline(text) do
    if String.ends_with?(text, "\n"), do: text, else: text <> "\n"
  end

  defp escape(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  defp split_balanced(html, limit) do
    html
    |> tokenize()
    |> Enum.reduce({[], "", []}, fn token, {chunks, current, stack} ->
      next_stack = update_stack(stack, token)
      candidate = current <> token <> closing_tags(next_stack)

      if utf16_units(candidate) <= limit do
        {chunks, current <> token, next_stack}
      else
        completed = current <> closing_tags(stack)
        reopened = opening_tags(stack)
        {[completed | chunks], reopened <> token, next_stack}
      end
    end)
    |> then(fn {chunks, current, stack} ->
      Enum.reverse([current <> closing_tags(stack) | chunks])
    end)
    |> Enum.reject(&(&1 == ""))
  end

  defp tokenize(html) do
    Regex.split(~r/(<[^>]+>|&(?:amp|lt|gt|quot);)/u, html,
      include_captures: true,
      trim: true
    )
    |> Enum.flat_map(fn token ->
      if String.starts_with?(token, ["<", "&"]), do: [token], else: String.graphemes(token)
    end)
  end

  defp update_stack(stack, "</" <> _ = token) do
    tag = token |> String.trim_leading("</") |> String.trim_trailing(">")

    case stack do
      [{^tag, _opening} | rest] -> rest
      _ -> stack
    end
  end

  defp update_stack(stack, "<" <> _ = token) do
    tag = token |> String.trim_leading("<") |> String.split([" ", ">"], parts: 2) |> hd()

    if tag in ~w(b i u s code pre a blockquote) do
      [{tag, token} | stack]
    else
      stack
    end
  end

  defp update_stack(stack, _token), do: stack

  defp closing_tags(stack), do: Enum.map_join(stack, fn {tag, _} -> "</#{tag}>" end)

  defp opening_tags(stack),
    do: stack |> Enum.reverse() |> Enum.map_join(fn {_, opening} -> opening end)

  defp utf16_units(text) do
    text
    |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
    |> byte_size()
    |> div(2)
  end
end
