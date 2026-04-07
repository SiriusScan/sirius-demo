#!/bin/bash

# Update DNS record for SiriusScan demo
# Usage: ./update-dns.sh <elastic-ip> <domain> [subdomain]

set -e

ELASTIC_IP="$1"
DOMAIN="$2"
SUBDOMAIN="${3:-demo}"

if [ -z "$ELASTIC_IP" ] || [ -z "$DOMAIN" ]; then
    echo "Usage: $0 <elastic-ip> <domain> [subdomain]"
    echo "Example: $0 34.219.87.111 yourdomain.com demo"
    exit 1
fi

FULL_DOMAIN="${SUBDOMAIN}.${DOMAIN}"

echo "🌐 Updating DNS A record for $FULL_DOMAIN -> $ELASTIC_IP"

# Check if Route 53 hosted zone exists
HOSTED_ZONE_ID=$(aws route53 list-hosted-zones --query "HostedZones[?Name=='${DOMAIN}.'].Id" --output text)

if [ -z "$HOSTED_ZONE_ID" ]; then
    echo "❌ No Route 53 hosted zone found for $DOMAIN"
    echo "Please create a hosted zone in Route 53 first:"
    echo "1. Go to Route 53 in AWS Console"
    echo "2. Create hosted zone for $DOMAIN"
    echo "3. Update your domain's nameservers"
    exit 1
fi

# Remove leading slash from hosted zone ID
HOSTED_ZONE_ID=$(echo $HOSTED_ZONE_ID | sed 's|/hostedzone/||')

echo "📋 Found hosted zone: $HOSTED_ZONE_ID"

# Check for conflicting CNAME and delete it first
EXISTING_CNAME=$(aws route53 list-resource-record-sets \
    --hosted-zone-id "$HOSTED_ZONE_ID" \
    --query "ResourceRecordSets[?Name=='${FULL_DOMAIN}.' && Type=='CNAME']" \
    --output json 2>/dev/null)

if echo "$EXISTING_CNAME" | jq -e '.[0]' > /dev/null 2>&1; then
    echo "⚠️  Found existing CNAME record for $FULL_DOMAIN — deleting before creating A record"
    CNAME_VALUE=$(echo "$EXISTING_CNAME" | jq -r '.[0].ResourceRecords[0].Value')
    CNAME_TTL=$(echo "$EXISTING_CNAME" | jq -r '.[0].TTL')

    cat > /tmp/dns-delete-cname.json << EOF
{
    "Changes": [
        {
            "Action": "DELETE",
            "ResourceRecordSet": {
                "Name": "$FULL_DOMAIN",
                "Type": "CNAME",
                "TTL": $CNAME_TTL,
                "ResourceRecords": [
                    {
                        "Value": "$CNAME_VALUE"
                    }
                ]
            }
        }
    ]
}
EOF

    aws route53 change-resource-record-sets \
        --hosted-zone-id "$HOSTED_ZONE_ID" \
        --change-batch file:///tmp/dns-delete-cname.json \
        --query 'ChangeInfo.Id' --output text > /dev/null
    echo "✅ CNAME deleted"
    rm -f /tmp/dns-delete-cname.json
    sleep 2
fi

# Create/update A record
cat > /tmp/dns-change.json << EOF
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
    --change-batch file:///tmp/dns-change.json \
    --query 'ChangeInfo.Id' \
    --output text)

echo "✅ DNS change submitted: $CHANGE_ID"

# Wait for change to propagate
echo "⏳ Waiting for DNS propagation (this may take a few minutes)..."
aws route53 wait resource-record-sets-changed --id "$CHANGE_ID"

echo "🎉 DNS record updated successfully!"
echo "🌐 Demo available at: http://$FULL_DOMAIN:3000"
echo "🔗 API available at: http://$FULL_DOMAIN:9001"

# Cleanup
rm -f /tmp/dns-change.json
