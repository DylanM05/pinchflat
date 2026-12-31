defmodule Pinchflat.Downloading.StagedDownload do
  @moduledoc """
  Give one download a private scratch directory and publish the video last.
  Indexing and path prediction always use the media directory.
  """

  alias Pinchflat.Downloading.DiskGuard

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

  def publish!(metadata, opts, link \\ &File.ln/2) do
    if directory = opts[:staging_directory] do
      source = Map.fetch!(metadata, "filepath")
      destination = relocate(source, directory, media_dir())
      File.mkdir_p!(Path.dirname(destination))

      publish_sidecars(source, destination)
      preserve = opts[:overwrite_behaviour] == :no_force_overwrites

      unless preserve and File.regular?(destination) do
        publish_file(source, destination, if(preserve, do: link))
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
  defp publish_file(source, destination, link \\ nil) do
    if DiskGuard.enabled?() do
      DiskGuard.before_copy!(destination, File.stat!(source).size)
      caller = self()

      task =
        Task.Supervisor.async_nolink(Pinchflat.YtDlp.PortSupervisor, fn ->
          try do
            DiskGuard.attach(caller)
            if Process.alive?(caller), do: copy_and_install(source, destination, link, caller)
          rescue
            error in [File.Error, File.CopyError, File.RenameError] -> {:error, error}
          end
        end)

      case Task.await(task, :infinity) do
        {:error, error} -> raise error
        result -> result
      end
    else
      copy_and_install(source, destination, link, self())
    end
  end

  defp copy_and_install(source, destination, link, caller) do
    temporary = Path.join(Path.dirname(destination), ".pinchflat-#{Ecto.UUID.generate()}.tmp")

    try do
      copy = Application.get_env(:pinchflat, :staged_copy, &File.copy!/2)
      bytes = copy.(source, temporary)

      if bytes != File.stat!(source).size or bytes != File.stat!(temporary).size do
        raise File.Error, reason: :eio, action: "verify copy", path: destination
      end

      # Two paths can alias the same file on a share. Serialize just the final
      # placement in this instance, leaving the large copies concurrent.
      install = fn ->
        if Process.alive?(caller) do
          if link, do: install_once!(temporary, destination, link), else: File.rename!(temporary, destination)
        end
      end

      :global.trans({__MODULE__, self()}, install, [node()])
    after
      File.rm(temporary)
    end
  end

  defp install_once!(temporary, destination, link) do
    case link.(temporary, destination) do
      :ok ->
        :ok

      {:error, :eexist} ->
        verify_existing!(destination)

      {:error, reason} when reason in [:enotsup, :eopnotsupp, :eperm, :enosys] ->
        # Shares without hard links rely on the local publication lock.
        case File.lstat(destination) do
          {:error, :enoent} -> File.rename!(temporary, destination)
          {:ok, _} -> verify_existing!(destination)
          {:error, error} -> raise File.Error, reason: error, action: "check", path: destination
        end

      {:error, reason} ->
        raise File.Error, reason: reason, action: "publish", path: destination
    end
  end

  defp verify_existing!(destination) do
    unless File.regular?(destination) do
      raise File.Error, reason: :eexist, action: "publish", path: destination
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
