defmodule Tracker.DevSeed.UpstreamTest do
  use Tracker.DataCase, async: false

  alias Tracker.DevSeed.Upstream

  alias Tracker.Nixpkgs.{
    BackportLink,
    Channel,
    ChannelRevision,
    Change,
    Maintainer,
    OptionFileSpan,
    OptionPackageSpan,
    OptionSpan,
    Package,
    PackageHistory,
    PackageSpan,
    RevisionComparison,
    Release,
    UpdateLogPage,
    Team
  }

  test "offline upstream scenarios populate actual paginated query scopes and chronological histories" do
    context = Upstream.seed!()

    assert Enum.map(context.channels, & &1.hydra_build_failed?) == [false, true, nil]

    for channel <- context.channels do
      revisions = Enum.filter(context.revisions, &(&1.channel_id == channel.id))
      assert length(revisions) == 20

      assert Enum.map(revisions, & &1.released_at) ==
               Enum.sort(Enum.map(revisions, & &1.released_at), DateTime)

      assert hd(revisions).previous_channel_revision_id == nil

      for [previous, current] <- Enum.chunk_every(revisions, 2, 1, :discard) do
        assert current.previous_channel_revision_id == previous.id
      end

      first = ChannelRevision.list_by_channel!(channel.id, page: [limit: 15, offset: 0])
      second = ChannelRevision.list_by_channel!(channel.id, page: [limit: 15, offset: 15])
      assert length(first.results) == 15
      assert length(second.results) == 5

      assert_page(
        Package.list!(nil, channel.id, page: [offset: 0]),
        Package.list!(nil, channel.id, page: [offset: 15])
      )

      latest = List.last(revisions)
      previous = Enum.at(revisions, -2)

      assert_page(
        OptionSpan.list_by_channel!(channel.id, latest.released_at, "demo", "",
          page: [offset: 0]
        ),
        OptionSpan.list_by_channel!(channel.id, latest.released_at, "demo", "",
          page: [offset: 15]
        )
      )

      for compare <- [&RevisionComparison.packages/3, &RevisionComparison.options/3] do
        first = compare.(previous, latest, page: 1, change: "changed")
        second = compare.(previous, latest, page: 2, change: "changed")
        assert length(first.results) == 15
        assert length(second.results) >= 5
        assert first.count == second.count
      end

      package = hd(context.packages)

      {first, count} =
        PackageHistory.version_changes_by_package(package.id, channel_id: channel.id, limit: 15)

      {second, ^count} =
        PackageHistory.version_changes_by_package(package.id,
          channel_id: channel.id,
          limit: 15,
          offset: 15
        )

      assert length(first) == 15
      assert length(second) == 5
      assert latest.package_summary.counts.changed >= 20
      assert latest.option_summary.counts.changed >= 20

      assert Enum.all?(latest.hydra_package_attributes, fn attribute ->
               Enum.any?(context.packages, &(&1.attribute == attribute))
             end)
    end

    assert_page(
      Maintainer.list!(nil, page: [offset: 0]),
      Maintainer.list!(nil, page: [offset: 15])
    )

    assert_page(Team.list!(nil, page: [offset: 0]), Team.list!(nil, page: [offset: 15]))

    assert_page(
      Change.list!(nil, nil, nil, page: [offset: 0]),
      Change.list!(nil, nil, nil, page: [offset: 15])
    )

    assert_page(
      Change.list!("demo", "master", "nixos-unstable", page: [offset: 0]),
      Change.list!("demo", "master", "nixos-unstable", page: [offset: 15])
    )

    assert_page(
      Package.list!("demo", hd(context.channels).id, page: [offset: 0]),
      Package.list!("demo", hd(context.channels).id, page: [offset: 15])
    )

    maintainer = Maintainer.get_by_github!("demo-maintainer-01")
    team = Team.get_by_short_name!("demo-team-01")
    change = Enum.find(context.changes, &(&1.number == 9_000_001))

    assert_page(
      Package.by_maintainer!(maintainer.id, nil, nil, page: [offset: 0]),
      Package.by_maintainer!(maintainer.id, nil, nil, page: [offset: 15])
    )

    assert_page(
      Package.by_team!(team.id, nil, nil, page: [offset: 0]),
      Package.by_team!(team.id, nil, nil, page: [offset: 15])
    )

    assert_page(
      Package.by_change!(change.id, nil, page: [offset: 0]),
      Package.by_change!(change.id, nil, page: [offset: 15])
    )

    channel = hd(context.channels)
    revisions = Enum.filter(context.revisions, &(&1.channel_id == channel.id))
    unchanged = Package.get_by_attribute!("hello")
    assert [_] = PackageSpan.by_package!(unchanged.id, channel.id)
    returning = Package.get_by_attribute!("demo.returning")
    assert length(PackageSpan.by_package!(returning.id, channel.id)) == 2

    assert [] ==
             PackageSpan.at_for_packages!(channel.id, Enum.at(revisions, 5).released_at, [
               returning.id
             ])

    assert [_] =
             PackageSpan.at_for_packages!(channel.id, Enum.at(revisions, 8).released_at, [
               returning.id
             ])

    assert is_nil(
             OptionSpan.get_by_name_at!(
               channel.id,
               Enum.at(revisions, 5).released_at,
               "services.demo.returning.package"
             )
           )

    returning_option =
      OptionSpan.get_by_name_at!(
        channel.id,
        Enum.at(revisions, 8).released_at,
        "services.demo.returning.package"
      )

    assert returning_option != nil
    assert length(OptionSpan.by_option!(returning_option.option_id, channel.id)) == 2

    assert MapSet.new(Enum.map(context.changes, & &1.state)) ==
             MapSet.new([:merged, :open, :draft, :closed])

    for resource <-
          Ash.Domain.Info.resources(Tracker.Nixpkgs) --
            [Tracker.Nixpkgs.ReconstructionJob, Tracker.Nixpkgs.ChangeReconcileSkip],
        Ash.Resource.Info.data_layer(resource) == AshPostgres.DataLayer do
      assert Ash.exists?(resource, authorize?: false), "missing #{inspect(resource)}"
    end

    metadata = Package.get_by_attribute!("demo.metadata")
    spans = PackageSpan.by_package!(metadata.id, channel.id)
    assert length(spans) == 2
    assert length(Enum.uniq_by(spans, & &1.version)) == 1
    assert length(Enum.uniq_by(spans, & &1.description)) == 2
    assert Enum.all?(spans, &(&1.problems != [] and is_nil(&1.long_description)))

    before_move = Enum.at(revisions, 8)
    after_move = Enum.at(revisions, 9)
    moved = Package.get_by_attribute!("demo.moved")
    [old_package] = PackageSpan.at_for_packages!(channel.id, before_move.released_at, [moved.id])
    [new_package] = PackageSpan.at_for_packages!(channel.id, after_move.released_at, [moved.id])
    assert old_package.version == new_package.version
    assert old_package.position == "pkgs/by-name/he/hello/package.nix:58"
    assert new_package.position == "pkgs/development/demo/hello.nix:1"

    old_option =
      OptionSpan.get_by_name_at!(
        channel.id,
        before_move.released_at,
        "services.demo.moved.package"
      )

    new_option =
      OptionSpan.get_by_name_at!(
        channel.id,
        after_move.released_at,
        "services.demo.moved.package"
      )

    assert old_option.option_id == new_option.option_id

    [old_file] =
      OptionFileSpan.files_for_options_at!(channel.id, before_move.released_at, [
        old_option.option_id
      ])

    [new_file] =
      OptionFileSpan.files_for_options_at!(channel.id, after_move.released_at, [
        old_option.option_id
      ])

    assert old_file.file.path == "nixos/modules/services/networking/ssh/sshd.nix"
    assert new_file.file.path == "nixos/modules/services/demo/moved.nix"

    [old_link] =
      OptionPackageSpan.packages_for_options_at!(channel.id, before_move.released_at, [
        old_option.option_id
      ])

    [new_link] =
      OptionPackageSpan.packages_for_options_at!(channel.id, after_move.released_at, [
        old_option.option_id
      ])

    assert old_link.package_id == moved.id
    assert new_link.package.attribute == "openssh"

    for revision <- context.revisions do
      release = Release.find_by_revision!(revision.channel_id, revision.revision)
      assert release.released_at == revision.released_at
      present = PackageSpan.at!(revision.channel_id, revision.released_at)

      selected =
        Package.ids_by_attributes!(revision.hydra_package_attributes) |> Enum.map(& &1.id)

      assert MapSet.subset?(MapSet.new(selected), MapSet.new(present, & &1.package_id))
    end

    for branch <- context.change_branches, branch.channel_revision_id do
      revision = Enum.find(context.revisions, &(&1.id == branch.channel_revision_id))
      change = Enum.find(context.changes, &(&1.id == branch.change_id))
      assert change.state == :merged
      assert DateTime.compare(revision.released_at, change.merged_at) in [:eq, :gt]
    end

    [backport] = BackportLink.for_change!(9_000_001)
    assert backport.original.number == 9_000_001
    assert backport.backport.number == 9_000_024
    assert backport.backport.base_ref == "release-25.11"
    [small, unstable, stable] = context.channels
    branches = Enum.filter(context.change_branches, &(&1.change_id == change.id))
    refute Enum.any?(branches, &(&1.branch_name == stable.name))
    small_branch = Enum.find(branches, &(&1.branch_name == small.name))
    unstable_branch = Enum.find(branches, &(&1.branch_name == unstable.name))
    small_revision = ChannelRevision.get_by_id!(small_branch.channel_revision_id)
    unstable_revision = ChannelRevision.get_by_id!(unstable_branch.channel_revision_id)
    assert DateTime.before?(small_revision.released_at, unstable_revision.released_at)

    [small_version] =
      PackageSpan.at_for_packages!(small.id, Enum.at(revisions, 1).released_at, [
        hd(context.packages).id
      ])

    unstable_revisions = Enum.filter(context.revisions, &(&1.channel_id == unstable.id))

    [lagged_version] =
      PackageSpan.at_for_packages!(unstable.id, Enum.at(unstable_revisions, 1).released_at, [
        hd(context.packages).id
      ])

    assert small_version.version != lagged_version.version

    [eventual_version] =
      PackageSpan.at_for_packages!(unstable.id, Enum.at(unstable_revisions, 2).released_at, [
        hd(context.packages).id
      ])

    assert small_version.version == eventual_version.version
    assert Channel.default_stable!().id == stable.id

    assert Enum.any?(
             context.change_branches,
             &(&1.change_id == backport.backport_id and &1.branch_name == stable.name)
           )

    [log] = Package.log_pages!("hello")
    assert log.url == "https://nixpkgs-update-logs.nix-community.org/hello/"
    assert [%{id: id}] = UpdateLogPage.by_key!(":top-level", "hello")
    assert id == log.id
  end

  defp assert_page(first, second) do
    assert length(first.results) == 15
    assert second.results != []

    assert MapSet.disjoint?(
             MapSet.new(first.results, & &1.id),
             MapSet.new(second.results, & &1.id)
           )
  end
end
