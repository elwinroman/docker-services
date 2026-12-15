#!/bin/bash
#
# Prepara el árbol de trabajo antes de construir el stack:
#   1. crea .env desde .env.example si falta
#   2. descarga los plugins de Grafana que la imagen local copia durante el build

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR/.." || exit 1

if [ ! -f .env ]; then
  cp .env.example .env
fi

# Plugins de Grafana. Se descargan aquí, en el host, porque grafana/Dockerfile los
# copia durante el build:
#   - Dentro del build no se pueden bajar: el builder no tiene salida a internet en
#     este entorno y falla con EOF.
#   - Al arrancar el contenedor tampoco: el contenido de la imagen cambiaría solo
#     entre arranques y las versiones dejarían de estar bajo control.
#
# Los plugins no están en git, así que este paso es el que los deja en disco. Si
# alguno falla, el build posterior falla con COPY not found: no hay imagen a medio
# construir, que es el aviso correcto.
#
# Para quitar un plugin del despliegue: borra su línea de aquí, la de
# grafana/Dockerfile y la de .dockerignore.
PLUGINS_DIR="config/grafana/plugins"
mkdir -p "$PLUGINS_DIR"

fallidos=""
while read -r plugin version; do
  [ -z "$plugin" ] && continue

  if [ -d "$PLUGINS_DIR/$plugin" ]; then
    echo "OK: $plugin ya presente"
    continue
  fi

  instalado=0
  for intento in 1 2 3; do
    echo "Descargando $plugin $version (intento $intento)..."
    if curl -fsSL --retry 3 -o "/tmp/$plugin.zip" \
         "https://grafana.com/api/plugins/$plugin/versions/$version/download" &&
       unzip -q -o "/tmp/$plugin.zip" -d "$PLUGINS_DIR"; then
      instalado=1
      break
    fi
    sleep 5
  done
  rm -f "/tmp/$plugin.zip"

  if [ "$instalado" -eq 1 ]; then
    echo "OK: $plugin $version instalado"
  else
    echo "FALLO: $plugin $version"
    fallidos="$fallidos $plugin"
  fi
done <<'LISTA'
yesoreyeram-infinity-datasource 4.1.5
grafana-exploretraces-app 3.1.0
grafana-lokiexplore-app 3.1.0
grafana-metricsdrilldown-app 3.1.0
grafana-pyroscope-app 3.1.0
grafana-advisor-app 1.1.1
LISTA

if [ -n "$fallidos" ]; then
  echo
  echo "No se pudieron descargar:$fallidos"
  echo "La imagen de Grafana no se podrá construir mientras falten esos plugins."
  exit 1
fi
