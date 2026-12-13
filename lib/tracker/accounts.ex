defmodule Tracker.Accounts do
  use Ash.Domain, otp_app: :tracker, extensions: [AshAdmin.Domain]

  admin do
    show? true
  end

  resources do
    resource Tracker.Accounts.ApiToken
    resource Tracker.Accounts.OAuthClient
    resource Tracker.Accounts.OAuthAuthorizationCode
    resource Tracker.Accounts.OAuthRefreshToken
    resource Tracker.Accounts.OAuthConsent
    resource Tracker.Accounts.Token
    resource Tracker.Accounts.User
    resource Tracker.Accounts.UserIdentity
  end
end
