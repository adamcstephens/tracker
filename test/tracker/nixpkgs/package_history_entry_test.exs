defmodule Tracker.Nixpkgs.PackageHistoryEntryTest do
  use Tracker.DataCase, async: true

  alias Tracker.Fixtures
  alias Tracker.Nixpkgs.PackageHistoryEntry

  setup do
    channel = Fixtures.channel!()
    package = Fixtures.package!("history-omp")
    actor = Fixtures.register_user!()

    revisions =
      for day <- 1..6 do
        Fixtures.channel_revision!(channel, %{
          revision: String.duplicate(Integer.to_string(day), 40),
          released_at: DateTime.add(~U[2026-01-01 00:00:00Z], day, :day)
        })
      end

    [first, metadata, update, removal, readd, unchanged] = revisions

    Fixtures.apply_package_revision!(first, [
      {package, %{version: "19.3.3", description: "old", position: "pkgs/omp.nix:1"}}
    ])

    Fixtures.apply_package_revision!(metadata, [
      {package, %{version: "19.3.3", description: "new", position: "pkgs/omp.nix:2"}}
    ])

    Fixtures.apply_package_revision!(update, [{package, "19.4.0"}])
    Fixtures.remove_package!(removal, package)
    Fixtures.apply_package_revision!(readd, [{package, "19.4.0"}])
    Fixtures.apply_package_revision!(unchanged, [{package, "19.4.0"}])

    %{channel: channel, package: package, actor: actor, revisions: revisions}
  end

  test "version history includes historical versions, removal and same-version readdition",
       context do
    page = history!(context)

    assert Enum.map(page.results, &{&1.event, &1.version}) == [
             {:added, "19.4.0"},
             {:removed, "19.4.0"},
             {:version_changed, "19.4.0"},
             {:added, "19.3.3"}
           ]

    assert Enum.map(page.results, & &1.revision) ==
             Enum.map([5, 4, 3, 1], &String.duplicate(Integer.to_string(&1), 40))

    assert Enum.at(page.results, 2).previous_version == "19.3.3"
    assert List.last(page.results).position == "pkgs/omp.nix:1"
    refute page.more?
  end

  test "metadata includes changed metadata without duplicating unchanged revisions", context do
    page = history!(context, %{detail: :metadata})
    assert length(page.results) == 5
    entry = Enum.find(page.results, &(&1.event == :metadata_changed))
    assert entry.version == "19.3.3"
    assert entry.description == "new"
    assert entry.position == "pkgs/omp.nix:2"
    assert entry.revision == String.duplicate("2", 40)
  end

  test "offset pagination is bounded and deterministic", context do
    first = history!(context, %{}, page: [limit: 2])
    second = history!(context, %{}, page: [limit: 2, offset: 2])
    assert first.more?
    refute second.more?
    assert first.results ++ second.results == history!(context).results
    assert history!(context).limit == 50
    assert history!(context, %{}, page: [limit: 101]).limit == 100
    assert history!(context, %{}, page: [offset: 100]).results == []
  end

  test "unknown package and channel return not found", context do
    assert {:error, %Ash.Error.Invalid{}} = history(context, %{package: "missing"})
    assert {:error, %Ash.Error.Invalid{}} = history(context, %{channel: "missing"})
  end

  test "unknown detail is rejected and unauthenticated reads are forbidden", context do
    assert {:error, %Ash.Error.Invalid{}} = history(context, %{detail: "invalid"})
    assert {:error, %Ash.Error.Forbidden{}} = history(%{context | actor: nil})
  end

  test "admin actors can read history", context do
    actor = %{context.actor | roles: [:admin]}
    assert length(history!(%{context | actor: actor}).results) == 4
  end

  test "existing package with no observations in channel has empty history", context do
    channel = Fixtures.channel!()
    assert history!(context, %{channel: channel.name}).results == []
  end

  test "another channel does not leak into the selected channel", context do
    channel = Fixtures.channel!()
    revision = Fixtures.channel_revision!(channel)
    Fixtures.apply_package_revision!(revision, [{context.package, "99.0"}])
    refute Enum.any?(history!(context).results, &(&1.version == "99.0"))
  end

  defp history(context, arguments \\ %{}, options \\ []) do
    PackageHistoryEntry.get_package_history(
      Map.merge(%{package: context.package.attribute, channel: context.channel.name}, arguments),
      Keyword.put(options, :actor, context.actor)
    )
  end

  defp history!(context, arguments \\ %{}, options \\ []) do
    {:ok, page} = history(context, arguments, options)
    page
  end
end
