defmodule Pinchflat.SecretKeyBaseTest do
  use ExUnit.Case, async: true

  alias Pinchflat.SecretKeyBase

  @moduletag :tmp_dir

  test "reuses the same key on restart and separates installations", %{tmp_dir: dir} do
    key = SecretKeyBase.resolve(nil, "selfhosted", dir)
    assert byte_size(key) == 64
    assert SecretKeyBase.resolve(nil, "selfhosted", dir) == key
    refute SecretKeyBase.resolve(nil, "selfhosted", Path.join(dir, "other")) == key

    if match?({:unix, _}, :os.type()) do
      assert Bitwise.band(File.stat!(Path.join(dir, ".secret_key_base")).mode, 0o777) == 0o600
    end
  end

  test "an explicit key takes precedence without touching disk", %{tmp_dir: dir} do
    key = String.duplicate("a", 64)
    assert SecretKeyBase.resolve(key, "selfhosted", dir) == key
    assert File.ls!(dir) == []
  end

  test "rejects missing or truncated secrets without replacing them", %{tmp_dir: dir} do
    path = Path.join(dir, ".secret_key_base")
    File.write!(path, "truncated")
    assert_raise RuntimeError, fn -> SecretKeyBase.resolve(nil, "selfhosted", dir) end
    assert File.read!(path) == "truncated"
    assert_raise RuntimeError, fn -> SecretKeyBase.resolve(nil, nil, dir) end
    assert_raise RuntimeError, fn -> SecretKeyBase.resolve("", "selfhosted", dir) end
  end
end
