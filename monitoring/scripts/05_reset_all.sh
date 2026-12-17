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
#   ./scripts/05_reset_all.sh              pide confirmacion escribiendo BORRAR
#   ./scripts/05_reset_all.sh --si         sin confirmacion, para automatizar
#
# Nota: no toca otros stacks del repositorio (rabbitmq, sonarqube). Este compose
# solo administra los servicios de monitoring.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.." || exit 1
# Perfil de recursos y opciones opcionales (default: recommended = compose.yml base).
#   MONITORING_PROFILE=(minimum|recommended|maximum) bash scripts/05_reset_all.sh
#   MONITORING_HOST_STATS=1 bash scripts/05_reset_all.sh
#   MONITORING_VOLUME_EXPORTER=1 bash scripts/05_reset_all.sh
. "$SCRIPT_DIR/lib/compose-args.sh"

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
# Sin COMPOSE_FILES, compose no conoce los overrides y deja fuera al
# volume-exporter (que monta los 4 volumenes) -> volume rm falla por "in use".
docker compose $COMPOSE_FILES down -v

echo ">>> Levantando el stack desde cero..."
docker compose $COMPOSE_FILES up -d

echo ">>> Esperando a que los servicios respondan..."
for intento in $(seq 1 30); do
  if curl -fsS -m 2 http://localhost:${GRAFANA_PORT:-3000}/api/health >/dev/null 2>&1; then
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
