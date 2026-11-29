#!/bin/bash
# Validator for the OpenTelemetry Collector provider.
# Called as: printf '%s' "<auth-header>" | bash opentelemetry.validate.sh "<endpoint-url>"
# The auth header arrives on stdin, never as an argument, so `ps` cannot show it.
# Exit 0 if both values are well-formed; non-zero with a message on stderr.
#
# Unlike NR (single licence key), OTel needs two operator-supplied values:
#   stdin — the value for the OTLP Authorization header (e.g. "Bearer xxx",
#        "Basic xxx", "api-key xxx"). We validate that it's non-empty and
#        contains only printable ASCII (no CR/LF, no controls — those would
#        forge headers).
#   $1 — the OTLP/HTTPS endpoint URL. Must be https://<host>[:port][/path].
#        http:// is rejected — egress allowlist is 443/tcp only.

set -e

auth=""
IFS= read -r -d '' auth || true
endpoint="${1:-}"

if [[ -z "$auth" ]]; then
    echo "ERROR: OTLP auth header value is empty (--observability-key-file=...)" >&2
    exit 1
fi

# Reject CR/LF and other controls (header-injection guard); require printable.
if [[ "$auth" =~ [[:cntrl:]] ]]; then
    echo "ERROR: OTLP auth header contains control characters" >&2
    exit 1
fi
if [[ ! "$auth" =~ ^[[:print:]]+$ ]]; then
    echo "ERROR: OTLP auth header must be printable ASCII" >&2
    exit 1
fi

if [[ -z "$endpoint" ]]; then
    echo "ERROR: OTLP endpoint URL is empty (--observability-endpoint=...)" >&2
    exit 1
fi

if [[ ! "$endpoint" =~ ^https://[A-Za-z0-9._-]+(:[0-9]+)?(/.*)?$ ]]; then
    echo "ERROR: OTLP endpoint must be https://<host>[:port][/path] (got: $endpoint)" >&2
    exit 1
fi

exit 0
