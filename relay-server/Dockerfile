FROM golang:1.23-alpine AS builder
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
RUN CGO_ENABLED=0 GOOS=linux go build -trimpath -ldflags="-s -w" -o /out/pixelvault-relay ./cmd/pixelvault-relay

FROM gcr.io/distroless/static-debian12:nonroot
COPY --from=builder /out/pixelvault-relay /pixelvault-relay
EXPOSE 8080
ENTRYPOINT ["/pixelvault-relay"]
