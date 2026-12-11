# Shatter as a release, for the lab in lab/compose.yaml. Build context is the
# repo root (see lab/Dockerfile.dockerignore).
FROM elixir:1.19 AS build
ENV MIX_ENV=prod
WORKDIR /src
RUN mix local.hex --force && mix local.rebar --force
COPY mix.exs mix.lock ./
COPY config config
RUN mix deps.get --only prod && mix deps.compile
COPY lib lib
COPY rel rel
RUN mix release --path /rel/shatter

# Same Debian and OTP as the build stage (elixir:1.19 is trixie, OTP 28).
FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
      libstdc++6 libncurses6 openssl ca-certificates curl iproute2 \
    && rm -rf /var/lib/apt/lists/*
ENV LANG=C.UTF-8 RELEASE_TMP=/tmp
WORKDIR /data
COPY --from=build /rel/shatter /rel/shatter
EXPOSE 67/udp 4000/tcp
CMD ["/rel/shatter/bin/shatter", "start"]
