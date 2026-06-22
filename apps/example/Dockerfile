FROM --platform=$BUILDPLATFORM golang:1.22-alpine AS build
ARG TARGETOS=linux
ARG TARGETARCH=amd64
WORKDIR /app
COPY main.go .
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH go build -o app main.go

FROM --platform=$TARGETPLATFORM alpine:3.19
RUN apk add --no-cache wget
WORKDIR /app
COPY --from=build /app/app .
EXPOSE 80
CMD ["./app"]
