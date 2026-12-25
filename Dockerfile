# C server + web gateway in one container (see render.yaml).
FROM debian:bookworm-slim AS build
RUN apt-get update && apt-get install -y --no-install-recommends gcc libc6-dev libsqlite3-dev make && rm -rf /var/lib/apt/lists/*
WORKDIR /src
COPY Makefile ./
COPY common ./common
COPY server ./server
# No CFLAGS_EXTRA: keep the real 180 s / 10 s auction timers.
RUN make bin/server

FROM python:3.13-slim-bookworm
RUN apt-get update && apt-get install -y --no-install-recommends libsqlite3-0 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
RUN useradd --system --no-create-home app && mkdir data logs && chown app data logs
COPY --from=build /src/bin/server ./bin/server
COPY web ./web
COPY deploy/start.sh ./deploy/start.sh
# POSIX TZ string, needs no tzdata: log times in Vietnam time (UTC+7).
ENV TZ=ICT-7 PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
USER app
EXPOSE 8080
CMD ["bash", "deploy/start.sh"]
