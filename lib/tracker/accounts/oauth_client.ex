defmodule Tracker.Accounts.OAuthClient do
  @moduledoc "Registered public OAuth clients for MCP authorization."

  use Ash.Resource,
    otp_app: :tracker,
    domain: Tracker.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAuthentication.Oauth2Server.ClientResource]

  postgres do
    table "oauth_clients"
    repo Tracker.Repo
  end

  actions do
    defaults [:read, :destroy]

    create :register do
      accept [
        :client_name,
        :redirect_uris,
        :grant_types,
        :response_types,
        :token_endpoint_auth_method,
        :scope
      ]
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
    attribute :client_name, :string, allow_nil?: false, public?: true
    attribute :redirect_uris, {:array, :string}, allow_nil?: false, public?: true
    attribute :grant_types, {:array, :string}, public?: true
    attribute :response_types, {:array, :string}, public?: true
    attribute :token_endpoint_auth_method, :string, public?: true
    attribute :scope, :string, public?: true
    attribute :cimd_url, :string
    attribute :last_used_at, :utc_datetime_usec
    timestamps()
  end
end
