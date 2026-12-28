defmodule Pinchflat.BuildTest do
  use ExUnit.Case, async: true

  alias Pinchflat.Build

  test "diagnostics include the short commit for CI builds" do
    revision = Build.revision(String.duplicate("0123456789", 4))
    assert revision == "0123456"
    assert Build.version(revision) == "#{Application.spec(:pinchflat, :vsn)} (0123456)"
  end

  test "local builds and invalid revisions show only the version" do
    assert is_nil(Build.revision(""))
    assert is_nil(Build.revision("not-a-commit"))
    assert Build.version(nil) == to_string(Application.spec(:pinchflat, :vsn))
  end
end
