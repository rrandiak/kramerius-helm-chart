#!/bin/sh
# Verify declared search-crawler addresses before fake-crawler.sql runs.
# Failed DNS lookups are recorded as unknown (empty PTR), never as fake.
set -eu

MAX_LOOKUPS=${MAX_CRAWLER_LOOKUPS:-200}
QUERY="$(clickhouse client --host="$CH_HOST" --format=TSVRaw --param_max_lookups="$MAX_LOOKUPS" --query "
    SELECT concat(remote_addr, '\t', claimed)
    FROM
    (
        SELECT remote_addr,
            if(match(http_user_agent, '(?i)Googlebot'), 'googlebot', 'bingbot') AS claimed,
            count() AS requests
        FROM default.nginx_access_logs
        WHERE timestamp >= now64(3) - INTERVAL 1 HOUR
          AND timestamp < now64(3)
          AND ua_class = 'search-bot'
          AND (match(http_user_agent, '(?i)Googlebot') OR match(http_user_agent, '(?i)Bingbot'))
          AND remote_addr != ''
        GROUP BY remote_addr, claimed
    ) AS claims
    WHERE (remote_addr, claimed) NOT IN
    (
        SELECT ip, claimed
        FROM default.crawler_verifications FINAL
        WHERE checked_at >= now() - INTERVAL 24 HOUR
          AND checked_at < now64(3)
    )
    ORDER BY requests DESC
    LIMIT {max_lookups:UInt64}
    FORMAT TSVRaw")"

queries=$(mktemp)
trap 'rm -f "$queries"' EXIT HUP INT TERM

lookup() {
    if command -v timeout >/dev/null 2>&1; then
        timeout 4 nslookup "$@" 2>&1
    else
        nslookup "$@" 2>&1
    fi
}

# BusyBox nslookup (the ClickHouse image) does not reverse a bare address when -type is
# given: it looks the address up as a host name and answers NXDOMAIN, which made every
# genuine crawler look unverified. Ask for the in-addr.arpa / ip6.arpa name instead.
# Prints nothing for a form it does not handle (IPv4-mapped IPv6), which stays unknown.
reverse_name() {
    printf '%s\n' "$1" | awk '
        /:/ && /\./ { exit }
        /:/ {
            n = split($0, halves, "::")
            nl = halves[1] == "" ? 0 : split(halves[1], l, ":")
            nr = (n < 2 || halves[2] == "") ? 0 : split(halves[2], r, ":")
            hex = ""
            for (i = 1; i <= nl; i++) hex = hex pad(l[i])
            for (i = 0; i < 8 - nl - nr; i++) hex = hex "0000"
            for (i = 1; i <= nr; i++) hex = hex pad(r[i])
            name = ""
            for (i = length(hex); i >= 1; i--) name = name substr(hex, i, 1) "."
            print tolower(name) "ip6.arpa"
            exit
        }
        {
            split($0, o, ".")
            print o[4] "." o[3] "." o[2] "." o[1] ".in-addr.arpa"
        }
        function pad(group) { while (length(group) < 4) group = "0" group; return group }
    '
}

while IFS="$(printf '\t')" read -r ip claimed; do
    [ -n "$ip" ] || continue
    case "$ip" in *[!0-9a-fA-F:.]*) echo "unknown crawler address format" >&2; continue ;; esac
    case "$claimed" in googlebot|bingbot) ;; *) continue ;; esac

    ptr_rc=0
    ptr_output=$(lookup -type=PTR "$(reverse_name "$ip")") || ptr_rc=$?
    ptr=$(printf '%s\n' "$ptr_output" | awk '
        /^Name:/ { name=$2 }
        /name =/ { name=$NF; sub(/\.$/, "", name) }
        END { sub(/\.$/, "", name); print name }
    ')
    verified=false
    recorded_ptr=
    case "$(printf '%s' "$ptr_output" | tr '[:lower:]' '[:upper:]')" in
        *NXDOMAIN*|*"NON-EXISTENT DOMAIN"*) recorded_ptr=nxdomain; ptr= ;;
    esac
    if [ "$ptr_rc" -ne 0 ] && [ "$recorded_ptr" != nxdomain ]; then
        # A resolver failure is unknown unless its response explicitly says
        # the name does not exist.
        ptr_output=
        ptr=
    fi
    if [ -n "$ptr" ]; then
        recorded_ptr=$(printf '%s' "$ptr" | tr '[:upper:]' '[:lower:]')
        valid_suffix=false
        case "$claimed:$recorded_ptr" in
            googlebot:googlebot.com|googlebot:*.googlebot.com|googlebot:google.com|googlebot:*.google.com|bingbot:search.msn.com|bingbot:*.search.msn.com)
                valid_suffix=true ;;
        esac
        if [ "$valid_suffix" = true ]; then
            forward_rc=0
            forward_output=$(lookup "$recorded_ptr") || forward_rc=$?
            addresses=$(printf '%s\n' "$forward_output" | awk '
                /^Name:/ { answer=1; next }
                answer && /^Address/ { print $NF }
            ')
            if printf '%s\n' "$addresses" | grep -Fxq "$ip"; then
                verified=true
            elif [ "$forward_rc" -ne 0 ]; then
                # SERVFAIL, timeout and other lookup errors are unknown.
                case "$(printf '%s' "$forward_output" | tr '[:lower:]' '[:upper:]')" in
                    *NXDOMAIN*|*"Non-existent domain"*) ;;
                    *) recorded_ptr= ;;
                esac
            fi
        fi
    fi
    # Keep interpolated values constrained to IP syntax and DNS labels.
    case "$recorded_ptr" in *[!a-z0-9.-]*) recorded_ptr= ;; esac
    printf "INSERT INTO default.crawler_verifications (ip, claimed, verified, ptr, checked_at) VALUES ('%s', '%s', %s, '%s', now64(3));\n" \
        "$ip" "$claimed" "$verified" "$recorded_ptr" >>"$queries"
    if [ "$verified" = true ]; then
        echo "verified $claimed $ip"
    elif [ -n "$recorded_ptr" ]; then
        echo "unverified $claimed $ip $recorded_ptr"
    else
        echo "unknown $claimed $ip"
    fi
done <<EOF
$QUERY
EOF

if [ -s "$queries" ]; then
    clickhouse client --host="$CH_HOST" --multiquery --queries-file="$queries"
fi
