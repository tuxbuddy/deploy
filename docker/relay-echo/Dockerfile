# 中继全链路演练端点 HTTP 服务（manage#20）：静态 Go 二进制，抗 1k 并发。
FROM golang:1.27-alpine AS build
WORKDIR /src
COPY go.mod main.go ./
RUN CGO_ENABLED=0 go build -trimpath -ldflags "-s -w" -o /out/relay-echo .

FROM alpine:3.25
COPY --from=build /out/relay-echo /usr/local/bin/relay-echo
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/relay-echo"]
