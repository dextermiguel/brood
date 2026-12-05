defmodule Brood.Server.Provider.HTTP do
  @moduledoc false

  # Shared JSON GET used by provider model catalogs. Tests inject :request.
  def get_json(url, headers, opts \\ []) do
    request = [
      url: url,
      headers: headers,
      receive_timeout: Keyword.get(opts, :receive_timeout, 15_000),
      retry: false
    ]

    result =
      case Keyword.get(opts, :request) do
        fun when is_function(fun, 1) -> fun.(request)
        _ -> Req.get(request)
      end

    case result do
      {:ok, %{status: status, body: body}} when status in 200..299 ->
        decode_body(body)

      {:ok, %{status: status, body: body}} ->
        {:error, "HTTP #{status}: #{format_error(body)}"}

      {:error, %{reason: reason}} ->
        {:error, exception_message(reason)}

      {:error, reason} ->
        {:error, exception_message(reason)}
    end
  end

  # Pre-first-byte timeouts on cloud providers are retryable (e.g. a hung
  # upstream request before any SSE tokens arrive). Mid-stream timeouts and
  # local servers (llama.cpp / Ollama, which pass `retry_timeout: false`
  # because aborting multi-minute local prefill to re-POST is worse) are not.
  def retryable?(reason, opts \\ []) do
    if timeout?(reason) do
      Keyword.get(opts, :retry_timeout, false) and not Keyword.get(opts, :streamed?, false)
    else
      true
    end
  end

  def timeout?(%{reason: :timeout}), do: true
  def timeout?(:timeout), do: true
  def timeout?({:timeout, _}), do: true
  def timeout?(_reason), do: false

  # Exponential backoff with jitter, honoring Retry-After when present.
  # Retries re-send identical input (streaming completions use store: false,
  # making them idempotent server-side); any partially streamed deltas are
  # transient UI-only duplication, and tool calls only execute after a fully
  # successful stream, so none re-run.
  def backoff_delay_ms(retry_after_ms, attempt) do
    base = trunc(:math.pow(2, attempt - 1) * 500)
    max(retry_after_ms || 0, base) + :rand.uniform(250)
  end

  def backoff(retry_after_ms, attempt) do
    Process.sleep(backoff_delay_ms(retry_after_ms, attempt))
  end

  def notify_retry(on_tool, provider_name, attempt, max_attempts, reason, delay_ms \\ nil)
      when is_function(on_tool, 1) do
    delay_suffix =
      if is_integer(delay_ms) and delay_ms >= 1_000 do
        " in #{Float.round(delay_ms / 1_000, 1)}s"
      else
        ""
      end

    text =
      "↻ #{provider_name} #{reason} (attempt #{attempt}/#{max_attempts}) — retrying#{delay_suffix}…"

    on_tool.(%{
      event: "provider.retry",
      provider: provider_name,
      attempt: attempt,
      max_attempts: max_attempts,
      reason: reason,
      text: text
    })
  end

  def notify_retry(_, _, _, _, _, _), do: :ok

  def retry_reason(reason) do
    if timeout?(reason) do
      "timed out"
    else
      "request failed (#{exception_message(reason)})"
    end
  end

  def retry_after_ms(resp) do
    case Req.Response.get_header(resp, "retry-after") do
      [seconds | _] ->
        case Integer.parse(seconds) do
          {value, _} -> value * 1_000
          :error -> nil
        end

      _ ->
        nil
    end
  end

  defp decode_body(body) when is_map(body), do: {:ok, body}

  defp decode_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      {:ok, _} -> {:error, "JSON response was not an object"}
      {:error, _} -> {:error, "invalid JSON response"}
    end
  end

  defp decode_body(_), do: {:error, "unexpected response body"}

  defp format_error(body) when is_binary(body), do: String.slice(body, 0, 500)
  defp format_error(body), do: inspect(body, limit: 20)

  defp exception_message(%{message: message}) when is_binary(message), do: message
  defp exception_message(reason) when is_exception(reason), do: Exception.message(reason)
  defp exception_message(reason) when is_binary(reason), do: reason
  defp exception_message(reason), do: inspect(reason)
end
