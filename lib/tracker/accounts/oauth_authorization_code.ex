defmodule Tracker.Accounts.OAuthAuthorizationCode do
  @moduledoc "Short-lived, single-use OAuth authorization codes bound to PKCE and resource."

  use Ash.Resource,
    otp_app: :tracker,
    domain: Tracker.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAuthentication.Oauth2Server.AuthorizationCodeResource]

  postgres do
    table "oauth_authorization_codes"
    repo Tracker.Repo
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      accept [
        :client_id,
        :user_id,
        :redirect_uri,
        :code_challenge,
        :scope,
        :resource_uri,
        :expires_at
      ]
    end

    update :consume do
      accept []

      validate absent(:consumed_at) do
        message "code already used"
      end

      change atomic_update(:consumed_at, expr(now()))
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
    attribute :client_id, :uuid_v7, allow_nil?: false
    attribute :user_id, :uuid_v7, allow_nil?: false
    attribute :redirect_uri, :string, allow_nil?: false
    attribute :code_challenge, :string, allow_nil?: false, sensitive?: true
    attribute :scope, :string, allow_nil?: false
    attribute :resource_uri, :string, allow_nil?: false
    attribute :expires_at, :utc_datetime_usec, allow_nil?: false
    attribute :consumed_at, :utc_datetime_usec
  end
end
