import Config

config :symphony_elixir, :workflow_file_path,
  Path.expand("WORKFLOW.md", Path.dirname(__DIR__))

config :symphony_elixir, :server_port_override, 4000

config :symphony_elixir, SymphonyElixirWeb.Endpoint,
  code_reloader: true,
  live_reload: [
    patterns: [
      ~r"priv/static/.*(js|css|png|jpeg|jpg|gif|svg)$",
      ~r"lib/symphony_elixir_web/.*(ex|heex)$",
      ~r"lib/symphony_elixir/.*(ex)$"
    ]
  ]
