FROM rust:1.83-slim AS builder
WORKDIR /app
COPY Cargo.toml ./
COPY crates ./crates
RUN cargo build --release -p hippo-relay

FROM debian:bookworm-slim
RUN useradd -r -s /bin/false hippo
COPY --from=builder /app/target/release/hippo-relay /usr/local/bin/hippo-relay
USER hippo
EXPOSE 8443
ENTRYPOINT ["/usr/local/bin/hippo-relay"]
