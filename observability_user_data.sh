#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ORBIT OBSERVABILITY - EC2 BOOTSTRAP SCRIPT (USER_DATA)
# ==============================================================================
exec > >(tee -a /var/log/orbit_observability_bootstrap.log) 2>&1

echo "[Orbit Observability] Iniciando aprovisionamiento en $(date)"

export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get upgrade -y
apt-get install -y \
  ca-certificates \
  curl \
  gnupg \
  lsb-release \
  git \
  htop \
  jq \
  unzip

# 1. Docker CE + Docker Compose Plugin
install -m 0755 -d /etc/apt/keyrings
curl -fsSL --proto '=https' --tlsv1.2 https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
chmod a+r /etc/apt/keyrings/docker.asc

echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu \
  $(. /etc/os-release && echo "$VERSION_CODENAME") stable" | \
  tee /etc/apt/sources.list.d/docker.list > /dev/null

apt-get update -y
apt-get install -y \
  docker-ce \
  docker-ce-cli \
  containerd.io \
  docker-buildx-plugin \
  docker-compose-plugin

systemctl enable --now docker
usermod -aG docker ubuntu

# 2. AWS SSM Agent + AWS CLI v2 (ARM64)
snap install amazon-ssm-agent --classic || true
systemctl enable --now snap.amazon-ssm-agent.amazon-ssm-agent.service || true

curl -fsSL --proto '=https' --tlsv1.2 "https://awscli.amazonaws.com/awscli-exe-linux-aarch64.zip" -o "/tmp/awscliv2.zip"
unzip -q /tmp/awscliv2.zip -d /tmp
/tmp/aws/install
rm -rf /tmp/aws /tmp/awscliv2.zip

# 3. Estructura de directorios para stack de observabilidad
mkdir -p /opt/orbit-observability/postgres
mkdir -p /opt/orbit-observability/prometheus
mkdir -p /opt/orbit-observability/loki
mkdir -p /opt/orbit-observability/grafana/provisioning/datasources
mkdir -p /opt/orbit-observability/grafana/provisioning/dashboards/json
mkdir -p /opt/orbit-observability/nginx/conf.d
mkdir -p /opt/orbit-observability/certbot/conf
mkdir -p /opt/orbit-observability/certbot/www
mkdir -p /opt/orbit-observability/ingestor

chown -R ubuntu:ubuntu /opt/orbit-observability
chmod -R 755 /opt/orbit-observability

echo "[Orbit Observability] Aprovisionamiento completado en $(date)"
