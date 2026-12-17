# SiriusScan Demo — Automated Infrastructure as Code

[![Deploy Demo](https://github.com/SiriusScan/sirius-demo/actions/workflows/deploy-demo.yml/badge.svg)](https://github.com/SiriusScan/sirius-demo/actions/workflows/deploy-demo.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

Hardened, automated demo deployment of [SiriusScan](https://github.com/SiriusScan/Sirius) on AWS EC2 using Terraform, GitHub Actions, Caddy automatic HTTPS, and prebuilt Sirius Community container images from the GitHub Container Registry (GHCR).

## Live Demo

| Service | URL |
|---------|-----|
| UI | https://scan.opensecurity.com |
| Health Probe | https://scan.opensecurity.com/health |

All Sirius application, database, cache, message broker, and gRPC ports (`3000`, `9001`, `50051`, `5432`, `6379`, `5672`, `15672`) are bound strictly to `127.0.0.1` and closed in the EC2 Security Group. Only Caddy (`80`/`443`) is exposed publicly.

## How It Works

The demo pulls **prebuilt, multi-arch Sirius Community Docker images** (`ghcr.io/siriusscan/sirius-{postgres,rabbitmq,valkey,ui,api,engine}`) — including `system-monitor` in every service — and runs a one-shot `sirius-migrate` schema migrator before `sirius-api` (`SIRIUS_SCHEMA_MODE=verify`) and `sirius-engine` start.

### Deployment Strategies

| Strategy | When | Time |
|----------|------|------|
| **Fast update** | Existing instance is healthy at `https://scan.opensecurity.com` | ~2 min |
| **Full deploy** | No instance / unhealthy / scheduled / force-rebuild | ~10 min |

- **Fast update** runs via AWS SSM in `/opt/sirius/demo`: `git pull --ff-only origin main`, updates `IMAGE_TAG`, then runs `docker compose -f docker-compose.demo.yml pull && up -d --remove-orphans`.
- **Full deploy** bootstraps the Terraform state bucket and lock table if they are missing, adopts the already-running demo instance and its Elastic IP into state, then applies Terraform. A full deploy replaces the EC2 instance in state (the same Elastic IP and `scan.opensecurity.com` address stay in place) and removes only leftover demo resources that Terraform does not manage. It then updates the Route 53 A record, waits for HTTPS health checks through Caddy, and runs loopback data seeding over SSM (failing the deploy if seeding fails).

### Trigger Flow

```
Push to Sirius main
  → CI builds images → pushes to GHCR
  → repository_dispatch to sirius-demo (via DEMO_DISPATCH_TOKEN)
  → Preflight checks https://scan.opensecurity.com/health
  → Fast update (if healthy) or Full deploy (if not)
  → Route 53 A record (scan.opensecurity.com) → HTTPS health check → Loopback SSM seeding
```

## Repository Structure

```
sirius-demo/
├── .github/workflows/
│   ├── deploy-demo.yml          # Main deployment (fast update + full deploy)
│   ├── monitor-demo.yml         # HTTPS health monitoring (every 2 hours)
│   ├── cleanup.yml              # Resource cleanup
│   └── test-deployment.yml      # PR validation (Terraform, Compose, shell scripts)
├── caddy/
│   └── Caddyfile                # Automatic HTTPS proxy (scan.opensecurity.com -> sirius-ui:3000, /health -> sirius-api:9001)
├── rabbitmq/
│   └── rabbitmq.conf            # Non-guest RabbitMQ configuration (matches Sirius Community)
├── demo-target/
│   └── index.html               # Static page for the isolated local scan target
├── infra/demo/
│   ├── main.tf                  # EC2 (IMDSv2), hardened SG, IAM, EIP
│   ├── variables.tf             # Terraform variables (default t3.medium, scan.opensecurity.com)
│   ├── outputs.tf               # Instance ID, IP, HTTPS URLs, SSM command
│   └── user_data.sh             # Bootstrap: Docker, secrets, EC P-256 gRPC TLS, compose up
├── docker-compose.demo.yml      # Hardened standalone compose (GHCR Community images + Caddy + isolated target)
├── scripts/
│   ├── seed_demo.sh             # Loopback data seeding using file-backed API key
│   ├── monitor_demo.sh          # HTTPS deployment readiness monitor
│   ├── cleanup-aws-resources.sh # AWS teardown
│   ├── update-dns.sh            # Route 53 A record update (defaults to scan.<domain>, refuses CNAME deletion)
│   └── wait_for_api.sh          # Local API health polling helper
├── fixtures/                    # Demo data fixtures
│   └── index.json
└── docs/
    ├── DNS_SETUP_GUIDE.md
    └── AWS_ACCESS_KEYS_SETUP.md
```

## Security & Architecture

### Runtime Contracts & File-Backed Secrets

The `user_data.sh` bootstrap script provisions all runtime credentials locally without ever echoing secrets to stdout, `/var/log/sirius-bootstrap.log`, or GitHub Actions logs:

- **Internal API key**: Generated via `openssl rand -hex 32` and written to `./secrets/sirius_api_key.txt` (`root:1001`, mode `0640`), mounted read-only at `/run/secrets/sirius_api_key` (`SIRIUS_API_KEY_FILE=/run/secrets/sirius_api_key`).
- **Agent gRPC TLS**: Self-signed ECDSA P-256 certificate (`./secrets/grpc-server.crt`, `0644`) and PKCS#8 private key (`./secrets/grpc-server.key`, `root:1001`, `0640`), mounted at `/run/secrets/grpc_server_cert` and `/run/secrets/grpc_server_key` with `GRPC_TRANSPORT=tls`.
- **Non-guest RabbitMQ**: Random `RABBITMQ_DEFAULT_PASS` with user `sirius` (`RABBITMQ_URL=amqp://sirius:<pass>@sirius-rabbitmq:5672/`) wired across `sirius-rabbitmq`, `sirius-api`, `sirius-ui`, and `sirius-engine`.
- **Database & Auth persistence**: Random `POSTGRES_PASSWORD` and `NEXTAUTH_SECRET` in `.env` (mode `0600`), plus persistent SQLite auth volume `ui_auth_data:/app/prisma-data` (`UI_DATABASE_URL=file:/app/prisma-data/dev.db`).
- **Fixed Demo Admin Login**: Username is `admin`; `INITIAL_ADMIN_PASSWORD` is read from AWS SSM Parameter Store (`/sirius/demo/initial-admin-password`) so demo teams keep a consistent login across nightly rebuilds.
- **Runtime Module Channel**: `sirius-engine` syncs NSE/Scribe modules (`NSE_REPO_URL`, `NSE_SYNC_INTERVAL`, `NSE_AUTO_UPDATE`, `NSE_BASE_PATH`) and agent templates (`AGENT_TEMPLATE_SYNC_INTERVAL`, `AGENT_TEMPLATE_AUTO_SYNC`).

### HTTPS Termination & Loopback Binding

- **Caddy (`caddy:2-alpine`)** terminates TLS automatically for `https://scan.opensecurity.com` (redirecting HTTP port 80 to HTTPS port 443), proxies `/` to `sirius-ui:3000`, and proxies read-only `GET`/`HEAD /health` to `sirius-api:9001`.
- `NEXTAUTH_URL`, `NEXT_PUBLIC_SIRIUS_API_URL`, and `CORS_ALLOWED_ORIGINS` are all pinned to `https://scan.opensecurity.com`.
- Every Sirius container port (`3000`, `9001`, `50051`, `5432`, `6379`, `5672`, `15672`) is bound strictly to `127.0.0.1`.

### Safe Local Scan Target & Egress Restrictions

- **Isolated target network**: `docker-compose.demo.yml` includes `demo-target-web` (`nginx:1.24.0-alpine`, read-only rootfs, dropped capabilities, zero host ports) attached exclusively to the `internal: true` Docker network `demo-targets` at **`172.28.0.10`** (`demo-target-web`). `sirius-engine` attaches to both `default` and `demo-targets`, allowing demo users to run real vulnerability scans safely against `172.28.0.10` / `demo-target-web`.
- **Restricted AWS Egress**: The EC2 Security Group does **not** allow unrestricted `0.0.0.0/0` outbound traffic. Egress is restricted to TCP `443`, TCP `80`, UDP/TCP `53` (DNS), and UDP `123` (NTP), preventing arbitrary outbound port scanning from AWS EC2.
- **EC2 Instance Hardening**:
  - IMDSv2 is required with `http_put_response_hop_limit = 1` (preventing containers from accessing EC2 instance metadata).
  - Security Group ingress allows only TCP `80` and `443` publicly. SSH (`22`) stays closed unless both `public_key` and explicit non-empty `ssh_allowed_cidrs` (never `0.0.0.0/0`) are provided.
  - Administrative operations (updates, diagnostics, data seeding) run through AWS Systems Manager (SSM).

## Deploy Your Own

### Prerequisites

- AWS account with EC2, S3, DynamoDB, SSM, and Route 53 access
- SSM SecureString parameter `/sirius/demo/initial-admin-password` in `us-west-2`
- GitHub repo secrets configured (see below)
- `DEMO_DISPATCH_TOKEN` PAT in the main Sirius repo (for cross-repo dispatch)

### Required GitHub Secrets

| Secret | Purpose |
|--------|---------|
| `AWS_ACCESS_KEY_ID` | AWS programmatic access |
| `AWS_SECRET_ACCESS_KEY` | AWS programmatic access |
| `DEMO_SSH_PUBLIC_KEY` | Optional EC2 SSH key (port 22 stays closed unless `ssh_allowed_cidrs` is also set) |

### Manual Deploy

```bash
# Via GitHub Actions
gh workflow run deploy-demo.yml

# Skip seeding
gh workflow run deploy-demo.yml --field skip_seeding=true

# Force full rebuild
gh workflow run deploy-demo.yml --field force_rebuild=true

# Deploy specific image tag
gh workflow run deploy-demo.yml --field image_tag=v1.3.0
```

### Terraform (direct)

```bash
export TF_VAR_vpc_id=vpc-XXXXX
export TF_VAR_subnet_id=subnet-XXXXX
export TF_VAR_demo_domain=scan.opensecurity.com
export TF_VAR_image_tag=latest

./scripts/ensure-terraform-backend.sh
terraform -chdir=infra/demo init
# Only when the state bucket is empty but the demo instance is already running:
./scripts/adopt-demo-resources.sh
terraform -chdir=infra/demo apply
```

## Infrastructure

| Component | Details |
|-----------|---------|
| Compute | EC2 `t3.medium` (2 vCPU, 4 GB RAM), IMDSv2 required (`hop_limit = 1`) |
| Storage | 30 GB encrypted gp3 EBS |
| Networking | Public subnet, SG ingress: `80`, `443` only; restricted egress (`80`, `443`, `53`, `123`) |
| Static IP | Elastic IP (managed by Terraform) |
| DNS | Route 53 A record → `scan.opensecurity.com` (never modifies `CNAME` records) |
| Access | AWS SSM Session Manager (SSH closed by default) |
| State | Encrypted, versioned S3 bucket + DynamoDB lock. Deploy creates them when missing; cleanup cannot delete them. |

### Estimated Monthly Cost

~$33–38/month (`t3.medium` running 24/7 + 30 GB gp3 EBS + Route 53).

## Monitoring

The `monitor-demo.yml` workflow runs every 2 hours:
- Checks `https://scan.opensecurity.com/health` and `https://scan.opensecurity.com`
- Reports instance type, uptime, and state
- Auto-creates a GitHub issue on health failures

## Troubleshooting

```bash
# SSM into the instance
aws ssm start-session --target <instance-id> --region us-west-2

# Check services (sirius-migrate should show Exited (0))
cd /opt/sirius/demo
docker compose -f docker-compose.demo.yml ps -a
docker compose -f docker-compose.demo.yml logs --tail=50 sirius-api sirius-ui sirius-engine caddy

# Check bootstrap progress on the host (secrets are never written here)
sudo tail -100 /var/log/sirius-bootstrap.log

# Retrieve the demo UI admin password directly from SSM (username: admin)
aws ssm get-parameter \
  --region us-west-2 \
  --name /sirius/demo/initial-admin-password \
  --with-decryption \
  --query 'Parameter.Value' \
  --output text
```

## Related

- [SiriusScan](https://github.com/SiriusScan/Sirius) — main repository
- [DNS Setup Guide](docs/DNS_SETUP_GUIDE.md)
- [AWS Access Keys Setup](docs/AWS_ACCESS_KEYS_SETUP.md)
