import Config

# PORT — when set, configures the server port used by HttpServer at boot.
# Complements the --port CLI flag; the CLI flag takes precedence when passed explicitly.
if port_str = System.get_env("PORT") do
  config :symphony_elixir, server_port_override: String.to_integer(port_str)
end

# PHX_HOST — when set, configures the bind address used by HttpServer at boot.
# Default when unset: "127.0.0.1" (from the Server schema default).
if host = System.get_env("PHX_HOST") do
  config :symphony_elixir, host_override: host
end

# PHX_SERVER — when "true", marks the Phoenix HTTP listener as enabled in the
# endpoint config. HttpServer.start_link still requires a port to actually bind.
if System.get_env("PHX_SERVER") == "true" do
  config :symphony_elixir, SymphonyElixirWeb.Endpoint, server: true
end
