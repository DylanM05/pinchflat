defmodule Pinchflat.Downloading.StagedDownloadTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures
  import Pinchflat.ProfilesFixtures

  alias Pinchflat.Downloading.MediaDownloader
  alias Pinchflat.Downloading.StagedDownload

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "local scratch")
    media = Path.join(tmp, "network share")
    original = Application.fetch_env!(:pinchflat, :media_directory)
    Application.put_env(:pinchflat, :media_directory, media)
    Application.put_env(:pinchflat, :temp_download_directory, root)

    on_exit(fn ->
      Application.put_env(:pinchflat, :media_directory, original)
      Application.delete_env(:pinchflat, :temp_download_directory)
    end)

    %{root: root, media: media}
  end

  test "stores final paths for the video, subtitles, thumbnail and metadata", %{root: root, media: media} do
    profile = media_profile_fixture(%{download_thumbnail: true, output_path_template: "Show/{{ title }}.{{ ext }}"})
    source = source_fixture(media_profile_id: profile.id)
    item = media_item_fixture(source_id: source.id, media_filepath: nil)

    expect(YtDlpRunnerMock, :run, 3, fn
      _, :get_downloadable_status, _, _, _ ->
        {:ok, "{}"}

      _, :download_thumbnail, _, _, _ ->
        {:ok, ""}

      _, :download, opts, _, _ ->
        [dir] = File.ls!(root)
        folder = Path.join([root, dir, "Show"])
        assert {:output, folder <> "/%(title)S.%(ext)S"} in opts
        assert {:output, "thumbnail:" <> folder <> "/%(title)S-thumb.%(ext)S"} in opts
        File.mkdir_p!(folder)
        stem = Path.join(folder, "Episode")

        for ext <- [".mp4", ".en.srt", "-thumb.jpg", ".info.json", ".part"] do
          File.write!(stem <> ext, ext)
        end

        metadata =
          Map.merge(render_parsed_metadata(:media_metadata), %{
            "filepath" => stem <> ".mp4",
            "filename" => stem <> ".mp4",
            "thumbnails" => [%{"filepath" => stem <> ".jpg"}],
            "infojson_filename" => stem <> ".info.json",
            "requested_subtitles" => %{"en" => %{"filepath" => stem <> ".en.srt"}}
          })

        {:ok, Jason.encode!(metadata)}
    end)

    assert {:ok, saved} = MediaDownloader.download_for_media_item(item)
    final = Path.join(media, "Show/Episode")
    assert saved.media_filepath == final <> ".mp4"
    assert saved.predicted_media_filepath == saved.media_filepath
    assert saved.subtitle_filepaths == [["en", final <> ".en.srt"]]
    assert saved.thumbnail_filepath == final <> "-thumb.jpg"
    assert saved.metadata_filepath == final <> ".info.json"
    assert File.read!(saved.media_filepath) == ".mp4"
    assert File.read!(saved.metadata_filepath) == ".info.json"
    assert File.read!(final <> ".en.srt") == ".en.srt"
    refute File.exists?(final <> ".part")
    assert File.ls!(root) == []
  end

  test "respects the overwrite policy for existing media", %{media: media} do
    File.mkdir_p!(media)
    final = Path.join(media, "video.mp4")
    File.write!(final, "existing")

    for {policy, expected} <- [no_force_overwrites: "existing", force_overwrites: "new"] do
      StagedDownload.with_directory(fn dir ->
        path = Path.join(dir, "video.mp4")
        File.write!(path, "new")
        opts = [staging_directory: dir, overwrite_behaviour: policy]
        assert %{"filepath" => ^final} = StagedDownload.publish!(%{"filepath" => path}, opts)
        assert File.read!(final) == expected
      end)
    end
  end

  test "a video arriving during the copy wins, including on shares without hard links", %{media: media} do
    for mode <- [:native, :unsupported] do
      name = "#{mode}.mp4"
      final = Path.join(media, name)

      link = fn temporary, destination ->
        assert File.read!(temporary) == "second"
        File.write!(destination, "first")
        if mode == :native, do: File.ln(temporary, destination), else: {:error, :enotsup}
      end

      StagedDownload.with_directory(fn dir ->
        path = Path.join(dir, name)
        File.write!(path, "second")
        opts = [staging_directory: dir, overwrite_behaviour: :no_force_overwrites]
        assert %{"filepath" => ^final} = StagedDownload.publish!(%{"filepath" => path}, opts, link)
      end)

      assert File.read!(final) == "first"
    end

    assert Enum.sort(File.ls!(media)) == ["native.mp4", "unsupported.mp4"]
  end

  test "competing publishers on a share without hard links keep one complete video", %{media: media} do
    File.mkdir_p!(Path.join(media, "show"))
    File.ln_s!("show", Path.join(media, "alias"))
    final = Path.join(media, "show/video.mp4")
    parent = self()

    publishers =
      for payload <- ["show", "alias"] do
        Task.async(fn ->
          StagedDownload.with_directory(fn dir ->
            File.mkdir_p!(Path.join(dir, payload))
            path = Path.join([dir, payload, "video.mp4"])
            File.write!(path, payload)
            opts = [staging_directory: dir, overwrite_behaviour: :no_force_overwrites]

            StagedDownload.publish!(%{"filepath" => path}, opts, fn _, _ ->
              unless File.exists?(final) do
                send(parent, {:publishing, payload, self()})
                assert_receive :proceed, 2_000
              end

              {:error, :enotsup}
            end)
          end)
        end)
      end

    assert_receive {:publishing, winner, first}, 1_000
    refute_receive {:publishing, _, _}
    send(first, :proceed)
    for task <- publishers, do: assert(%{"filepath" => _} = Task.await(task))
    assert File.read!(final) == winner
    assert File.ls!(Path.dirname(final)) == ["video.mp4"]
  end

  test "a failed rename returns an error and removes temporary files", %{root: root, media: media} do
    File.mkdir_p!(Path.join(media, "test.mp4"))

    assert {:error, :download_failed, _} =
             StagedDownload.with_directory(fn dir ->
               path = Path.join(dir, "test.mp4")
               File.write!(path, "video")
               StagedDownload.publish!(%{"filepath" => path}, staging_directory: dir)
             end)

    assert File.ls!(media) == ["test.mp4"]
    assert File.ls!(root) == []
  end
end
