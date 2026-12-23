#!/usr/bin/env bash
set -u

echo "=== LINUX HEALTH SUMMARY ==="
echo "Hostname      : $(hostname -f 2>/dev/null || hostname)"
echo "Kernel        : $(uname -sr)"
echo "Uptime        : $(uptime -p 2>/dev/null || uptime)"
echo "Load Average  : $(awk '{print $1", "$2", "$3}' /proc/loadavg 2>/dev/null || echo 'n/a')"

echo ""
echo "=== MEMORY ==="
free -h 2>/dev/null || free -m

echo ""
echo "=== DISK UTILIZATION ==="
df -h -x tmpfs -x devtmpfs -x squashfs 2>/dev/null || df -h

echo ""
echo "=== FAILED SYSTEMD UNITS ==="
if command -v systemctl >/dev/null 2>&1; then
    FAILED="$(systemctl --failed --no-legend --plain 2>/dev/null || true)"
    if [ -z "$FAILED" ]; then
        echo "  None"
    else
        echo "$FAILED"
    fi
else
    echo "  systemctl not available"
fi

echo ""
echo "=== AZURE LINUX AGENT ==="
if command -v systemctl >/dev/null 2>&1; then
    systemctl is-active walinuxagent waagent 2>/dev/null | head -n 1 || echo "  unknown"
fi
