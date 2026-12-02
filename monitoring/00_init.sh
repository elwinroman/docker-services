#!/bin/bash

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

if [ ! -f .env ]; then
  cp .env.example .env
fi

# Plugins de Grafana: se descargan aqui, no al arrancar el contenedor.
# GF_INSTALL_PLUGINS haria la descarga durante el arranque y, si falla la red,
# Grafana no levanta. En este paso, un fallo solo deja un aviso.
PLUGINS_DIR="config/grafana/plugins"
INFINITY_DIR="$PLUGINS_DIR/yesoreyeram-infinity-datasource"
INFINITY_VERSION="4.1.5"

if [ -d "$INFINITY_DIR" ]; then
  echo "OK: plugin Infinity ya presente"
else
  echo "Descargando yesoreyeram-infinity-datasource $INFINITY_VERSION..."
  mkdir -p "$PLUGINS_DIR"
  for intento in 1 2 3; do
    if curl -fsSL --retry 3 -o /tmp/infinity.zip "https://grafana.com/api/plugins/yesoreyeram-infinity-datasource/versions/$INFINITY_VERSION/download" && unzip -q -o /tmp/infinity.zip -d "$PLUGINS_DIR" && rm -f /tmp/infinity.zip; then
      echo "OK: plugin instalado en $INFINITY_DIR"
      break
    fi
    echo "Intento $intento fallido; reintentando..."
    sleep 5
  done
  if [ ! -d "$INFINITY_DIR" ]; then
    echo "AVISO: Infinity no se pudo instalar. Los paneles que lo usan no cargaran; el resto del stack funciona igual."
  fi
fi
