#!/bin/bash
#
# Deja el stack de monitoring completamente limpio: borra TODOS los volumenes y
# levanta los servicios desde cero.
#
# QUE SE PIERDE (no hay recuperacion desde el stack):
#   - grafana-data          dashboards, usuarios, preferencias, anotaciones
#   - tempo-data            todas las trazas
#   - loki-data             todos los logs
#   - prometheus-data       series de Prometheus
#   - victoriametrics-data  series de VictoriaMetrics
#
# QUE SE CONSERVA (viene del repo y se vuelve a crear solo):
#   - datasources con sus uid fijos y sus correlaciones Lok<-Tempo
#   - el plugin Infinity desde config/grafana/plugins
#   - la configuracion de Tempo, Loki y el collector
#
# Los dashboards ya no estan aprovisionados: despues de esto hay que importarlos
# desde tus backups (monitoring/exports/ o donde los guardes). Al tener los uid de
# los datasources fijados, los paneles vuelven a funcionar sin remapear nada.
#
# Uso:
#   ./05_reset_all.sh              pide confirmacion escribiendo BORRAR
#   ./05_reset_all.sh --si         sin confirmacion, para automatizar
#
# Nota: no toca otros stacks del repositorio (rabbitmq, sonarqube). Este compose
# solo administra los servicios de monitoring.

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

if [ "${1:-}" != "--si" ]; then
  echo "Esto BORRA todos los datos del stack de monitoring: dashboards, trazas, logs y metricas."
  echo "Escribe BORRAR para continuar (cualquier otra cosa cancela):"
  read -r respuesta
  if [ "$respuesta" != "BORRAR" ]; then
    echo "Cancelado. No se borro nada."
    exit 1
  fi
fi

echo ">>> Deteniendo servicios y eliminando volumenes..."
docker compose down -v

echo ">>> Levantando el stack desde cero..."
docker compose $COMPOSE_FILES up -d

echo ">>> Esperando a que los servicios respondan..."
for intento in $(seq 1 30); do
  if curl -fsS -m 2 http://localhost:5000/api/health >/dev/null 2>&1; then
    echo "Grafana responde."
    break
  fi
  sleep 2
done

echo
echo ">>> Estado actual:"
docker compose ps

echo
echo "Recordatorio: los datasources vuelven con sus uid; los dashboards hay que importarlos."
