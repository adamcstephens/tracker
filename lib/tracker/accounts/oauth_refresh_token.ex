defmodule Tracker.Accounts.OAuthRefreshToken do
  @moduledoc "Hashed refresh tokens with atomic rotation and chain-wide replay revocation."

  use Ash.Resource,
    otp_app: :tracker,
    domain: Tracker.Accounts,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAuthentication.Oauth2Server.RefreshTokenResource]

  postgres do
    table "oauth_refresh_tokens"
    repo Tracker.Repo
  end

  actions do
    defaults [:read, :destroy]

    create :issue do
      accept [
        :id,
        :chain_id,
        :generation,
        :token_hash,
        :client_id,
        :user_id,
        :scope,
        :resource_uri,
        :expires_at
      ]
    end

    update :rotate do
      argument :rotated_to_id, :uuid_v7, allow_nil?: false
      accept []
      change AshAuthentication.Oauth2Server.Changes.RotateRefreshToken
    end

    update :revoke do
      accept []
      change atomic_update(:revoked_at, expr(now()))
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
    attribute :id, :uuid_v7 do
      primary_key? true
      allow_nil? false
      default &Ash.UUIDv7.generate/0
      writable? true
    end

    attribute :token_hash, :string, allow_nil?: false, sensitive?: true
    attribute :client_id, :uuid_v7, allow_nil?: false
    attribute :user_id, :uuid_v7, allow_nil?: false
    attribute :scope, :string, allow_nil?: false
    attribute :resource_uri, :string, allow_nil?: false
    attribute :expires_at, :utc_datetime_usec, allow_nil?: false
    attribute :chain_id, :uuid_v7, allow_nil?: false
    attribute :generation, :integer, allow_nil?: false, default: 0
    attribute :rotated_to_id, :uuid_v7
    attribute :rotated_at, :utc_datetime_usec
    attribute :revoked_at, :utc_datetime_usec
  end

  identities do
    identity :by_token_hash, [:token_hash]
  end
end
