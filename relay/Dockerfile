# syntax=docker/dockerfile:1
# gato-relay image: static-ish Rust binary on distroless/cc (glibc, no shell), non-root.
#   docker build --platform linux/arm64 -t gato-relay relay/
# Usually built through infra/docker/docker-compose.yml.

FROM rust:1.100-bookworm AS build
WORKDIR /src
COPY Cargo.toml Cargo.lock rustfmt.toml ./
COPY src ./src
COPY migrations ./migrations
# Cache mounts keep the crates.io index and compiled deps between builds.
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/src/target \
    cargo build --release --locked \
 && install -m 755 target/release/gato-relay /gato-relay

FROM gcr.io/distroless/cc-debian12:nonroot
COPY --from=build /gato-relay /usr/local/bin/gato-relay
USER nonroot:nonroot
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/gato-relay", "-c", "/etc/gato/relay.toml"]
CMD ["serve"]
