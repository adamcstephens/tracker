defmodule Tracker.Nixpkgs.PackageSpan do
  @moduledoc """
  Validity-interval ("span") of a package's version + metadata within a channel.

  One row per *change*: a span opens when a package first appears (or its
  fingerprint changes) and closes (`valid` upper bound set) when it is removed or
  changes again. Keyed on `(channel_id, package_id)`; overlap is prevented
  per-channel by the `btree_gist` EXCLUDE constraint. Point-in-time reads use
  `channel_id = $c AND valid @> $released_at`; "current" is `upper_inf(valid)`.

  Payload (fingerprint basis) moved off the identity-only `packages` table:
  `version` plus the packages.json metadata listed in `payload_columns/0`.
  """
  use Ash.Resource, otp_app: :tracker, domain: Tracker.Nixpkgs, data_layer: AshPostgres.DataLayer

  postgres do
    table "package_spans"
    repo Tracker.Repo

    custom_statements do
      # btree_gist EXCLUDE: no two spans for the same (channel, package) may have
      # overlapping validity. Its backing GiST index also serves point-in-time
      # `valid @> released_at` containment reads.
      statement :package_spans_no_overlap do
        up "ALTER TABLE package_spans ADD CONSTRAINT package_spans_no_overlap EXCLUDE USING gist (channel_id WITH =, package_id WITH =, valid WITH &&)"
        down "ALTER TABLE package_spans DROP CONSTRAINT package_spans_no_overlap"
      end

      # Partial index over open spans for hot current-state browse.
      statement :package_spans_current do
        up "CREATE INDEX package_spans_current ON package_spans (channel_id, package_id) WHERE upper_inf(valid)"
        down "DROP INDEX package_spans_current"
      end

      # Boundary lookups for revision diffs: only spans opening or closing inside
      # the window can change a version, so these bound the candidate set by the
      # size of the diff rather than by the size of the channel.
      statement :package_spans_opened_at do
        up "CREATE INDEX package_spans_opened_at ON package_spans (channel_id, lower(valid))"
        down "DROP INDEX package_spans_opened_at"
      end

      statement :package_spans_closed_at do
        up "CREATE INDEX package_spans_closed_at ON package_spans (channel_id, upper(valid))"
        down "DROP INDEX package_spans_closed_at"
      end

      statement :package_spans_autoanalyze do
        up "ALTER TABLE package_spans SET (autovacuum_analyze_scale_factor = 0.01)"
        down "ALTER TABLE package_spans RESET (autovacuum_analyze_scale_factor)"
      end
    end
  end

  code_interface do
    define :read
    define :at, args: [:channel_id, :at]
    define :at_for_packages, args: [:channel_id, :at, :package_ids]
    define :for_packages, args: [:channel_id, :package_ids]
    define :by_package, args: [:package_id, {:optional, :channel_id}]
    define :current_for_packages, args: [:channel_id, :package_ids]
    define :open_in_channels, args: [:package_id, :channel_ids], not_found_error?: false
    define :current_for_package_in_channels, args: [:package_id, :channel_ids]
    define :comparison_candidates, args: [:channel_id, :from_at, :to_at]
    define :comparison_opened, args: [:channel_id, :from_at, :to_at]
    define :comparison_closed, args: [:channel_id, :from_at, :to_at]
  end

  @payload_columns [
    :version,
    :description,
    :homepage,
    :licenses,
    :position,
    :package_set,
    :set_version,
    :pname,
    :outputs,
    :default_output,
    :long_description,
    :main_program,
    :broken,
    :unfree,
    :insecure,
    :unsupported,
    :known_vulnerabilities,
    :platforms,
    :bad_platforms,
    :changelog,
    :download_page,
    :source_provenance,
    :problems
  ]

  @doc """
  The `SpanEngine.Spec` driving package metadata spans: keyed on `package_id`
  within a channel, fingerprinted on version + the metadata payload.
  """
  @spec spec() :: Tracker.Nixpkgs.SpanEngine.Spec.t()
  def spec do
    Tracker.Nixpkgs.SpanEngine.Spec.new(
      resource: __MODULE__,
      key_columns: [:package_id],
      payload_columns: @payload_columns
    )
  end

  @doc "The payload (fingerprint) columns carried on each package span."
  @spec payload_columns() :: [atom()]
  def payload_columns, do: @payload_columns

  actions do
    defaults [:read]

    read :comparison_candidates do
      argument :channel_id, :integer, allow_nil?: false
      argument :from_at, :utc_datetime, allow_nil?: false
      argument :to_at, :utc_datetime, allow_nil?: false
      prepare build(select: [:package_id], distinct: [:package_id])

      filter expr(
               channel_id == ^arg(:channel_id) and
                 ((fragment("lower(?)", valid) > ^arg(:from_at) and
                     fragment("lower(?)", valid) <= ^arg(:to_at)) or
                    (fragment("upper(?)", valid) > ^arg(:from_at) and
                       fragment("upper(?)", valid) <= ^arg(:to_at)))
             )
    end

    read :comparison_opened do
      description "Spans that opened after the first endpoint and are valid at the second."
      argument :channel_id, :integer, allow_nil?: false
      argument :from_at, :utc_datetime, allow_nil?: false
      argument :to_at, :utc_datetime, allow_nil?: false
      prepare build(select: [:package_id, :version])

      filter expr(
               channel_id == ^arg(:channel_id) and
                 fragment("lower(?)", valid) > ^arg(:from_at) and
                 fragment("lower(?)", valid) <= ^arg(:to_at) and
                 fragment("? @> ?::timestamptz", valid, ^arg(:to_at))
             )
    end

    read :comparison_closed do
      description "Spans that were valid at the first endpoint and closed by the second."
      argument :channel_id, :integer, allow_nil?: false
      argument :from_at, :utc_datetime, allow_nil?: false
      argument :to_at, :utc_datetime, allow_nil?: false
      prepare build(select: [:package_id, :version])

      filter expr(
               channel_id == ^arg(:channel_id) and
                 fragment("upper(?)", valid) > ^arg(:from_at) and
                 fragment("upper(?)", valid) <= ^arg(:to_at) and
                 fragment("? @> ?::timestamptz", valid, ^arg(:from_at))
             )
    end

    read :open_for_channel do
      description "Currently-open spans (unbounded upper) for a channel."
      argument :channel_id, :integer, allow_nil?: false
      filter expr(channel_id == ^arg(:channel_id) and fragment("upper_inf(?)", valid))
    end

    read :at do
      description "Spans valid at a point in time for a channel."
      argument :channel_id, :integer, allow_nil?: false
      argument :at, :utc_datetime, allow_nil?: false

      filter expr(
               channel_id == ^arg(:channel_id) and
                 fragment("? @> ?::timestamptz", valid, ^arg(:at))
             )
    end

    read :at_for_packages do
      description "Spans valid at a point in time for specific packages in a channel."
      argument :channel_id, :integer, allow_nil?: false
      argument :at, :utc_datetime, allow_nil?: false
      argument :package_ids, {:array, :integer}, allow_nil?: false

      filter expr(
               channel_id == ^arg(:channel_id) and
                 package_id in ^arg(:package_ids) and
                 fragment("? @> ?::timestamptz", valid, ^arg(:at))
             )
    end

    read :for_packages do
      description "All spans for a set of packages in a channel, regardless of validity."
      argument :channel_id, :integer, allow_nil?: false
      argument :package_ids, {:array, :integer}, allow_nil?: false

      filter expr(channel_id == ^arg(:channel_id) and package_id in ^arg(:package_ids))
    end

    read :by_package do
      description "All spans for a package, optionally scoped to one channel."
      argument :package_id, :integer, allow_nil?: false
      argument :channel_id, :integer

      filter expr(
               package_id == ^arg(:package_id) and
                 if not is_nil(^arg(:channel_id)) do
                   channel_id == ^arg(:channel_id)
                 else
                   true
                 end
             )
    end

    read :open_in_channels do
      description "The package's open span in any of the given channels, if it has one."
      get? true

      argument :package_id, :integer, allow_nil?: false
      argument :channel_ids, {:array, :integer}, allow_nil?: false

      prepare build(limit: 1)

      filter expr(
               package_id == ^arg(:package_id) and channel_id in ^arg(:channel_ids) and
                 fragment("upper_inf(?)", valid)
             )
    end

    read :current_for_packages do
      description "Open (current) spans for a set of packages in a channel."
      argument :channel_id, :integer, allow_nil?: false
      argument :package_ids, {:array, :integer}, allow_nil?: false

      filter expr(
               channel_id == ^arg(:channel_id) and
                 package_id in ^arg(:package_ids) and
                 fragment("upper_inf(?)", valid)
             )
    end

    read :current_for_package_in_channels do
      description "Open (current) spans for one package across the given channels."
      argument :package_id, :integer, allow_nil?: false
      argument :channel_ids, {:array, :integer}, allow_nil?: false

      prepare build(select: [:channel_id, :version])

      filter expr(
               package_id == ^arg(:package_id) and channel_id in ^arg(:channel_ids) and
                 fragment("upper_inf(?)", valid)
             )
    end

    update :close do
      argument :closed_at, :utc_datetime, allow_nil?: false

      change atomic_update(
               :valid,
               expr(
                 fragment("tstzrange(lower(?), ?::timestamptz, '[)')", valid, ^arg(:closed_at))
               )
             )
    end
  end

  attributes do
    integer_primary_key :id

    attribute :valid, Tracker.Nixpkgs.Types.TstzRange do
      allow_nil? false
      public? true
    end

    # Derived from the payload columns, so never one of them. Nil on spans
    # written before the column existed; the engine treats that as changed.
    attribute :fingerprint, :binary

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

    attribute :problems, {:array, Tracker.Nixpkgs.Problem},
      public?: true,
      allow_nil?: false,
      default: []

    timestamps()
  end

  relationships do
    belongs_to :channel, Tracker.Nixpkgs.Channel, attribute_type: :integer, allow_nil?: false
    belongs_to :package, Tracker.Nixpkgs.Package, attribute_type: :integer, allow_nil?: false
  end
end
