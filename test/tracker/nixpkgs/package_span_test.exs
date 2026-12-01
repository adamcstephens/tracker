defmodule Tracker.Nixpkgs.PackageSpanTest do
  use Tracker.DataCase, async: true

  alias Tracker.Fixtures
  alias Tracker.Nixpkgs.PackageSpan

  test "package spans are configured for more frequent automatic analysis" do
    %{rows: [[options]]} =
      Tracker.Repo.query!(
        "SELECT reloptions FROM pg_class WHERE oid = 'public.package_spans'::regclass"
      )

    assert "autovacuum_analyze_scale_factor=0.01" in options
  end

  test "problem structs round trip through persisted spans with exact text" do
    channel = Fixtures.channel!()
    revision = Fixtures.channel_revision!(channel)
    package = Fixtures.package!()

    problem =
      struct!(Tracker.Nixpkgs.Problem,
        id: "  identifier ",
        kind: "future kind",
        message: "  Preserve whitespace\n",
        urls: [" https://example.test/detail "]
      )

    Fixtures.apply_package_revision!(revision, [{package, %{version: "1", problems: [problem]}}])
    [stored] = PackageSpan.current_for_packages!(channel.id, [package.id])
    assert stored.problems == [problem]

    assert Tracker.Nixpkgs.SpanEngine.reconstruct(
             PackageSpan.spec(),
             channel.id,
             revision.released_at
           )[
             [package.id]
           ].problems == [problem]
  end

  describe "for_packages" do
    test "returns all spans for the packages in one channel" do
      chan = Fixtures.channel!()
      other_chan = Fixtures.channel!()
      rev1 = Fixtures.channel_revision!(chan, %{released_at: ~U[2026-06-01 10:00:00Z]})
      rev2 = Fixtures.channel_revision!(chan, %{released_at: ~U[2026-06-15 10:00:00Z]})
      pkg = Fixtures.package!()
      excluded = Fixtures.package!()

      Fixtures.apply_package_revision!(rev1, [{pkg, "1.0"}, {excluded, "1.0"}])
      Fixtures.apply_package_revision!(rev2, [{pkg, "2.0"}])
      Fixtures.apply_package_revision!(Fixtures.channel_revision!(other_chan), [{pkg, "9.9"}])

      spans = PackageSpan.for_packages!(chan.id, [pkg.id])

      assert spans |> Enum.map(& &1.version) |> Enum.sort() == ["1.0", "2.0"]
      assert Enum.all?(spans, &(&1.channel_id == chan.id and &1.package_id == pkg.id))
    end
  end

  describe "current_for_package_in_channels" do
    test "returns only open spans for the package in the supplied channels" do
      chan = Fixtures.channel!()
      other_chan = Fixtures.channel!()
      excluded_chan = Fixtures.channel!()
      rev1 = Fixtures.channel_revision!(chan, %{released_at: ~U[2026-06-01 10:00:00Z]})
      rev2 = Fixtures.channel_revision!(chan, %{released_at: ~U[2026-06-15 10:00:00Z]})
      pkg = Fixtures.package!()
      excluded = Fixtures.package!()

      Fixtures.apply_package_revision!(rev1, [{pkg, "1.0"}])
      Fixtures.apply_package_revision!(rev2, [{pkg, "2.0"}])
      Fixtures.apply_package_revision!(Fixtures.channel_revision!(other_chan), [{pkg, "9.9"}])

      Fixtures.apply_package_revision!(Fixtures.channel_revision!(excluded_chan), [
        {pkg, "8.8"},
        {excluded, "7.7"}
      ])

      spans = PackageSpan.current_for_package_in_channels!(pkg.id, [chan.id, other_chan.id])

      assert spans |> Enum.map(&{&1.channel_id, &1.version}) |> Enum.sort() ==
               Enum.sort([{chan.id, "2.0"}, {other_chan.id, "9.9"}])
    end
  end
end
