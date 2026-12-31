defmodule Pinchflat.YtDlp.CommandRunner do
  @moduledoc """
  Runs yt-dlp commands using the `System.cmd/3` function
  """

  require Logger

  alias Pinchflat.Settings
  alias Pinchflat.Downloading.Progress
  alias Pinchflat.Utils.CliUtils
  alias Pinchflat.Utils.NumberUtils
  alias Pinchflat.YtDlp.Cookies
  alias Pinchflat.YtDlp.YtDlpCommandRunner
  alias Pinchflat.Utils.FilesystemUtils, as: FSUtils

  @behaviour YtDlpCommandRunner

  @doc """
  Runs a yt-dlp command and returns the string output. Saves the output to
  a file and then returns its contents because yt-dlp will return warnings
  to stdout even if the command is successful, but these will break JSON parsing.

  Additional Opts:
    - :output_filepath - the path to save the output to. If not provided, a temporary
      file will be created. Callers own any path they supply.
    - :stream_output - return a lazy line stream over the output file instead of reading it all at once.
      The caller is responsible for removing the file after consuming the stream.
    - :use_cookies - if true, will add a cookie file to the command options. Will not
      attach a cookie file if the user hasn't set one up.
    - :skip_sleep_interval - if true, will not add the sleep interval options to the command.
      Usually only used for commands that would be UI-blocking

  Returns {:ok, binary() | File.Stream.t()} | {:error, output, status}.
  """
  @impl YtDlpCommandRunner
  def run(url, action_name, command_opts, output_template, addl_opts \\ []) do
    Logger.debug("Running yt-dlp command for action: #{action_name}")

    into = if action_name == :download, do: %Progress{}, else: ""

    with_output_file(addl_opts[:output_filepath], fn output_filepath ->
      run_to_file(url, action_name, command_opts, output_template, addl_opts, output_filepath, into)
    end)
  end

  @doc false
  def pool_and_priority(action_name, addl_opts \\ []) do
    cond do
      action_name in [:download, :get_downloadable_status, :download_thumbnail] ->
        {:download, :normal}

      action_name == :get_source_details and Keyword.get(addl_opts, :skip_sleep_interval, false) ->
        {:background, :high}

      true ->
        {:background, :normal}
    end
  end

  defp run_to_file(url, action_name, command_opts, output_template, addl_opts, output_filepath, into) do
    print_to_file_opts = [{:print_to_file, output_template}, output_filepath]
    settings = Settings.record()

    user_configured_opts =
      cookie_file_options(addl_opts) ++ rate_limit_options(settings, addl_opts) ++ misc_options(settings)

    # These must stay in exactly this order, hence why I'm giving it its own variable.
    all_opts = command_opts ++ print_to_file_opts ++ user_configured_opts ++ global_options()
    formatted_command_opts = [url] ++ CliUtils.parse_options(all_opts)
    {pool, priority} = pool_and_priority(action_name, addl_opts)

    paths =
      if pool == :download and Pinchflat.Downloading.DiskGuard.enabled?() do
        outputs =
          for {:output, path} when is_binary(path) <- command_opts, do: String.replace_prefix(path, "thumbnail:", "")

        Pinchflat.Downloading.DiskGuard.output_directories([addl_opts[:predicted_path] | outputs])
      end

    case run_command(pool, priority, formatted_command_opts, [stderr_to_stdout: true, into: into], paths) do
      # yt-dlp exit codes:
      #   0 = Everything is successful
      #   100 = yt-dlp must restart for update to complete
      #   101 = Download cancelled by --max-downloads etc
      #     2 = Error in user-provided options
      #     1 = Any other error
      {_, status} when status in [0, 101] ->
        if Keyword.get(addl_opts, :stream_output, false) do
          {:ok, File.stream!(output_filepath)}
        else
          File.read(output_filepath)
        end

      {output, status} ->
        {:error, output, status}
    end
  end

  @doc """
  Returns the version of yt-dlp as a string

  Returns {:ok, binary()} | {:error, binary()}
  """
  @impl YtDlpCommandRunner
  def version do
    command = backend_executable()

    case CliUtils.wrap_cmd(command, ["--version"]) do
      {output, 0} ->
        {:ok, String.trim(output)}

      {output, _} ->
        {:error, output}
    end
  end

  @doc """
  Updates yt-dlp to the latest version

  Returns {:ok, binary()} | {:error, binary()}
  """
  @impl YtDlpCommandRunner
  def update do
    case run_command(:background, :high, ["--update"], []) do
      {output, 0} ->
        {:ok, String.trim(output)}

      {output, _} ->
        {:error, output}
    end
  end

  defp run_command(pool, priority, args, passthrough_opts, paths \\ nil) do
    opts = [yt_dlp_pool: pool, yt_dlp_priority: priority]

    CliUtils.wrap_cmd(
      backend_executable(),
      args,
      passthrough_opts,
      if(paths, do: Keyword.put(opts, :write_paths, paths), else: opts)
    )
  end

  defp with_output_file(nil, run) do
    path = FSUtils.generate_metadata_tmpfile(:json)

    try do
      run.(path)
    catch
      kind, reason ->
        File.rm(path)
        :erlang.raise(kind, reason, __STACKTRACE__)
    else
      {:ok, %File.Stream{}} = stream ->
        stream

      result ->
        File.rm(path)
        result
    end
  end

  defp with_output_file(path, run), do: run.(path)

  defp global_options do
    [
      :windows_filenames,
      :quiet,
      cache_dir: Path.join(Application.get_env(:pinchflat, :tmpfile_directory), "yt-dlp-cache")
    ]
  end

  defp cookie_file_options(addl_opts) do
    if Keyword.get(addl_opts, :use_cookies) && Cookies.status() == :present do
      [cookies: Cookies.path()]
    else
      []
    end
  end

  defp rate_limit_options(settings, addl_opts) do
    throughput_limit = settings.download_throughput_limit
    throughput_option = if throughput_limit, do: [limit_rate: throughput_limit], else: []

    throughput_option ++ sleep_interval_opts(settings.extractor_sleep_interval_seconds, addl_opts)
  end

  defp sleep_interval_opts(sleep_interval, addl_opts) do
    if sleep_interval <= 0 || Keyword.get(addl_opts, :skip_sleep_interval) do
      []
    else
      [
        sleep_requests: NumberUtils.add_jitter(sleep_interval),
        sleep_interval: NumberUtils.add_jitter(sleep_interval),
        sleep_subtitles: NumberUtils.add_jitter(sleep_interval)
      ]
    end
  end

  defp misc_options(settings) do
    if settings.restrict_filenames, do: [:restrict_filenames], else: []
  end

  defp backend_executable do
    Application.get_env(:pinchflat, :yt_dlp_executable)
  end
end
