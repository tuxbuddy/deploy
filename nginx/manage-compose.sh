#!/bin/sh
# Only Docker user-defined networks use the embedded resolver. Helm and
# Kustomize keep their ClusterIP, and the host template keeps its own target.
set -eu
case "${1:-}" in
    legacy-ai|without-ai) mode=$1 ;;
    *) echo "expected legacy-ai or without-ai" >&2; exit 2 ;;
esac

render() {
    awk -v mode="$mode" '
        /^[[:space:]]*server manage-service:18080;[[:space:]]*$/ {
            n++
            print "        resolver 127.0.0.11 valid=2s;"
            print "        resolver_timeout 1s;"
            print "        server manage-service:18080 resolve max_fails=1 fail_timeout=3s;"
            next
        }
        mode == "without-ai" {
            sub(/proxy_pass http:\/\/ai-service:18000\/;/, "return 503;")
        }
        { print }
        END { if (n != 1) exit 1 }
    '
}

if [ "${2:-}" = --render ]; then
    render
    exit
fi

# The mounted input is read-only. Do not share the derived file across starts.
conf=$(mktemp /tmp/manage-compose.XXXXXX)
render < /etc/nginx/nginx.conf > "$conf"
nginx -t -c "$conf"
exec nginx -c "$conf" -g 'daemon off;'
