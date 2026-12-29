defmodule Pinchflat.Downloading.EmbeddedThumbnail do
  @moduledoc false

  # Embedding already downloads and converts the image. Keep it just long
  # enough to populate the metadata cache, outside the published files.
  def with_directory(options, repair, run) do
    if !repair and :embed_thumbnail in options and :write_thumbnail not in options and
         not Enum.any?(options, &match?({:config_locations, _}, &1)) do
      with_private_output(run)
    else
      run.(nil)
    end
  end

  defp with_private_output(run) do
    root = Application.fetch_env!(:pinchflat, :tmpfile_directory)
    directory = Path.join(root, Ecto.UUID.generate())

    if no_implicit_config?(root) and File.mkdir(directory) == :ok do
      try do
        run.(directory)
      after
        File.rm_rf(directory)
      end
    else
      run.(nil)
    end
  end

  def output_options(options, nil, _cookies), do: options

  def output_options(options, directory, cookies) do
    stem = String.replace(stem(directory, cookies), "%", "%%")
    options ++ [:write_thumbnail, output: "thumbnail:#{stem}.%(ext)s"]
  end

  def path(nil, _cookies), do: nil
  def path(directory, cookies), do: stem(directory, cookies) <> ".jpg"

  # Never pick up a partial image from the anonymous attempt on a cookie retry.
  defp stem(directory, cookies), do: Path.join(directory, if(cookies, do: "authenticated", else: "anonymous"))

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
