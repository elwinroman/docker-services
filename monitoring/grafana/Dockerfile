# Imagen local de Grafana con sus plugins incluidos.
#
# Por qué existe: sin el plugin Infinity, el datasource Infinity queda sin motor y
# el desplegable de aplicaciones de los dashboards de trazas sale vacío. Y las
# cinco apps de observabilidad (Explore Traces/Logs, Metrics Drilldown, Pyroscope
# y Advisor) las instalaba Grafana en segundo plano, así que dependían de la red
# en cada arranque y podían cambiar de versión sin que la imagen cambiara.
#
# CÓMO QUITAR UN PLUGIN
#   Borra su línea COPY y su línea !... en .dockerignore. Nada más: la
#   verificación del final se adapta sola y no cuenta plugins fijos.
#
# Los plugins NO están en git (config/grafana/plugins está ignorado): se copian
# desde el árbol de trabajo, así que hay que ejecutar 00_init.sh antes de construir.
#
# Se instalan fuera de /var/lib/grafana a propósito: ese directorio es el volumen
# grafana-data, y en un volumen ya existente taparía el contenido de la imagen.
#
# Cada COPY va a su propio destino: con varias carpetas como origen, Docker copia
# el CONTENIDO de cada una en el destino y los plugins se pisarían entre sí.

FROM grafana/grafana:13.3.0

USER root

ENV GF_PATHS_PLUGINS=/opt/grafana/plugins

# Datasource HTTP que consulta la API de tags de Tempo para los dashboards.
COPY --chown=472:472 config/grafana/plugins/yesoreyeram-infinity-datasource \
     /opt/grafana/plugins/yesoreyeram-infinity-datasource

# Apps de observabilidad de la interfaz. Si alguna no se usa, se borra su COPY.
COPY --chown=472:472 config/grafana/plugins/grafana-exploretraces-app    /opt/grafana/plugins/grafana-exploretraces-app
COPY --chown=472:472 config/grafana/plugins/grafana-lokiexplore-app      /opt/grafana/plugins/grafana-lokiexplore-app
COPY --chown=472:472 config/grafana/plugins/grafana-metricsdrilldown-app /opt/grafana/plugins/grafana-metricsdrilldown-app
COPY --chown=472:472 config/grafana/plugins/grafana-pyroscope-app        /opt/grafana/plugins/grafana-pyroscope-app
COPY --chown=472:472 config/grafana/plugins/grafana-advisor-app          /opt/grafana/plugins/grafana-advisor-app

# Verificación del build. No cuenta plugins fijos, así que añadir o quitar uno no
# obliga a tocar esta línea. Lo que sí detecta es el error que rompe la imagen:
# un COPY con varias carpetas que fusiona el contenido en la raíz.
RUN set -e; \
    chmod -R u+rwX,go+rX /opt/grafana/plugins; \
    for p in /opt/grafana/plugins/*/; do \
      test -f "$p/plugin.json" || { echo "ERROR: falta plugin.json en $p"; exit 1; }; \
    done; \
    if find /opt/grafana/plugins -maxdepth 1 -name plugin.json | grep -q .; then \
      echo "ERROR: hay un plugin.json suelto en la raíz; un COPY fusionó carpetas"; exit 1; \
    fi; \
    if [ -d /opt/grafana/plugins/yesoreyeram-infinity-datasource ]; then \
      test -n "$(find /opt/grafana/plugins -name 'gpx_infinity_linux_*' -perm -u+x)" \
        || { echo "ERROR: el backend del plugin llegó sin permiso de ejecución"; exit 1; }; \
    fi; \
    echo "OK: $(ls -1d /opt/grafana/plugins/*/ | wc -l) plugins con su plugin.json y permisos correctos"

USER 472
