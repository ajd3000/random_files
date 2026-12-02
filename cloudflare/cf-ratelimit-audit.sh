#!/usr/bin/env bash
#
# Audit Cloudflare zones for rate limiting rules (http_ratelimit phase).
# Progress is printed every N completed zones. CSV only includes zones that
# have at least one rate limiting rule configured (enabled or disabled).
#
# Token permissions needed:
#   Zone:Read, Account Rulesets:Read (or Zone Config Rules:Read / Account WAF:Read)
#
# Dependencies: curl, jq
#
set -euo pipefail

CF_API="https://api.cloudflare.com/client/v4"
PROGRESS_EVERY=50
CONCURRENCY=20

usage() {
    cat << 'EOF'
Usage: cf-ratelimit-audit.sh -t <CF-API-TOKEN> [--account-id <ID>] [-o <outfile.csv>]

Scan all active zones for rate limiting rules. Only domains with at least one
configured rule (enabled or disabled) are written to the CSV.

Required:
  -t, --token TOKEN   Cloudflare API token

Optional:
  --account-id ID     Limit scan to one Cloudflare account
  -o, --output FILE   CSV path (default: cf_ratelimit_report_<timestamp>.csv)
  -j, --jobs N        Parallel API workers (default: 20)
  --progress N        Status line every N zones (default: 50)
  -h, --help          Show this help

Examples:
  export CLOUDFLARE_API_TOKEN='...'
  ./cf-ratelimit-audit.sh -t "$CLOUDFLARE_API_TOKEN"
  ./cf-ratelimit-audit.sh -t "$CLOUDFLARE_API_TOKEN" -j 30 --account-id abc123
EOF
}

error() { echo "Error: $*" >&2; }
info()  { echo "$*" >&2; }

require_cmds() {
    local missing=()
    for c in curl jq; do
        command -v "$c" >/dev/null 2>&1 || missing+=("$c")
    done
    if ((${#missing[@]})); then
        error "Missing required commands: ${missing[*]}"
        exit 1
    fi
}

TOKEN="${CLOUDFLARE_API_TOKEN:-}"
ACCOUNT_ID=""
OUT=""

while [[ $# -gt 0 ]]; do
    case "$1" in
        -t|--token) TOKEN="${2:-}"; shift 2 ;;
        --account-id) ACCOUNT_ID="${2:-}"; shift 2 ;;
        -o|--output) OUT="${2:-}"; shift 2 ;;
        -j|--jobs) CONCURRENCY="${2:-}"; shift 2 ;;
        --progress) PROGRESS_EVERY="${2:-}"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) error "Unknown argument: $1"; usage; exit 1 ;;
    esac
done

require_cmds

if [[ -z "$TOKEN" ]]; then
    error "Provide -t/--token or set CLOUDFLARE_API_TOKEN"
    exit 1
fi

if [[ -z "$OUT" ]]; then
    OUT="cf_ratelimit_report_$(date +%Y%m%d-%H%M%S).csv"
fi

TMPDIR_RUN=$(mktemp -d)
trap 'rm -rf "$TMPDIR_RUN"' EXIT

ZONES_FILE="$TMPDIR_RUN/zones.tsv"
COUNTER_FILE="$TMPDIR_RUN/counter"
MATCH_FILE="$TMPDIR_RUN/matches.csv"
ERROR_FILE="$TMPDIR_RUN/errors"

: > "$ZONES_FILE"
: > "$MATCH_FILE"
: > "$ERROR_FILE"
echo 0 > "$COUNTER_FILE"

info "Listing zones..."
page=1
total_zones=0
while :; do
    qs=("page=${page}" "per_page=50" "status=active")
    if [[ -n "$ACCOUNT_ID" ]]; then
        qs+=("account.id=${ACCOUNT_ID}")
    fi
    url="${CF_API}/zones?$(IFS='&'; echo "${qs[*]}")"

    resp=$(curl -sS "$url" \
        -H "Authorization: Bearer $TOKEN" \
        -H "Content-Type: application/json") || {
        error "Failed to list zones (page $page)"
        exit 1
    }

    if ! echo "$resp" | jq -e '.success == true' >/dev/null 2>&1; then
        msg=$(echo "$resp" | jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null || echo "unknown")
        error "Zone list failed (page $page): $msg"
        exit 1
    fi

    count=$(echo "$resp" | jq '.result | length')
    [[ "$count" -eq 0 ]] && break

    echo "$resp" | jq -r '.result[] | [.id, .name] | @tsv' >> "$ZONES_FILE"
    total_zones=$((total_zones + count))
    info "  listed page $page ($total_zones zones so far)"

    total_pages=$(echo "$resp" | jq -r '.result_info.total_pages // 1')
    [[ "$page" -ge "$total_pages" ]] && break
    page=$((page + 1))
