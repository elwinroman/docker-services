#!/bin/sh
#
# Verifica que prometheus.yml y prometheus-rules.yml sean válidos, usando la misma
# imagen de Prometheus que corre en el compose. Es determinista y no necesita el
# stack levantado: sirve como comprobación previa a cada commit que toque reglas.
#
# Uso:  bash tests/verify-rules-syntax.sh

set -eu

cd "$(dirname "$0")/.."

IMG="prom/prometheus:v3.15.1"

# Los archivos se montan en las mismas rutas que usa el contenedor en producción:
# `rule_files` apunta a /etc/prometheus/rules.yml, no al nombre del repositorio.
if command -v cygpath >/dev/null 2>&1; then
  export MSYS_NO_PATHCONV=1
  CFG="$(cygpath -m "$PWD/config")"
else
  CFG="$PWD/config"
fi

docker run --rm \
  -v "$CFG/prometheus.yml:/etc/prometheus/prometheus.yml:ro" \
  -v "$CFG/prometheus-rules.yml:/etc/prometheus/rules.yml:ro" \
  --entrypoint promtool "$IMG" check config /etc/prometheus/prometheus.yml
