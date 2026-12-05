if Mix.env() == :dev and Application.get_env(:tracker, :offline, false) do
  Tracker.DevSeeds.run!()
end