done

echo "domain,zone_id,enabled_count,disabled_count,total_rules,rule_details" > "$OUT"

info "Scanning ${total_zones} zones with ${CONCURRENCY} workers -> $OUT"
info "Progress every ${PROGRESS_EVERY} zones"
info "---"

# Worker: check one zone. Args: zone_id zone_name
check_one() {
    local id=$1
    local name=$2
    local attempt=0
    local max_attempts=5
    local code body enabled disabled total details details_csv msg wait

    while (( attempt < max_attempts )); do
        attempt=$((attempt + 1))
        body=$(curl -sS -w "\n%{http_code}" \
            "${CF_API}/zones/${id}/rulesets/phases/http_ratelimit/entrypoint" \
            -H "Authorization: Bearer $TOKEN" \
            -H "Content-Type: application/json" \
            --connect-timeout 10 \
            --max-time 30) || {
            if (( attempt >= max_attempts )); then
                (
                    flock 9
                    echo "$name" >> "$ERROR_FILE"
                    n=$(cat "$COUNTER_FILE")
                    n=$((n + 1))
                    echo "$n" > "$COUNTER_FILE"
                    if (( n % PROGRESS_EVERY == 0 )); then
                        m=$(wc -l < "$MATCH_FILE" | tr -d ' ')
                        e=$(wc -l < "$ERROR_FILE" | tr -d ' ')
                        echo "[progress] checked=${n}/${total_zones} matched=${m} errors=${e} last=${name}" >&2
                    fi
                ) 9>"$TMPDIR_RUN/lock"
                return
            fi
            sleep $((attempt * 2))
            continue
        }

        code=$(echo "$body" | tail -n1)
        body=$(echo "$body" | sed '$d')

        if [[ "$code" == "429" ]]; then
            wait=$((attempt * 3))
            sleep "$wait"
            continue
        fi

        if [[ "$code" == "404" ]]; then
            :
        elif [[ "$code" == "200" ]]; then
            enabled=$(echo "$body" | jq '[.result.rules[]? | select(.enabled == true)] | length')
            disabled=$(echo "$body" | jq '[.result.rules[]? | select(.enabled == false)] | length')
            total=$((enabled + disabled))

            if [[ "$total" -gt 0 ]]; then
                details=$(echo "$body" | jq -r '
                    [.result.rules[]? |
                        (.description // .id) +
                        "[" + (if .enabled then "enabled" else "disabled" end) + "]"
                    ] | join("; ")
                ')
                details_csv=${details//\"/\"\"}
                (
                    flock 9
                    echo "${name},${id},${enabled},${disabled},${total},\"${details_csv}\"" >> "$MATCH_FILE"
                    echo "  MATCH: $name (enabled=$enabled disabled=$disabled)" >&2
                ) 9>"$TMPDIR_RUN/lock"
            fi
        else
            msg=$(echo "$body" | jq -r '[.errors[]?.message] | join("; ")' 2>/dev/null || echo "HTTP $code")
            (
                flock 9
                echo "$name" >> "$ERROR_FILE"
                echo "[error] $name: $msg" >&2
            ) 9>"$TMPDIR_RUN/lock"
        fi

        (
            flock 9
            n=$(cat "$COUNTER_FILE")
            n=$((n + 1))
            echo "$n" > "$COUNTER_FILE"
            if (( n % PROGRESS_EVERY == 0 || n == total_zones )); then
                m=$(wc -l < "$MATCH_FILE" | tr -d ' ')
                e=$(wc -l < "$ERROR_FILE" | tr -d ' ')
                echo "[progress] checked=${n}/${total_zones} matched=${m} errors=${e} last=${name}" >&2
            fi
        ) 9>"$TMPDIR_RUN/lock"
        return
    done
}

export -f check_one info
export CF_API TOKEN MATCH_FILE ERROR_FILE COUNTER_FILE TMPDIR_RUN PROGRESS_EVERY total_zones

# Feed "id<TAB>name" lines into parallel workers
# shellcheck disable=SC2016
xargs -P "$CONCURRENCY" -n 2 bash -c 'check_one "$1" "$2"' _ < "$ZONES_FILE"

if [[ -s "$MATCH_FILE" ]]; then
    cat "$MATCH_FILE" >> "$OUT"
fi

matched=$(wc -l < "$MATCH_FILE" | tr -d ' ')
errors=$(wc -l < "$ERROR_FILE" | tr -d ' ')
checked=$(cat "$COUNTER_FILE")

info "---"
info "Done. checked=${checked}/${total_zones} matched=${matched} errors=${errors}"
info "CSV (matches only): $OUT"
