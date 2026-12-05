defmodule Tracker.Nixpkgs.ChangeInspectionTest do
  use Tracker.DataCase, async: true

  alias Tracker.Nixpkgs.{Change, ChangePackage, Package}

  test "argument-free discovery does not construct a nil channel filter" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        query = Ash.Query.for_read(Change, :list_package_changes, %{}, authorize?: false)
        assert query.load == []
      end)

    assert log == ""
  end

  test "package changes require a recorded channel association" do
    package = Package.create!(%{attribute: "hello"})
    change = create_change(991_001)

    ChangePackage.bulk_create_all([
      %{change_id: change.id, package_id: package.id, type: :changed}
    ])

    assert %{results: []} =
             Change.list_package_changes!("hello", "nixos-unstable", authorize?: false)

    Tracker.Nixpkgs.ChangeBranch.create!(%{change_id: change.id, branch_name: "nixos-unstable"})

    assert %{results: []} =
             Change.list_package_changes!("hello", "nixos-unstable", authorize?: false)

    Tracker.Nixpkgs.Channel.create!(%{
      name: "nixos-unstable",
      display_name: "Unstable",
      status: :active,
      is_stable: false
    })

    assert %{results: [result]} =
             Change.list_package_changes!("hello", "nixos-unstable", authorize?: false)

    assert result.number == change.number
    assert result.processing_status == :pending
    assert [%{branch_name: "nixos-unstable", channel_revision: nil}] = result.change_branches
  end

  test "details expose counts and independently bounded associations" do
    change = create_change(991_002)

    for attribute <- ["hello", "world"] do
      package = Package.create!(%{attribute: attribute})

      ChangePackage.bulk_create_all([
        %{change_id: change.id, package_id: package.id, type: :changed}
      ])
    end

    details =
      Change.get_change_details!(change.number, %{association_limit: 1}, authorize?: false)

    assert details.number == change.number
    assert details.recorded_package_count == 2
    assert length(details.change_packages) == 1
    assert details.recorded_file_count == 0
    assert details.change_files == []
    assert details.source_backport_links == []
    assert details.target_backport_links == []

    next =
      Change.get_change_details!(change.number, %{association_limit: 1, association_offset: 1},
        authorize?: false
      )

    refute hd(details.change_packages).id == hd(next.change_packages).id

    loaded =
      Change
      |> Ash.Query.for_read(:get_change_details, %{number: change.number, association_limit: 1},
        authorize?: false
      )
      |> Ash.read_one!(authorize?: false, load: [change_packages: [:package]])

    assert length(loaded.change_packages) == 1

    serialized =
      AshAi.Serializer.serialize_value(loaded, Change, [], Tracker.Nixpkgs,
        load: [change_packages: [:package], recorded_package_count: []]
      )

    assert length(serialized.change_packages) == 1
    assert serialized.recorded_package_count == 2
  end

  test "details preserve file metadata and both directions of backport evidence" do
    original = create_change(991_004)
    backport = create_change(991_005)
    file_ids = Tracker.Nixpkgs.File.bulk_upsert_all(["pkgs/hello.nix", "pkgs/world.nix"])

    Tracker.Nixpkgs.ChangeFile.bulk_insert_all(
      Enum.map(file_ids, fn {_path, id} -> %{change_id: backport.id, file_id: id} end)
    )

    Tracker.Nixpkgs.BackportLink.create!(%{
      source_number: original.number,
      backport_id: backport.id,
      confidence: :confirmed,
      evidence: ["body_reference"],
      source_status: :imported
    })

    details =
      Change.get_change_details!(backport.number, %{association_limit: 1}, authorize?: false)

    assert details.merge_commit_sha == "abc"
    assert details.recorded_file_count == 2
    assert [%{file: %{path: path}}] = details.change_files
    assert path in ["pkgs/hello.nix", "pkgs/world.nix"]
    assert details.target_backport_count == 1

    assert [
             %{
               confidence: :confirmed,
               evidence: ["body_reference"],
               source_status: :imported,
               original: %{number: 991_004}
             }
           ] = details.target_backport_links

    source = Change.get_change_details!(original.number, %{}, authorize?: false)
    assert source.source_backport_count == 1
    assert [%{backport: %{number: 991_005}}] = source.source_backport_links
  end

  test "rejects unbounded relationship requests and returns nil for missing changes" do
    assert {:error, _} =
             Change.get_change_details(991_003, %{association_limit: 101}, authorize?: false)

    assert {:error, _} =
             Change.get_change_details(991_003, %{association_offset: -1}, authorize?: false)

    assert Change.get_change_details!(991_003, %{}, authorize?: false) == nil

    assert {:error, %Ash.Error.Forbidden{}} = Change.get_change_details(991_003)

    assert {:error, %Ash.Error.Forbidden{}} =
             Change.list_package_changes("hello", "nixos-unstable")
  end

  defp create_change(number) do
    Change.bulk_upsert_all([
      %{
        number: number,
        title: "inspect",
        state: :merged,
        author: "alice",
        merge_commit_sha: "abc"
      }
    ])

    Change.get_by_number!(number)
  end
end
