defmodule Tracker.Repo.Migrations.AddDevSeedInitializations do
  @moduledoc """
  Records the atomic completion of development database initialization.
  """

  use Ecto.Migration

  def change do
    create table(:dev_seed_initializations, primary_key: false) do
      add :id, :integer, primary_key: true, null: false
    end
  end
end
