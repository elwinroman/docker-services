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
#   bash scripts/04_reset_metrics.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.." || exit 1
# Perfil de recursos y opciones opcionales (default: recommended = compose.yml base).
#   MONITORING_PROFILE=(minimum|recommended|maximum) bash scripts/04_reset_metrics.sh
#   MONITORING_HOST_STATS=1 bash scripts/04_reset_metrics.sh
#   MONITORING_VOLUME_EXPORTER=1 bash scripts/04_reset_metrics.sh
. "$SCRIPT_DIR/lib/compose-args.sh"

echo ">>> Deteniendo servicios que usan volúmenes de datos..."
# volume-exporter monta los cuatro volúmenes: hay que pararlo para poder borrarlos.
docker compose $COMPOSE_FILES stop prometheus victoriametrics loki tempo volume-exporter

echo ">>> Eliminando contenedores detenidos para liberar volúmenes..."
docker compose $COMPOSE_FILES rm -f prometheus victoriametrics loki tempo volume-exporter

echo ">>> Eliminando volúmenes de métricas, trazas y logs..."
docker volume rm monitoring_prometheus-data monitoring_victoriametrics-data monitoring_loki-data monitoring_tempo-data

echo ">>> Reiniciando el collector para descartar el acumulado delta..."
# Recrea (no restart) para aplicar los limites del perfil activo y vaciar el acumulador.
docker compose $COMPOSE_FILES up -d --force-recreate otel-collector

echo ">>> Levantando servicios de datos..."
docker compose $COMPOSE_FILES up -d prometheus victoriametrics loki tempo volume-exporter

echo ">>> Métricas, trazas y logs reiniciados. Estado actual:"
docker compose $COMPOSE_FILES ps prometheus victoriametrics loki tempo volume-exporter otel-collector
