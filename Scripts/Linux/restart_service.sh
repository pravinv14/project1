#!/usr/bin/env bash
set -u

SERVICE_NAME="${1:-}"
if [ -z "$SERVICE_NAME" ]; then
    echo "ERROR: Service name argument is required (pass via Parameters tab)."
    exit 1
fi

echo "Before : $(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo 'unknown')"
systemctl restart "$SERVICE_NAME"
RC=$?
sleep 1
echo "After  : $(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo 'unknown')"
exit $RC
