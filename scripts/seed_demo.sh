#!/bin/bash

# seed_demo.sh - Seed demo data into SiriusScan API (loopback on the demo host)
# Usage: ./seed_demo.sh [api_url] [api_key]
# If api_key is omitted, reads SIRIUS_API_KEY env var or secrets/sirius_api_key.txt.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

API_URL="${1:-http://127.0.0.1:9001}"
API_KEY="${2:-${SIRIUS_API_KEY:-}}"
KEY_FILE="${SIRIUS_API_KEY_FILE:-$REPO_ROOT/secrets/sirius_api_key.txt}"

if [ -z "$API_KEY" ] && [ -r "$KEY_FILE" ]; then
    API_KEY="$(tr -d '\r\n' < "$KEY_FILE")"
fi

if [ -z "$API_KEY" ]; then
    echo "❌ Error: No API key provided and $KEY_FILE is not readable."
    echo "Usage: $0 [api_url] [api_key] (or set SIRIUS_API_KEY_FILE)"
    exit 1
fi

FIXTURES_DIR="$REPO_ROOT/fixtures"
INDEX_FILE="$FIXTURES_DIR/index.json"
LOG_DIR="/var/log/sirius"
LOG_FILE="$LOG_DIR/seed-demo.log"

RESPONSE_FILE=$(mktemp)
trap 'rm -f "$RESPONSE_FILE"' EXIT

# Log to file + console if writable, otherwise console only
if mkdir -p "$LOG_DIR" 2>/dev/null && [ -w "$LOG_DIR" ]; then
    touch "$LOG_FILE"
    chmod 0640 "$LOG_FILE" 2>/dev/null || true
    exec > >(tee -a "$LOG_FILE")
    exec 2>&1
fi

echo "========================================="
echo "SiriusScan Demo Data Seeding"
echo "Started at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "========================================="
echo "API URL: $API_URL"
echo "Fixtures directory: $FIXTURES_DIR"
echo ""

# Check if jq is installed
if ! command -v jq &> /dev/null; then
    echo "❌ Error: jq is not installed"
    echo "Install with: apt-get install jq"
    exit 1
fi

# Check if index file exists
if [ ! -f "$INDEX_FILE" ]; then
    echo "❌ Error: Fixture index not found: $INDEX_FILE"
    exit 1
fi

# Read fixture list from index
FIXTURE_COUNT=$(jq '.fixtures | length' "$INDEX_FILE")
echo "📊 Found $FIXTURE_COUNT fixtures to load"
echo ""

if [ "$FIXTURE_COUNT" -eq 0 ]; then
    echo "❌ Error: No fixtures defined in $INDEX_FILE"
    exit 1
fi

SUCCESS_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

# Iterate through fixtures
for i in $(seq 0 $((FIXTURE_COUNT - 1))); do
    FIXTURE_FILE=$(jq -r ".fixtures[$i].file" "$INDEX_FILE")
    DESCRIPTION=$(jq -r ".fixtures[$i].description" "$INDEX_FILE")
    PRIORITY=$(jq -r ".fixtures[$i].priority" "$INDEX_FILE")

    FIXTURE_PATH="$FIXTURES_DIR/$FIXTURE_FILE"

    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
    echo "[$((i + 1))/$FIXTURE_COUNT] Loading: $DESCRIPTION"
    echo "File: $FIXTURE_FILE (Priority: $PRIORITY)"

    # Check if fixture file exists
    if [ ! -f "$FIXTURE_PATH" ]; then
        echo "⚠️  Fixture file not found: $FIXTURE_PATH"
        SKIP_COUNT=$((SKIP_COUNT + 1))
        continue
    fi

    # Validate JSON syntax
    if ! jq empty "$FIXTURE_PATH" 2>/dev/null; then
        echo "❌ Invalid JSON in fixture file"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        continue
    fi

    # Get host IP for logging
    HOST_IP=$(jq -r '.ip' "$FIXTURE_PATH" 2>/dev/null || echo "unknown")
    echo "Host: $HOST_IP"

    # POST to API with retries
    MAX_RETRIES=3
    RETRY=0
    SUCCESS=false

    while [ $RETRY -lt $MAX_RETRIES ] && [ "$SUCCESS" = "false" ]; do
        if [ $RETRY -gt 0 ]; then
            echo "   Retry $RETRY/$MAX_RETRIES..."
            sleep 2
        fi

        HTTP_CODE=$(curl -s -o "$RESPONSE_FILE" -w "%{http_code}" \
            -X POST \
            -H "Content-Type: application/json" \
            -H "X-API-Key: $API_KEY" \
            -d @"$FIXTURE_PATH" \
            "$API_URL/host" \
            --connect-timeout 10 \
            --max-time 30 || echo "000")

        if [ "$HTTP_CODE" = "200" ] || [ "$HTTP_CODE" = "201" ]; then
            echo "✅ Success (HTTP $HTTP_CODE)"
            SUCCESS=true
            SUCCESS_COUNT=$((SUCCESS_COUNT + 1))

            if [ -s "$RESPONSE_FILE" ]; then
                echo "   Response: $(cat "$RESPONSE_FILE")"
            fi
        else
            echo "❌ Failed (HTTP $HTTP_CODE)"
            if [ -s "$RESPONSE_FILE" ]; then
                echo "   Error response:"
                jq '.' "$RESPONSE_FILE" 2>/dev/null || cat "$RESPONSE_FILE"
            fi
            RETRY=$((RETRY + 1))
        fi
    done

    if [ "$SUCCESS" = "false" ]; then
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi

    echo ""
done

# Summary
echo "========================================="
echo "Seeding Summary"
echo "========================================="
echo "Total fixtures:    $FIXTURE_COUNT"
echo "✅ Successful:     $SUCCESS_COUNT"
echo "❌ Failed:         $FAIL_COUNT"
echo "⚠️  Skipped:       $SKIP_COUNT"
echo "========================================="
echo "Completed at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo ""

# Verify hosts in database
echo "🔍 Verifying seeded data..."
TOTAL_HOSTS=$(curl -fsS -H "X-API-Key: $API_KEY" "$API_URL/host" | jq '. | length' 2>/dev/null || echo "unknown")
echo "Total hosts in database: $TOTAL_HOSTS"
echo ""

# Exit with error if any fixtures failed or none succeeded
if [ "$FAIL_COUNT" -gt 0 ] || [ "$SUCCESS_COUNT" -eq 0 ]; then
    echo "❌ Seeding completed with errors"
    echo "Check log file: $LOG_FILE"
    exit 1
else
    echo "✅ All fixtures seeded successfully!"
    exit 0
fi
