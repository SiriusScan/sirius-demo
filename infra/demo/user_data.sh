#!/bin/bash
set -euo pipefail

touch /var/log/sirius-bootstrap.log
chmod 0640 /var/log/sirius-bootstrap.log

exec > >(tee -a /var/log/sirius-bootstrap.log)
exec 2>&1

echo "========================================="
echo "SiriusScan Demo Bootstrap Script"
echo "Started at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "========================================="

# ── System packages ──────────────────────────────────────────────────────────
apt-get update -y
DEBIAN_FRONTEND=noninteractive apt-get upgrade -y

apt-get install -y \
    awscli \
    git \
    jq \
    curl \
    ca-certificates \
    gnupg \
    lsb-release \
    openssl

# ── Docker ───────────────────────────────────────────────────────────────────
install -m 0755 -d /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
chmod a+r /etc/apt/keyrings/docker.gpg

echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
  $(lsb_release -cs) stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null

apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin

systemctl enable docker
systemctl start docker
usermod -aG docker ubuntu

docker --version
docker compose version

# ── Clone only the sirius-demo repo (compose, Caddyfile, fixtures, scripts) ─
mkdir -p /opt/sirius
cd /opt/sirius

git clone --single-branch --branch main https://github.com/SiriusScan/sirius-demo.git demo
cd /opt/sirius/demo

# ── Retrieve fixed admin password from SSM Parameter Store ──────────────────
FIXED_ADMIN_PASSWORD=$(aws ssm get-parameter \
    --region "${aws_region}" \
    --name "${initial_admin_password_parameter_name}" \
    --with-decryption \
    --query 'Parameter.Value' \
    --output text)

if [ -z "$FIXED_ADMIN_PASSWORD" ] || [ "$FIXED_ADMIN_PASSWORD" = "None" ]; then
    echo "Failed to retrieve fixed admin password from SSM"
    exit 1
fi

# ── Generate per-deploy secrets and EC P-256 gRPC TLS certificate/key ───────
GENERATED_API_KEY=$(openssl rand -hex 32)
GENERATED_NEXTAUTH_SECRET=$(openssl rand -hex 32)
GENERATED_PG_PASSWORD=$(openssl rand -hex 24)
GENERATED_RABBITMQ_PASS=$(openssl rand -hex 24)

install -d -m 0750 -o root -g 1001 secrets

(
    umask 027
    printf '%s\n' "$GENERATED_API_KEY" > secrets/sirius_api_key.txt
    openssl genpkey \
        -algorithm EC \
        -pkeyopt ec_paramgen_curve:prime256v1 \
        -out secrets/grpc-server.key
    openssl req -new -x509 \
        -key secrets/grpc-server.key \
        -out secrets/grpc-server.crt \
        -days 825 \
        -sha256 \
        -subj "/CN=sirius-engine/O=Sirius Scan" \
        -addext "basicConstraints=critical,CA:FALSE" \
        -addext "keyUsage=critical,digitalSignature,keyEncipherment" \
        -addext "extendedKeyUsage=serverAuth" \
        -addext "subjectAltName=DNS:sirius-engine,DNS:engine,DNS:localhost,IP:127.0.0.1,IP:::1"
)

chown root:1001 secrets/sirius_api_key.txt secrets/grpc-server.key secrets/grpc-server.crt
chmod 0640 secrets/sirius_api_key.txt secrets/grpc-server.key
chmod 0644 secrets/grpc-server.crt

