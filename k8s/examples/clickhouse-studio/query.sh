#!/usr/bin/env bash
# Read SQL from standard input. Fetch the password into the encrypted exec stream.
set -euo pipefail
k=(kubectl --context=prod-studio -n clickhouse)
[[ "$("${k[@]}" config view --minify -o jsonpath='{.clusters[0].cluster.server}')" == "https://10.10.30.31:6443" ]] || {
  echo 'Unexpected prod-studio endpoint.' >&2
  exit 1
}
if [[ -t 0 ]]; then
  echo "Pass SQL on stdin, for example  echo 'SELECT version()' | ./query.sh" >&2
  exit 2
fi
# The remote shell expands the password variable only inside the container.
# shellcheck disable=SC2016
{
  "${k[@]}" get secret clickhouse-auth -o go-template='{{index .data "password" | base64decode}}{{"\n"}}'
  cat
} | "${k[@]}" exec -i clickhouse-0 -c clickhouse -- /bin/sh -ec '
  IFS= read -r CLICKHOUSE_PASSWORD
  test -n "$CLICKHOUSE_PASSWORD"
  export CLICKHOUSE_PASSWORD
  exec clickhouse-client --host 127.0.0.1 --user ch_admin --multiquery
'
