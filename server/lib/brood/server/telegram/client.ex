defmodule Brood.Server.Telegram.Client do
  @moduledoc false

  alias Brood.Server.Telegram.Formatter

  defstruct [
    :token,
    :request,
    :download,
    base_url: "https://api.telegram.org/bot",
    file_base_url: "https://api.telegram.org/file/bot"
  ]

  # Telegram bots may download files up to 20 MB via getFile.
  @max_file_bytes 20 * 1024 * 1024

  def new(options) do
    %__MODULE__{
      token: Keyword.fetch!(options, :token),
      request: Keyword.get(options, :request, &Req.post/1),
      download: Keyword.get(options, :download, &Req.get/1),
      base_url: Keyword.get(options, :base_url, "https://api.telegram.org/bot"),
      file_base_url: Keyword.get(options, :file_base_url, "https://api.telegram.org/file/bot")
    }
  end

  def max_file_bytes, do: @max_file_bytes

  def get_file(client, file_id), do: call(client, "getFile", %{file_id: file_id})

  @doc """
  Resolve and download a Telegram file by id.

  Enforces Telegram's 20 MB bot download cap both from getFile's reported
  size and from the received body, so oversize media fails with a clear
  reason instead of being dropped silently.
  """
  def fetch_file(client, file_id) do
    with {:ok, info} <- get_file(client, file_id),
         :ok <- check_file_size(file_size(info)),
         {:ok, file_path} <- file_path(info) do
      download_file(client, file_path)
    end
  end

  defp file_size(%{"file_size" => size}) when is_integer(size), do: size
  defp file_size(_info), do: nil

  defp check_file_size(size) when is_integer(size) and size > @max_file_bytes,
    do: {:error, "file is #{size} bytes; Telegram bots can download at most 20 MB"}

  defp check_file_size(_size), do: :ok

  defp file_path(%{"file_path" => path}) when is_binary(path) and path != "", do: {:ok, path}
  defp file_path(_info), do: {:error, "Telegram getFile returned no file_path"}

  defp download_file(client, file_path) do
    request = [
      url: client.file_base_url <> client.token <> "/" <> file_path,
      receive_timeout: 60_000
    ]

    try do
      case client.download.(request) do
        {:ok, %{status: status, body: body}}
        when status in 200..299 and is_binary(body) and byte_size(body) > @max_file_bytes ->
          {:error, "file is #{byte_size(body)} bytes; Telegram bots can download at most 20 MB"}

        {:ok, %{status: status, body: body}} when status in 200..299 and is_binary(body) ->
          {:ok, body}

        {:ok, %{status: status}} ->
          {:error, "Telegram file download failed with HTTP #{status}"}

        {:error, reason} ->
          {:error, inspect(reason)}
      end
    rescue
      exception -> {:error, Exception.message(exception)}
    catch
      kind, reason -> {:error, inspect({kind, reason})}
    end
  end

  @doc false
  def retry_after(reason) when is_binary(reason) do
    case Regex.run(~r/retry after\s+(\d+)/i, reason, capture: :all_but_first) do
      [seconds] -> String.to_integer(seconds)
      _ -> nil
    end
  end

  def retry_after(_reason), do: nil

  @doc "True when another getUpdates client already owns this bot token."
  def conflict?(reason) when is_binary(reason),
    do: String.contains?(reason, "terminated by other getUpdates")

  def conflict?(_reason), do: false

  def get_updates(client, offset, timeout_seconds) do
    call(
      client,
      "getUpdates",
      %{
        offset: offset,
        timeout: timeout_seconds,
        allowed_updates: Jason.encode!(["message", "callback_query"])
      },
      receive_timeout: (timeout_seconds + 5) * 1_000
    )
  end

  def send_message(client, chat_id, thread_id, markdown, options \\ []) do
    markup = Keyword.get(options, :reply_markup)

    markdown
    |> Formatter.render_chunks()
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {html, index}, :ok ->
      case send_html(client, chat_id, thread_id, html, if(index == 0, do: markup)) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # Streaming text can contain incomplete Markdown. Keep drafts plain and only
  # apply Telegram HTML when the completed response settles.
  def send_draft(client, chat_id, thread_id, text) do
    [first | _rest] = plain_chunks(text)
    params = %{chat_id: chat_id, text: first} |> put_thread(thread_id)

    case call(client, "sendMessage", params) do
      {:ok, %{"message_id" => id}} when is_integer(id) -> {:ok, id}
      {:ok, %{message_id: id}} when is_integer(id) -> {:ok, id}
      {:ok, _} -> {:error, "Telegram response did not include a message ID"}
      {:error, _} = error -> error
    end
  end

  # Rich Messages (Bot API 10.1+): drafts are ephemeral ~30s streaming
  # previews for private chats; finals must be persisted separately with
  # sendRichMessage. Reuse one draft_id per streamed response segment.
  def send_rich_draft(client, chat_id, thread_id, draft_id, markdown)
      when is_integer(draft_id) and draft_id > 0 and is_binary(markdown) do
    params =
      %{
        chat_id: chat_id,
        draft_id: draft_id,
        rich_message: Jason.encode!(%{markdown: markdown})
      }
      |> put_thread(thread_id)

    case call(client, "sendRichMessageDraft", params) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def send_rich_message(client, chat_id, thread_id, markdown) when is_binary(markdown) do
    params =
      %{chat_id: chat_id, rich_message: Jason.encode!(%{markdown: markdown})}
      |> put_thread(thread_id)

    case call(client, "sendRichMessage", params) do
      {:ok, %{"message_id" => id}} when is_integer(id) -> {:ok, id}
      {:ok, %{message_id: id}} when is_integer(id) -> {:ok, id}
      {:ok, _} -> {:error, "Telegram response did not include a message ID"}
      {:error, _} = error -> error
    end
  end

  def send_formatted_draft(client, chat_id, thread_id, markdown) do
    [html | _rest] = Formatter.render_chunks(markdown)

    params =
      %{chat_id: chat_id, parse_mode: "HTML", text: html}
      |> put_thread(thread_id)

    case call(client, "sendMessage", params) do
      {:ok, %{"message_id" => id}} when is_integer(id) -> {:ok, id}
      {:ok, %{message_id: id}} when is_integer(id) -> {:ok, id}
      {:ok, _} -> {:error, "Telegram response did not include a message ID"}
      {:error, _} = error -> error
    end
  end

  def edit_formatted_message(client, chat_id, message_id, markdown) do
    [html | _rest] = Formatter.render_chunks(markdown)
    edit_html(client, chat_id, message_id, html)
  end

  # Interactive menus need the sent message's id so later steps can edit it
  # in place; send_message intentionally hides ids behind chunked delivery.
  def send_menu(client, chat_id, thread_id, text, markup) do
    [first | _rest] = plain_chunks(text)

    params =
      %{chat_id: chat_id, text: first}
      |> put_thread(thread_id)
      |> put_markup(markup)

    case call(client, "sendMessage", params) do
      {:ok, %{"message_id" => message_id}} -> {:ok, message_id}
      {:ok, _} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  # Menu workflows navigate by editing one message in place (text and
  # keyboard together): tapping through providers/models must not stack a
  # new chat message per step. "message is not modified" is success: the
  # user re-tapped a state the message already shows.
  def edit_menu(client, chat_id, message_id, text, markup) do
    [first | _rest] = plain_chunks(text)

    params =
      %{chat_id: chat_id, message_id: message_id, text: first}
      |> put_markup(markup)

    client |> call("editMessageText", params) |> edit_result()
  end

  # Rich-text menus: render Markdown to Telegram HTML and pair it with an
  # inline keyboard, so a paginated list can be both formatted and navigable.
  def send_rich_menu(client, chat_id, thread_id, markdown, markup) do
    [first | _rest] = Formatter.render_chunks(markdown)

    params =
      %{chat_id: chat_id, parse_mode: "HTML", text: first}
      |> put_thread(thread_id)
      |> put_markup(markup)

    case call(client, "sendMessage", params) do
      {:ok, %{"message_id" => message_id}} -> {:ok, message_id}
      {:ok, _} -> {:ok, nil}
      {:error, _} = error -> error
    end
  end

  def edit_rich_menu(client, chat_id, message_id, markdown, markup) do
    [first | _rest] = Formatter.render_chunks(markdown)

    params =
      %{chat_id: chat_id, message_id: message_id, parse_mode: "HTML", text: first}
      |> put_markup(markup)

    client |> call("editMessageText", params) |> edit_result()
  end

  def edit_message(client, chat_id, message_id, text) do
    [first | _rest] = plain_chunks(text)

    client
    |> call("editMessageText", %{chat_id: chat_id, message_id: message_id, text: first})
    |> edit_result()
  end

  def settle_message(client, chat_id, thread_id, message_id, markdown) do
    [first | rest] = Formatter.render_chunks(markdown)

    with :ok <- edit_html(client, chat_id, message_id, first) do
      Enum.reduce_while(rest, :ok, fn html, :ok ->
        case send_html(client, chat_id, thread_id, html, nil) do
          :ok -> {:cont, :ok}
          {:error, _} = error -> {:halt, error}
        end
      end)
    end
  end

  def send_typing(client, chat_id, thread_id) do
    params = %{chat_id: chat_id, action: "typing"} |> put_thread(thread_id)

    case call(client, "sendChatAction", params) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def answer_callback(client, callback_id, text \\ nil) do
    params = %{callback_query_id: callback_id}
    params = if is_binary(text), do: Map.put(params, :text, text), else: params

    case call(client, "answerCallbackQuery", params) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def clear_keyboard(client, chat_id, message_id) do
    case call(client, "editMessageReplyMarkup", %{
           chat_id: chat_id,
           message_id: message_id,
           reply_markup: Jason.encode!(%{inline_keyboard: []})
         }) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def delete_message(client, chat_id, message_id) do
    case call(client, "deleteMessage", %{chat_id: chat_id, message_id: message_id}) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def delete_webhook(client) do
    case call(client, "deleteWebhook", %{drop_pending_updates: false}) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  def set_commands(client, commands) when is_list(commands) do
    case call(client, "setMyCommands", %{commands: Jason.encode!(commands)}) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp call(client, method, form, options \\ []) do
    request = [
      url: client.base_url <> client.token <> "/" <> method,
      form: form,
      receive_timeout: Keyword.get(options, :receive_timeout, 15_000)
    ]

    try do
      case client.request.(request) do
        {:ok, %{status: status, body: %{"ok" => true, "result" => result}}}
        when status in 200..299 ->
          {:ok, result}

        {:ok, %{status: status, body: body}} ->
          {:error, "Telegram HTTP #{status}: #{error_description(body)}#{retry_suffix(body)}"}

        {:error, reason} ->
          {:error, inspect(reason)}
      end
    rescue
      exception -> {:error, Exception.message(exception)}
    catch
      kind, reason -> {:error, inspect({kind, reason})}
    end
  end

  defp error_description(%{"description" => description}), do: description
  defp error_description(body), do: inspect(body, limit: 10)

  defp retry_suffix(%{"description" => description, "parameters" => %{"retry_after" => seconds}})
       when is_integer(seconds) do
    if retry_after(description), do: "", else: "; retry after #{seconds}"
  end

  defp retry_suffix(_body), do: ""

  defp put_thread(params, id) when is_integer(id) and id > 0,
    do: Map.put(params, :message_thread_id, id)

  defp put_thread(params, _id), do: params

  defp put_markup(params, nil), do: params
  defp put_markup(params, markup), do: Map.put(params, :reply_markup, Jason.encode!(markup))

  defp send_html(client, chat_id, thread_id, html, markup) do
    params =
      %{chat_id: chat_id, parse_mode: "HTML", text: html}
      |> put_thread(thread_id)
      |> put_markup(markup)

    case call(client, "sendMessage", params) do
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp plain_chunks(""), do: [" "]

  defp plain_chunks(text) do
    {chunks, current, _units} =
      text
      |> String.graphemes()
      |> Enum.reduce({[], [], 0}, fn grapheme, {chunks, current, units} ->
        grapheme_units = utf16_units(grapheme)

        if units + grapheme_units > 4_000 and current != [] do
          {[current |> Enum.reverse() |> Enum.join() | chunks], [grapheme], grapheme_units}
        else
          {chunks, [grapheme | current], units + grapheme_units}
        end
      end)

    Enum.reverse([current |> Enum.reverse() |> Enum.join() | chunks])
  end

  defp utf16_units(text) do
    text
    |> :unicode.characters_to_binary(:utf8, {:utf16, :little})
    |> byte_size()
    |> div(2)
  end

  defp edit_html(client, chat_id, message_id, html) do
    client
    |> call("editMessageText", %{
      chat_id: chat_id,
      message_id: message_id,
      parse_mode: "HTML",
      text: html
    })
    |> edit_result()
  end

  # Telegram rejects edits whose content already matches with HTTP 400
  # "message is not modified". That is a benign no-op, not a delivery
  # failure: the message already shows exactly what we wanted. Treating it
  # as an error pauses delivery and alarms the user for nothing.
  defp edit_result({:ok, _}), do: :ok

  defp edit_result({:error, reason} = error) do
    if is_binary(reason) and reason =~ "message is not modified", do: :ok, else: error
  end
end
