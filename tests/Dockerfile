# Offline test environment: every tool `make validate` and the tests need,
# pinned to the versions the homelab runs (burndev: Debian 13, Docker 29.10,
# Compose v5.8.1, kubectl v1.36.0; kwsdisplay: Prometheus 3.13.2).
#
#   make test-image                      build it (needs network once)
#   make validate-container              run make validate inside it
#
# The image holds tools only; the repo is mounted read-only at /repo and
# copied into the container's /work, so a test can never write to the host.
FROM docker:29.10.2-cli@sha256:7033d6e9290fd5ef08d3844decb87257ec87670a62865d5be57f8fa10bbb3a08 AS dockercli
FROM prom/prometheus:v3.13.2@sha256:508729e0e2d18e11fd742a5a5ca70e557b940a93948c3c95fd0123a6fd538b69 AS prometheus

FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0
ARG KUBECTL_VERSION=v1.36.0
ARG KUBECTL_SHA256=123d8c8844f46b1244c547fffb3c17180c0c26dac9890589fe7e67763298748e

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      bash ca-certificates coreutils curl findutils gawk git gnupg grep make \
      python3 python3-venv python3-yaml rsync sed util-linux procps \
      rsyslog logrotate \
 && rm -rf /var/lib/apt/lists/*

# Docker CLI and the Compose plugin: `docker compose config` (policy) needs
# no daemon. Integration tests talk to a separate, disposable daemon.
COPY --from=dockercli /usr/local/bin/docker /usr/local/bin/docker
COPY --from=dockercli /usr/local/libexec/docker/cli-plugins/docker-compose /usr/local/libexec/docker/cli-plugins/docker-compose
COPY --from=prometheus /bin/promtool /usr/local/bin/promtool

RUN curl -sSfLo /usr/local/bin/kubectl "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
 && echo "${KUBECTL_SHA256}  /usr/local/bin/kubectl" | sha256sum -c - \
 && chmod 755 /usr/local/bin/kubectl

# Python tools and Ansible collections at the repo's pins, in the same place
# the Makefile expects them (iac/ansible/.venv, iac/ansible/collections).
COPY iac/ansible/requirements.txt iac/ansible/requirements.yml /opt/pins/
RUN python3 -m venv /opt/venv \
 && /opt/venv/bin/pip install --no-cache-dir -r /opt/pins/requirements.txt \
 && /opt/venv/bin/ansible-galaxy collection install -r /opt/pins/requirements.yml -p /opt/collections

RUN useradd -m tester && git config --system safe.directory '*'
COPY tests/container-entry.sh /usr/local/bin/container-entry
USER tester
WORKDIR /work
ENTRYPOINT ["container-entry"]
CMD ["make", "validate"]
