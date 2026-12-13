defmodule Tracker.Accounts.OAuthConsent do
  @moduledoc "Persisted user consent for a registered OAuth client and granted scopes."

  use Ash.Resource,
    otp_app: :tracker,
    domain: Tracker.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "oauth_consents"
    repo Tracker.Repo
  end

  actions do
    defaults [:read, :destroy]

    create :grant do
      upsert? true
      upsert_identity :by_user_client
      accept [:user_id, :client_id, :scope]
      change set_attribute(:granted_at, &DateTime.utc_now/0)
    end
  end

  policies do
    bypass AshAuthentication.Checks.AshAuthenticationInteraction do
      authorize_if always()
    end

    policy always() do
      forbid_if always()
    end
  end

  attributes do
    uuid_v7_primary_key :id
    attribute :user_id, :uuid_v7, allow_nil?: false
    attribute :client_id, :uuid_v7, allow_nil?: false
    attribute :scope, :string, allow_nil?: false
    attribute :granted_at, :utc_datetime_usec, allow_nil?: false
  end

  identities do
    identity :by_user_client, [:user_id, :client_id]
  end
end
