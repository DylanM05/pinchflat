defmodule Pinchflat.Downloading.MediaDownloaderTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures
  import Pinchflat.ProfilesFixtures

  alias Pinchflat.Media
  alias Pinchflat.Downloading.MediaDownloader

  setup do
    media_item =
      Repo.preload(
        media_item_fixture(%{title: "Something", media_filepath: nil}),
        [:metadata, source: :media_profile]
      )

    stub(HTTPClientMock, :get, fn _url, _headers, _opts -> {:ok, ""} end)

    {:ok, %{media_item: media_item}}
  end

  describe "download_for_media_item/3" do
    test "calls the backend runner", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, "{}"}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}

        url, :download, _opts, ot, addl ->
          assert url == media_item.original_url
          assert ot == "after_move:%()j"
          assert [{:output_filepath, filepath} | _] = addl
          assert is_binary(filepath)

          {:ok, render_metadata(:media_metadata)}
      end)

      assert {:ok, _} = MediaDownloader.download_for_media_item(media_item)
    end

    test "saves the metadata filepath to the database", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, _addl -> {:ok, "{}"}
        _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
        _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
      end)

      assert is_nil(media_item.metadata)
      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)

      assert updated_media_item.metadata.metadata_filepath =~ "media_items/#{media_item.id}/metadata.json.gz"
      assert updated_media_item.metadata.thumbnail_filepath =~ "media_items/#{media_item.id}/thumbnail.jpg"
    end

    test "errors for non-downloadable media are passed through", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn _url, :get_downloadable_status, _opts, _ot, _addl ->
        {:ok, Phoenix.json_library().encode!(%{"live_status" => "is_live"})}
      end)

      assert {:error, :unsuitable_for_download, message} = MediaDownloader.download_for_media_item(media_item)
      assert message =~ "Media item ##{media_item.id} isn't suitable for download yet."
    end

    test "non-recoverable errors are passed through", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_downloadable_status, _opts, _ot, _addl -> {:ok, "{}"}
        _url, :download, _opts, _ot, _addl -> {:error, :some_error, 1}
      end)

      assert {:error, :download_failed, :some_error} = MediaDownloader.download_for_media_item(media_item)
    end

    test "unknown errors are passed through", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_downloadable_status, _opts, _ot, _addl -> {:ok, "{}"}
        _url, :download, _opts, _ot, _addl -> {:error, :some_error}
      end)

      assert {:error, :unknown, message} = MediaDownloader.download_for_media_item(media_item)
      assert message == "Unknown error: {:error, :some_error}"
    end
  end

  describe "download_for_media_item/3 when testing non-downloadable media" do
    test "calls the download runner if the media is currently downloadable", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, Phoenix.json_library().encode!(%{"live_status" => "was_live"})}

        _url, :download, _opts, _ot, _addl ->
          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      assert {:ok, _} = MediaDownloader.download_for_media_item(media_item)
    end

    test "does not call the download runner if the media is not downloadable", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, Phoenix.json_library().encode!(%{"live_status" => "is_live"})}
      end)

      expect(YtDlpRunnerMock, :run, 0, fn _url, :download, _opts, _ot, _addl -> {:ok, ""} end)

      assert {:error, :unsuitable_for_download, message} = MediaDownloader.download_for_media_item(media_item)
      assert message =~ "Media item ##{media_item.id} isn't suitable for download yet."
    end

    test "returns unexpected errors from the download status determination method", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, fn _url, :get_downloadable_status, _opts, _ot, _addl -> {:error, :what_tha} end)

      assert {:error, :unknown, "Unknown error: {:error, :what_tha}"} =
               MediaDownloader.download_for_media_item(media_item)
    end
  end

  describe "download_for_media_item/3 when testing override options" do
    test "includes override opts if specified", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, "{}"}

        _url, :download, opts, _ot, _addl ->
          refute :force_overwrites in opts
          assert :no_force_overwrites in opts

          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      override_opts = [overwrite_behaviour: :no_force_overwrites]

      assert {:ok, _} = MediaDownloader.download_for_media_item(media_item, override_opts)
    end
  end

  describe "download_for_media_item/3 when testing cookie usage" do
    test "sets use_cookies if the source uses cookies" do
      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, addl ->
          assert {:use_cookies, true} in addl
          {:ok, "{}"}

        _url, :download, _opts, _ot, addl ->
          assert {:use_cookies, true} in addl
          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      source = source_fixture(%{cookie_behaviour: :all_operations})
      media_item = media_item_fixture(%{source_id: source.id})

      assert {:ok, _} = MediaDownloader.download_for_media_item(media_item)
    end

    test "does not set use_cookies if the source uses cookies when needed" do
      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, addl ->
          assert {:use_cookies, false} in addl
          {:ok, "{}"}

        _url, :download, _opts, _ot, addl ->
          assert {:use_cookies, false} in addl
          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      source = source_fixture(%{cookie_behaviour: :when_needed})
      media_item = media_item_fixture(%{source_id: source.id})

      assert {:ok, _} = MediaDownloader.download_for_media_item(media_item)
    end

    test "does not set use_cookies if the source does not use cookies" do
      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, addl ->
          assert {:use_cookies, false} in addl
          {:ok, "{}"}

        _url, :download, _opts, _ot, addl ->
          assert {:use_cookies, false} in addl
          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      source = source_fixture(%{cookie_behaviour: :disabled})
      media_item = media_item_fixture(%{source_id: source.id})

      assert {:ok, _} = MediaDownloader.download_for_media_item(media_item)
    end
  end

  describe "download_for_media_item/3 when testing non-cookie retries" do
    test "returns a recovered tuple on recoverable errors", %{media_item: media_item} do
      message = "Unable to communicate with SponsorBlock"

      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, "{}"}

        _url, :download, _opts, _ot, addl ->
          [{:output_filepath, filepath} | _] = addl
          File.write(filepath, render_metadata(:media_metadata))
          send(self(), {:output, filepath})

          {:error, message, 1}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      assert {:recovered, _media_item, ^message} = MediaDownloader.download_for_media_item(media_item)
      assert_received {:output, path}
      refute File.exists?(path)
    end

    test "attempts to update the media item on recoverable errors", %{media_item: media_item} do
      message = "Unable to communicate with SponsorBlock"

      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :download, _opts, _ot, addl ->
          [{:output_filepath, filepath} | _] = addl
          File.write(filepath, render_metadata(:media_metadata))

          {:error, message, 1}

        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, "{}"}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      assert {:recovered, updated_media_item, ^message} = MediaDownloader.download_for_media_item(media_item)

      assert DateTime.diff(DateTime.utc_now(), updated_media_item.media_downloaded_at) < 2
      assert String.ends_with?(updated_media_item.media_filepath, ".mkv")
    end

    test "returns an unrecoverable tuple if recovery fails", %{media_item: media_item} do
      message = "Unable to communicate with SponsorBlock"

      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, "{}"}

        _url, :download, _opts, _ot, _addl ->
          # This errors because the metadata is not written to the file so JSON parsing fails
          {:error, message, 1}
      end)

      assert {:error, :unrecoverable, ^message} = MediaDownloader.download_for_media_item(media_item)
    end

    test "sets the last_error appropriately when recovered", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :download, _opts, _ot, addl ->
          [{:output_filepath, filepath} | _] = addl
          File.write(filepath, render_metadata(:media_metadata))

          {:error, "Unable to communicate with SponsorBlock", 1}

        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, "{}"}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      assert {:recovered, updated_media_item, _message} = MediaDownloader.download_for_media_item(media_item)
      assert updated_media_item.last_error == "Unable to communicate with SponsorBlock"
    end

    test "sets the last_error appropriately when unrecoverable", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, "{}"}

        _url, :download, _opts, _ot, _addl ->
          {:error, "Unable to communicate with SponsorBlock", 1}
      end)

      assert {:error, :unrecoverable, _message} = MediaDownloader.download_for_media_item(media_item)
      media_item = Repo.reload(media_item)

      assert media_item.last_error == "Unable to communicate with SponsorBlock"
    end
  end

  describe "embedded artwork without external thumbnails" do
    @describetag :tmp_dir

    setup %{tmp_dir: dir} do
      extras = Application.fetch_env!(:pinchflat, :extras_directory)
      Application.put_env(:pinchflat, :extras_directory, dir)
      on_exit(fn -> Application.put_env(:pinchflat, :extras_directory, extras) end)

      profile = media_profile_fixture(embed_thumbnail: true, download_thumbnail: false)
      source = source_fixture(media_profile_id: profile.id, cookie_behaviour: :when_needed)
      item = media_item_fixture(source_id: source.id, media_filepath: nil)
      expect(YtDlpRunnerMock, :run, fn _, :get_downloadable_status, _, _, _ -> {:ok, "{}"} end)
      %{item: item}
    end

    test "copies only attached artwork after the download succeeds", %{item: item, tmp_dir: dir} do
      path = audio_with_cover(dir)

      expect(YtDlpRunnerMock, :run, fn _, :download, options, _, _ ->
        assert :embed_thumbnail in options
        refute :write_thumbnail in options
        refute Enum.any?(options, &match?({:config_locations, _}, &1))
        {:ok, embedded_metadata(path)}
      end)

      assert {:ok, saved} = MediaDownloader.download_for_media_item(item)
      assert is_nil(saved.thumbnail_filepath)
      assert File.read!(saved.metadata.thumbnail_filepath) == File.read!(thumbnail_filepath_fixture())
      assert File.ls!(dir) == ["audio.mp3"]
    end

    test "unavailable scratch space falls back after the media succeeds", %{item: item} do
      root = Application.fetch_env!(:pinchflat, :tmpfile_directory)
      on_exit(fn -> Application.put_env(:pinchflat, :tmpfile_directory, root) end)

      expect(YtDlpRunnerMock, :run, fn _, :download, options, _, _ ->
        refute :write_thumbnail in options
        Application.put_env(:pinchflat, :tmpfile_directory, media_filepath_fixture())
        {:ok, embedded_metadata(media_filepath_fixture())}
      end)

      expect(YtDlpRunnerMock, :run, fn _, :download_thumbnail, _, _, _ -> {:ok, ""} end)
      assert {:ok, _} = MediaDownloader.download_for_media_item(item)
    end

    test "a video frame cannot stand in for missing artwork on cookie retry", %{item: item, tmp_dir: dir} do
      video = Path.join(dir, "video.mkv")
      assert {_, 0} = System.cmd("ffmpeg", ["-v", "error", "-i", thumbnail_filepath_fixture(), "-c:v", "copy", video])
      path = Pinchflat.YtDlp.Cookies.path()
      File.write!(path, ".youtube.com\tTRUE\t/\tTRUE\t0\tTEST\tfixture\n")
      on_exit(fn -> File.rm(path) end)

      expect(YtDlpRunnerMock, :run, fn _, :download, _, _, _ ->
        {:error, "Sign in to confirm you're not a bot", 1}
      end)

      expect(YtDlpRunnerMock, :run, fn _, :download, _, _, _ ->
        {:ok, embedded_metadata(video)}
      end)

      expect(YtDlpRunnerMock, :run, fn _, :download_thumbnail, _, _, [use_cookies: true] -> {:ok, ""} end)
      assert {:ok, _} = MediaDownloader.download_for_media_item(item)
    end

    test "respects a custom thumbnail configuration", %{item: item, tmp_dir: dir} do
      audio = audio_with_cover(dir)
      root = Application.fetch_env!(:pinchflat, :extras_directory)
      path = Path.join([root, "yt-dlp-configs", "media-item-#{item.id}-config.txt"])
      Pinchflat.Utils.FilesystemUtils.write_p!(path, "--no-write-thumbnail")
      on_exit(fn -> File.rm(path) end)

      expect(YtDlpRunnerMock, :run, fn _, :download, options, _, _ ->
        refute :write_thumbnail in options
        assert {:config_locations, path} in options
        {:ok, embedded_metadata(audio)}
      end)

      expect(YtDlpRunnerMock, :run, fn _, :download_thumbnail, _, _, _ -> {:ok, ""} end)
      assert {:ok, _} = MediaDownloader.download_for_media_item(item)
    end
  end

  defp audio_with_cover(dir) do
    path = Path.join(dir, "audio.mp3")

    args =
      ~w(-v error -f lavfi -i anullsrc -i) ++
        [thumbnail_filepath_fixture()] ++
        ~w(-map 0:a -map 1:v -t 0.1 -c:v copy -disposition:v attached_pic) ++ [path]

    assert {_, 0} = System.cmd("ffmpeg", args)
    path
  end

  defp embedded_metadata(path) do
    render_metadata(:media_metadata)
    |> Jason.decode!()
    |> Map.merge(%{"__real_download" => true, "filepath" => path})
    |> Jason.encode!()
  end

  describe "download_for_media_item/3 when testing cookie retries" do
    setup do
      path = Pinchflat.YtDlp.Cookies.path()
      File.write!(path, ".youtube.com\tTRUE\t/\tTRUE\t0\tTEST\tfixture\n")
      on_exit(fn -> File.rm(path) end)
      %{cookie_file: path}
    end

    test "does not repeat anonymous requests without cookie entries", %{cookie_file: path} do
      source = source_fixture(%{cookie_behaviour: :when_needed})
      media = media_item_fixture(source_id: source.id)
      message = "WARNING: No title found\nERROR: [youtube] abc: Sign in to confirm you're not a bot"

      for contents <- ["  \n", "# Netscape HTTP Cookie File\n", nil] do
        if contents, do: File.write!(path, contents), else: File.rm!(path)

        expect(YtDlpRunnerMock, :run, fn _, :get_downloadable_status, _, _, [use_cookies: false] ->
          {:error, message, 1}
        end)

        assert {:error, :download_failed, ^message} = MediaDownloader.download_for_media_item(media)
        assert Repo.reload!(media).last_error == message
      end
    end

    test "retries only the download if verification follows a successful precheck" do
      source = source_fixture(%{cookie_behaviour: :when_needed})
      media = media_item_fixture(source_id: source.id, last_error: "previous error")

      expect(YtDlpRunnerMock, :run, fn _, :get_downloadable_status, _, _, [use_cookies: false] -> {:ok, "{}"} end)

      expect(YtDlpRunnerMock, :run, fn _, :download, _, _, opts ->
        refute opts[:use_cookies]
        {:error, "Sign in to confirm youâ€™re not a bot", 1}
      end)

      expect(YtDlpRunnerMock, :run, fn _, :download, _, _, opts ->
        assert opts[:use_cookies]
        {:ok, render_metadata(:media_metadata)}
      end)

      expect(YtDlpRunnerMock, :run, fn _, :download_thumbnail, _, _, [use_cookies: true] -> {:ok, ""} end)

      assert {:ok, %{last_error: nil}} = MediaDownloader.download_for_media_item(media)
    end

    test "a failed thumbnail does not strand a downloaded video" do
      source = source_fixture(%{cookie_behaviour: :all_operations})
      media = media_item_fixture(source_id: source.id, media_filepath: nil, last_error: "previous error")

      expect(YtDlpRunnerMock, :run, 3, fn
        _, :get_downloadable_status, _, _, _ -> {:ok, "{}"}
        _, :download, _, _, _ -> {:ok, render_metadata(:media_metadata)}
        _, :download_thumbnail, _, _, [use_cookies: true] -> {:error, "Thumbnail unavailable", 1}
      end)

      assert {:ok, _} = MediaDownloader.download_for_media_item(media)
      saved = Repo.reload!(media)
      assert saved.media_filepath
      assert is_nil(saved.last_error)
    end

    test "keeps the previous thumbnail if a refresh fails" do
      media = media_item_with_metadata()

      expect(YtDlpRunnerMock, :run, 3, fn
        _, :get_downloadable_status, _, _, _ -> {:ok, "{}"}
        _, :download, _, _, _ -> {:ok, render_metadata(:media_metadata)}
        _, :download_thumbnail, _, _, _ -> {:error, "Thumbnail unavailable", 1}
      end)

      assert {:ok, updated} = MediaDownloader.download_for_media_item(media)
      assert updated.metadata.thumbnail_filepath == media.metadata.thumbnail_filepath
      assert File.exists?(updated.metadata.metadata_filepath)
    end

    test "stops if verification persists after the authenticated precheck" do
      source = source_fixture(%{cookie_behaviour: :when_needed})
      media = media_item_fixture(source_id: source.id)
      message = "Sign in to confirm you're not a bot"

      expect(YtDlpRunnerMock, :run, fn _, :get_downloadable_status, _, _, [use_cookies: false] ->
        {:error, message, 1}
      end)

      expect(YtDlpRunnerMock, :run, fn _, :get_downloadable_status, _, _, [use_cookies: true] -> {:ok, "{}"} end)

      expect(YtDlpRunnerMock, :run, fn _, :download, _, _, opts ->
        assert opts[:use_cookies]
        {:error, message, 1}
      end)

      assert {:error, :download_failed, ^message} = MediaDownloader.download_for_media_item(media)
    end

    test "keeps cookies for the video and thumbnail after an authenticated precheck" do
      expect(YtDlpRunnerMock, :run, 4, fn
        _url, :get_downloadable_status, _opts, _ot, [use_cookies: false] ->
          {:error, "Sign in to confirm your age", 1}

        _url, :get_downloadable_status, _opts, _ot, [use_cookies: true] ->
          {:ok, "{}"}

        _url, :download, _opts, _ot, addl ->
          assert {:use_cookies, true} in addl
          {:ok, render_metadata(:media_metadata)}

        _url, :download_thumbnail, _opts, _ot, [use_cookies: cookies] ->
          if cookies, do: {:ok, ""}, else: {:error, "Sign in to confirm your age", 1}
      end)

      source = source_fixture(%{cookie_behaviour: :when_needed})
      media_item = media_item_fixture(source_id: source.id, media_filepath: nil, last_error: "previous error")

      assert {:ok, updated} = MediaDownloader.download_for_media_item(media_item)
      assert updated.metadata.thumbnail_filepath
      assert updated.media_filepath
      assert is_nil(updated.last_error)
    end

    test "does not retry with cookies if we don't think it would help even the source allows" do
      expect(YtDlpRunnerMock, :run, 1, fn
        _url, :get_downloadable_status, _opts, _ot, [use_cookies: false] ->
          {:error, "Some other error", 1}
      end)

      source = source_fixture(%{cookie_behaviour: :when_needed})
      media_item = media_item_fixture(%{source_id: source.id})

      assert {:error, :download_failed, "Some other error"} = MediaDownloader.download_for_media_item(media_item)
    end

    test "does not retry with cookies even if we think it would help but source doesn't allow" do
      expect(YtDlpRunnerMock, :run, 1, fn
        _url, :get_downloadable_status, _opts, _ot, [use_cookies: false] ->
          {:error, "Sign in to confirm your age", 1}
      end)

      source = source_fixture(%{cookie_behaviour: :disabled})
      media_item = media_item_fixture(%{source_id: source.id})

      assert {:error, :download_failed, "Sign in to confirm your age"} =
               MediaDownloader.download_for_media_item(media_item)
    end

    test "does not retry with cookies if cookies were already used" do
      expect(YtDlpRunnerMock, :run, 1, fn
        _url, :get_downloadable_status, _opts, _ot, [use_cookies: true] ->
          {:error, "This video is available to this channel's members", 1}
      end)

      source = source_fixture(%{cookie_behaviour: :all_operations})
      media_item = media_item_fixture(%{source_id: source.id})

      assert {:error, :download_failed, "This video is available to this channel's members"} =
               MediaDownloader.download_for_media_item(media_item)
    end
  end

  describe "download_for_media_item/3 when testing media_item attributes" do
    setup do
      stub(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
        _url, :get_downloadable_status, _opts, _ot, _addl -> {:ok, "{}"}
        _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
      end)

      :ok
    end

    test "sets the media_downloaded_at", %{media_item: media_item} do
      assert media_item.media_downloaded_at == nil
      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)
      assert DateTime.diff(DateTime.utc_now(), updated_media_item.media_downloaded_at) < 2
    end

    test "sets the culled_at to nil", %{media_item: media_item} do
      Media.update_media_item(media_item, %{culled_at: DateTime.utc_now()})
      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)
      assert updated_media_item.culled_at == nil
    end

    test "extracts the title", %{media_item: media_item} do
      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)
      assert updated_media_item.title == "Pinchflat Example Video"
    end

    test "extracts the description", %{media_item: media_item} do
      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)
      assert is_binary(updated_media_item.description)
    end

    test "extracts the media_filepath", %{media_item: media_item} do
      assert media_item.media_filepath == nil
      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)
      assert String.ends_with?(updated_media_item.media_filepath, ".mkv")
    end

    test "extracts the subtitle_filepaths", %{media_item: media_item} do
      assert media_item.subtitle_filepaths == []
      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)
      assert [["de", _], ["en", _] | _rest] = updated_media_item.subtitle_filepaths
    end

    test "extracts the duration_seconds", %{media_item: media_item} do
      assert media_item.duration_seconds == nil
      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)
      assert is_integer(updated_media_item.duration_seconds)
    end

    test "reuses a downloaded JPEG without another yt-dlp request", %{media_item: item} do
      path = Path.join(System.tmp_dir!(), "#{item.uuid}-thumb.jpg")
      File.cp!(thumbnail_filepath_fixture(), path)
      on_exit(fn -> File.rm(path) end)

      expect(YtDlpRunnerMock, :run, fn _, :get_downloadable_status, _, _, _ -> {:ok, "{}"} end)

      expect(YtDlpRunnerMock, :run, fn _, :download, _, _, _ ->
        thumbnail = %{"filepath" => String.replace_suffix(path, "-thumb.jpg", ".jpg")}
        metadata = Map.put(render_parsed_metadata(:media_metadata), "thumbnails", [thumbnail])
        {:ok, Jason.encode!(metadata)}
      end)

      assert {:ok, updated} = MediaDownloader.download_for_media_item(item)
      assert updated.thumbnail_filepath == path
      File.rm!(path)
      assert File.read!(updated.metadata.thumbnail_filepath) == File.read!(thumbnail_filepath_fixture())
    end

    test "extracts the thumbnail_filepath", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, "{}"}

        _url, :download, _opts, _ot, _addl ->
          metadata = render_parsed_metadata(:media_metadata)

          thumbnail_filepath =
            metadata["thumbnails"]
            |> Enum.reverse()
            |> Enum.find_value(fn attrs -> attrs["filepath"] end)
            |> String.split(~r{\.}, include_captures: true)
            |> List.insert_at(-3, "-thumb")
            |> Enum.join()

          :ok = File.cp(thumbnail_filepath_fixture(), thumbnail_filepath)

          {:ok, Phoenix.json_library().encode!(metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      assert media_item.thumbnail_filepath == nil
      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)
      assert String.ends_with?(updated_media_item.thumbnail_filepath, ".webp")

      File.rm(updated_media_item.thumbnail_filepath)
    end

    test "extracts the metadata_filepath", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 3, fn
        _url, :get_downloadable_status, _opts, _ot, _addl ->
          {:ok, "{}"}

        _url, :download, _opts, _ot, _addl ->
          metadata = render_parsed_metadata(:media_metadata)
          infojson_filepath = metadata["infojson_filename"]
          :ok = File.cp(infojson_filepath_fixture(), infojson_filepath)

          {:ok, Phoenix.json_library().encode!(metadata)}

        _url, :download_thumbnail, _opts, _ot, _addl ->
          {:ok, ""}
      end)

      assert media_item.metadata_filepath == nil
      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)
      assert String.ends_with?(updated_media_item.metadata_filepath, ".info.json")

      File.rm(updated_media_item.metadata_filepath)
    end

    test "sets the last_error to nil on success" do
      media_item = media_item_fixture(%{last_error: "Some error"})

      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)
      assert updated_media_item.last_error == nil
    end

    test "sets the last_error to the error message on failure", %{media_item: media_item} do
      expect(YtDlpRunnerMock, :run, 2, fn
        _url, :get_downloadable_status, _opts, _ot, _addl -> {:ok, "{}"}
        _url, :download, _opts, _ot, _addl -> {:error, :some_error}
      end)

      assert {:error, :unknown, _message} = MediaDownloader.download_for_media_item(media_item)
      media_item = Repo.reload(media_item)

      assert media_item.last_error == "Unknown error: {:error, :some_error}"
    end
  end

  describe "download_for_media_item/3 when testing NFO generation" do
    setup do
      stub(YtDlpRunnerMock, :run, fn
        _url, :download, _opts, _ot, _addl -> {:ok, render_metadata(:media_metadata)}
        _url, :get_downloadable_status, _opts, _ot, _addl -> {:ok, "{}"}
        _url, :download_thumbnail, _opts, _ot, _addl -> {:ok, ""}
      end)

      :ok
    end

    test "generates an NFO file if the source is set to download NFOs" do
      profile = media_profile_fixture(%{download_nfo: true})
      source = source_fixture(%{media_profile_id: profile.id})
      media_item = media_item_fixture(%{source_id: source.id})

      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)

      assert String.ends_with?(updated_media_item.nfo_filepath, ".nfo")
      assert File.exists?(updated_media_item.nfo_filepath)

      File.rm!(updated_media_item.nfo_filepath)
    end

    test "does not generate an NFO file if the source is set to not download NFOs" do
      profile = media_profile_fixture(%{download_nfo: false})
      source = source_fixture(%{media_profile_id: profile.id})
      media_item = media_item_fixture(%{source_id: source.id})

      assert {:ok, updated_media_item} = MediaDownloader.download_for_media_item(media_item)

      assert updated_media_item.nfo_filepath == nil
    end
  end
end
