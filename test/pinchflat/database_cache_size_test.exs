defmodule Pinchflat.DatabaseCacheSizeTest do
  use ExUnit.Case

  @key "DATABASE_CACHE_SIZE_KIB"

  setup do
    previous = System.get_env(@key)
    on_exit(fn -> if previous, do: System.put_env(@key, previous), else: System.delete_env(@key) end)
  end

  test "leaves the adapter default in place unless a KiB target is set" do
    System.delete_env(@key)
    assert is_nil(cache_size())

    System.put_env(@key, "16000")
    assert cache_size() == -16_000
  end

  test "rejects invalid cache sizes at startup" do
    for invalid <- ["", "0", "-1", "16000 ", "1.5", "16MB", "2147483648"] do
      System.put_env(@key, invalid)
      assert_raise ArgumentError, ~r/DATABASE_CACHE_SIZE_KIB/, &cache_size/0
    end
  end

  defp cache_size do
    config = Config.Reader.read!("config/runtime.exs", env: :test)
    config[:pinchflat][Pinchflat.Repo][:cache_size]
  end
end
