defmodule Tracker.Secrets do
  @moduledoc "Runtime authentication secrets and domain-separated OAuth signing material."

  use AshAuthentication.Secret

  def secret_for([:signing_secret], Tracker.Oauth2Server, _opts, _context) do
    with {:ok, secret} <- Application.fetch_env(:tracker, :token_signing_secret) do
      {:ok, :crypto.mac(:hmac, :sha256, secret, "tracker:oauth2:signing:v1")}
    else
      :error -> :error
    end
  end

  def secret_for(
        [:authentication, :tokens, :signing_secret],
        Tracker.Accounts.User,
        _opts,
        _context
      ) do
    Application.fetch_env(:tracker, :token_signing_secret)
  end

  def secret_for(
        [:authentication, :strategies, :github, :client_id],
        Tracker.Accounts.User,
        _,
        _context
      ) do
    get_github_config(:client_id)
  end

  def secret_for(
        [:authentication, :strategies, :github, :client_secret],
        Tracker.Accounts.User,
        _,
        _context
      ) do
    get_github_config(:client_secret)
  end

  defp get_github_config(key) do
    Application.get_env(:tracker, :github, [])
    |> Keyword.fetch(key)
  end
end
