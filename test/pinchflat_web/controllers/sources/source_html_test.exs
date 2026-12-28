defmodule PinchflatWeb.Sources.SourceHTMLTest do
  use ExUnit.Case, async: true

  alias PinchflatWeb.Sources.SourceHTML

  test "cutoff presets use local dates across missing and repeated hours" do
    zone = "America/New_York"
    spring = DateTime.new!(~D[2026-03-15], ~T[02:30:00], zone, Tzdata.TimeZoneDatabase)
    autumn = DateTime.new!(~D[2026-11-08], ~T[01:30:00], zone, Tzdata.TimeZoneDatabase)

    assert {"7 days", "2026-03-08"} in SourceHTML.cutoff_date_presets(spring)
    assert {"7 days", "2026-11-01"} in SourceHTML.cutoff_date_presets(autumn)
  end
end
