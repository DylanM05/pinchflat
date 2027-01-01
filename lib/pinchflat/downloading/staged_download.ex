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

    if DiskGuard.enabled?() do
      caller = self()

      {:ok, owner} =
        Task.Supervisor.start_child(Pinchflat.YtDlp.PortSupervisor, fn ->
          monitor = Process.monitor(caller)
          send(caller, {:watching, self()})

          receive do
            {:DOWN, ^monitor, :process, ^caller, _} ->
              cleanup(directory, caller)

            :finished ->
              cleanup(directory, caller)
              send(caller, {:cleaned, self()})
          end
        end)

      receive do
        {:watching, ^owner} -> :ok
      end

      try do
        File.mkdir!(directory)
        run.(directory)
      after
        send(owner, :finished)

        receive do
          {:cleaned, ^owner} -> :ok
        end
      end
    else
      File.mkdir!(directory)

      try do
        run.(directory)
      after
        File.rm_rf(directory)
      end
    end
  rescue
    error in [File.Error, File.CopyError, File.RenameError] ->
      {:error, :download_failed, Exception.message(error)}
  end

  defp cleanup(directory, caller) do
    for pid <- DiskGuard.writers(caller) do
      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _} -> :ok
      end
    end

    File.rm_rf(directory)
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
      unless DiskGuard.enabled?(), do: File.mkdir_p!(Path.dirname(destination))

      preserve = opts[:overwrite_behaviour] == :no_force_overwrites
      caller = self()

      publish = fn ->
        publish_sidecars(source, destination, caller)

        unless preserve and File.regular?(destination) do
          publish_file(source, destination, if(preserve, do: link), caller)
        end
      end

      if DiskGuard.enabled?(), do: guarded_publish(caller, Path.dirname(destination), publish), else: publish.()

      final_paths(metadata, directory)
    else
      metadata
    end
  end

  defp guarded_publish(caller, directory, publish) do
    task =
      Task.Supervisor.async_nolink(Pinchflat.YtDlp.PortSupervisor, fn ->
        try do
          prepare_destination(caller, directory)
          publish.()
          :ok
        rescue
          error in [File.Error, File.CopyError, File.RenameError] -> {:error, error}
        end
      end)

    case Task.await(task, :infinity) do
      :ok -> :ok
      {:error, error} -> raise error
    end
  end

  defp prepare_destination(caller, directory) do
    DiskGuard.attach(caller, {:output, directory})
    wait_for_space(caller)

    case File.mkdir_p(directory) do
      :ok ->
        DiskGuard.attach(caller, directory)
        wait_for_space(caller)

      {:error, :enospc} ->
        Process.sleep(1000)
        prepare_destination(caller, directory)

      {:error, reason} ->
        raise File.Error, reason: reason, action: "create directory", path: directory
    end
  end

  defp wait_for_space(caller) do
    unless Process.alive?(caller), do: exit(:normal)

    unless DiskGuard.allowed?() do
      Process.sleep(100)
      wait_for_space(caller)
    end
  end

  defp copy(source, temporary, caller) do
    File.open!(source, [:read, :binary, :raw], fn input ->
      File.open!(temporary, [:write, :binary, :raw], fn output ->
        copy_chunks(input, output, caller, 0)
      end)
    end)
  end

  defp copy_chunks(input, output, caller, bytes) do
    case :file.read(input, 1_048_576) do
      :eof ->
        bytes

      {:ok, chunk} ->
        wait_for_space(caller)

        case :file.write(output, chunk) do
          :ok -> copy_chunks(input, output, caller, bytes + byte_size(chunk))
          {:error, reason} -> raise File.Error, reason: reason, action: "write", path: "staged video"
        end

      {:error, reason} ->
        raise File.Error, reason: reason, action: "read", path: "staged video"
    end
  end

  defp place(caller, install) do
    wait_for_space(caller)

    result =
      :global.trans(
        {__MODULE__, self()},
        fn ->
          if DiskGuard.allowed?(), do: install.(), else: :paused
        end,
        [node()]
      )

    if result == :paused, do: place(caller, install), else: result
  end

  defp publish_sidecars(source, destination, caller) do
    parent = Path.dirname(source)
    stem = Path.basename(Path.rootname(source))

    for name <- File.ls!(parent),
        name != Path.basename(source),
        String.starts_with?(name, [stem <> ".", stem <> "-thumb."]),
        not String.ends_with?(name, [".part", ".ytdl", ".tmp"]) do
      publish_file(Path.join(parent, name), Path.join(Path.dirname(destination), name), nil, caller)
    end
  end

  # Cross-device moves must not expose a partial video under its final name.
  defp publish_file(source, destination, link, caller) do
    guarded = DiskGuard.enabled?()
    temporary = Path.join(Path.dirname(destination), ".pinchflat-#{Ecto.UUID.generate()}.tmp")

    try do
      bytes = if guarded, do: copy(source, temporary, caller), else: File.copy!(source, temporary)

      if bytes != File.stat!(source).size or bytes != File.stat!(temporary).size do
        raise File.Error, reason: :eio, action: "verify copy", path: destination
      end

      # Two paths can alias the same file on a share. Serialize final placement.
      install = fn ->
        if Process.alive?(caller) do
          if link, do: install_once!(temporary, destination, link), else: File.rename!(temporary, destination)
        end
      end

      if guarded, do: place(caller, install), else: :global.trans({__MODULE__, self()}, install, [node()])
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
