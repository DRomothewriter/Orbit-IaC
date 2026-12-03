#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# ORBIT OBSERVABILITY - DESPLIEGUE AUTOMATIZADO EN EC2 (VÍA AWS SSM)
# ==============================================================================
OBS_DIR="/opt/orbit-observability"
AWS_REGION="${AWS_REGION:-us-east-2}"
AWS_HOSTED_ZONE_ID="${AWS_HOSTED_ZONE_ID:-}"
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
AWS_REGION=${AWS_REGION}
AWS_HOSTED_ZONE_ID=${AWS_HOSTED_ZONE_ID}
AWS_WAIT_FOR_RECORD_SETS_CHANGED=true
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

# Inicialización automática de certificado TLS Let's Encrypt vía Route 53 DNS-01 en el primer despliegue
CERT_PATH="${OBS_DIR}/certbot/conf/certificates"
if [ ! -f "${CERT_PATH}/${GRAFANA_DOMAIN}.crt" ] || [ ! -f "${CERT_PATH}/${GRAFANA_DOMAIN}.key" ]; then
  echo "[Orbit Obs Deploy] Inicializando certificado TLS Let's Encrypt (DNS-01 Route 53 con lego) para ${GRAFANA_DOMAIN}..."
  mkdir -p "${OBS_DIR}/certbot/conf"
  docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml run --rm \
    --entrypoint /lego \
    certbot \
    --path /etc/letsencrypt \
    --dns route53 \
    --dns.propagation-disable-ans \
    --email "${CERTBOT_EMAIL}" \
    --domains "${GRAFANA_DOMAIN}" \
    --domains "obs.${GRAFANA_DOMAIN#grafana.}" \
    --key-type rsa4096 \
    --accept-tos \
    run
fi

echo "[Orbit Obs Deploy] Levantando/actualizando stack de observabilidad y dashboards..."
rm -f "${OBS_DIR}/grafana/provisioning/datasources/datasources.local.yml"
docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml up -d --build --remove-orphans
docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml restart grafana nginx

echo "[Orbit Obs Deploy] Verificando salud de Grafana (/api/health)..."
for i in $(seq 1 20); do
  if docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml exec -T grafana \
    sh -c 'if command -v curl >/dev/null 2>&1; then curl -sf http://127.0.0.1:3000/api/health; else wget -qO- http://127.0.0.1:3000/api/health; fi' >/dev/null 2>&1; then
    echo "[Orbit Obs Deploy] Grafana saludable!"
    break
  fi
  if [ "$i" -eq 20 ]; then
    echo "::error::Grafana no respondió /api/health tras 20 intentos."
    docker compose --env-file "${ENV_FILE}" -f docker-compose.observability.yml logs --tail 40 grafana || true
    exit 1
  fi
  sleep 3
done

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
