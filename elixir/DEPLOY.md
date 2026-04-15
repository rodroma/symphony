# Deploying Symphony to Fly.io

## Prerequisites

- [flyctl](https://fly.io/docs/flyctl/install/) installed
- Fly.io account (`fly auth login`)

## Initial setup

```sh
# 1. Launch the app (creates fly.toml with your app name — keep fly.toml)
fly launch --no-deploy

# 2. Set required secrets
fly secrets set ANTHROPIC_API_KEY=<your-anthropic-key> LINEAR_API_KEY=<your-linear-key>

# 3. Create the persistent volume for agent workspaces
fly volumes create symphony_workspaces --region iad --size 10

# 4. Deploy
fly deploy
```

> **Note:** The `fly launch` command will prompt you to rename the app.
> Keep the generated `fly.toml` (or commit your updated version) before deploying.

## Updating

```sh
fly deploy
```

## Environment variables

| Variable | Description | Default in fly.toml |
|---|---|---|
| `ANTHROPIC_API_KEY` | Anthropic API key for the agent | — (set via `fly secrets`) |
| `LINEAR_API_KEY` | Linear API key for issue tracking | — (set via `fly secrets`) |
| `WORKSPACE_ROOT` | Root path for agent workspaces | `/data/workspaces` |
| `PHX_HOST` | Phoenix host binding | `0.0.0.0` |

## Monitoring

```sh
# Stream live logs
fly logs

# Check machine status
fly status

# Open a remote console
fly ssh console
```

## Volume management

Agent workspaces are stored on a persistent Fly volume at `/data/workspaces`.
The volume is created during initial setup and survives deploys.

```sh
# List volumes
fly volumes list

# Extend volume size if needed
fly volumes extend <volume-id> --size 20
```
