#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ORBIT BACKEND - DESPLIEGUE AUTOMATIZADO EN EC2 (NGINX + TLS + BACKEND)
# ==============================================================================
APP_DIR="/opt/orbit"
AWS_REGION="${AWS_REGION:-us-east-2}"
API_DOMAIN="${API_DOMAIN:-api.orbit.diego-romo-dev.com}"
HEALTH_URL="https://${API_DOMAIN}/health"
CERT_DIR="${APP_DIR}/certbot/conf/live/${API_DOMAIN}"
SSM_ENV_PARAM="${SSM_ENV_PARAM:-/orbit/production/env}"

cd "${APP_DIR}"

if [ ! -f "${APP_DIR}/.env.production" ]; then
  echo "[Orbit Backend Deploy] No se encontró ${APP_DIR}/.env.production; intentando restaurar desde SSM Parameter Store (${SSM_ENV_PARAM})..."
  if aws ssm get-parameter \
    --name "${SSM_ENV_PARAM}" \
    --with-decryption \
    --region "${AWS_REGION}" \
    --query "Parameter.Value" \
    --output text > "${APP_DIR}/.env.production.tmp" 2>/dev/null && [ -s "${APP_DIR}/.env.production.tmp" ]; then
    mv "${APP_DIR}/.env.production.tmp" "${APP_DIR}/.env.production"
    chmod 600 "${APP_DIR}/.env.production"
    echo "[Orbit Backend Deploy] .env.production restaurado automáticamente desde SSM (${SSM_ENV_PARAM})."
  else
    rm -f "${APP_DIR}/.env.production.tmp"
    echo "::error::No se encontró ${APP_DIR}/.env.production en la instancia EC2 ni en SSM Parameter Store (${SSM_ENV_PARAM})."
    exit 1
  fi
fi

# Cargar ECR_REGISTRY si está disponible en .env o .env.production
if [ -z "${ECR_REGISTRY:-}" ]; then
  if [ -f "${APP_DIR}/.env" ]; then
    ECR_REGISTRY=$(grep -E '^ECR_REGISTRY=' "${APP_DIR}/.env" | tail -n 1 | cut -d= -f2- | tr -d '\r' || true)
  fi
  if [ -z "${ECR_REGISTRY:-}" ]; then
    ECR_REGISTRY=$(grep -E '^ECR_REGISTRY=' "${APP_DIR}/.env.production" | tail -n 1 | cut -d= -f2- | tr -d '\r' || true)
  fi
fi

if [ -n "${ECR_REGISTRY:-}" ]; then
  export ECR_REGISTRY
  if [ -z "${IMAGE_TAG:-}" ] && [ -f "${APP_DIR}/.env.production" ]; then
    IMAGE_TAG=$(grep -E '^IMAGE_TAG=' "${APP_DIR}/.env.production" | tail -n 1 | cut -d= -f2- | tr -d '\r' || true)
    export IMAGE_TAG
  fi
  echo "[Orbit Backend Deploy] Autenticando Docker en Amazon ECR (${ECR_REGISTRY})..."
  aws ecr get-login-password --region "${AWS_REGION}" | docker login --username AWS --password-stdin "${ECR_REGISTRY}"
  echo "[Orbit Backend Deploy] Descargando imagen más reciente del backend..."
  docker compose -f docker-compose.prod.yml pull backend
fi

# Bootstrap automático de certificados Let's Encrypt si faltan o si quedó un certificado temporal self-signed (/CN=localhost)
NEEDS_CERT=false
if [ ! -f "${CERT_DIR}/fullchain.pem" ] || [ ! -f "${CERT_DIR}/privkey.pem" ]; then
  NEEDS_CERT=true
elif openssl x509 -in "${CERT_DIR}/fullchain.pem" -noout -issuer 2>/dev/null | grep -qiE 'CN\s*=\s*localhost'; then
  echo "[Orbit Backend Deploy] Detectado certificado temporal self-signed en ${CERT_DIR}; regenerando con Let's Encrypt..."
  NEEDS_CERT=true
fi

if [ "${NEEDS_CERT}" = "true" ]; then
  echo "[Orbit Backend Deploy] Ejecutando scripts/init-ssl.sh para emitir certificado TLS real..."
  chmod +x "${APP_DIR}/scripts/init-ssl.sh"
  bash "${APP_DIR}/scripts/init-ssl.sh"
fi

echo "[Orbit Backend Deploy] Levantando stack completo (backend, nginx, certbot)..."
docker compose -f docker-compose.prod.yml up -d --remove-orphans

echo "[Orbit Backend Deploy] Recargando configuración de Nginx..."
docker compose -f docker-compose.prod.yml exec -T nginx nginx -s reload || true

echo "[Orbit Backend Deploy] Verificando endpoint público ${HEALTH_URL}..."
HEALTH_OK=false
for i in $(seq 1 12); do
  if curl -fsS --max-time 5 "${HEALTH_URL}" >/dev/null 2>&1; then
    HEALTH_OK=true
    break
  fi
  echo "[Orbit Backend Deploy] Esperando respuesta HTTPS en ${HEALTH_URL} (${i}/12)..."
  sleep 5
done

docker compose -f docker-compose.prod.yml ps

if [ "${HEALTH_OK}" != "true" ]; then
  echo "::error::El endpoint público ${HEALTH_URL} no respondió 200 OK tras el despliegue."
  docker compose -f docker-compose.prod.yml logs --tail 50 nginx backend || true
  exit 1
fi

docker image prune -f
echo "[Orbit Backend Deploy] Despliegue completado y verificado exitosamente en ${HEALTH_URL}!"
