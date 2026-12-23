# The image holds the webhook server, workers, reports and the metrics exporter.
# Kubernetes picks which one to run. See docs/kubernetes.md.
FROM ruby:3.4.13-slim@sha256:b52345aadece7434239b7d331ac4e812e79ebbb1d27b9180b2c2685e880fdd8d AS gems
WORKDIR /keystone
ENV BUNDLE_FROZEN=true BUNDLE_WITH=postgres BUNDLE_JOBS=4
COPY Gemfile Gemfile.lock .ruby-version ./
# The compiler is only for bigdecimal, and stays behind in this stage. The
# lockfile names ready-built copies of the SQLite and PostgreSQL gems.
RUN apt-get update -qq \
 && apt-get install -y -qq --no-install-recommends gcc libc6-dev make > /dev/null
RUN gem install --no-document "bundler:$(tail -n 1 Gemfile.lock | tr -d ' ')" \
 && bundle install \
 && rm -rf /usr/local/bundle/cache

FROM ruby:3.4.13-slim@sha256:b52345aadece7434239b7d331ac4e812e79ebbb1d27b9180b2c2685e880fdd8d AS keystone
WORKDIR /keystone
# Nothing is written to disk, so Bundler must not look for a home directory.
ENV BUNDLE_FROZEN=true BUNDLE_WITH=postgres BUNDLE_USER_HOME=/usr/local/bundle RUBY_YJIT_ENABLE=1
COPY --from=gems /usr/local/bundle /usr/local/bundle
COPY Gemfile Gemfile.lock .ruby-version LICENSE ./
COPY lib lib
COPY bin bin
USER 10001:10001
CMD ["bin/shopify-webhook"]

# A stand-in for Shopify, used only by the demo cluster.
FROM keystone AS demo-shopify
COPY test/kubernetes/shopify_simulator.rb test/kubernetes/
CMD ["test/kubernetes/shopify_simulator.rb"]
