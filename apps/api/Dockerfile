FROM golang:1.27.5-alpine@sha256:8a75a689dd0c842764e6df05ff6d8a06fd2c2824f3668352f747bef28e6b39fa AS builder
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
