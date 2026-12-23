#!/usr/bin/env bash
set -u

SERVICES="${1:-ssh walinuxagent cron}"

echo "=== SERVICE STATUS CHECK ==="
for svc in $SERVICES; do
    if command -v systemctl >/dev/null 2>&1; then
        state="$(systemctl is-active "$svc" 2>/dev/null || echo "missing")"
        printf "  %-24s : %s\n" "$svc" "$state"
    else
        echo "  $svc : systemctl unavailable"
    fi
done

echo ""
echo "=== RECENT JOURNAL ERRORS (Last 20) ==="
if command -v journalctl >/dev/null 2>&1; then
    journalctl -p err -n 20 --no-pager 2>/dev/null || echo "  Unable to read journalctl"
fi
