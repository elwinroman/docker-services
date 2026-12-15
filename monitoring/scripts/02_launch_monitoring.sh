#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.." || exit 1
# Perfil de recursos y opciones opcionales (default: recommended = compose.yml base).
#   MONITORING_PROFILE=(minimum|recommended|maximum) bash scripts/02_launch_monitoring.sh
#   MONITORING_HOST_STATS=1 bash scripts/02_launch_monitoring.sh
#   MONITORING_VOLUME_EXPORTER=1 bash scripts/02_launch_monitoring.sh
. "$SCRIPT_DIR/lib/compose-args.sh"

docker compose $COMPOSE_FILES up -d
