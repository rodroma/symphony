# ──────────────────────────────────────────────────────────────────────────────
# Build stage
# ──────────────────────────────────────────────────────────────────────────────
FROM hexpm/elixir:1.19.5-erlang-28.0-debian-bookworm-20260406-slim AS build

# Install build-time system dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    git \
  && rm -rf /var/lib/apt/lists/*

WORKDIR /app

ENV MIX_ENV=prod

# Install hex + rebar
RUN mix local.hex --force && mix local.rebar --force

# Fetch and compile dependencies first (layer-cached until mix files change)
COPY mix.exs mix.lock ./
RUN mix deps.get --only prod && mix deps.compile

# Copy full source tree and build the escript
COPY . .
RUN mix escript.build

# ──────────────────────────────────────────────────────────────────────────────
# Runtime stage
# Using the same hexpm/elixir base so Erlang/OTP is present without extra work.
# ──────────────────────────────────────────────────────────────────────────────
FROM hexpm/elixir:1.19.5-erlang-28.0-debian-bookworm-20260406-slim AS runtime

# Install runtime system dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    git \
    openssh-client \
    ca-certificates \
    curl \
    locales \
  && rm -rf /var/lib/apt/lists/*

# Configure UTF-8 locale
ENV LANG=C.UTF-8

WORKDIR /app

# Copy the built escript from the build stage
COPY --from=build /app/bin/symphony /app/bin/symphony

# Bake in the default workflow config (users can override by mounting their own)
COPY WORKFLOW.md /app/WORKFLOW.md

# Copy and configure the entrypoint script
COPY docker-entrypoint.sh /app/docker-entrypoint.sh
RUN chmod +x /app/docker-entrypoint.sh

ENTRYPOINT ["/app/docker-entrypoint.sh"]
