defmodule Tracker.Nixpkgs.ChangePackage do
  @moduledoc "Recorded links between PRs and affected packages, with historical positions for MCP inspection."

  use Ash.Resource, otp_app: :tracker, domain: Tracker.Nixpkgs, data_layer: AshPostgres.DataLayer

  postgres do
    table "change_packages"
    repo Tracker.Repo
  end

  code_interface do
    define :read
    define :load
    define :for_change, args: [:change_id]
  end

  actions do
    defaults [:read, :destroy]

    read :for_change do
      description "The package links recorded for one change."
      argument :change_id, :integer, allow_nil?: false
      filter expr(change_id == ^arg(:change_id))
    end

    create :load do
      accept [:change_id, :package_id, :type]
      upsert? true
      upsert_identity :unique_change_package
      upsert_fields [:type, :updated_at]
    end
  end

  attributes do
    integer_primary_key :id

    attribute :type, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:added, :changed, :removed]
    end

    timestamps()
  end

  relationships do
    belongs_to :change, Tracker.Nixpkgs.Change, attribute_type: :integer, allow_nil?: false
    belongs_to :package, Tracker.Nixpkgs.Package, attribute_type: :integer, allow_nil?: false
  end

  # 6 columns: id, change_id, package_id, type, inserted_at, updated_at
  @ash_cols 6
  @max_batch div(65_535, @ash_cols)

  def bulk_create_all(records) do
    Tracker.Nixpkgs.BulkCreate.run!(records, __MODULE__, :load, @max_batch)
  end

  @doc """
  Bulk-destroys every ChangePackage row belonging to the given change_id.
  Returns `:ok`.
  """
  def clear_for_change!(change_id) do
    require Ash.Query

    __MODULE__
    |> Ash.Query.filter(change_id == ^change_id)
    |> Ash.bulk_destroy!(:destroy, %{}, strategy: :atomic, return_errors?: true)

    :ok
  end

  calculations do
    calculate :position, :string, __MODULE__.HistoricalPosition, public?: true
  end

  defmodule HistoricalPosition do
    @moduledoc "Loads positions for a page of package links belonging to one PR."

    use Ash.Resource.Calculation

    alias Tracker.Nixpkgs.{ChangeBranch, ChangePackage, PackageSpan}

    @impl Ash.Resource.Calculation
    def load(_query, _opts, _context), do: [:change_id, :package_id]

    @impl Ash.Resource.Calculation
    def calculate([%ChangePackage{change_id: change_id} | _] = links, _opts, %{
          source_context: %{position_channel: channel},
          actor: actor
        })
        when is_binary(channel) do
      with {:ok, %{channel_revision: %{channel_id: channel_id, released_at: at}}} <-
             ChangeBranch.for_change_and_channel(change_id, channel, actor: actor),
           {:ok, spans} <-
             PackageSpan.at_for_packages(channel_id, at, Enum.map(links, & &1.package_id),
               actor: actor
             ) do
        positions = Map.new(spans, &{&1.package_id, &1.position})
        {:ok, Enum.map(links, &positions[&1.package_id])}
      else
        {:ok, _missing_revision} -> calculate(links, [], %{})
        {:error, error} -> {:error, error}
      end
    end

    def calculate(links, _opts, _context), do: {:ok, Enum.map(links, fn _ -> nil end)}
  end

  identities do
    identity :unique_change_package, [:change_id, :package_id]
  end
end
