#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ORBIT OBSERVABILITY - DESPLIEGUE AUTOMATIZADO EN EC2 (VÍA AWS SSM)
# ==============================================================================
OBS_DIR="/opt/orbit-observability"
AWS_REGION="${AWS_REGION:-us-east-2}"
GRAFANA_DOMAIN="${GRAFANA_DOMAIN:-grafana.orbit.diego-romo-dev.com}"
CERTBOT_EMAIL="${CERTBOT_EMAIL:-diego.romo.dev@gmail.com}"
ENV_FILE="${OBS_DIR}/.env.observability"

cd "${OBS_DIR}"

echo "[Orbit Obs Deploy] Leyendo secretos desde AWS SSM Parameter Store (/orbit/observability/)..."
PARAMS_JSON=$(aws ssm get-parameters-by-path \
  --path "/orbit/observability" \
  --with-decryption \
  --region "${AWS_REGION}" \
  --output json)

get_param() {
  local key="$1"
  local default_val="${2:-}"
  local val
  val=$(echo "${PARAMS_JSON}" | jq -r --arg name "/orbit/observability/${key}" '.Parameters[] | select(.Name == $name) | .Value' | head -n 1)
  if [ -z "${val}" ] || [ "${val}" = "null" ]; then
    echo "${default_val}"
  else
    echo "${val}"
  fi
}

POSTGRES_PASSWORD=$(get_param "POSTGRES_PASSWORD")
GF_ADMIN_PASSWORD=$(get_param "GF_ADMIN_PASSWORD")
GF_AUTH_GITHUB_CLIENT_ID=$(get_param "GF_AUTH_GITHUB_CLIENT_ID")
GF_AUTH_GITHUB_CLIENT_SECRET=$(get_param "GF_AUTH_GITHUB_CLIENT_SECRET")
GITHUB_TOKEN=$(get_param "GITHUB_TOKEN")
GITHUB_WEBHOOK_SECRET=$(get_param "GITHUB_WEBHOOK_SECRET")

if [ -z "${POSTGRES_PASSWORD}" ] || [ -z "${GF_ADMIN_PASSWORD}" ] || [ -z "${GITHUB_TOKEN}" ] || [ -z "${GITHUB_WEBHOOK_SECRET}" ]; then
  echo "::error::Faltan parámetros obligatorios en SSM Parameter Store (/orbit/observability/*)."
  exit 1
fi

cat <<EOF > "${ENV_FILE}"
GRAFANA_DOMAIN=${GRAFANA_DOMAIN}
POSTGRES_DB=orbit_observability
POSTGRES_USER=orbit_obs
POSTGRES_PASSWORD=${POSTGRES_PASSWORD}
GF_ADMIN_USER=orbit-admin
GF_ADMIN_PASSWORD=${GF_ADMIN_PASSWORD}
GF_AUTH_GITHUB_CLIENT_ID=${GF_AUTH_GITHUB_CLIENT_ID}
GF_AUTH_GITHUB_CLIENT_SECRET=${GF_AUTH_GITHUB_CLIENT_SECRET}
GF_AUTH_GITHUB_ALLOWED_ORGS=
GITHUB_OWNER=DRomothewriter
GITHUB_REPOS=Orbit-Backend,Orbit-Frontend,Orbit-IaC
GITHUB_TOKEN=${GITHUB_TOKEN}
GITHUB_WEBHOOK_SECRET=${GITHUB_WEBHOOK_SECRET}
EOF
chmod 600 "${ENV_FILE}"

# Inicialización automática de certificado TLS Let's Encrypt en el primer despliegue
CERT_PATH="${OBS_DIR}/certbot/conf/live/${GRAFANA_DOMAIN}"
if [ ! -f "${CERT_PATH}/fullchain.pem" ] || [ ! -f "${CERT_PATH}/privkey.pem" ]; then
  echo "[Orbit Obs Deploy] Inicializando certificado TLS Let's Encrypt para ${GRAFANA_DOMAIN}..."
  mkdir -p "${CERT_PATH}" "${OBS_DIR}/certbot/www"
  openssl req -x509 -nodes -newkey rsa:2048 -days 1 \
    -keyout "${CERT_PATH}/privkey.pem" \
    -out "${CERT_PATH}/fullchain.pem" \
    -subj "/CN=${GRAFANA_DOMAIN}"

  docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml up -d nginx
  sleep 3

  rm -rf "${CERT_PATH}"
  docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml run --rm --entrypoint "\
    certbot certonly --webroot -w /var/www/certbot \
      --email ${CERTBOT_EMAIL} \
      -d ${GRAFANA_DOMAIN} \
      --rsa-key-size 4096 \
      --agree-tos \
      --no-eff-email \
      --non-interactive" certbot
fi

echo "[Orbit Obs Deploy] Levantando/actualizando stack de observabilidad y dashboards..."
docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml up -d --build --remove-orphans
docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml restart grafana nginx

echo "[Orbit Obs Deploy] Verificando si se requiere backfill inicial..."
sleep 5
RUN_COUNT=$(docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml exec -T postgres \
  psql -U orbit_obs -d orbit_observability -tAc "SELECT COUNT(*) FROM pipeline_runs;" || echo "0")

if [ "${RUN_COUNT}" = "0" ]; then
  echo "[Orbit Obs Deploy] Tabla pipeline_runs vacía; ejecutando backfill inicial..."
  docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml exec -T ingestor npm run backfill || true
fi

docker image prune -f
echo "[Orbit Obs Deploy] Despliegue completado exitosamente!"
