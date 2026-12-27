# Supply a verified Linux arm64 release binary named ai-agent as the build context.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e
RUN addgroup -g 10001 terminal && adduser -D -u 10001 -G terminal -s /bin/sh terminal
COPY --chmod=0555 ai-agent /usr/local/bin/ai-agent
ENV HOME=/home/terminal SHELL=/bin/sh TERM=xterm-256color
USER 10001:10001
WORKDIR /home/terminal
ENTRYPOINT ["/usr/local/bin/ai-agent"]
