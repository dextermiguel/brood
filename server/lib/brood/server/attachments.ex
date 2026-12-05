defmodule Brood.Server.Attachments do
  @moduledoc """
  Durable image attachments referenced from conversation messages.

  The JSONL transcript stores only metadata (`%{path, media_type, sha256}`);
  the bytes live as content-addressed files under
  `Paths.state_dir()/attachments/<agent_id>/<sha256>.<ext>`. Providers hydrate
  (base64-encode) attachments lazily at request-build time, so a missing or
  deleted file degrades to a text-only message instead of crashing replay.
  """

  require Logger

  alias Brood.Server.Paths

  # Fixed per-image budget used by context token estimates. Providers bill
  # images by resolution tiles; a flat estimate keeps threshold decisions deterministic.
  @image_token_estimate 1_600

  def image_token_estimate, do: @image_token_estimate

  def root(base \\ nil), do: Path.join(base || Paths.state_dir(), "attachments")

  def dir(agent_id, base \\ nil) when is_binary(agent_id), do: Path.join(root(base), agent_id)

  @doc """
  Persist attachment bytes content-addressed by SHA-256.

  Returns `{:ok, %{path, media_type, sha256}}` — the metadata recorded in the
  transcript. Re-storing identical bytes is idempotent.
  """
  def store(binary, media_type, agent_id, base \\ nil)
      when is_binary(binary) and is_binary(media_type) and is_binary(agent_id) do
    sha256 = :crypto.hash(:sha256, binary) |> Base.encode16(case: :lower)
    directory = dir(agent_id, base)
    path = Path.join(directory, sha256 <> extension(media_type))

    with :ok <- File.mkdir_p(directory),
         :ok <- write_unless_present(path, binary) do
      {:ok, %{path: path, media_type: media_type, sha256: sha256}}
    end
  end

  defp write_unless_present(path, binary) do
    if File.regular?(path), do: :ok, else: File.write(path, binary)
  end

  # Disk-intake cap for Brood.see/2; mirrors the Telegram bot download cap so
  # both image ingress paths accept the same sizes.
  @max_intake_bytes 20 * 1024 * 1024

  def max_intake_bytes, do: @max_intake_bytes

  @sha256_hex ~r/^[0-9a-f]{64}$/

  @doc """
  Read a stored attachment by agent and content hash.

  Resolves `<sha256>.*` under the agent's attachment directory. The extension
  is discovered on disk; the caller does not supply a media type.
  """
  def read(agent_id, sha256)
      when is_binary(agent_id) and is_binary(sha256) do
    with :ok <- validate_agent_id(agent_id),
         :ok <- validate_sha256(sha256),
         {:ok, path} <- locate(agent_id, sha256),
         :ok <- within_intake_cap(path),
         {:ok, binary} <- read_bytes(path),
         {:ok, media_type} <- detect_media_type(binary) do
      {:ok, %{data: Base.encode64(binary), media_type: media_type, bytes: byte_size(binary)}}
    end
  end

  defp validate_agent_id(agent_id) do
    segments = Path.split(agent_id)

    cond do
      agent_id == "" -> {:error, "invalid agent_id"}
      Path.type(agent_id) == :absolute -> {:error, "invalid agent_id"}
      Enum.any?(segments, &(&1 in [".", ".."])) -> {:error, "invalid agent_id"}
      length(segments) != 1 -> {:error, "invalid agent_id"}
      true -> :ok
    end
  end

  defp validate_sha256(sha256) do
    if String.match?(sha256, @sha256_hex), do: :ok, else: {:error, "invalid sha256"}
  end

  defp locate(agent_id, sha256) do
    directory = Path.join(root(), agent_id)

    with :ok <- confine(directory),
         {:ok, names} <- list_confined(directory),
         [name] <- Enum.filter(names, &String.starts_with?(&1, sha256 <> ".")),
         path = Path.join(directory, name),
         :ok <- confine(path),
         :ok <- confine_symlink(path) do
      {:ok, path}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _ -> {:error, "attachment not found"}
    end
  end

  defp list_confined(directory) do
    case File.lstat(directory) do
      {:ok, %File.Stat{type: :directory}} ->
        File.ls(directory)

      {:ok, %File.Stat{type: :symlink}} ->
        with :ok <- confine_symlink(directory), do: File.ls(directory)

      _ ->
        {:error, "attachment not found"}
    end
  end

  defp confine(path) do
    if inside_root?(path), do: :ok, else: {:error, "attachment not found"}
  end

  defp confine_symlink(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} ->
        :ok

      {:ok, %File.Stat{type: :directory}} ->
        :ok

      {:ok, %File.Stat{type: :symlink}} ->
        case File.read_link(path) do
          {:ok, target} -> confine(resolve_link(path, target))
          {:error, _} -> {:error, "attachment not found"}
        end

      _ ->
        {:error, "attachment not found"}
    end
  end

  defp resolve_link(link_path, target) do
    if Path.type(target) == :absolute,
      do: Path.expand(target),
      else: Path.expand(target, Path.dirname(link_path))
  end

  defp inside_root?(path) do
    root = Path.expand(root())
    expanded = Path.expand(path)
    prefix = root <> "/"
    expanded == root or String.starts_with?(expanded, prefix)
  end

  defp within_intake_cap(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} when size > @max_intake_bytes ->
        {:error, "attachment exceeds maximum size"}

      {:ok, %File.Stat{type: :regular}} ->
        :ok

      _ ->
        {:error, "attachment not found"}
    end
  end

  defp read_bytes(path) do
    case File.read(path) do
      {:ok, binary} -> {:ok, binary}
      {:error, _} -> {:error, "attachment not found"}
    end
  end

  @doc """
  Pull an on-disk image into the durable store for `agent_id`.

  Detects the media type from magic bytes (png, jpeg, gif, webp), rejects
  non-images and files over `max_intake_bytes/0`, and returns
  `{:ok, %{path, media_type, sha256, bytes}}` — store metadata plus the byte
  count — or `{:error, reason}` with a human-readable reason.
  """
  def intake(source_path, agent_id, base \\ nil)
      when is_binary(source_path) and is_binary(agent_id) do
    with :ok <- check_intake_size(source_path),
         {:ok, binary} <- read_source(source_path),
         {:ok, media_type} <- detect_media_type(binary),
         {:ok, stored} <- store(binary, media_type, agent_id, base) do
      {:ok, Map.put(stored, :bytes, byte_size(binary))}
    end
  end

  # Stat before read so an oversize file is rejected without loading it.
  defp check_intake_size(source_path) do
    case File.stat(source_path) do
      {:ok, %File.Stat{size: size}} when size > @max_intake_bytes ->
        {:error, "file is #{size} bytes; images over #{@max_intake_bytes} bytes are not accepted"}

      {:ok, %File.Stat{type: :regular}} ->
        :ok

      {:ok, %File.Stat{type: type}} ->
        {:error, "#{source_path} is a #{type}, not a regular file"}

      {:error, reason} ->
        {:error, "cannot read #{source_path}: #{:file.format_error(reason)}"}
    end
  end

  defp read_source(source_path) do
    case File.read(source_path) do
      {:ok, binary} -> {:ok, binary}
      {:error, reason} -> {:error, "cannot read #{source_path}: #{:file.format_error(reason)}"}
    end
  end

  @doc "Detect a supported image media type from leading magic bytes."
  def detect_media_type(<<0x89, "PNG\r\n", 0x1A, "\n", _rest::binary>>), do: {:ok, "image/png"}
  def detect_media_type(<<0xFF, 0xD8, 0xFF, _rest::binary>>), do: {:ok, "image/jpeg"}
  def detect_media_type(<<"GIF87a", _rest::binary>>), do: {:ok, "image/gif"}
  def detect_media_type(<<"GIF89a", _rest::binary>>), do: {:ok, "image/gif"}
  def detect_media_type(<<"RIFF", _size::32, "WEBP", _rest::binary>>), do: {:ok, "image/webp"}

  def detect_media_type(_binary),
    do: {:error, "not a supported image (expected png, jpeg, gif, or webp magic bytes)"}

  def extension("image/jpeg"), do: ".jpg"
  def extension("image/png"), do: ".png"
  def extension("image/gif"), do: ".gif"
  def extension("image/webp"), do: ".webp"
  def extension(_media_type), do: ".bin"

  def image?(media_type) when is_binary(media_type),
    do: String.starts_with?(media_type, "image/")

  def image?(_media_type), do: false

  @doc "Attachments carried by a message map; absent means none."
  def from_message(message) when is_map(message) do
    List.wrap(message[:attachments] || message["attachments"])
  end

  @doc "Restore transcript metadata (string keys) into the canonical shape."
  def normalize(attachments) when is_list(attachments) do
    Enum.flat_map(attachments, fn
      %{path: path} = attachment when is_binary(path) ->
        [Map.take(attachment, [:path, :media_type, :sha256])]

      %{"path" => path} = attachment when is_binary(path) ->
        [
          %{
            path: path,
            media_type: attachment["media_type"],
            sha256: attachment["sha256"]
          }
        ]

      _ ->
        []
    end)
  end

  def normalize(_attachments), do: []

  @doc """
  Read and base64-encode attachment bytes for a provider request.

  Returns `:error` (after logging) when the file is gone; callers skip the
  image block and keep the text so replay never crashes on deleted files.
  """
  def base64(%{path: path}) when is_binary(path) do
    case File.read(path) do
      {:ok, binary} ->
        {:ok, Base.encode64(binary)}

      {:error, reason} ->
        Logger.warning(
          "attachment unavailable, sending text only: #{path} (#{:file.format_error(reason)})"
        )

        :error
    end
  end

  def base64(_attachment), do: :error

  # Images larger than this threshold are downscaled/re-encoded before wire
  # transmission so multi-megabyte retina screenshots do not blow provider
  # request-body limits (e.g. Google AI Studio's 20 MB cap via OpenRouter).
  @wire_downscale_threshold_bytes 500 * 1024
  @wire_max_dimension 2048
  @wire_jpeg_quality 82
  @wire_stepdown_bytes 1_500 * 1024
  @wire_stepdown_dimension 1568
  @wire_stepdown_quality 72

  def wire_downscale_threshold_bytes, do: @wire_downscale_threshold_bytes

  @doc """
  Read, optionally downscale/compress, and base64-encode an attachment for
  wire transmission to a provider.

  Images at or below `wire_downscale_threshold_bytes/0` pass through untouched.
  Larger images are downscaled to fit within 2048x2048 and re-encoded as JPEG
  (cached on disk beside the original as `<path>.wire.jpg`), falling back to
  original bytes if no image tool is available or conversion fails.
  """
  def wire_encode(attachment, opts \\ [])

  def wire_encode(%{path: path, media_type: media_type}, opts)
      when is_binary(path) and is_binary(media_type) do
    threshold = Keyword.get(opts, :threshold_bytes, @wire_downscale_threshold_bytes)

    case File.read(path) do
      {:ok, binary} ->
        {wire_bin, wire_type} =
          if byte_size(binary) > threshold and image?(media_type) do
            maybe_downscale_for_wire(path, binary, media_type, opts)
          else
            {binary, media_type}
          end

        {:ok, %{data: Base.encode64(wire_bin), media_type: wire_type, bytes: byte_size(wire_bin)}}

      {:error, reason} ->
        Logger.warning(
          "attachment unavailable, sending text only: #{path} (#{:file.format_error(reason)})"
        )

        :error
    end
  end

  def wire_encode(%{path: path} = attachment, opts) when is_binary(path) do
    case File.read(path) do
      {:ok, binary} ->
        case detect_media_type(binary) do
          {:ok, media_type} -> wire_encode(Map.put(attachment, :media_type, media_type), opts)
          _ -> :error
        end

      _ ->
        :error
    end
  end

  def wire_encode(_attachment, _opts), do: :error

  @doc "Compact on-demand text handle for an omitted historical image attachment."
  def handle_note(attachment) when is_map(attachment) do
    path = attachment[:path] || attachment["path"] || "unknown"
    media_type = attachment[:media_type] || attachment["media_type"] || "image"
    bytes = attachment[:bytes] || attachment["bytes"] || file_bytes(path)
    size_label = if is_integer(bytes) and bytes > 0, do: ", #{format_bytes(bytes)}", else: ""

    "[image omitted from earlier turn: #{path} (#{media_type}#{size_label}) — call Brood.see(#{inspect(path)}) to view again]"
  end

  defp file_bytes(path) when is_binary(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size
      _ -> nil
    end
  end

  defp file_bytes(_), do: nil

  defp format_bytes(bytes) when bytes >= 1024 * 1024,
    do: "#{Float.round(bytes / (1024 * 1024), 1)} MB"

  defp format_bytes(bytes) when bytes >= 1024,
    do: "#{Float.round(bytes / 1024, 1)} KB"

  defp format_bytes(bytes), do: "#{bytes} B"

  defp maybe_downscale_for_wire(path, original_binary, original_media_type, opts) do
    max_dim = Keyword.get(opts, :max_dimension, @wire_max_dimension)
    quality = Keyword.get(opts, :jpeg_quality, @wire_jpeg_quality)
    cache_path = path <> ".wire.jpg"

    with {:ok, cached} <- read_cached_wire(cache_path, opts),
         true <- byte_size(cached) < byte_size(original_binary) do
      {cached, "image/jpeg"}
    else
      _ ->
        case transcode_to_jpeg(path, cache_path, max_dim, quality) do
          {:ok, encoded} when byte_size(encoded) > @wire_stepdown_bytes ->
            case transcode_to_jpeg(
                   path,
                   cache_path,
                   @wire_stepdown_dimension,
                   @wire_stepdown_quality
                 ) do
              {:ok, smaller} when byte_size(smaller) < byte_size(original_binary) ->
                {smaller, "image/jpeg"}

              _ ->
                if byte_size(encoded) < byte_size(original_binary),
                  do: {encoded, "image/jpeg"},
                  else: {original_binary, original_media_type}
            end

          {:ok, encoded} when byte_size(encoded) < byte_size(original_binary) ->
            {encoded, "image/jpeg"}

          _ ->
            {original_binary, original_media_type}
        end
    end
  end

  defp read_cached_wire(cache_path, opts) do
    if Keyword.get(opts, :use_cache?, true) and File.regular?(cache_path) do
      File.read(cache_path)
    else
      :miss
    end
  end

  defp transcode_to_jpeg(source_path, dest_path, max_dim, quality) do
    tmp_path = "#{dest_path}.tmp-#{System.unique_integer([:positive])}.jpg"

    result =
      cond do
        exe = System.find_executable("magick") ->
          run_transcode(exe, [
            "#{source_path}[0]",
            "-auto-orient",
            "-background",
            "white",
            "-alpha",
            "remove",
            "-alpha",
            "off",
            "-resize",
            "#{max_dim}x#{max_dim}>",
            "-strip",
            "-quality",
            Integer.to_string(quality),
            tmp_path
          ])

        exe = System.find_executable("convert") ->
          run_transcode(exe, [
            "#{source_path}[0]",
            "-auto-orient",
            "-background",
            "white",
            "-alpha",
            "remove",
            "-alpha",
            "off",
            "-resize",
            "#{max_dim}x#{max_dim}>",
            "-strip",
            "-quality",
            Integer.to_string(quality),
            tmp_path
          ])

        exe = System.find_executable("sips") ->
          run_transcode(exe, [
            "-Z",
            Integer.to_string(max_dim),
            "-s",
            "format",
            "jpeg",
            "-s",
            "formatOptions",
            Integer.to_string(quality),
            source_path,
            "--out",
            tmp_path
          ])

        exe = System.find_executable("ffmpeg") ->
          run_transcode(exe, [
            "-y",
            "-loglevel",
            "error",
            "-i",
            source_path,
            "-vf",
            "scale='min(#{max_dim},iw)':'min(#{max_dim},ih)':force_original_aspect_ratio=decrease",
            "-q:v",
            "4",
            tmp_path
          ])

        true ->
          :error
      end

    case result do
      :ok ->
        case File.read(tmp_path) do
          {:ok, bytes} when byte_size(bytes) > 0 ->
            _ = File.rename(tmp_path, dest_path)
            {:ok, bytes}

          _ ->
            File.rm(tmp_path)
            :error
        end

      :error ->
        File.rm(tmp_path)
        :error
    end
  end

  defp run_transcode(exe, args) do
    case System.cmd(exe, args, stderr_to_stdout: true) do
      {_, 0} -> :ok
      _ -> :error
    end
  rescue
    _ -> :error
  end

  def data_url(%{media_type: _media_type} = attachment) do
    with {:ok, %{data: encoded, media_type: wire_type}} <- wire_encode(attachment),
         do: {:ok, "data:#{wire_type};base64,#{encoded}"}
  end

  def data_url(_attachment), do: :error

  def parse_data_url("data:" <> rest) do
    case String.split(rest, ";base64,", parts: 2) do
      [media_type, data] when media_type != "" and data != "" ->
        {:ok, media_type, data}

      _ ->
        :error
    end
  end

  def parse_data_url(_), do: :error
end
