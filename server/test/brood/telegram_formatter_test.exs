defmodule Brood.Server.Telegram.FormatterTest do
  use ExUnit.Case, async: true

  alias Brood.Server.Telegram.Formatter

  test "renders common Markdown as Telegram-safe HTML" do
    markdown = """
    # Heading

    **bold** and *italic* and ~~strike~~ and `x < y`

    - first
    - second

    > quoted <unsafe>

    [Pilot](https://example.com/?a=1&b=2)

    ```elixir
    IO.puts("<ok> & done")
    ```
    """

    assert [html] = Formatter.render_chunks(markdown)
    assert html =~ "<b>Heading</b>"
    assert html =~ "<b>bold</b> and <i>italic</i> and <s>strike</s> and <code>x &lt; y</code>"
    assert html =~ "• first\n• second"
    assert html =~ "<blockquote>quoted &lt;unsafe&gt;</blockquote>"
    assert html =~ ~s(<a href="https://example.com/?a=1&amp;b=2">Pilot</a>)

    assert html =~
             "<pre><code class=\"language-elixir\">IO.puts(&quot;&lt;ok&gt; &amp; done&quot;)\n</code></pre>"

    refute html =~ "<h1>"
    refute html =~ "<ul>"
  end

  test "escapes raw HTML and unsafe links instead of passing them to Telegram" do
    assert [html] =
             Formatter.render_chunks("<script>alert('x')</script>\n\n[bad](javascript:alert(1))")

    assert html =~ "&lt;script&gt;"
    refute html =~ "<script>"
    refute html =~ "href="
    assert html =~ "bad"
  end

  test "degrades an oversized link target to a safe label" do
    markdown = "[safe label](https://example.com/#{String.duplicate("a", 4_100)})"

    assert ["safe label"] = Formatter.render_chunks(markdown)
  end

  test "produces balanced chunks within Telegram's UTF-16 limit" do
    markdown = "**#{String.duplicate("🙂", 4_100)}**"
    chunks = Formatter.render_chunks(markdown)

    assert length(chunks) > 1
    assert Enum.all?(chunks, &(utf16_units(&1) <= 4_000))

    assert Enum.all?(chunks, fn chunk ->
             String.starts_with?(chunk, "<b>") and String.ends_with?(chunk, "</b>")
           end)
  end

  defp utf16_units(text) do
    text
    |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
    |> byte_size()
    |> div(2)
  end
end
