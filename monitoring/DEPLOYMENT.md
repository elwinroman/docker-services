# Despliegue del stack de observabilidad desde cero

Guía paso a paso para levantar el stack de monitoreo (`monitoring/compose.yml`) en una máquina o servidor nuevo: requisitos, configuración, arranque, verificación y operación del día a día.

## Índice

- [Requisitos](#requisitos)
- [Paso 0: crear `.env`](#paso-0-crear-env)
- [Paso 1: preparar plugins de Grafana (`00_init.sh`)](#paso-1-preparar-plugins-de-grafana-00_initsh)
- [Paso 2: crear la red externa (`01_create_environment.sh`)](#paso-2-crear-la-red-externa-01_create_environmentsh)
- [Paso 3: levantar el stack (`02_launch_monitoring.sh`)](#paso-3-levantar-el-stack-02_launch_monitoringsh)
- [Paso 4: verificación del despliegue](#paso-4-verificación-del-despliegue)
- [Seguridad de la entrada OTLP (bearer token)](#seguridad-de-la-entrada-otlp-bearer-token)
- [Operación posterior](#operación-posterior)
- [Problemas conocidos](#problemas-conocidos)

## Requisitos

- **Acceso a internet solo en el paso 1**: `scripts/00_init.sh` descarga los plugins de Grafana desde grafana.com. Después, el arranque del stack no necesita egreso (el compose desactiva el instalador de plugins en caliente con `GF_PLUGINS_PREINSTALL_DISABLED=true`).
- **Puertos publicados al host** (valores por defecto de `compose.yml`; el puerto real lo decide `.env`):

| Puerto host | Servicio | Para qué |
| --- | --- | --- |
| `3000` (`GRAFANA_PORT`) | Grafana | Interfaz de consulta |
| `4317` (`OTEL_GRPC_PORT`) | OTel Collector | OTLP gRPC (entrada de telemetría de las apps) |
| `4318` (`OTEL_HTTP_PORT`) | OTel Collector | OTLP HTTP (entrada de telemetría de las apps) |
| `9090` (`PROMETHEUS_PORT`) | Prometheus | Métricas recientes y estado de targets (`/targets`) |
| `8428` (`VICTORIAMETRICS_PORT`) | VictoriaMetrics | Histórico de métricas (UI en `/vmui`) |

  Loki, Tempo y el endpoint de métricas del Collector (`9464` y `8888`) no publican puerto al host: solo son alcanzables dentro de la red Docker.
- **Recursos mínimos según perfil de capacidad** (presupuesto entero del servidor y capacidad medida con la rampa de tres señales):

| Perfil | Presupuesto | Capacidad medida (margen / techo sin pérdida / rotura) |
| --- | --- | --- |
| `minimum` | 2 GiB RAM / 2 núcleos | 200 / 600 / 800 ops/s |
| `recommended` (base, default) | 3 GiB RAM / 3 núcleos | 400 / 800 / 1000 ops/s |
| `maximum` | 4 GiB RAM / 4 núcleos | 1000 / ≥1200 ops/s / rotura no alcanzada (≥1200) |

  El detalle por perfil (techos por servicio, picos reales, cuellos dominantes y método de medición) está en [docs/perfiles-capacidad.md](docs/perfiles-capacidad.md). Sin override, el base ya es el perfil `recommended`.

## Paso 0: crear `.env`

```bash
cp .env.example .env
```

`scripts/00_init.sh` (paso siguiente) hace esta copia automáticamente si `.env` no existe; el comando manual solo hace explícito ese paso. `.env.example` es la plantilla con todas las variables y sus valores por defecto.

Qué conviene ajustar en `.env` antes del primer arranque:

| Variable | Defecto en `compose.yml` | Cuándo tocarla |
| --- | --- | --- |
| `GF_SECURITY_ADMIN_USER` / `GF_SECURITY_ADMIN_PASSWORD` | `admin` / `admin` | Siempre antes de exponer Grafana fuera de localhost: las credenciales iniciales del login. |
| `GRAFANA_PORT` | `3000` | Puerto de Grafana; solo si hay colisión con otro servicio. |
| `OTEL_GRPC_PORT`, `OTEL_HTTP_PORT` | `4317`, `4318` | Solo si hay colisión con otro servicio. |
| `PROMETHEUS_PORT`, `VICTORIAMETRICS_PORT` | `9090`, `8428` | Solo si hay colisión con otro servicio. |
| `PROMETHEUS_RETENTION` | `15d` | Ventana operativa local de Prometheus. |
| `PROMETHEUS_RETENTION_SIZE` | `40GB` | Tope de disco de la TSDB de Prometheus. |
| `VICTORIAMETRICS_RETENTION` | `12` | Meses de histórico en VictoriaMetrics. |
| `LOKI_RETENTION_PERIOD` / `LOKI_MAX_QUERY_LOOKBACK` | `720h` / `720h` | Retención y ventana de consulta de logs (30 días por defecto). |
| `TEMPO_TRACE_RETENTION` | `168h` | Retención de trazas (7 días por defecto). |
| `OTEL_COLLECTOR_TOKEN` | — (obligatorio) | Token de la entrada OTLP: sin él el compose no valida. Generación y rotación en [Seguridad de la entrada OTLP](#seguridad-de-la-entrada-otlp-bearer-token). |
| `GF_SERVER_ROOT_URL` / `GF_SERVER_SERVE_FROM_SUB_PATH` | vacío / `false` | Si Grafana se sirve detrás de un proxy o bajo un subpath. |
| `GF_SMTP_*` | deshabilitado | Solo si se quiere notificación por correo. |

Las retenciones solo se aplican al arrancar el contenedor correspondiente: cambiarlas después exige recrearlo (`scripts/03_redeploy_monitoring.sh <servicio>`).

## Paso 1: preparar plugins de Grafana (`00_init.sh`)

```bash
bash scripts/00_init.sh
```

Qué hace:

1. Crea `.env` desde `.env.example` solo si no existe (no pisa un `.env` ya editado).
2. Descarga en `config/grafana/plugins/` los seis plugins de Grafana con versión fija: `yesoreyeram-infinity-datasource 4.1.5`, `grafana-exploretraces-app 3.1.0`, `grafana-lokiexplore-app 3.1.0`, `grafana-metricsdrilldown-app 3.1.0`, `grafana-pyroscope-app 3.1.0` y `grafana-advisor-app 1.1.1`. Si un plugin ya está en disco, lo salta con `OK: <plugin> ya presente`.

Este paso es obligatorio y su resultado no está en git: `grafana/Dockerfile` copia esos plugins durante el build de la imagen local `monitoring-grafana:13.3.0`. Si alguno falla (el script reintenta tres veces), el script termina con código de error y el build posterior fallará con `COPY not found`; no queda una imagen a medio construir. Reejecutar el script tras el fallo solo descarga lo que falta.

## Paso 2: crear la red externa (`01_create_environment.sh`)

```bash
bash scripts/01_create_environment.sh
```

Crea la red Docker externa `monitoring` (si ya existe, no hace nada). El compose la declara como `external: true`, así que sin este paso ningún contenedor arranca. Es también la red a la que se conectan los proyectos que envían telemetría al Collector (ver [Conectar un proyecto Docker](README.md#conectar-un-proyecto-docker) en el README).

## Paso 3: levantar el stack (`02_launch_monitoring.sh`)

```bash
bash scripts/02_launch_monitoring.sh
```

Levanta el stack completo (7 contenedores: los 6 servicios + `volume-exporter`) con perfil `recommended`, métricas de host/contenedor y disco por servicio. Los tres ajustes son opcionales:

| Qué trae | Por defecto | Cómo cambiarlo |
| --- | --- | --- |
| Perfil de capacidad | `recommended` | `MONITORING_PROFILE=minimum\|maximum` |
| CPU y memoria por contenedor y host | activo | `MONITORING_HOST_STATS=0` para apagar |
| Disco por servicio | activo | `MONITORING_VOLUME_EXPORTER=0` para apagar |

Un ejemplo alternativo (los extras siguen activos por defecto):

```bash
MONITORING_PROFILE=maximum bash scripts/02_launch_monitoring.sh
```

Aplicar o quitar un perfil o un extra **recrea contenedores** (ver [advertencia de pérdida de estado](#problemas-conocidos)).

## Paso 4: verificación del despliegue

Por defecto hay **7 contenedores** (los 6 del stack + `volume-exporter`, activo por defecto); con ese extra desactivado (`MONITORING_VOLUME_EXPORTER=0`), **6**:

```bash
docker compose ps
# Grafana, Loki, Prometheus, VictoriaMetrics, otel-collector, tempo (+ volume-exporter si el extra está activo)
```

Comprobaciones, en orden:

1. **Targets de Prometheus en `up`:** abrir `http://localhost:9090/targets` (puerto `PROMETHEUS_PORT`). Todos los jobs deben estar `UP`: `prometheus`, `victoriametrics`, `otel-collector-apps` (`otel-collector:9464`), `otel-collector-self` (`otel-collector:8888`), `loki` y `tempo`. Con el extra `volume-exporter` aparece además el job `volume-exporter` (`volume-exporter:9100`).
2. **Grafana en su puerto con dashboards provisionados:** abrir `http://localhost:3000` (puerto `GRAFANA_PORT`) y entrar con `GF_SECURITY_ADMIN_USER` / `GF_SECURITY_ADMIN_PASSWORD`. Los dashboards llegan por provisionamiento de archivos con `foldersFromFilesStructure`: las carpetas son `Corebank` (paneles de escritorio) y `stack` (`collector-health`, `infra-health`). Los cinco datasources están provisionados con UID fijo.
3. **Collector listo:** sus logs deben terminar con el mensaje estándar del collector:

   ```bash
   docker compose logs otel-collector | grep "Everything is ready"
   # "Everything is ready. Begin running and processing data."
   ```

4. **Métricas clave visibles** (consultas en `http://localhost:9090`):
   - `up` — salud de los jobs scrapeados.
   - `max(otelcol_process_uptime)` — el proceso del collector corre y acumula tiempo sin reinicios; es la que usa el panel `collector-health`.
   - `volume_size_bytes` — con el extra `volume-exporter` (activo por defecto; se desactiva con `MONITORING_VOLUME_EXPORTER=0`): tamaño en disco por servicio (`prometheus`, `victoriametrics`, `loki`, `tempo`). Con el extra desactivado la serie no existe, lo que es el comportamiento esperado.

Si alguna señal de la aplicación no aparece, revisar que el proyecto emisor esté conectado a la red externa `monitoring` y apuntando su endpoint OTLP a `otel-collector:4318` (HTTP) o `4317` (gRPC) dentro de la red Docker.

## Seguridad de la entrada OTLP (bearer token)

La entrada OTLP del collector (gRPC `4317` y HTTP `4318`) exige un header `Authorization: Bearer <token>`: el autenticador `bearertokenauth` rechaza con 401/403 cualquier envío sin header o con un token inválido. El token vive SOLO en `monitoring/.env` como `OTEL_COLLECTOR_TOKEN` (gitignoreado): lo interpola el compose (`${OTEL_COLLECTOR_TOKEN:?...}`) y se lo pasa al collector como variable de entorno, que la lee de `${env:OTEL_COLLECTOR_TOKEN}` en su config.

Generación (una vez, desde `monitoring/`):

```bash
printf 'OTEL_COLLECTOR_TOKEN=%s\n' "$(openssl rand -hex 32)" >> .env
```

Comportamiento sin token: `docker compose` falla en la validación (`error while interpolating ... OTEL_COLLECTOR_TOKEN`) y no levanta nada — fail-fast a propósito.

Los clientes (las aplicaciones que envían telemetría) deben mandar el header; con el SDK de OTel basta la variable de entorno:

```bash
OTEL_EXPORTER_OTLP_HEADERS="Authorization=Bearer <token>"
```

El SDK la aplica en gRPC y HTTP por igual (el generador de carga de `loadtest/` la recibe por `compose.real.yml`). Un cliente Docker debe interpolarla desde `.env`: `--env-file .env` en el compose del cliente (ver [loadtest/README.md](loadtest/README.md)).

Rotación: regenerar el token (`printf 'OTEL_COLLECTOR_TOKEN=%s\n' "$(openssl rand -hex 32)" >> .env` y borrar la línea anterior del archivo), recrear el collector (`docker compose up -d otel-collector`, que pierde el acumulado de `delta_to_cumulative`, ver abajo) y actualizar el header en las aplicaciones. Durante la ventana entre regeneración y actualización los envíos viejos se rechazan con 401; no hay periodo de gracia con dos tokens.

## Operación posterior

Los tres scripts de operación **no son intercambiables**: cada uno borra una cantidad distinta de cosas.

| Operación | Comando | Qué se pierde |
| --- | --- | --- |
| Redeploy puntual | `bash scripts/03_redeploy_monitoring.sh` | Nada persistente: recrea contenedores con `--force-recreate`, conserva todos los volúmenes. Con argumento, recrea solo esos servicios (`bash scripts/03_redeploy_monitoring.sh otel-collector`). Con `PRUNE_IMAGES=true` limpia además imágenes dangling. |
| Redeploy tras cambiar config del collector | `bash scripts/03_redeploy_monitoring.sh otel-collector` | El acumulado de `delta_to_cumulative` (vive en la memoria del collector). |
| Reset de métricas | `bash scripts/04_reset_metrics.sh` | Borra los volúmenes de Prometheus, VictoriaMetrics, Loki y Tempo. **Conserva Grafana** (dashboards, usuarios, configuración). Reinicia además el collector: el acumulador `delta_to_cumulative` vive en su memoria y, si no se recrea, los totales seguirían sumando desde el valor anterior al borrado y los paneles mostrarían cifras viejas. |
| Reset total | `bash scripts/05_reset_all.sh` (`--si` para saltar la confirmación) | **BORRA todo**: `docker compose down -v` elimina los cinco volúmenes, incluido `grafana-data` (dashboards, usuarios, preferencias, anotaciones). Pide confirmación escribiendo `BORRAR`. Después levanta el stack desde cero: los datasources vuelven con sus UID fijos, pero los dashboards hay que importarlos de nuevo (desde `monitoring/exports/` o el backup disponible). |

Toda recreación del collector pierde el estado del acumulador de contadores (ver siguiente sección).

Para medir la capacidad con carga real: [loadtest/README.md](loadtest/README.md); veredictos por perfil en [docs/perfiles-capacidad.md](docs/perfiles-capacidad.md).


## Problemas conocidos

- **El collector no tiene shell.** La imagen `otel/opentelemetry-collector-contrib` es distroless: cualquier `docker exec` dentro de `otel-collector` falla. Para diagnosticar, usar `docker compose logs otel-collector` y sus métricas `otelcol_*` (job `otel-collector-self`).
- **En Git Bash, `MSYS_NO_PATHCONV=1`** al hacer `docker run` con rutas Linux montadas (`-v /a:/b`), porque Git Bash reescribe los argumentos que empiezan por `/`. Con `pwd -W` se obtiene la ruta con letra de unidad que Docker Desktop espera. Ejemplo en [Validación](README.md#validación) del README.
- **Prometheus recarga las reglas en caliente** con `curl -X POST http://localhost:9090/-/reload` (el servicio arranca con `--web.enable-lifecycle`). Las reglas viven en `config/prometheus-rules.yml`, separadas de `config/prometheus.yml` para poder editarlas sin tocar el scrape. El resto de la configuración de Prometheus sí exige recrear el contenedor.
- **Regla de `GOMEMLIMIT`: que quede por debajo del 55 % del `mem_limit`** del collector. El `memory_limiter` calcula su tope blando como 75 % duro − 20 % spike (= 55 % del `mem_limit`) y `GOMEMLIMIT` debe actuar antes que ese descarte. Valores en uso: 384m → `192MiB` (minimum), 512m → `256MiB` (recommended/base), 768m → `384MiB` (maximum). Si el montículo vivo superara `GOMEMLIMIT`, subir `GOMEMLIMIT` antes que `mem_limit`.
- **Aplicar un perfil o un extra RECREA los contenedores** (`up -d` detecta el cambio de definición). Dos consecuencias: se pierde el estado del acumulador `delta_to_cumulative` (vive en la memoria del collector, con `max_stale: 168h` que no sobrevive al reinicio), y los totales acumulados empiezan de cero hasta que las aplicaciones vuelvan a emitir. No hay aviso ni alerta; planificar los cambios de perfil fuera de ventanas de medición.

- **Grafana no baja de 512m.** En reposo ya usa 344–400 MiB; cualquier límite menor lo pone al borde del OOM sin tráfico real.
- **Los techos de los perfiles son la cifra conservadora para pedir presupuesto.** Los picos reales bajo carga son menores; mídelos en los paneles de Recursos del tablero de infraestructura antes de ajustar a la baja.
## Seguridad y exposición de puertos

Principio: **solo se expone al exterior lo que un cliente externo necesita consumir**. Todo lo demás es del host o de la red interna. El punto de control es el firewall del servidor y el gateway (todo inbound bloqueado por defecto); el compose publica al host, no al exterior.

| Puerto | Servicio | Expuesto vía gateway | Consumidor |
| --- | --- | --- | --- |
| 3000 | Grafana | **Sí** | Usuarios (interfaz de consulta) |
| 4317 / 4318 | Collector OTLP | **Sí** | Apps que envían telemetría |
| 9090 | Prometheus | No | Solo host: diagnóstico y rampa de carga |
| 8428 | VictoriaMetrics | No | Solo host: histórico/debug |
| 3100 / 3200 | Loki / Tempo | No | Solo red interna `monitoring` |
| 9100 / 9464 / 8888 | volume-exporter / scrape del collector | No | Solo red interna `monitoring` |

En la práctica:

- El gateway acepta solo 3000 y 4317/4318 desde fuera, cifra con TLS y exige credenciales antes de reenviar.
- 9090 y 8428 no se aceptan desde fuera: solo se usan desde el propio servidor.
- Capa extra opcional: publicar esos dos puertos como `127.0.0.1:9090` y `127.0.0.1:8428` en el compose, para que solo escuchen dentro de la máquina. Así, aunque el firewall se configure mal, nadie de fuera llega (dos capas independientes).
- Motivo concreto para 9090: Prometheus arranca con `--web.enable-lifecycle`, que habilita `/-/quit`, un endpoint que apaga el proceso con un POST. Si 9090 fuera alcanzable desde la red, cualquiera podría apagar el monitoreo.

