#!/bin/bash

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

docker compose $COMPOSE_FILES up -d
