# syntax=docker/dockerfile:1

# ---- build ----
FROM golang:1.27.5@sha256:3e9fdd830830e9c6005d172aefd8a14aa1fd193c9975c6cb244b7810173f6d1a AS build
WORKDIR /src

# Cache modules first.
COPY go.mod go.sum ./
RUN --mount=type=cache,target=/go/pkg/mod go mod download

COPY . .
# VERSION is injected by CI (docker metadata-action) and stamped into the binary.
ARG VERSION=dev
# CGO disabled: modernc.org/sqlite is pure Go, so the binary is fully static
# and runs on distroless/static (and scratch).
RUN --mount=type=cache,target=/go/pkg/mod \
    --mount=type=cache,target=/root/.cache/go-build \
    CGO_ENABLED=0 GOOS=linux go build -trimpath \
      -ldflags="-s -w -X main.version=${VERSION}" \
      -o /out/go-bookshelf ./cmd/go-bookshelf

# The SQLite database and the cover cache live in /data, pre-created and owned
# by the distroless nonroot user (65532:65532) since the final image has no
# shell to mkdir or chown at runtime. A Postgres deployment never touches it.
RUN mkdir -p /out/data && chown 65532:65532 /out/data

# ---- runtime ----
FROM gcr.io/distroless/static-debian13:nonroot@sha256:8ce6dd87e9823c5b48dcfb2c8604714ccb351ce59607327bcc4957448da279b5
COPY --from=build /out/go-bookshelf /usr/local/bin/go-bookshelf
# The only outbound HTTPS go-bookshelf makes is OIDC discovery and token
# exchange, and that is enough to need a CA bundle. Pin it explicitly rather
# than depend on a future base tag still shipping one.
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY --from=build --chown=65532:65532 /out/data /data

# The database path and data directory are the only settings baked in, and they
# describe the default single-box deployment: SQLite in /data. Every other
# application setting is entered in the app at /setup and stored in the database
# - except GOBOOKSHELF_SECRETS_KEY, which encrypts those stored credentials and
# must be supplied at run time:
#
#   docker run -e GOBOOKSHELF_SECRETS_KEY="$(openssl rand -base64 32)" ...
#
# There is deliberately no default: a baked-in key would be the same on every
# installation of this image.
#
# To run on Postgres instead, clear both of these and supply a DSN. Nothing is
# then written to local disk - cover images included - so the volume below goes
# unused and the container can be rescheduled onto any node:
#
#   docker run \
#     -e GOBOOKSHELF_DB_DRIVER=postgres \
#     -e GOBOOKSHELF_DB_DSN="postgres://bookshelf:PASSWORD@db.example.com:5432/bookshelf?sslmode=require" \
#     -e GOBOOKSHELF_DB_PATH= -e GOBOOKSHELF_DATA_DIR= ...
ENV GOBOOKSHELF_DB_DRIVER=sqlite \
    GOBOOKSHELF_DB_PATH=/data/go-bookshelf.db \
    GOBOOKSHELF_DATA_DIR=/data

# Kept for SQLite installations. A Postgres one leaves it empty.
VOLUME ["/data"]
EXPOSE 8080
USER nonroot:nonroot
ENTRYPOINT ["/usr/local/bin/go-bookshelf"]
