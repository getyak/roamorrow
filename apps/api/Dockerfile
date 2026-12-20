FROM golang:1.27.5-alpine@sha256:116c17d8c68fa18fe4d06e6701246279c4640780f2b45d91282fa33b3bc8e3b1 AS builder
WORKDIR /app
COPY go.mod go.sum ./
RUN GOMAXPROCS=2 go mod download
COPY . .
ARG SOURCE_REVISION=unknown
RUN GOMAXPROCS=2 CGO_ENABLED=0 GOOS=linux go build -p 2 -ldflags "-X main.buildRevision=${SOURCE_REVISION}" -o /api-server .

FROM alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc
RUN apk --no-cache add ca-certificates \
    && addgroup -S app \
    && adduser -S -G app app
WORKDIR /app
COPY --from=builder /api-server .
# Harness migrations ship inside the runtime image (applied idempotently at
# startup or via `api-server migrate`).
COPY --from=builder /app/migrations /app/migrations
RUN chmod -R a+rX /app/migrations
USER app
EXPOSE 8080
ENTRYPOINT ["/app/api-server"]
