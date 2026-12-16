#!/bin/bash
# Helper de argumentos de compose para los scripts de monitoring (02/03/04/05).
#
# Uso: sourcear desde un script con cwd = monitoring/ (los scripts de scripts/ ya
# hacen `cd "$SCRIPT_DIR/.."` antes del source). Exporta COMPOSE_FILES con la lista de
# overrides seleccionada por variables de entorno:
#
#   MONITORING_PROFILE          (minimum|recommended|maximum) — override de recursos (opcional)
#   MONITORING_HOST_STATS       (activar: 1|true|yes, desactivar: 0|false|no) — métricas de host/contenedor
#   MONITORING_VOLUME_EXPORTER  (activar: 1|true|yes, desactivar: 0|false|no) — sidecar volume-exporter
#   MONITORING_DASHBOARDS_SYNC  (activar: 1|true|yes; default apagado) — dashboards desde repo externo
#
# Por defecto (sin variables) incluye host-stats y volume-exporter; se desactivan
# poniendo la variable a 0, false o no. Ejemplo de desactivado:
#   MONITORING_HOST_STATS=0 MONITORING_VOLUME_EXPORTER=0 bash scripts/02_launch_monitoring.sh
#
# Que equivale a: docker compose -f compose.yml up -d
#
# El perfil sigue siendo opcional: sin MONITORING_PROFILE, base (recommended).

# .env es obligatorio ahora: OTEL_COLLECTOR_TOKEN (autenticación de la entrada
# OTLP del collector) y el resto de variables viven ahí. --env-file lo pasa a
# compose para que la interpolación funcione en cualquier compose que use este
# helper, aunque el cwd del comando no sea monitoring/.
if [ ! -f ".env" ]; then
  echo "ERROR: falta monitoring/.env. Crealo con: printf 'OTEL_COLLECTOR_TOKEN=%s\\n' \"\$(openssl rand -hex 32)\" >> .env (o 'cp .env.example .env' y completa)." >&2
  exit 1
fi

COMPOSE_FILES="--env-file .env -f compose.yml"

if [ -n "${MONITORING_PROFILE:-}" ]; then
  case "$MONITORING_PROFILE" in
    minimum|recommended|maximum)
      [ -f "profiles/$MONITORING_PROFILE.yml" ] || { echo "Falta profiles/$MONITORING_PROFILE.yml" >&2; exit 1; }
      COMPOSE_FILES="$COMPOSE_FILES -f profiles/$MONITORING_PROFILE.yml"
      ;;
    *)
      echo "Perfil desconocido: $MONITORING_PROFILE (minimum|recommended|maximum)" >&2
      exit 1
      ;;
  esac
fi

case "${MONITORING_HOST_STATS:-1}" in
  0|false|no) ;;
  *) COMPOSE_FILES="$COMPOSE_FILES -f options/host-stats.yml" ;;
esac

case "${MONITORING_VOLUME_EXPORTER:-1}" in
  0|false|no) ;;
  *) COMPOSE_FILES="$COMPOSE_FILES -f options/volume-exporter.yml" ;;
esac

case "${MONITORING_DASHBOARDS_SYNC:-0}" in
  1|true|yes) COMPOSE_FILES="$COMPOSE_FILES -f options/dashboards-sync.yml" ;;
  *) ;;
esac

export COMPOSE_FILES
