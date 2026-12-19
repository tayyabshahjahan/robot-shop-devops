#
# Build
#
# Dependencies are pinned in go.mod/go.sum. The original Dockerfile ran
# `go mod init && go get` at build time, which pulled whatever was newest and
# broke once go-sensor started requiring a newer Go than the base image.
#
# Build with the current Go release: the binary embeds Go's standard library,
# so its security fixes only arrive by rebuilding with a patched toolchain.
# go.mod's `go` line is the minimum version, not the one used here.
FROM golang:1.27-alpine AS build

WORKDIR /src

# Module download is its own layer, so code-only changes reuse the cache.
COPY go.mod go.sum ./
RUN go mod download

COPY *.go ./

# Static binary (no cgo) so it runs on a distroless base with no libc.
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/dispatch .

#
# Run
#
# distroless/static: no shell, no package manager, runs as uid 65532.
# dispatch is a pure queue consumer with no inbound port, so nothing to EXPOSE.
#
FROM gcr.io/distroless/static-debian12:nonroot

COPY --from=build /out/dispatch /dispatch

USER nonroot:nonroot

ENTRYPOINT ["/dispatch"]
