#!/bin/bash

# monitor_demo.sh - Monitor demo deployment progress over HTTPS
# Usage: ./monitor_demo.sh [demo_base_url]

set -euo pipefail

RAW_URL="${1:-https://scan.opensecurity.com}"
DEMO_URL="${RAW_URL%/}"
HEALTH_URL="$DEMO_URL/health"
UI_URL="$DEMO_URL"

echo "========================================="
echo "SiriusScan Demo Deployment Monitor"
echo "========================================="
echo "UI URL:     $UI_URL"
echo "Health URL: $HEALTH_URL"
echo ""
echo "Monitoring deployment progress..."
echo "Press Ctrl+C to stop"
echo "========================================="
echo ""

ATTEMPT=0
MAX_ATTEMPTS=120  # 10 minutes

while [ $ATTEMPT -lt $MAX_ATTEMPTS ]; do
    ATTEMPT=$((ATTEMPT + 1))

    # Check API health and UI availability over HTTPS
    HEALTH_CODE=$(curl -s -o /dev/null -w "%{http_code}" "$HEALTH_URL" --connect-timeout 3 --max-time 5 2>/dev/null || echo "000")
    UI_CODE=$(curl -s -o /dev/null -w "%{http_code}" -I "$UI_URL" --connect-timeout 3 --max-time 5 2>/dev/null || echo "000")

    TIMESTAMP=$(date +"%H:%M:%S")

    if [ "$HEALTH_CODE" = "200" ] && [[ "$UI_CODE" =~ ^[23][0-9]{2}$ ]]; then
        echo "[$TIMESTAMP] ✅ SUCCESS! Demo is ready!"
        echo ""
        echo "========================================="
        echo "🎉 SiriusScan Demo is Live!"
        echo "========================================="
        echo ""
        echo "Access the demo:"
        echo "  UI:     $UI_URL"
        echo "  Health: $HEALTH_URL"
        echo ""
        echo "Admin credentials:"
        echo "  Username: admin"
        echo "  Password: stored in AWS SSM Parameter Store (/sirius/demo/initial-admin-password)"
        echo "            Retrieve with:"
        echo "            aws ssm get-parameter --region us-west-2 --name /sirius/demo/initial-admin-password --with-decryption --query Parameter.Value --output text"
        echo ""
        echo "Safe isolated scan target (internal-only Docker network):"
        echo "  172.28.0.10 (demo-target-web)"
        echo ""
        echo "========================================="
        exit 0
    elif [ "$HEALTH_CODE" = "000" ]; then
        echo "[$TIMESTAMP] ⏳ Attempt $ATTEMPT/$MAX_ATTEMPTS - Waiting for HTTPS endpoint (health=$HEALTH_CODE, ui=$UI_CODE)..."
    else
        echo "[$TIMESTAMP] 🔄 Attempt $ATTEMPT/$MAX_ATTEMPTS - Services starting (health=$HEALTH_CODE, ui=$UI_CODE)..."
    fi

    sleep 5
done

echo ""
echo "========================================="
echo "⚠️  Timeout after 10 minutes"
echo "========================================="
echo ""
echo "The instance may still be bootstrapping or obtaining a TLS certificate."
echo "You can:"
echo "1. Wait a few more minutes and try: curl -fsS $HEALTH_URL"
echo "2. Check instance status via SSM Session Manager:"
echo "   aws ssm start-session --target <instance-id> --region us-west-2"
echo "   cd /opt/sirius/demo && docker compose -f docker-compose.demo.yml ps -a"
echo ""

exit 1
