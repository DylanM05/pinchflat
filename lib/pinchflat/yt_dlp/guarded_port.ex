defmodule Pinchflat.YtDlp.GuardedPort do
  @moduledoc false
  alias Pinchflat.Downloading.DiskGuard
  require Logger

  def run(caller, monitor, ref, spec, args, ms) do
    script = Path.expand("guarded_download.py", :code.priv_dir(:pinchflat))
    mode = if spec.stderr_to_stdout, do: "merge", else: "inherit"

    port =
      Port.open({:spawn_executable, System.find_executable("python3")}, [
        :binary,
        :exit_status,
        :use_stdio,
        packet: 4,
        cd: spec.cd,
        env: spec.env,
        args: [script, mode, spec.command | args]
      ])

    if is_integer(ms), do: Process.send_after(self(), :run_timeout, ms)
    loop(port, caller, monitor, ref, %{sent: -1, ack: -1, forking: false, done: false, cancel: nil})
  end

  defp loop(port, caller, monitor, ref, state) do
    receive do
      {^port, {:data, "F"}} when is_nil(state.cancel) ->
        command(port, "F")
        loop(port, caller, monitor, ref, %{state | forking: true})

      {^port, {:data, "R"}} ->
        send(self(), :poll)
        loop(port, caller, monitor, ref, state)

      :poll when is_nil(state.cancel) and not state.done ->
        {generation, deadline} = DiskGuard.lease()
        seq = generation * 2 + if(deadline == 0, do: 1, else: 0)
        if seq > state.sent or state.ack < seq, do: command(port, "#{seq} #{deadline}")
        Process.send_after(self(), :poll, 150)
        loop(port, caller, monitor, ref, %{state | sent: seq})

      {^port, {:data, <<"A", seq::binary>>}} ->
        loop(port, caller, monitor, ref, %{state | ack: String.to_integer(seq)})

      {^port, {:data, <<"D", chunk::binary>>}} ->
        unless state.cancel, do: send(caller, {ref, {:data, chunk}})
        loop(port, caller, monitor, ref, state)

      {^port, {:data, "X"}} ->
        loop(port, caller, monitor, ref, %{state | done: true})

      {^port, {:exit_status, status}} ->
        if state.forking and not state.done do
          Logger.error("Download controller exited without confirming cleanup. Holding slot until restart.")
          Process.sleep(:infinity)
        end

        send(caller, {ref, if(state.cancel, do: :timeout, else: {:exit_status, status})})

      {:DOWN, ^monitor, :process, ^caller, _} ->
        command(port, "\n")
        loop(port, caller, monitor, ref, %{state | cancel: :down})

      :run_timeout ->
        command(port, "\n")
        loop(port, caller, monitor, ref, %{state | cancel: :timeout})
    end
  end

  defp command(port, data) do
    Port.command(port, data)
  rescue
    ArgumentError -> :closed
  end
end
