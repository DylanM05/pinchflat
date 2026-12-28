defmodule Pinchflat.Downloading.ProgressTest do
  use ExUnit.Case, async: true

  alias Pinchflat.Downloading.Progress

  test "streams partial and batched yt-dlp lines without losing diagnostics" do
    Progress.track(111, fn ->
      {state, collect} = Collectable.into(%Progress{})
      state = collect.(state, {:cont, "Warning\nPF:{\"status\":\"down"})
      assert Progress.get(111) == nil

      sample = "loading\",\"downloaded_bytes\":4,\"total_bytes_estimate\":10.1,\"eta\":\"NA\"}\nPF:bad\n"
      state = collect.(state, {:cont, sample})
      assert %{status: :downloading, downloaded: 4, total: 10, eta: nil} = Progress.get(111)
      assert Progress.get(112) == nil

      state = collect.(state, {:cont, "PF:{\"status\":\"finished\",\"downloaded_bytes\":10}\nERROR: retry"})
      assert Progress.get(111).status == :finished
      assert collect.(state, :done) == "Warning\nERROR: retry"
    end)

    assert Progress.get(111) == nil
  end
end