# ── Write .env (strict 0600 permissions; API key is file-backed only) ───────
(
    umask 077
    cat > .env << ENVEOF
# Auto-generated demo configuration — $(date -u +%Y-%m-%dT%H:%M:%SZ)
DEMO_MODE=true
NEXT_PUBLIC_DEMO_MODE=true

# Caddy reverse proxy & HTTPS origin
DEMO_SITE_ADDRESS=${demo_domain}
NEXTAUTH_URL=https://${demo_domain}
NEXT_PUBLIC_SIRIUS_API_URL=https://${demo_domain}
CORS_ALLOWED_ORIGINS=https://${demo_domain}
SIRIUS_API_URL=http://sirius-api:9001

# File-backed secrets
SIRIUS_API_KEY_FILE=/run/secrets/sirius_api_key
GRPC_TLS_CERT_HOST_PATH=./secrets/grpc-server.crt
GRPC_TLS_KEY_HOST_PATH=./secrets/grpc-server.key

# Database & UI SQLite auth store
POSTGRES_USER=postgres
POSTGRES_DB=sirius
POSTGRES_PASSWORD=$GENERATED_PG_PASSWORD
DATABASE_URL=postgresql://postgres:$GENERATED_PG_PASSWORD@sirius-postgres:5432/sirius
UI_DATABASE_URL=file:/app/prisma-data/dev.db

# Valkey & non-guest RabbitMQ credentials
VALKEY_HOST=sirius-valkey
VALKEY_PORT=6379
RABBITMQ_DEFAULT_USER=sirius
RABBITMQ_DEFAULT_PASS=$GENERATED_RABBITMQ_PASS
RABBITMQ_URL=amqp://sirius:$GENERATED_RABBITMQ_PASS@sirius-rabbitmq:5672/

# Auth secrets
NEXTAUTH_SECRET=$GENERATED_NEXTAUTH_SECRET
INITIAL_ADMIN_PASSWORD=$FIXED_ADMIN_PASSWORD

# Image tag
IMAGE_TAG=${image_tag}
ENVEOF
)
chmod 0600 .env

unset GENERATED_API_KEY GENERATED_NEXTAUTH_SECRET GENERATED_PG_PASSWORD GENERATED_RABBITMQ_PASS FIXED_ADMIN_PASSWORD

echo "Secrets, gRPC TLS cert/key, and Caddy HTTPS config provisioned (redacted from logs)."

# ── Pull images from GHCR ───────────────────────────────────────────────────
echo "Pulling images from GHCR (tag: ${image_tag})..."
docker compose -f docker-compose.demo.yml pull

# ── Start services (includes Caddy reverse proxy and isolated demo target) ──
echo "Starting SiriusScan services..."
docker compose -f docker-compose.demo.yml up -d

# ── Wait for local loopback service health ──────────────────────────────────
echo "Waiting for services to initialize..."

echo "Waiting for PostgreSQL..."
timeout 120 bash -c 'until docker inspect --format="{{.State.Health.Status}}" sirius-postgres 2>/dev/null | grep -q healthy; do sleep 3; done' \
  || echo "PostgreSQL health timeout"

echo "Waiting for RabbitMQ..."
timeout 120 bash -c 'until docker inspect --format="{{.State.Health.Status}}" sirius-rabbitmq 2>/dev/null | grep -q healthy; do sleep 3; done' \
  || echo "RabbitMQ health timeout"

echo "Waiting for schema migration..."
timeout 120 bash -c 'until [ "$(docker inspect --format="{{.State.Status}}:{{.State.ExitCode}}" sirius-migrate 2>/dev/null)" = "exited:0" ]; do sleep 3; done' \
  || echo "Schema migration timeout"

echo "Waiting for API (loopback)..."
timeout 180 bash -c 'until curl -sf http://127.0.0.1:9001/health > /dev/null; do sleep 5; done' \
  || echo "API health timeout"

echo "Waiting for UI (loopback)..."
timeout 180 bash -c 'until curl -sf -I http://127.0.0.1:3000 > /dev/null; do sleep 5; done' \
  || echo "UI health timeout"

# ── Diagnostics (container statuses only — no secrets) ──────────────────────
echo "=== Container Status ==="
docker compose -f docker-compose.demo.yml ps -a

FAILED=$(docker compose -f docker-compose.demo.yml ps -a --format "{{.Name}}\t{{.Status}}" | grep -iE "exited \([1-9]|dead|restarting|unhealthy" || true)
if [ -n "$FAILED" ]; then
    echo "Unhealthy or failed containers detected:"
    echo "$FAILED"
fi

mkdir -p /var/log/sirius
chmod 0750 /var/log/sirius

echo "========================================="
echo "Bootstrap completed at: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "========================================="
echo "Access:"
echo "  UI:     https://${demo_domain}"
echo "  Health: https://${demo_domain}/health"
echo "========================================="
