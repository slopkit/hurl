FROM golang:1.22-alpine AS build
WORKDIR /app
COPY main.go .
RUN go build -o app main.go

FROM alpine:3.19
WORKDIR /app
COPY --from=build /app/app .
EXPOSE 80
CMD ["./app"]
