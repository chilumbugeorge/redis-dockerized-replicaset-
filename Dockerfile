# syntax=docker/dockerfile:1
FROM ubuntu:24.04

ARG REDIS_SIGNING_FPR=7D18B3118601AE8E7164060C1DAFBC586C45B649

# Latest stable Redis from the official Redis APT repository.
# The "redis" metapackage pulls in redis-server, redis-sentinel and redis-tools.
# The signing key is checked against the fingerprint published in the Redis docs:
# https://redis.io/docs/latest/operate/oss_and_stack/install/install-stack/apt/
# gettext-base provides envsubst, which entrypoint.sh uses to render templates.
RUN set -eux; \
    export DEBIAN_FRONTEND=noninteractive; \
    apt-get update; \
    apt-get install -y --no-install-recommends ca-certificates curl gettext-base gpg; \
    curl -fsSL https://packages.redis.io/keys/deb -o /tmp/redis.asc; \
    gpg --show-keys --with-colons /tmp/redis.asc | grep -q "^fpr:*${REDIS_SIGNING_FPR}:"; \
    gpg --dearmor -o /usr/share/keyrings/redis-archive-keyring.gpg /tmp/redis.asc; \
    rm -rf /tmp/redis.asc /root/.gnupg; \
    chmod 644 /usr/share/keyrings/redis-archive-keyring.gpg; \
    . /etc/os-release; \
    echo "deb [signed-by=/usr/share/keyrings/redis-archive-keyring.gpg] https://packages.redis.io/deb ${VERSION_CODENAME} main" \
        > /etc/apt/sources.list.d/redis.list; \
    apt-get update; \
    apt-get install -y --no-install-recommends redis redis-server redis-sentinel redis-tools; \
    apt-get purge -y --auto-remove curl gpg; \
    rm -rf /var/lib/apt/lists/*; \
    redis-server --version; \
    command -v redis-sentinel

# Read-only templates. The runtime copies live in /data, which Redis can rewrite.
# COPY keeps the host's file modes, so set them explicitly: Redis runs as an
# unprivileged user and could not read templates that are owner-only on the host.
COPY config/ /etc/redis-lab/templates/
RUN chmod -R u=rwX,go=rX /etc/redis-lab
COPY --chmod=0755 entrypoint.sh /usr/local/bin/entrypoint.sh

RUN install -d -o redis -g redis -m 0750 /data

# A new named volume mounted on /data inherits the redis ownership set above.
USER redis
WORKDIR /data
VOLUME /data

EXPOSE 6379 26379

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
