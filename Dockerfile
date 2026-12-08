# The sync container: rhema, the port's toolchain, and the tools the
# agent needs to read upstream and verify its work. The scripts and the
# agent instructions are NOT baked in: bin/sync mounts the repository
# read-only at /opt/sync, so edits take effect without a rebuild.

ARG RUST_IMAGE=rust:1-bookworm

FROM ${RUST_IMAGE} AS rhema
# Pin the harness for the length of the experiment; every run records
# `rhema --version`, so a bump shows up in the data.
ARG RHEMA_REPO=https://github.com/vhaudiquet/rhema.git
ARG RHEMA_REF=v0.5.3
RUN apt-get update && apt-get install -y --no-install-recommends libdbus-1-dev pkg-config \
    && rm -rf /var/lib/apt/lists/*
RUN git clone --depth 1 --branch "${RHEMA_REF}" "${RHEMA_REPO}" /src/rhema
WORKDIR /src/rhema
RUN cargo build --release --locked -p rhema-code \
    && install -m 0755 target/release/rhema /usr/local/bin/rhema

FROM ${RUST_IMAGE}
ARG WITH_JVM=1
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        ca-certificates curl git jq python3 nodejs npm ripgrep fd-find \
        less file procps util-linux libdbus-1-3; \
    if [ "${WITH_JVM}" = 1 ]; then \
        apt-get install -y --no-install-recommends openjdk-17-jdk-headless maven; \
    fi; \
    ln -s /usr/bin/fdfind /usr/local/bin/fd; \
    curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /usr/share/keyrings/githubcli-archive-keyring.gpg; \
    echo "deb [signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list; \
    apt-get update; apt-get install -y --no-install-recommends gh; \
    rm -rf /var/lib/apt/lists/*
RUN rustup target add wasm32-unknown-unknown
COPY --from=rhema /usr/local/bin/rhema /usr/local/bin/rhema

# Everything stateful lives under /state (one host directory):
#   /state/work   clones, cargo and maven caches
#   /state/data   the experiment log (its own git repository)
#   /state/home   rhema's config, credentials, and caches
ENV HOME=/state/home \
    CARGO_HOME=/state/work/cargo \
    MAVEN_OPTS=-Dmaven.repo.local=/state/work/m2 \
    SYNC_HOME=/opt/sync \
    STATE=/state
WORKDIR /state
ENTRYPOINT ["/opt/sync/lib/sync.sh"]
