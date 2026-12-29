defmodule Pinchflat.Downloading.EmbeddedThumbnail do
  @moduledoc false

  alias Pinchflat.Metadata.MetadataFileHelpers

  # Use only the successful attempt's own file, including when staged.
  def source(%{"__real_download" => true, "filepath" => path}, options) when is_binary(path) do
    if :embed_thumbnail in options and :write_thumbnail not in options and
         not Enum.any?(options, &match?({:config_locations, _}, &1)) and
         no_implicit_config?(Application.fetch_env!(:pinchflat, :tmpfile_directory)) do
      path
    end
  end

  def source(_, _), do: nil

  def copy_for(_media, nil), do: nil

  def copy_for(media, path) do
    root = Application.fetch_env!(:pinchflat, :tmpfile_directory)
    directory = Path.join(root, Ecto.UUID.generate())

    if File.regular?(path) and File.mkdir(directory) == :ok do
      try do
        output = Path.join(directory, "cover.jpg")
        if extract(path, output), do: MetadataFileHelpers.copy_thumbnail_for(media, output)
      after
        File.rm_rf(directory)
      end
    end
  end

  # Select video streams, then exclude ordinary video. Copy the attached
  # picture without decoding or encoding frames. Failure just skips reuse.
  defp extract(path, output) do
    input =
      ~w(-nostdin -loglevel quiet -protocol_whitelist file -format_whitelist mov,mp4,m4a,3gp,3g2,mj2,mp3,matroska,webm,flac,ogg)

    copy = ~w(-map 0:v -map -0:V? -c copy -frames:v 1 -f image2 -update 1 -n)
    args = ~w(-k 1s 5s ffmpeg) ++ input ++ ["-i", path] ++ copy ++ [output]
    match?({_, 0}, System.cmd("timeout", args, stderr_to_stdout: true))
  rescue
    _ in [ArgumentError, ErlangError] -> false
  end

  defp no_implicit_config?(root) do
    home = System.get_env("HOME") || System.user_home()
    executable = Application.get_env(:pinchflat, :yt_dlp_executable)

    if home && executable && :os.type() == {:unix, :linux} do
      xdg = System.get_env("XDG_CONFIG_HOME")
      dirs = Enum.reject([Path.join(home, ".config"), xdg, System.get_env("appdata"), "/etc"], &(&1 in [nil, ""]))

      paths =
        for dir <- dirs, name <- ["yt-dlp.conf", "yt-dlp/config", "yt-dlp/config.txt"], do: Path.join(dir, name)

      portable = Path.join(Path.dirname(executable), "yt-dlp.conf")
      user = Enum.map(["yt-dlp.conf", "yt-dlp.conf.txt", ".yt-dlp/config", ".yt-dlp/config.txt"], &Path.join(home, &1))
      Enum.all?([portable, Path.join(root, "yt-dlp.conf") | user ++ paths], &(File.stat(&1) == {:error, :enoent}))
    else
      false
    end
  end
end
