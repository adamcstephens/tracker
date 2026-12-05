defmodule Tracker.DevSeed.Upstream do
  @moduledoc "Offline, deterministic upstream projections derived from the bundled capture."

  alias Tracker.Nixpkgs.{
    BackportLink,
    Change,
    ChangeBranch,
    ChangeFile,
    ChangePackage,
    Channel,
    ChannelRevision,
    File,
    MetadataSnapshot,
    Option,
    OptionFileSpan,
    OptionPackageLinker,
    OptionPackageSpan,
    OptionSpan,
    Package,
    PackageFamily,
    PackageSpan,
    PackageVariantGroup,
    Release,
    RevisionSummary,
    SpanEngine,
    UpdateLogPage
  }

  defmodule Context do
    @moduledoc "Persisted seed records; revisions are oldest-first within each channel."
    use TypedStruct

    typedstruct enforce: true do
      field :channels, list()
      field :revisions, list()
      field :packages, list()
      field :changes, list()
      field :change_branches, list()
    end
  end

  @start ~U[2026-02-01 12:00:00Z]

  def seed! do
    captured =
      :tracker
      |> Application.app_dir("priv/dev_seed/upstream.json")
      |> Elixir.File.read!()
      |> Jason.decode!()

    packages = packages!()
    channels = channels!(captured)
    reconcile_metadata!(hd(channels), packages, captured)

    revisions =
      Enum.flat_map(Enum.with_index(channels), fn {channel, lag} ->
        revisions!(channel, packages, captured, lag)
      end)

    changes = changes!(packages, captured)
    branches = branches!(channels, revisions, changes)

    Enum.each(captured["update_log_links"], fn path ->
      UpdateLogPage.upsert!(
        String.trim_trailing(path, "/"),
        "https://nixpkgs-update-logs.nix-community.org/" <> path
      )
    end)

    %Context{
      channels: channels,
      revisions: revisions,
      packages: packages,
      changes: changes,
      change_branches: branches
    }
  end

  defp packages! do
    family = PackageFamily.bulk_upsert!("hello", %{ecosystem: "GNU"})
    variant = PackageVariantGroup.bulk_upsert!("pkgs/by-name/he/hello/package.nix:58")

    attributes =
      Enum.map(1..20, &("demo.hello" <> pad(&1))) ++
        ["hello", "demo.metadata", "demo.returning", "demo.moved", "openssh", "lilypond-unstable"]

    Enum.map(attributes, fn attribute ->
      if attribute in ["openssh", "lilypond-unstable"] do
        Package.bulk_upsert!(attribute)
      else
        Package.bulk_upsert!(attribute, %{
          package_family_id: family.id,
          package_variant_group_id: variant.id
        })
      end
    end)
  end

  defp channels!(captured) do
    hydra = hd(captured["hydra_job_failed"])["metric"]

    ["nixos-unstable-small", "nixos-unstable", "nixos-25.11"]
    |> Enum.with_index()
    |> Enum.map(fn {name, index} ->
      channel =
        Channel.create!(%{
          name: name,
          display_name: name,
          status: :active,
          is_stable: index == 2,
          options_source: name
        })

      case index do
        2 ->
          channel

        _ ->
          Channel.update_hydra_status!(channel, %{
            hydra_build_failed?: index == 1,
            hydra_project: hydra["project"],
            hydra_jobset: if(index == 0, do: hydra["jobset"], else: "unstable"),
            hydra_exported_job: hydra["exported_job"]
          })
      end
    end)
  end

  defp reconcile_metadata!(channel, packages, captured) do
    maintainers =
      Map.new(1..18, fn index ->
        id = 90_000_000 + index
        {id, %{github_id: id, github: "demo-maintainer-" <> pad(index)}}
      end)

    captured_maintainers =
      Enum.flat_map(captured["packages"], fn {_attribute, package} ->
        package["meta"]["maintainers"]
      end) ++ captured["team"]["members"]

    maintainers =
      Enum.reduce(captured_maintainers, maintainers, fn entry, acc ->
        Map.put(acc, entry["githubId"], %{github_id: entry["githubId"], github: entry["github"]})
      end)

    teams =
      Map.new(1..18, fn index ->
        name = "demo-team-" <> pad(index)

        {name,
         %{
           short_name: name,
           scope: "Derived local development package maintenance",
           github: nil,
           github_id: nil,
           member_github_ids: [90_000_001, 90_000_000 + index] |> Enum.uniq()
         }}
      end)

    team = captured["team"]

    teams =
      Map.put(teams, team["shortName"], %{
        short_name: team["shortName"],
        scope: team["scope"],
        github: team["github"],
        github_id: team["githubId"],
        member_github_ids: Enum.map(team["members"], & &1["githubId"])
      })

    joins =
      Map.new(Enum.with_index(packages), fn {package, index} ->
        source = Map.get(captured["packages"], package.attribute, captured["packages"]["hello"])
        upstream_ids = Enum.map(source["meta"]["maintainers"], & &1["githubId"])

        {package.attribute,
         %{
           maintainer_github_ids:
             Enum.uniq([90_000_001, 90_000_001 + rem(index, 18)] ++ upstream_ids),
           team_short_names: Enum.uniq(["demo-team-01", "demo-team-" <> pad(rem(index, 18) + 1)])
         }}
      end)

    :applied =
      Channel.reconcile_metadata!(channel.id, %MetadataSnapshot{
        package_ids: Map.new(packages, &{&1.attribute, &1.id}),
        maintainers: maintainers,
        teams: teams,
        joins: joins
      })
  end

  defp revisions!(channel, packages, captured, lag) do
    Enum.map_reduce(1..20, nil, fn index, previous ->
      released_at = DateTime.add(@start, (index - 1) * 86_400 + lag * 3_600)

      revision =
        ChannelRevision.create!(%{
          channel_id: channel.id,
          revision: hash("#{channel.name}:#{index}"),
          released_at: released_at,
          previous_channel_revision_id: previous && previous.id
        })

      Release.upsert!(%{
        channel_id: channel.id,
        revision: revision.revision,
        released_at: released_at,
        base_url: "https://releases.nixos.org/nixos/#{channel.name}/demo-#{index}"
      })

      present = Enum.reject(packages, &(&1.attribute == "demo.returning" and index in 6..8))
      payloads = Enum.map(present, &package_payload(&1, captured, index, lag))
      apply!(PackageSpan, revision, payloads)
      options!(revision, present, packages, captured, index, lag)

      revision =
        ChannelRevision.record_result!(revision, %{result: :success},
          # The hook only enqueues into this transaction; DevSeeds removes its jobs before commit.
          context: %{warn_on_transaction_hooks?: false}
        )

      revision = ChannelRevision.record_options_result!(revision, %{options_result: :success})

      revision =
        ChannelRevision.record_hydra_package_attributes!(revision, %{
          hydra_package_attributes: Enum.map(present, & &1.attribute)
        })

      {:ok, revision} = RevisionSummary.persist(revision)
      {revision, revision}
    end)
    |> elem(0)
  end

  defp package_payload(package, captured, index, lag) do
    source = Map.get(captured["packages"], package.attribute, captured["packages"]["hello"])
    meta = source["meta"]
    mass? = String.starts_with?(package.attribute, "demo.hello")

    version =
      if mass?, do: "#{source["version"]}-demo.#{index + 20 - lag}", else: source["version"]

    description =
      if package.attribute == "demo.metadata" and index >= 10,
        do: "Derived metadata correction; version intentionally unchanged",
        else: meta["description"]

    position =
      if package.attribute == "demo.moved" and index >= 10,
        do: "pkgs/development/demo/hello.nix:1",
        else: source_path(meta["position"])

    PackageSpan.payload_columns()
    |> Map.new(&{&1, nil})
    |> Map.merge(%{
      package_id: package.id,
      version: version,
      description: description,
      homepage: List.wrap(meta["homepage"]),
      licenses: Enum.map(List.wrap(meta["license"]), & &1["spdxId"]),
      position: position,
      pname: source["pname"],
      outputs: source["outputs"],
      default_output: "out",
      platforms: meta["platforms"],
      broken: package.attribute == "demo.metadata",
      problems:
        if(package.attribute == "demo.metadata",
          do: [
            %{
              "id" => "demo-build",
              "kind" => "build",
              "message" => "Derived failed build example",
              "urls" => []
            }
          ],
          else: []
        )
    })
  end

  defp options!(revision, present, packages, captured, index, lag) do
    source = captured["options"]["services.openssh.package"]

    options =
      Map.new(present, fn package ->
        name = "services.#{package.attribute}.package"
        mass? = String.starts_with?(package.attribute, "demo.hello")

        target =
          if package.attribute == "demo.moved" and index >= 10,
            do: "openssh",
            else: package.attribute

        declaration =
          if package.attribute == "demo.moved" and index >= 10,
            do: "nixos/modules/services/demo/moved.nix",
            else: source_path(hd(source["declarations"]))

        entry =
          source
          |> Map.put("default", %{"_type" => "literalExpression", "text" => "pkgs.#{target}"})
          |> Map.put("declarations", [declaration])
          |> Map.put(
            "description",
            if(mass?,
              do: "Derived demo service package revision #{index + 20 - lag}",
              else: source["description"]
            )
          )
          |> Map.put("loc", String.split(name, "."))

        {name, entry}
      end)

    option_ids = Option.bulk_upsert_all(Enum.map(options, fn {name, _} -> %{name: name} end))

    incoming =
      Enum.map(options, fn {name, entry} ->
        OptionSpan.payload_from_entry(Map.fetch!(option_ids, name), entry)
      end)

    apply!(OptionSpan, revision, incoming)

    paths =
      options
      |> Enum.flat_map(fn {_, entry} -> entry["declarations"] end)
      |> Enum.map(&File.normalize_path/1)
      |> Enum.uniq()

    file_ids = File.bulk_upsert_all(paths)

    files =
      for {name, entry} <- options,
          path <- entry["declarations"],
          do: %{
            option_id: Map.fetch!(option_ids, name),
            file_id: Map.fetch!(file_ids, File.normalize_path(path))
          }

    apply!(OptionFileSpan, revision, files)
    package_ids = Map.new(packages, &{&1.attribute, &1.id})

    links =
      for {name, attribute} <- OptionPackageLinker.extract_links(options),
          do: %{
            option_id: Map.fetch!(option_ids, name),
            package_id: Map.fetch!(package_ids, attribute)
          }

    apply!(OptionPackageSpan, revision, links)
  end

  defp apply!(resource, revision, incoming) do
    SpanEngine.diff_and_apply(
      resource.spec(),
      revision.channel_id,
      revision.released_at,
      incoming,
      complete?: true
    )
  end

  defp changes!(packages, captured) do
    pr = captured["pull_request"]

    real =
      Change.bulk_upsert!(pr["number"], %{
        node_id: pr["node_id"],
        title: pr["title"],
        state: :merged,
        author: pr["user"]["login"],
        author_github_id: pr["user"]["id"],
        url: pr["html_url"],
        base_ref: pr["base"]["ref"],
        head_ref: pr["head"]["ref"],
        head_sha: pr["head"]["sha"],
        gh_created_at: pr["created_at"],
        gh_updated_at: pr["updated_at"],
        closed_at: pr["closed_at"],
        merged_at: pr["merged_at"],
        merge_commit_sha: pr["merge_commit_sha"],
        processing_status: :processed
      })

    derived =
      Enum.map(1..24, fn index ->
        state =
          if index <= 20,
            do: :merged,
            else: Enum.at([:open, :draft, :closed, :merged], index - 21)

        at = DateTime.add(@start, (min(index, 18) - 1) * 86_400 - 3_600)

        change =
          Change.bulk_upsert!(9_000_000 + index, %{
            title: "[derived demo] hello package update #{index}",
            body: "Locally derived scenario, not an upstream pull request.",
            state: state,
            author: "demo-maintainer-01",
            author_github_id: 90_000_001,
            base_ref: if(index == 24, do: "release-25.11", else: "master"),
            head_ref: "demo/hello-#{index}",
            head_sha: hash("head:#{index}"),
            labels: ["derived-demo"],
            gh_created_at: at,
            gh_updated_at: at,
            merged_at: if(state == :merged, do: at),
            closed_at: if(state in [:merged, :closed], do: at),
            merge_commit_sha: if(state == :merged, do: hash("merge:#{index}")),
            processing_status: :processed
          })

        linked = if index in [1, 24], do: packages, else: [Enum.at(packages, rem(index - 1, 20))]
        link_change!(change, linked, captured)
      end)

    real =
      link_change!(real, Enum.filter(packages, &(&1.attribute == "lilypond-unstable")), captured)

    BackportLink.create!(%{
      source_number: hd(derived).number,
      backport_id: List.last(derived).id,
      confidence: :confirmed,
      evidence: ["derived explicit backport"],
      source_status: :imported
    })

    derived ++ [real]
  end

  defp link_change!(change, packages, captured) do
    ChangePackage.bulk_create_all(
      Enum.map(packages, &%{change_id: change.id, package_id: &1.id, type: :changed})
    )

    paths =
      Enum.map(packages, fn package ->
        source = Map.get(captured["packages"], package.attribute, captured["packages"]["hello"])
        source["meta"]["position"] |> source_path() |> String.split(":") |> hd()
      end)

    file_ids = File.bulk_upsert_all(Enum.uniq(paths))

    ChangeFile.bulk_insert_all(
      Enum.map(Map.values(file_ids), &%{change_id: change.id, file_id: &1})
    )

    Change.update_package_count!(change, %{package_count: length(packages)})
  end

  defp branches!(channels, revisions, changes) do
    [small, unstable, stable] = channels
    # The hook only enqueues into this transaction; DevSeeds removes its jobs before commit.
    opts = [context: %{warn_on_transaction_hooks?: false}]

    Enum.flat_map(Enum.filter(changes, &(&1.state == :merged)), fn change ->
      if change.base_ref == "release-25.11" do
        [
          ChangeBranch.create!(%{change_id: change.id, branch_name: "release-25.11"}, opts),
          ChangeBranch.create!(
            %{
              change_id: change.id,
              branch_name: stable.name,
              channel_revision_id: revision_id(revisions, stable.id, 19)
            },
            opts
          )
        ]
      else
        index = if change.number < 9_000_000, do: 1, else: min(change.number - 9_000_000, 18)

        [
          ChangeBranch.create!(%{change_id: change.id, branch_name: "master"}, opts),
          ChangeBranch.create!(
            %{
              change_id: change.id,
              branch_name: small.name,
              channel_revision_id: revision_id(revisions, small.id, index)
            },
            opts
          ),
          ChangeBranch.create!(
            %{
              change_id: change.id,
              branch_name: unstable.name,
              channel_revision_id: revision_id(revisions, unstable.id, index + 2)
            },
            opts
          )
        ]
      end
    end)
  end

  defp revision_id(revisions, channel_id, index),
    do:
      revisions
      |> Enum.filter(&(&1.channel_id == channel_id))
      |> Enum.at(index - 1)
      |> Map.fetch!(:id)

  defp pad(index), do: index |> Integer.to_string() |> String.pad_leading(2, "0")

  defp source_path(path),
    do: Regex.replace(~r{^/nix/store/[^/]+/}, path, "") |> File.normalize_path()

  defp hash(value),
    do: :crypto.hash(:sha, "tracker-dev-seed:" <> value) |> Base.encode16(case: :lower)
end
