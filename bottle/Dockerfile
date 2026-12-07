# syntax = docker/dockerfile:1
#
# Cloud in a Bottle image for Sure. Built from the repo root (cloudinabottle.toml: image = "bottle/Dockerfile").
#
# The build stages mirror upstream's ../Dockerfile; keep them in step when syncing upstream. The runtime stage adds
# what upstream gets from docker compose: a Postgres server, Redis, and a supervisor (bottle/start.sh) that runs
# Postgres, Redis, Puma and Sidekiq in this one container.

# Must match ../.ruby-version (the upstream sync workflow keeps it in step).
ARG RUBY_VERSION=3.4.13
# Postgres server major version. Changing it on an installed app needs a dump and restore: start.sh refuses to start
# a cluster made by a different major version.
ARG PG_MAJOR=18

FROM docker.io/library/ruby:$RUBY_VERSION-slim AS base
ARG PG_MAJOR

WORKDIR /rails

# Same base packages as upstream, plus the Postgres server (instead of only the client), Redis, and tini.
RUN apt-get update -qq \
    && apt-get install --no-install-recommends -y ca-certificates curl libvips libyaml-0-2 procps libjemalloc2 poppler-utils \
    && install -d /usr/share/postgresql-common/pgdg \
    && curl -fsSL -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc https://www.postgresql.org/media/keys/ACCC4CF8.asc \
    && . /etc/os-release \
    && echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt.postgresql.org/pub/repos/apt ${VERSION_CODENAME}-pgdg main" > /etc/apt/sources.list.d/pgdg.list \
    && apt-get update -qq \
    && apt-get install --no-install-recommends -y "postgresql-${PG_MAJOR}" "postgresql-client-${PG_MAJOR}" redis-server tini \
    && rm -rf /var/lib/apt/lists /var/cache/apt/archives

ARG BUILD_COMMIT_SHA
ENV RAILS_ENV="production" \
    BUNDLE_DEPLOYMENT="1" \
    BUNDLE_PATH="/usr/local/bundle" \
    BUNDLE_WITHOUT="development" \
    BUILD_COMMIT_SHA=${BUILD_COMMIT_SHA}

FROM base AS build

RUN apt-get update -qq \
    && apt-get install --no-install-recommends -y build-essential libpq-dev git pkg-config libyaml-dev \
    && rm -rf /var/lib/apt/lists /var/cache/apt/archives

COPY .ruby-version Gemfile Gemfile.lock ./
RUN bundle install \
    && rm -rf ~/.bundle/ "${BUNDLE_PATH}"/ruby/*/cache "${BUNDLE_PATH}"/ruby/*/bundler/gems/*/.git \
    && bundle exec bootsnap precompile --gemfile -j 0

COPY . .

RUN bundle exec bootsnap precompile -j 0 app/ lib/

RUN SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile

FROM base
ARG PG_MAJOR

RUN groupadd --system --gid 1000 rails && \
    useradd rails --uid 1000 --gid 1000 --create-home --shell /bin/bash

COPY --chown=rails:rails --from=build "${BUNDLE_PATH}" "${BUNDLE_PATH}"
COPY --chown=rails:rails --from=build /rails /rails

ENV PATH="/usr/lib/postgresql/${PG_MAJOR}/bin:${PATH}" \
    PG_MAJOR=${PG_MAJOR} \
    SELF_HOSTED="true" \
    # TLS ends at the Cloud in a Bottle router, which forwards plain HTTP with X-Forwarded-Proto. Rails takes the
    # scheme from that header, so URLs and secure cookies follow whatever the visitor used.
    RAILS_FORCE_SSL="false" \
    RAILS_ASSUME_SSL="false" \
    RAILS_LOG_TO_STDOUT="true" \
    BOTTLE_OWNER_SSO="true"

# start.sh runs as root to fix up data-dir ownership, then drops to the postgres and rails users.
EXPOSE 8080
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["/rails/bottle/start.sh"]
