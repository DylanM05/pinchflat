defmodule Pinchflat.Downloading.StagedDownload do
  @moduledoc """
  Give one download a private scratch directory and publish the video last.
  Indexing and path prediction always use the media directory.
  """

  def with_directory(run) do
    case Application.get_env(:pinchflat, :temp_download_directory) do
      nil -> run.(nil)
      root -> stage(root, run)
    end
  end

  defp stage(root, run) do
    directory = Path.join(root, "pinchflat-#{Ecto.UUID.generate()}")
    File.mkdir_p!(root)
    File.mkdir!(directory)

    try do
      run.(directory)
    after
      File.rm_rf(directory)
    end
  rescue
    error in [File.Error, File.CopyError, File.RenameError] ->
      {:error, :download_failed, Exception.message(error)}
  end

  def output_options(options, nil), do: options

  def output_options(options, directory) do
    Enum.map(options, fn
      {:output, "thumbnail:" <> path} -> {:output, "thumbnail:" <> relocate(path, media_dir(), directory)}
      {:output, path} -> {:output, relocate(path, media_dir(), directory)}
      option -> option
    end)
  end

  def publish!(metadata, opts) do
    if directory = opts[:staging_directory] do
      source = Map.fetch!(metadata, "filepath")
      destination = relocate(source, directory, media_dir())
      File.mkdir_p!(Path.dirname(destination))

      publish_sidecars(source, destination)

      unless opts[:overwrite_behaviour] == :no_force_overwrites and File.regular?(destination) do
        publish_file(source, destination)
      end

      final_paths(metadata, directory)
    else
      metadata
    end
  end

  defp publish_sidecars(source, destination) do
    parent = Path.dirname(source)
    stem = Path.basename(Path.rootname(source))

    for name <- File.ls!(parent),
        name != Path.basename(source),
        String.starts_with?(name, [stem <> ".", stem <> "-thumb."]),
        not String.ends_with?(name, [".part", ".ytdl", ".tmp"]) do
      publish_file(Path.join(parent, name), Path.join(Path.dirname(destination), name))
    end
  end

  # Cross-device moves must not expose a partial video under its final name.
  defp publish_file(source, destination) do
    temporary = Path.join(Path.dirname(destination), ".pinchflat-#{Ecto.UUID.generate()}.tmp")

    try do
      bytes = File.copy!(source, temporary)

      if bytes != File.stat!(source).size or bytes != File.stat!(temporary).size do
        raise File.Error, reason: :eio, action: "verify copy", path: destination
      end

      File.rename!(temporary, destination)
    after
      File.rm(temporary)
    end
  end

  defp final_paths(map, directory) when is_map(map) do
    Map.new(map, fn {key, value} -> {key, final_paths(value, directory)} end)
  end

  defp final_paths(list, directory) when is_list(list), do: Enum.map(list, &final_paths(&1, directory))

  defp final_paths(value, directory) when is_binary(value) do
    String.replace_prefix(value, directory <> "/", media_dir() <> "/")
  end

  defp final_paths(value, _directory), do: value

  defp relocate(path, from, to) do
    relative = Path.relative_to(path, from)

    if Path.type(relative) != :relative or ".." in Path.split(relative) do
      raise File.Error, reason: :einval, action: "stage download", path: path
    end

    Path.join(to, relative)
  end

  defp media_dir, do: Application.fetch_env!(:pinchflat, :media_directory)
end
