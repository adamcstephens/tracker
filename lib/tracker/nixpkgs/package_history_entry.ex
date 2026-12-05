defmodule Tracker.Nixpkgs.PackageHistoryEntry do
  @moduledoc """
  Read-only channel package history derived from recorded metadata spans.

  Version detail includes additions, removals and version changes. Metadata
  detail also includes same-version metadata changes and their complete payload.
  Revisions identify channel observations, not the commits introducing a change.
  """
  use Ash.Resource,
    otp_app: :tracker,
    domain: Tracker.Nixpkgs,
    data_layer: Ash.DataLayer.Simple,
    authorizers: [Ash.Policy.Authorizer]

  code_interface do
    define :get_package_history
  end

  actions do
    read :get_package_history do
      description "Recorded history of one package attribute in one channel, newest first."
      argument :package, :string, allow_nil?: false
      argument :channel, :string, allow_nil?: false

      argument :detail, :atom,
        allow_nil?: false,
        default: :versions,
        constraints: [one_of: [:versions, :metadata]]

      prepare build(sort: [released_at: :desc, id: :asc])

      pagination do
        offset? true
        required? true
        default_limit 50
        max_page_size 100
      end

      manual Tracker.Nixpkgs.PackageHistory
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_if actor_present()
    end
  end

  attributes do
    attribute :id, :string, primary_key?: true, allow_nil?: false, public?: true
    attribute :package, :string, public?: true
    attribute :channel, :string, public?: true

    attribute :event, :atom,
      public?: true,
      constraints: [one_of: [:added, :removed, :version_changed, :metadata_changed]]

    attribute :previous_version, :string, public?: true
    attribute :revision, :string, public?: true
    attribute :released_at, :utc_datetime, public?: true
    attribute :version, :string, public?: true
    attribute :description, :string, public?: true
    attribute :homepage, {:array, :string}, public?: true
    attribute :licenses, {:array, :string}, public?: true
    attribute :position, :string, public?: true
    attribute :package_set, :string, public?: true
    attribute :set_version, :string, public?: true
    attribute :pname, :string, public?: true
    attribute :outputs, {:array, :string}, public?: true
    attribute :default_output, :string, public?: true
    attribute :long_description, :string, public?: true
    attribute :main_program, :string, public?: true
    attribute :broken, :boolean, public?: true
    attribute :unfree, :boolean, public?: true
    attribute :insecure, :boolean, public?: true
    attribute :unsupported, :boolean, public?: true
    attribute :known_vulnerabilities, {:array, :string}, public?: true
    attribute :platforms, {:array, :string}, public?: true
    attribute :bad_platforms, {:array, :string}, public?: true
    attribute :changelog, {:array, :string}, public?: true
    attribute :download_page, :string, public?: true
    attribute :source_provenance, {:array, :string}, public?: true
    attribute :problems, {:array, Tracker.Nixpkgs.Problem}, public?: true
  end
end
