defmodule Pinchflat.DatabaseTimeoutTest do
  use ExUnit.Case

  test "uses the default timeout or a positive millisecond override" do
    previous = System.get_env("DATABASE_TIMEOUT_MS")

    on_exit(fn ->
      if previous, do: System.put_env("DATABASE_TIMEOUT_MS", previous), else: System.delete_env("DATABASE_TIMEOUT_MS")
    end)

    System.delete_env("DATABASE_TIMEOUT_MS")
    assert timeout() == 15_000

    System.put_env("DATABASE_TIMEOUT_MS", "60000")
    assert timeout() == 60_000

    for invalid <- ["", "0", "-1", "30s", "4294967296"] do
      System.put_env("DATABASE_TIMEOUT_MS", invalid)
      assert_raise ArgumentError, ~r/DATABASE_TIMEOUT_MS/, &timeout/0
    end
  end

  defp timeout do
    config = Config.Reader.read!("config/runtime.exs", env: :test)
    config[:pinchflat][Pinchflat.Repo][:timeout]
  end
end
