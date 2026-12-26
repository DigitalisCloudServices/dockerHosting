# Tools for test_security_events_e2e.bats: journald's own writer, and openssl.
FROM debian:trixie-slim
RUN apt-get update -qq \
    && apt-get install -y -qq --no-install-recommends openssl systemd-journal-remote \
    && rm -rf /var/lib/apt/lists/*
