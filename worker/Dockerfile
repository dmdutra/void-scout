FROM debian:bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl jq mawk postgresql-client \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app
COPY worker.sh parse-template.awk ./
COPY lib/ ./lib/

ENTRYPOINT ["bash", "/app/worker.sh"]
