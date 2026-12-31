defmodule Pinchflat.Utils.CliUtils do
  @moduledoc """
  Utility methods for working with CLI executables
  """

  require Logger

  alias Pinchflat.Utils.StringUtils
  alias Pinchflat.YtDlp.Limiter

  @doc """
  Wraps a command in a shell script that will terminate
  the command if stdin is closed. Useful for stopping
  commands if the job runner is cancelled.

  Delegates to `System.cmd/3` (or `Pinchflat.YtDlp.Limiter` when a bounded
  yt-dlp pool is requested) and any options/output are passed through.

  Custom options:
    - logging_arg_override: if set, the passed value will be logged in place of
      the actual arguments passed to the command
    - redact_output: hide command output in logs without changing the returned value
    - yt_dlp_pool: optional `:download` or `:background` pool to gate through `Limiter`
    - yt_dlp_priority: optional `:high` or `:normal` priority within `:background`

  Returns {binary(), integer()}
  """
  def wrap_cmd(command, args, passthrough_opts \\ [], opts \\ []) do
    command_opts = set_command_opts() ++ passthrough_opts

    Logger.debug(fn -> "[command_wrapper]: #{command} called with: #{log_args(args, opts)}" end)

    {output, status} = execute_wrapped(command, args, command_opts, opts)
    log_cmd_result(command, args, opts, status, if(opts[:redact_output], do: "[redacted]", else: output))

    {output, status}
  end

  defp execute_wrapped(command, args, command_opts, opts) do
    pool = opts[:yt_dlp_pool]

    if (pool && Limiter.limit(pool)) || (pool == :download and Pinchflat.Downloading.DiskGuard.enabled?()) do
      limiter_opts = Keyword.put(command_opts, :priority, Keyword.get(opts, :yt_dlp_priority, :normal))
      Limiter.run(pool, command, args, Keyword.put(limiter_opts, :write_paths, opts[:write_paths]))
    else
      wrapper_command = Path.join(:code.priv_dir(:pinchflat), "cmd_wrapper.sh")
      System.cmd(wrapper_command, [command | args], command_opts)
    end
  end

  @doc """
  Parses a list of command options into a list of strings suitable for passing to
  `System.cmd/3`.

  We want to satisfy the following behaviours:
    1. If the key is an atom, convert it to a string and convert it to kebab case (for convenience)
    2. If the key is a string, assume we want it as-is and don't convert it
    3. If the key is accompanied by a value, append the value to the list
    4. If the key is not accompanied by a value, assume it's a flag and PREpend it to the list

  Returns [binary()]
  """
  def parse_options(command_opts) do
    command_opts
    |> List.wrap()
    |> Enum.reduce([], &parse_option/2)
  end

  defp parse_option({k, v}, acc) when is_atom(k) do
    stringified_key = StringUtils.to_kebab_case(Atom.to_string(k))

    parse_option({"--#{stringified_key}", v}, acc)
  end

  defp parse_option({k, v}, acc) when is_binary(k) do
    acc ++ [k, to_string(v)]
  end

  defp parse_option(arg, acc) when is_atom(arg) do
    stringified_arg =
      arg
      |> Atom.to_string()
      |> StringUtils.to_kebab_case()

    parse_option("--#{stringified_arg}", acc)
  end

  defp parse_option(arg, acc) when is_binary(arg) do
    acc ++ [arg]
  end

  defp log_args(args, opts) do
    Keyword.get_lazy(opts, :logging_arg_override, fn -> Enum.join(args, " ") end)
  end

  defp log_cmd_result(command, args, opts, status, output) do
    log_level = if status == 0, do: :debug, else: :error

    Logger.log(log_level, fn ->
      "[command_wrapper]: #{command} called with: #{log_args(args, opts)} exited: #{status} with: #{output}"
    end)
  end

  defp set_command_opts do
    # This resolves an issue where yt-dlp would attempt to write to a read-only directory
    # if you scanned a new video with `--windows-filenames` enabled. Hopefully can be removed
    # in the future.
    [
      cd: Application.get_env(:pinchflat, :tmpfile_directory)
    ]
  end
end
