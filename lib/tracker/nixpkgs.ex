defmodule Tracker.Nixpkgs do
  use Ash.Domain, otp_app: :tracker, extensions: [AshAdmin.Domain, AshJsonApi.Domain, AshAi]

  admin do
    show? true
    show_resources [Tracker.Nixpkgs.Channel]
  end

  json_api do
    authorize? true
  end

  tools do
    tool :list_channel_heads, Tracker.Nixpkgs.Channel, :list_channel_heads do
      action_parameters([:limit])
      select [:name, :display_name, :status]
      load [:latest_revision, :latest_release]
    end

    tool :list_channel_revisions, Tracker.Nixpkgs.ChannelRevision, :list_channel_revisions do
      action_parameters([:limit])
      select [:revision, :released_at]
    end

    tool :get_package_history, Tracker.Nixpkgs.PackageHistory, :get_package_history do
      action_parameters([:limit, :offset])
    end

    tool :list_package_changes, Tracker.Nixpkgs.Change, :list_package_changes do
      action_parameters([:limit, :offset])
      load change_branches: [:channel_revision]
    end

    tool :list_recent_changes, Tracker.Nixpkgs.Change, :list_recent_changes do
      action_parameters([:limit, :offset])
      select [:number, :title]
      load [:recorded_file_count, :recorded_package_count]
    end

    tool :list_packages_by_position, Tracker.Nixpkgs.Package, :list_packages_by_position do
      action_parameters([:limit, :offset])
      select [:attribute]
    end

    tool :get_change_details, Tracker.Nixpkgs.Change, :get_change_details do
      action_parameters([])

      load [
        :recorded_package_count,
        :recorded_file_count,
        :recorded_branch_count,
        :source_backport_count,
        :target_backport_count,
        change_packages: [:package, :position],
        change_files: [:file],
        change_branches: [:channel_revision],
        source_backport_links: [:backport],
        target_backport_links: [:original]
      ]
    end
  end

  resources do
    resource Tracker.Nixpkgs.Channel
    resource Tracker.Nixpkgs.Release
    resource Tracker.Nixpkgs.PackageFamily
    resource Tracker.Nixpkgs.PackageVariantGroup
    resource Tracker.Nixpkgs.Package
    resource Tracker.Nixpkgs.UpdateLogPage
    resource Tracker.Nixpkgs.PackageSpan
    resource Tracker.Nixpkgs.PackageHistory
    resource Tracker.Nixpkgs.ChannelRevision
    resource Tracker.Nixpkgs.Maintainer
    resource Tracker.Nixpkgs.Team
    resource Tracker.Nixpkgs.PackageMaintainer
    resource Tracker.Nixpkgs.PackageTeam
    resource Tracker.Nixpkgs.TeamMember
    resource Tracker.Nixpkgs.Option
    resource Tracker.Nixpkgs.OptionSpan
    resource Tracker.Nixpkgs.OptionPackageSpan
    resource Tracker.Nixpkgs.File
    resource Tracker.Nixpkgs.OptionFileSpan
    resource Tracker.Nixpkgs.Change
    resource Tracker.Nixpkgs.ChangePackage
    resource Tracker.Nixpkgs.ChangeBranch
    resource Tracker.Nixpkgs.ChangeFile
    resource Tracker.Nixpkgs.BackportLink
    resource Tracker.Nixpkgs.ChangeReconcileSkip
    resource Tracker.Nixpkgs.ReconstructionJob
  end
end
