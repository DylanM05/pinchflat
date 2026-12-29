defmodule Pinchflat.Downloading.MediaDownloader do
  @moduledoc """
  This is the integration layer for actually downloading media.
  It takes into account the media profile's settings in order
  to download the media with the desired options.
  """

  require Logger

  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.Sources
  alias Pinchflat.YtDlp.Cookies
  alias Pinchflat.YtDlp.DownloadError
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Utils.StringUtils
  alias Pinchflat.Metadata.NfoBuilder
  alias Pinchflat.Metadata.MetadataParser
  alias Pinchflat.Metadata.MetadataFileHelpers
  alias Pinchflat.Utils.FilesystemUtils
  alias Pinchflat.Downloading.StagedDownload
  alias Pinchflat.Downloading.EmbeddedThumbnail
  alias Pinchflat.Downloading.DownloadOptionBuilder

  alias Pinchflat.YtDlp.Media, as: YtDlpMedia

  @doc """
  Downloads media for a media item, updating the media item based on the metadata
  returned by yt-dlp. Encountered errors are saved to the Media Item record.
  The internal metadata cache is optional when no thumbnail is available.

  NOTE: related methods (like the download worker) won't download if Pthe media item's source
  is set to not download media. However, I'm not enforcing that here since I need this for testing.
  This may change in the future but I'm not stressed.

  Returns {:ok, %MediaItem{}} | {:skipped, :members_only} | {:error, atom(), String.t()} | {:recovered, %MediaItem{}, String.t()}
  """
  def download_for_media_item(%MediaItem{} = media_item, override_opts \\ []) do
    case attempt_download_and_update_for_media_item(media_item, override_opts) do
      {:ok, media_item} ->
        # Returns {:ok, %MediaItem{}}
        Media.update_media_item(media_item, %{last_error: nil})

      {:skipped, :members_only} = skipped ->
        {:ok, _} = Media.update_media_item(media_item, %{availability: "subscriber_only", last_error: nil})
        skipped

      {:error, error_atom, message} ->
        text = StringUtils.wrap_string(message)
        attrs = if DownloadError.members_only?(text), do: %{availability: "subscriber_only"}, else: %{}
        Media.update_media_item(media_item, Map.put(attrs, :last_error, text))

        {:error, error_atom, message}

      {:recovered, media_item, message} ->
        {:ok, updated_media_item} = Media.update_media_item(media_item, %{last_error: StringUtils.wrap_string(message)})

        {:recovered, updated_media_item, message}
    end
  end

  # Looks complicated, but here's the key points:
  # - download_with_options runs a pre-check to see if the media item is suitable for download.
  # - If the media item fails the precheck, it returns {:error, :unsuitable_for_download, message}
  #   - However, if the precheck or download fails in a way that we think can be fixed by using cookies, we retry with cookies
  #     and return the result of that
  # - If the precheck passes but the download fails, it normally returns {:error, :download_failed, message}
  #   - However, there are some errors we can recover from (eg: failure to communicate with SponsorBlock).
  #     In this case, we attempt the download anyway and update the media item with what details we do have.
  #     This case returns {:recovered, updated_media_item, message}
  #   - If we attempt a retry but it fails, we return {:error, :unrecoverable, message}
  # - If there is an unknown error unrelated to the above, we return {:error, :unknown, message}
  # - Finally, if there is no error, we update the media item with the parsed JSON and return {:ok, updated_media_item}
  #
  # Restated, here are the return values for each case:
  # - On success: {:ok, updated_media_item}
  # - On initial failure but successfully recovered: {:recovered, updated_media_item, message}
  # - On error: {:error, error_atom, message} where error_atom is one of:
  #   - `:unsuitable_for_download` if the media item fails the precheck
  #   - `:unrecoverable` if there was an initial failure and the recovery attempt failed
  #   - `:download_failed` for all other yt-dlp-related downloading errors
  #   - `:unknown` for any other errors, including those not related to yt-dlp
  # - If we retry using cookies, all of the above return values apply. The cookie retry
  #   logic is handled transparently as far as the caller is concerned
  defp attempt_download_and_update_for_media_item(media_item, override_opts) do
    output_filepath = FilesystemUtils.generate_metadata_tmpfile(:json)

    try do
      StagedDownload.with_directory(fn directory ->
        download_and_recover(media_item, override_opts, output_filepath, directory)
      end)
    after
      File.rm(output_filepath)
    end
  end

  defp download_and_recover(media_item, override_opts, output_filepath, directory) do
    media_with_preloads = Repo.preload(media_item, [:metadata, source: :media_profile])
    opts = Keyword.put(override_opts, :staging_directory, directory)
    {:ok, options} = DownloadOptionBuilder.build(media_with_preloads, opts)

    EmbeddedThumbnail.with_directory(options, opts[:repair], fn thumbnail_dir ->
      opts = Keyword.put(opts, :thumbnail_dir, thumbnail_dir)
      {result, use_cookies} = download_with_options(media_with_preloads, output_filepath, opts, options)
      handle_download(result, media_with_preloads, output_filepath, opts, use_cookies)
    end)
  end

  defp handle_download(result, media_with_preloads, output_filepath, opts, use_cookies) do
    case result do
      {:ok, :members_only} ->
        {:skipped, :members_only}

      {:ok, parsed_json} ->
        if opts[:repair] do
          update_sidecars(media_with_preloads, parsed_json)
        else
          metadata = StagedDownload.publish!(parsed_json, opts)
          thumbnail = EmbeddedThumbnail.path(opts[:thumbnail_dir], use_cookies)
          update_media_item_from_parsed_json(media_with_preloads, metadata, use_cookies, thumbnail)
        end

      {:error, :unsuitable_for_download} ->
        message =
          "Media item ##{media_with_preloads.id} isn't suitable for download yet. May be an active or processing live stream"

        Logger.warning(message)

        {:error, :unsuitable_for_download, message}

      {:error, message, _exit_code} ->
        Logger.error("yt-dlp download error for media item ##{media_with_preloads.id}: #{inspect(message)}")

        if !opts[:repair] && String.contains?(to_string(message), recoverable_errors()) do
          attempt_recovery_from_error(media_with_preloads, output_filepath, message, use_cookies, opts)
        else
          {:error, :download_failed, message}
        end

      err ->
        Logger.error("Unknown error downloading media item ##{media_with_preloads.id}: #{inspect(err)}")

        {:error, :unknown, "Unknown error: #{inspect(err)}"}
    end
  end

  defp attempt_recovery_from_error(media_with_preloads, output_filepath, error_message, use_cookies, opts) do
    with {:ok, contents} <- File.read(output_filepath),
         {:ok, parsed_json} <- Phoenix.json_library().decode(contents) do
      Logger.info("""
      Recovery from yt-dlp error seems possible. Updating media item ##{media_with_preloads.id}
      with parsed JSON from partial download attempt. Full download will be re-attemted in future
      anyway
      """)

      metadata = StagedDownload.publish!(parsed_json, opts)
      {:ok, updated_media_item} = update_media_item_from_parsed_json(media_with_preloads, metadata, use_cookies)
      {:recovered, updated_media_item, error_message}
    else
      err ->
        Logger.error("Unable to recover error for media item ##{media_with_preloads.id}: #{inspect(err)}")

        {:error, :unrecoverable, error_message}
    end
  end

  defp update_sidecars(item, json) do
    json = Map.put(json, "filepath", item.media_filepath)
    attrs = MetadataParser.parse_for_media_item(json)
    subtitles = Enum.uniq_by(attrs.subtitle_filepaths ++ item.subtitle_filepaths, &hd/1)

    Media.update_media_item(item, %{
      subtitle_filepaths: subtitles,
      thumbnail_filepath: attrs.thumbnail_filepath || item.thumbnail_filepath,
      metadata_filepath: attrs.metadata_filepath || item.metadata_filepath,
      nfo_filepath: determine_nfo_filepath(item, json) || item.nfo_filepath
    })
  end

  defp update_media_item_from_parsed_json(media_with_preloads, parsed_json, use_cookies, thumbnail \\ nil) do
    parsed_attrs =
      parsed_json
      |> MetadataParser.parse_for_media_item()
      |> Map.merge(%{
        media_downloaded_at: DateTime.utc_now(),
        culled_at: nil,
        nfo_filepath: determine_nfo_filepath(media_with_preloads, parsed_json)
      })
      |> put_internal_metadata(media_with_preloads, parsed_json, use_cookies, thumbnail)

    Media.update_media_item(media_with_preloads, parsed_attrs)
  end

  # The internal metadata record requires a thumbnail. Keep an existing one
  # or skip this optional record when the image is unavailable.
  defp put_internal_metadata(attrs, media, parsed_json, use_cookies, embedded_thumbnail) do
    thumbnail =
      MetadataFileHelpers.copy_thumbnail_for(media, attrs.thumbnail_filepath) ||
        MetadataFileHelpers.copy_thumbnail_for(media, embedded_thumbnail) ||
        MetadataFileHelpers.download_and_store_thumbnail_for(media, use_cookies) ||
        (media.metadata && media.metadata.thumbnail_filepath)

    if thumbnail do
      Map.put(attrs, :metadata, %{
        metadata_filepath: MetadataFileHelpers.compress_and_store_metadata_for(media, parsed_json),
        thumbnail_filepath: thumbnail
      })
    else
      Logger.warning("Skipping internal metadata for media item ##{media.id}: thumbnail unavailable")
      attrs
    end
  end

  defp determine_nfo_filepath(media_item, parsed_json) do
    if media_item.source.media_profile.download_nfo do
      filepath = Path.rootname(parsed_json["filepath"]) <> ".nfo"

      NfoBuilder.build_and_store_for_media_item(filepath, parsed_json)
    else
      nil
    end
  end

  defp download_with_options(item_with_preloads, output_filepath, override_opts, options) do
    url = item_with_preloads.original_url
    force_use_cookies = Keyword.get(override_opts, :force_use_cookies, false)
    source = item_with_preloads.source
    source = if override_opts[:force], do: %{source | skip_members_only: false}, else: source
    source_uses_cookies = Sources.use_cookies?(source, :downloading)
    should_use_cookies = force_use_cookies || source_uses_cookies

    # YouTube can ask for verification at either step. Retry just the
    # failed step, carrying authenticated precheck success into the download.
    check = fn cookies ->
      YtDlpMedia.get_downloadable_status(url, use_cookies: cookies, skip_members_only: source.skip_members_only)
    end

    case with_cookie_retry(source, should_use_cookies, check) do
      {{:ok, :downloadable}, use_cookies} ->
        with_cookie_retry(source, use_cookies, fn cookies ->
          options =
            if override_opts[:repair] do
              sidecar_options(options, item_with_preloads.media_filepath)
            else
              options
              |> StagedDownload.output_options(override_opts[:staging_directory])
              |> EmbeddedThumbnail.output_options(override_opts[:thumbnail_dir], cookies)
            end

          YtDlpMedia.download(url, options, output_filepath: output_filepath, use_cookies: cookies)
        end)

      {{:ok, :ignorable}, cookies} ->
        {{:error, :unsuitable_for_download}, cookies}

      other ->
        other
    end
  end

  defp sidecar_options(options, path) do
    stem = path |> Path.rootname() |> String.replace("%", "%%")

    [
      :skip_download
      | Enum.map(options, fn
          {:output, "thumbnail:" <> _} -> {:output, "thumbnail:#{stem}-thumb.%(ext)s"}
          {:output, _} -> {:output, "#{stem}.%(ext)s"}
          option -> option
        end)
    ]
  end

  defp with_cookie_retry(source, use_cookies, run) do
    case run.(use_cookies) do
      {:error, message, _} = error ->
        cond do
          source.skip_members_only && DownloadError.members_only?(to_string(message)) ->
            {{:ok, :members_only}, use_cookies}

          !use_cookies && Sources.use_cookies?(source, :error_recovery) &&
            DownloadError.cookie_retry?(to_string(message)) &&
              Cookies.status() == :present ->
            with_cookie_retry(source, true, run)

          true ->
            {error, use_cookies}
        end

      result ->
        {result, use_cookies}
    end
  end

  defp recoverable_errors do
    ["Unable to communicate with SponsorBlock"]
  end
end
