#!/bin/bash
# Redeploy del stack de monitoreo preservando volúmenes/datos.
#
# Uso:
#   bash 03_redeploy_monitoring.sh                       → redeploy de todo el stack
#   bash 03_redeploy_monitoring.sh otel-collector        → redeploy solo del collector
#   bash 03_redeploy_monitoring.sh grafana loki           → redeploy de servicios puntuales
#   PRUNE_IMAGES=true bash 03_redeploy_monitoring.sh      → además limpia imágenes dangling
#
# Importante:
#   No usa `docker compose down -v`, por lo tanto conserva los volúmenes de
#   Grafana, Loki, Prometheus, Tempo y VictoriaMetrics.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1
# Perfil de recursos opcional (default: recomendado = compose.yml base).
#   MONITORING_PROFILE=minimum bash 02_launch_monitoring.sh
PROFILE="${MONITORING_PROFILE:-}"
COMPOSE_FILES="-f compose.yml"
if [ -n "$PROFILE" ]; then
  [ -f "compose.profile-${PROFILE}.yml" ] || { echo "Perfil desconocido: $PROFILE (minimum|recommended)" >&2; exit 1; }
  COMPOSE_FILES="$COMPOSE_FILES -f compose.profile-${PROFILE}.yml"
fi

echo ">>> Asegurando red externa 'monitoring'..."
docker network inspect monitoring >/dev/null 2>&1 || docker network create monitoring

if [ "$#" -gt 0 ]; then
  echo ">>> Redeploy de servicios: $*"
  docker compose $COMPOSE_FILES up -d --force-recreate "$@"
else
  echo ">>> Redeploy del stack monitoring..."
  docker compose $COMPOSE_FILES up -d --force-recreate --remove-orphans
fi

if [ "${PRUNE_IMAGES:-false}" = "true" ]; then
  echo ">>> Limpiando imágenes dangling..."
  docker image prune -f
fi

echo ">>> Estado del stack monitoring:"
docker compose ps
