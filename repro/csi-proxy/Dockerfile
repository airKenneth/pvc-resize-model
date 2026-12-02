FROM golang:1.24 AS builder
WORKDIR /src
COPY go.mod main.go ./
RUN go mod tidy && CGO_ENABLED=0 go build -o /csi-proxy .

FROM gcr.io/distroless/static-debian12
COPY --from=builder /csi-proxy /csi-proxy
ENTRYPOINT ["/csi-proxy"]
