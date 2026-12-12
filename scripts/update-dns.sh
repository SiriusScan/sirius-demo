#!/bin/bash

# Update DNS A record for SiriusScan demo
# Usage: ./update-dns.sh <elastic-ip> <domain> [subdomain]

set -euo pipefail

ELASTIC_IP="${1:-}"
DOMAIN="${2:-}"
SUBDOMAIN="${3:-scan}"

if [ -z "$ELASTIC_IP" ] || [ -z "$DOMAIN" ]; then
    echo "Usage: $0 <elastic-ip> <domain> [subdomain]"
    echo "Example: $0 34.219.87.111 opensecurity.com scan"
    exit 1
fi

FULL_DOMAIN="${SUBDOMAIN}.${DOMAIN}"

# Guardrail: never overwrite or hijack the primary `sirius.<domain>` hostname
if [ "${SUBDOMAIN,,}" = "sirius" ]; then
    echo "❌ Refusing to modify protected subdomain: $FULL_DOMAIN"
    echo "Use the dedicated demo subdomain (default: scan)."
    exit 1
fi

echo "🌐 Updating DNS A record for $FULL_DOMAIN -> $ELASTIC_IP"

# Check if Route 53 hosted zone exists
HOSTED_ZONE_ID=$(aws route53 list-hosted-zones --query "HostedZones[?Name=='${DOMAIN}.'].Id" --output text)

if [ -z "$HOSTED_ZONE_ID" ] || [ "$HOSTED_ZONE_ID" = "None" ]; then
    echo "❌ No Route 53 hosted zone found for $DOMAIN"
    echo "Please create a hosted zone in Route 53 first:"
    echo "1. Go to Route 53 in AWS Console"
    echo "2. Create hosted zone for $DOMAIN"
    echo "3. Update your domain's nameservers"
    exit 1
fi

# Remove leading slash from hosted zone ID
HOSTED_ZONE_ID="${HOSTED_ZONE_ID#/hostedzone/}"

echo "📋 Found hosted zone: $HOSTED_ZONE_ID"

# Refuse to destroy an existing CNAME record automatically
EXISTING_CNAME=$(aws route53 list-resource-record-sets \
    --hosted-zone-id "$HOSTED_ZONE_ID" \
    --query "ResourceRecordSets[?Name=='${FULL_DOMAIN}.' && Type=='CNAME']" \
    --output json 2>/dev/null || echo "[]")

if echo "$EXISTING_CNAME" | jq -e '.[0]' > /dev/null 2>&1; then
    CNAME_VALUE=$(echo "$EXISTING_CNAME" | jq -r '.[0].ResourceRecords[0].Value')
    echo "❌ Conflicting CNAME record already exists for $FULL_DOMAIN -> $CNAME_VALUE"
    echo "Refusing to delete an existing CNAME automatically. Choose a dedicated subdomain or review DNS manually."
    exit 1
fi

CHANGE_BATCH_FILE=$(mktemp)
trap 'rm -f "$CHANGE_BATCH_FILE"' EXIT

# Create/update A record
cat > "$CHANGE_BATCH_FILE" << EOF
{
    "Changes": [
        {
            "Action": "UPSERT",
            "ResourceRecordSet": {
                "Name": "$FULL_DOMAIN",
                "Type": "A",
                "TTL": 300,
                "ResourceRecords": [
                    {
                        "Value": "$ELASTIC_IP"
                    }
                ]
            }
        }
    ]
}
EOF

echo "🔄 Updating DNS record..."
CHANGE_ID=$(aws route53 change-resource-record-sets \
    --hosted-zone-id "$HOSTED_ZONE_ID" \
    --change-batch "file://$CHANGE_BATCH_FILE" \
    --query 'ChangeInfo.Id' \
    --output text)

echo "✅ DNS change submitted: $CHANGE_ID"

# Wait for change to propagate
echo "⏳ Waiting for DNS propagation (this may take a minute)..."
aws route53 wait resource-record-sets-changed --id "$CHANGE_ID"

echo "🎉 DNS record updated successfully!"
echo "🌐 Demo UI:     https://$FULL_DOMAIN"
echo "🔗 Health check: https://$FULL_DOMAIN/health"
