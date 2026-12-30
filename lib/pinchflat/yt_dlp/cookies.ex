defmodule Pinchflat.YtDlp.Cookies do
  @moduledoc false

  alias Pinchflat.YtDlp.Limiter

  @login_budget_ms 30_000
  @login_teardown_grace_ms 2_000

  def path, do: Path.join(Application.fetch_env!(:pinchflat, :extras_directory), "cookies.txt")

  # This only checks whether there is data to pass to yt-dlp. A file on
  # disk doesn't tell us whether YouTube will accept the session.
  def status do
    case File.read(path()) do
      {:ok, data} -> if has_entries?(data), do: :present, else: :empty
      {:error, :enoent} -> :missing
      {:error, _} -> :unreadable
    end
  end

  @login_cookies ~w(SID HSID SSID SAPISID __Secure-1PSID __Secure-3PSID __Secure-1PAPISID __Secure-3PAPISID)

  def check_login(opts \\ []) do
    with {:ok, data} <- File.read(path()),
         true <- has_entries?(data) do
      now = System.system_time(:second)

      data
      |> String.splitter("\n")
      |> Enum.map(&login_expiry/1)
      |> Enum.reject(&is_nil/1)
      |> case do
        [] -> :no_login
        times -> if Enum.any?(times, &(&1 == 0 or &1 > now)), do: verify_login(opts), else: :expired
      end
    else
      _ -> :unavailable
    end
  end

  defp login_expiry(line) do
    fields = line |> String.replace_prefix("#HttpOnly_", "") |> String.split("\t", parts: 7)

    with [domain, _, _, _, expiry, name, value] when name in @login_cookies <- fields,
         true <- domain in [".youtube.com", "youtube.com", "www.youtube.com"],
         true <- String.trim(value) != "",
         {time, ""} <- Integer.parse(expiry) do
      time
    else
      _ -> nil
    end
  end

  defp verify_login(opts) do
    script = Path.join(:code.priv_dir(:pinchflat), "check_youtube_login.sh")
    executable = Application.fetch_env!(:pinchflat, :yt_dlp_executable)
    jar = Path.absname(path())
    budget_ms = Keyword.get(opts, :budget_ms, @login_budget_ms)
    grace_ms = Keyword.get(opts, :teardown_grace_ms, @login_teardown_grace_ms)
    deadline = System.monotonic_time(:millisecond) + budget_ms

    args = fn run_ms ->
      timeout_s = max(1, div(run_ms, 1_000))
      [script, jar, executable, Integer.to_string(timeout_s)]
    end

    limiter_opts =
      opts
      |> Keyword.take([:limiter, :port_supervisor, :env])
      |> Keyword.merge(
        priority: :high,
        deadline: deadline,
        teardown_grace_ms: grace_ms,
        cd: Application.fetch_env!(:pinchflat, :tmpfile_directory),
        stderr_to_stdout: true
      )

    case Limiter.run(:background, "sh", args, limiter_opts) do
      {_, 0} -> :verified
      _ -> :inconclusive
    end
  rescue
    _ in [ArgumentError, ErlangError] -> :inconclusive
  end

  defp has_entries?(data) do
    data
    |> String.splitter("\n")
    |> Enum.any?(fn line ->
      case String.trim_leading(line) do
        "" -> false
        "#HttpOnly_" <> _ -> true
        "#" <> _ -> false
        _ -> true
      end
    end)
  end
end
