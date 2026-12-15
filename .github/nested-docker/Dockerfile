# The worker's nested Docker and nothing else, for nested-docker-sysbox.yml: the same Ruby
# and the same Docker packages as Dockerfile.base, plus bin/nested-docker. Built with the
# repository root as its context and Dockerfile.base's RUBY_VERSION.
ARG RUBY_VERSION
FROM docker.io/library/ruby:$RUBY_VERSION-slim
RUN apt-get update -qq && \
    apt-get install --no-install-recommends -y ca-certificates curl iptables && \
    install -m 0755 -d /etc/apt/keyrings && \
    curl -fsSL https://download.docker.com/linux/debian/gpg -o /etc/apt/keyrings/docker.asc && \
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/debian $(. /etc/os-release && echo "$VERSION_CODENAME") stable" > /etc/apt/sources.list.d/docker.list && \
    apt-get update -qq && \
    apt-get install --no-install-recommends -y docker-ce docker-ce-cli docker-buildx-plugin containerd.io && \
    rm -rf /var/lib/apt/lists/*
COPY bin/nested-docker /rails/bin/nested-docker
