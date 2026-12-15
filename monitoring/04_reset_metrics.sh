#!/bin/bash
# Reinicia datos de métricas, trazas y logs del stack de monitoreo.
#
# Borra los volúmenes de Prometheus, VictoriaMetrics, Loki y Tempo, pero conserva:
# - Grafana dashboards/configuración
#
# También reinicia el collector, porque el acumulado de delta_to_cumulative vive en su
# memoria: sin reiniciarlo, el total seguiría sumando desde el valor que ya tenía antes
# de borrar los volúmenes y los paneles mostrarían cifras viejas.
#
# Uso:
#   bash 04_reset_metrics.sh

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

echo ">>> Deteniendo servicios que usan volúmenes de datos..."
docker compose stop prometheus victoriametrics loki tempo

echo ">>> Eliminando contenedores detenidos para liberar volúmenes..."
docker compose rm -f prometheus victoriametrics loki tempo

echo ">>> Eliminando volúmenes de métricas, trazas y logs..."
docker volume rm monitoring_prometheus-data monitoring_victoriametrics-data monitoring_loki-data monitoring_tempo-data

echo ">>> Reiniciando el collector para descartar el acumulado delta..."
docker compose restart otel-collector

echo ">>> Levantando servicios de datos..."
docker compose $COMPOSE_FILES up -d prometheus victoriametrics loki tempo

echo ">>> Métricas, trazas y logs reiniciados. Estado actual:"
docker compose ps prometheus victoriametrics loki tempo otel-collector
