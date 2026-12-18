# Stack general de monitoreo

Stack de Docker Compose que centraliza la observabilidad de varios proyectos: recibe telemetría de las aplicaciones por OTLP, la almacena por tipo de señal y la expone en Grafana. Los seis servicios que lo componen son Grafana para consultar, Loki para logs, Prometheus para métricas operativas, VictoriaMetrics para el histórico de métricas, Tempo para trazas y el OpenTelemetry Collector como única puerta de entrada.

La regla de diseño que explica el resto del documento es una sola: **las aplicaciones envían OTLP al Collector y nunca hablan directamente con Loki, Prometheus, VictoriaMetrics ni Tempo**. Así la topología interna puede cambiar —agregar destinos, mover retención, retirar un backend— sin tocar una sola aplicación. Valkey se mantiene fuera de este stack porque es cache de aplicación, no infraestructura de monitoreo.

## Índice

- [Arquitectura y flujo de datos](#arquitectura-y-flujo-de-datos)
- [Puesta en marcha](#puesta-en-marcha) — guía completa paso a paso: [DEPLOYMENT.md](DEPLOYMENT.md)
- [URLs](#urls)
- [Grafana y datasources](#grafana-y-datasources)
- [Servicios](#servicios)
- [Decisiones de diseño](#decisiones-de-diseño)
- [Riesgos conocidos](#riesgos-conocidos)
- [Conectar un proyecto Docker](#conectar-un-proyecto-docker)
- [Consultas esperadas](#consultas-esperadas)
- [Validación](#validación)
- [Comandos útiles](#comandos-útiles)
- [Límites actuales](#límites-actuales)

## Arquitectura y flujo de datos

```txt
Aplicaciones
  └─ OTLP -> OpenTelemetry Collector
               ├─ logs     -> Loki
               ├─ métricas -> endpoint :9464 -> Prometheus -> VictoriaMetrics
               └─ traces   -> Tempo

Grafana
  ├─ métricas recientes de Prometheus
  ├─ métricas históricas de VictoriaMetrics
  ├─ logs de Loki
  └─ traces de Tempo
```

Cada señal tiene su ruta y su motivo. Los **logs** van a Loki y cubren debugging, auditoría operativa y búsqueda por labels o mensaje, incluida la correlación por `correlationId`, `session.id` o `userId`. Las **métricas** pasan por el Collector, que las publica en `:9464` y Prometheus las scrapea; Prometheus guarda la ventana operativa y replica a VictoriaMetrics por `remote_write` para las consultas históricas mensuales y anuales. Lo que se espera medir son TPS/RPS, latencia p50/p95/p99, error rate, conteos por endpoint o status y alertas operativas. Las **trazas** van a Tempo y sirven para entender el recorrido de una request, aislar qué paso fue lento y separar latencia entre API, cache, SQL y llamadas externas.

## Puesta en marcha

Desde la carpeta `monitoring` del repositorio, la primera vez:

```bash
cd monitoring
bash scripts/00_init.sh
bash scripts/01_create_environment.sh
bash scripts/02_launch_monitoring.sh
```

`scripts/00_init.sh` crea `.env` desde `.env.example` solo si no existe y descarga los seis plugins de Grafana con versión fija en `config/grafana/plugins`; ese directorio no está en git y es el material que el build copia dentro de la imagen, así que sin este paso la imagen no se construye. `scripts/01_create_environment.sh` crea la red Docker externa `monitoring`, a la que deben conectarse los proyectos que envíen datos. Los otros tres scripts existen para el día a día y **no son intercambiables**: cada uno borra una cantidad distinta de cosas.

| Script | Qué hace | Qué se pierde |
| --- | --- | --- |
| `scripts/02_launch_monitoring.sh` | `docker compose up -d` | Nada |
| `scripts/03_redeploy_monitoring.sh [servicio]` | `up -d --force-recreate`, conserva volúmenes | Nada persistente |
| `scripts/04_reset_metrics.sh` | Borra métricas, trazas y logs; reinicia el Collector | Series, logs y trazas |
| `scripts/05_reset_all.sh` | Borra todos los volúmenes y levanta desde cero | Todo, incluidos dashboards, usuarios y preferencias de Grafana |

El detalle que importa de `scripts/04_reset_metrics.sh`: además de borrar los volúmenes, reinicia el Collector, porque el acumulado de `delta_to_cumulative` vive en su memoria. Sin ese reinicio, el total seguiría sumando desde el valor anterior al borrado y los paneles mostrarían cifras viejas.

Los scripts construyen sus argumentos de compose con `scripts/lib/compose-args.sh`, que lee tres variables de entorno y exporta `COMPOSE_FILES`. El comando por defecto ya incluye los dos extras **activos**; desactivarlos es la excepción:

| Variable | Valores | Efecto |
| --- | --- | --- |
| `MONITORING_PROFILE` | `minimum`, `recommended` o `maximum` | Añade el override de recursos `profiles/<perfil>.yml`. Opcional: sin ella, base (recommended). Un valor desconocido aborta el script. |
| `MONITORING_HOST_STATS` | **Activo por defecto**; desactivar con `0`, `false` o `no` | Incluye el override `options/host-stats.yml` (métricas de contenedor y host; necesita socket de Docker y root). |
| `MONITORING_VOLUME_EXPORTER` | **Activo por defecto**; desactivar con `0`, `false` o `no` | Incluye el override `options/volume-exporter.yml` (sidecar `volume-exporter` y su job de scrape). |

Ejemplos:

```bash
# Desactivar un extra (los paneles de Recursos quedan sin datos; comportamiento esperado)
MONITORING_HOST_STATS=0 bash scripts/02_launch_monitoring.sh

# Perfil maximum, aplicado con redeploy (los extras siguen activos por defecto)
MONITORING_PROFILE=maximum bash scripts/03_redeploy_monitoring.sh
```

Cada override vive en su directorio: los perfiles de capacidad en `profiles/` y las opciones portables en `options/`.

## URLs

| Servicio | URL desde el host |
| --- | --- |
| Grafana | `http://localhost:3000` |
| Prometheus | `http://localhost:9090` |
| VictoriaMetrics | `http://localhost:8428` |
| VictoriaMetrics UI | `http://localhost:8428/vmui` |
| OTLP gRPC | `localhost:4317` |
| OTLP HTTP | `http://localhost:4318` |

Esos son los valores por defecto. El puerto real lo decide `.env`: si define `GRAFANA_PORT`, ese manda sobre el `3000` del compose. Antes de guardar una URL, confirma con `docker compose config`.


Loki, Tempo y el endpoint de métricas del Collector no publican puerto al host: solo son alcanzables dentro de la red Docker, en `http://loki:3100`, `http://tempo:3200` y `http://otel-collector:9464`.

## Grafana y datasources

Grafana no almacena datos de observabilidad: consulta sistemas externos llamados datasources, que este stack aprovisiona desde `config/grafana/provisioning/datasources/datasources.yml`. Son cinco y todos tienen **UID fijo**, porque las correlaciones entre ellos se referencian por UID y no por nombre: si Grafana inventara uno nuevo en cada instalación, los paneles y los enlaces dejarían de resolver.

| Datasource | Tipo | Destino |
| --- | --- | --- |
| Prometheus | métricas (por defecto) | `http://prometheus:9090` |
| VictoriaMetrics | métricas históricas | `http://victoriametrics:8428` |
| Loki | logs | `http://loki:3100` |
| Tempo | trazas | `http://tempo:3200` |
| Infinity (`yesoreyeram-infinity-datasource`) | datos externos por HTTP | `http://tempo:3200` como base |

Loki enlaza cada registro con su traza en Tempo, y Tempo abre los logs de esa traza en Loki. Tempo además define `timeRangeForTags: 604800`, siete días, para que el desplegable de servicios no se limite a la última media hora. El punto que conviene tener claro: **el archivo es la fuente de verdad**, porque cada arranque de Grafana reescribe el datasource y descarta cualquier cambio hecho por la interfaz.

## Servicios

Todas las imágenes se fijan con tags explícitos para que un `docker compose pull` no cambie versiones por sorpresa.

| Servicio | Imagen |
| --- | --- |
| Grafana | `grafana/grafana:13.3.0` como base; el servicio construye `monitoring-grafana:13.3.0` |
| Loki | `grafana/loki:3.7.9` |
| Prometheus | `prom/prometheus:v3.15.1` |
| VictoriaMetrics | `victoriametrics/victoria-metrics:v1.155.0` |
| OpenTelemetry Collector | `otel/opentelemetry-collector-contrib:0.164.0` |
| Tempo | `grafana/tempo:3.1.1` |

Para actualizar una versión: revisar el changelog del servicio, respaldar los volúmenes relevantes, cambiar el tag en `compose.yml`, ejecutar `docker compose pull`, luego `docker compose up -d` y validar Grafana, los datasources y los targets de Prometheus.

### Grafana

Se define en `compose.yml` y persiste en el volumen `grafana-data:/var/lib/grafana`. Sus variables principales son el puerto publicado (`GRAFANA_PORT`, por defecto `3000`), las credenciales iniciales (`GF_SECURITY_ADMIN_USER` y `GF_SECURITY_ADMIN_PASSWORD`), el registro de usuarios (`GF_USERS_ALLOW_SIGN_UP`, por defecto `false`) y las dos variables para servirlo detrás de un proxy: `GF_SERVER_ROOT_URL` y `GF_SERVER_SERVE_FROM_SUB_PATH`, esta última en `true` si Grafana vive bajo `/grafana/`.

El servicio no usa la imagen oficial directamente: construye una imagen local, `monitoring-grafana:13.3.0`, desde `grafana/Dockerfile`, que la toma como base y le añade el plugin **Infinity** (`yesoreyeram-infinity-datasource`). El plugin no es decorativo: los dashboards de trazas consultan la API de tags de Tempo (`/api/v2/search/tag/trace:rootName/values`) a través de él, y sin el plugin el desplegable de aplicaciones queda vacío aunque el datasource exista.

Además del plugin, la imagen incluye las cinco apps de observabilidad que Grafana instala por su cuenta en segundo plano —`exploretraces`, `lokiexplore`, `metricsdrilldown`, `pyroscope` y `advisor`—, para no perderlas al desactivar ese instalador y para que no dependan de la red en cada arranque. Cada plugin va en su propio `COPY`: con varias carpetas como origen, Docker copia el *contenido* en el destino y los plugins se pisarían entre sí. El build lo verifica comprobando que cada carpeta tenga su `plugin.json`, sin contar plugins fijos: quitar uno es borrar su línea `COPY`.

Se instala en `/opt/grafana/plugins`, fuera de `/var/lib/grafana`, por dos razones concretas: el volumen `grafana-data` taparía lo que traiga la imagen, y un montaje del host sobre esa ruta lo reemplazaría por el contenido local. El Dockerfile además arregla el bit de ejecución del backend y lo verifica durante el build, porque el archivo llega desde Windows sin ese permiso y el fallo en runtime sería silencioso: Grafana arrancaría, el plugin no funcionaría y no habría ningún error visible en el despliegue.

Actualizar el plugin son dos pasos: `scripts/00_init.sh` descarga en `config/grafana/plugins` la versión fijada en `INFINITY_VERSION`, y después `docker compose build grafana && docker compose up -d grafana`. Como los plugins no están en git, la construcción depende del árbol de trabajo. El compose además fija `GF_PLUGINS_PREINSTALL_DISABLED: "true"` para que el instalador de fondo no intente descargar apps en cada arranque: en un equipo sin salida a internet eso deja el log con una veintena de errores de red cada vez.

### Loki

Se define en `compose.yml` y `config/loki-config.yml`, y persiste en `loki-data:/loki`. No publica puerto al host: Grafana lo consume en `http://loki:3100`. Corre con `auth_enabled: false`, así que debe quedar en red privada o detrás de un proxy con autenticación. La retención y la ventana de consulta se controlan juntas con `LOKI_RETENTION_PERIOD` y `LOKI_MAX_QUERY_LOOKBACK`, ambas en `720h` (30 días) por defecto; para bajarla a 15 días se usan `360h` en las dos y para subirla a 90 días, `2160h`. El compactor aplica la retención con `retention_enabled: true` y mantiene una cache embebida de 100 MB (`max_size_mb`) para acelerar consultas repetidas.

### Prometheus

Se define en `compose.yml` y `config/prometheus.yml`, y persiste en `prometheus-data:/prometheus`. Scrapea cada 15 segundos y evalúa reglas cada 15 segundos. Retiene 15 días con un tope de 40 GB (VictoriaMetrics guarda el histórico de 12 meses) en disco (`PROMETHEUS_RETENTION` y `PROMETHEUS_RETENTION_SIZE`). Los targets configurados son los propios servicios: `prometheus:9090`, `otel-collector:9464` (datos del pipeline), `otel-collector:8888` (telemetría del propio collector), `loki:3100`, `tempo:3200` y `victoriametrics:8428`. Además replica todas las muestras a VictoriaMetrics por `remote_write` en `http://victoriametrics:8428/api/v1/write`, y el estado de los targets se consulta en `http://localhost:9090/targets`.

Las alertas viven en `config/prometheus-rules.yml` y se cargan con `rule_files`; se editan sin tocar `prometheus.yml` y se recargan en caliente con `curl -X POST http://localhost:9090/-/reload`, porque el servicio arranca con `--web.enable-lifecycle`. Son cinco sobre la salud del proceso —scrape caído, acumulador cerca del tope, cola de salida llena, CPU al techo y RSS alto— más el grupo `collector-descartes` con siete alertas que atribuyen la pérdida de datos al componente que la causa (ver [Riesgos conocidos](#riesgos-conocidos)). La cabecera del archivo documenta qué familias existen en este despliegue y cuáles no son observables.

### VictoriaMetrics

Se define en `compose.yml` y persiste en `victoriametrics-data:/victoria-metrics-data`. Es el almacenamiento de mayor retención: recibe el `remote_write` de Prometheus y guarda 12 meses (`VICTORIAMETRICS_RETENTION`), con el puerto `8428` publicado en el host. Grafana lo consulta con un datasource de tipo Prometheus apuntando a `http://victoriametrics:8428`. El reparto de responsabilidades es deliberado: Prometheus responde por lo reciente, el estado de los targets y las alertas operativas; VictoriaMetrics por las consultas históricas de TPS, errores y latencia.

### OpenTelemetry Collector

Se define en `compose.yml` y **dos archivos de configuración**, porque el Collector acepta varios `--config` y los combina.

| Archivo | Contenido | Estado |
| --- | --- | --- |
| `config/otel-collector-config.yml` | Núcleo: OTLP, procesadores, exportadores y los pipelines de apps, logs y trazas. | Activo. Portable: no depende del host. |
| `config/otel-collector-host.yml` | Métricas de contenedor y de máquina (`docker_stats`, `hostmetrics`). | Opcional vía `options/host-stats.yml`. Solo Docker: necesita el socket y `/proc`, `/sys`. |

La separación es la que permite exportar el monitoreo a otro entorno: el núcleo valida y arranca por sí solo, mientras que el perfil de host no valida sin él. El perfil se activa con el override `options/host-stats.yml` (activo por defecto; se desactiva con `MONITORING_HOST_STATS=0`), mismo patrón que `options/volume-exporter.yml`: En Kubernetes ese perfil se reemplaza por uno con `kubeletstats` y `hostPath`, sin tocar el núcleo.

Los pipelines activos son `logs` (OTLP hacia Loki en `http://loki:3100/otlp`), `metrics/apps` (OTLP hacia el exporter de Prometheus en `:9464`) y `traces` (OTLP hacia `tempo:4317`); `metrics/host` existe vía `options/host-stats.yml` (activo por defecto; desactivar con `MONITORING_HOST_STATS=0`). Los puertos de entrada son `4317` para OTLP gRPC, recomendado cuando el SDK lo soporta, y `4318` para OTLP HTTP, el más simple desde Node; `9464` es el que Prometheus scrapea.

Los procesadores explican el comportamiento de los datos: `memory_limiter` evita que el Collector exceda la memoria asignada, `batch` agrupa antes de exportar, `transform/metricas` borra la identidad de instancia solo en métricas (ver [Cardinalidad](#cardinalidad-en-escritorio)), y `cumulative_to_delta` con `delta_to_cumulative` reparan los contadores que se reinician (ver [Contadores](#contadores-que-se-reinician)). La cadena completa queda así:

```txt
App -> otel-collector:4318
  ├─ logs         -> loki:3100/otlp
  ├─ metrics/apps -> reparación de contadores -> otel-collector:9464 -> prometheus
  └─ traces       -> tempo:4317
```

El Collector publica además su propia telemetría en `:8888` (`service.telemetry` con `level: detailed`), y Prometheus la scrapea como job `otel-collector-self`. Es la única fuente de las métricas `otelcol_*`, y sin ella el panel del collector se dibuja vacío. Las que más importan para dimensionar: `otelcol_deltatocumulative_streams_tracked` frente a `..._streams_limit` (cuánto ocupa el acumulador), `otelcol_exporter_queue_size` frente a `..._capacity` (presión de salida), y `otelcol_process_cpu_seconds` junto con `otelcol_process_memory_rss` (consumo real).

Tres precisiones que cuestan caro si se ignoran. `otelcol_deltatocumulative_streams_max_stale` **no** cuenta descartes: es la duración configurada de `max_stale` (604800 s), así que un `delta()` sobre ella vale siempre cero. Los contadores de esta telemetría **no llevan sufijo `_total`**, a diferencia de lo que asume `plataforma-collector.json`: de sus ocho métricas, cinco no existen con ese nombre (`otelcol_process_cpu_seconds_total`, `otelcol_receiver_accepted_spans_total`, `otelcol_receiver_refused_spans_total`, `otelcol_exporter_sent_spans_total` y `otelcol_exporter_send_failed_spans_total`), así que esos paneles siguen vacíos. Y las familias `otelcol_receiver_*` y `otelcol_exporter_sent_*` solo aparecen cuando hay tráfico OTLP: en un collector en reposo no existen, y su ausencia no es un fallo.


### Tempo

Se define en `compose.yml` y `config/tempo.yml`, y persiste en `tempo-data:/var/tempo`. Almacena solo trazas, con backend `local` de un solo nodo, retención de 7 días (`TEMPO_TRACE_RETENTION`, `168h`) y la API de consulta en el puerto `3200`, que es el que consume Grafana.

## Decisiones de diseño

### Métricas: separación desktop y web (routing connector)

- **Criterio de origen:** el atributo de recurso `deployment.type`. El SDK de escritorio emite `desktop` (WinForms 2.1.1) y el de servidor `web` (Web 1.3.1). `routing/metricas` (contexto `resource`, una decisión por lote) manda a `metrics/desktop` lo que lo declara y a `metrics/web` (default) el resto.
- **Por qué no el nombre de métrica:** `db.client.operation.duration` es nombre estándar de OTel y lo emiten los dos (SqlClient del SDK de escritorio y de una API). Además los atributos de recurso son por **lote**: un `where` por nombre se llevaría la instancia de las métricas web del mismo lote. El connector separa lotes completos por emisor.
- `metrics/desktop`: `transform/metricas` borra `service.instance.id` sin condición y corre el par `cumulative_to_delta → delta_to_cumulative` con su `include` de familias (ahí sí por nombre: `db.client.operation.duration` queda fuera porque duplica a `core.data_access.sp.duration`). Estado y `max_streams` (15000) solo en este pipeline.
- `metrics/web`: sin transform y sin par delta; `service.instance.id` se promociona a label (`resource_constant_labels.included`) y el collector no acumula estado: reiniciarlo no pierde totales.
- **Emitir el marcador:** un emisor que no declare `deployment.type` cae en `metrics/web`. Toda aplicación que use el SDK lo declara por construcción (`ConfigureResourceBuilder` / `BuildResource`).

### Dashboards: fuente de verdad y fases

- **Fuente de verdad: este repo**, carpeta propia `monitoring/dashboards/{stack,corebank}/`. Los uids son la identidad: inmutables tras creados; Grafana reconcilia por uid (mover de repo no duplica ni rompe enlaces).
- **Tags por ejes:** `observability` (común) + **origen** (`corebank` para la app de escritorio; el **nombre del servicio** para cada API web, p. ej. `claclientes`) + **rol** (`overview` solo en el principal) + **tema** (`events`, `logs`, `traces`, `sql`, `http`). La capa no se repite como tag: la dicen el nombre (`desktop-*`, `web-*`) y la carpeta. En web, que son varios servicios distribuidos, el tag de origen es el servicio —y `api` sirve para agrupar todos los de servidor—; en escritorio hay una sola app, `corebank`.
- **Schema v2 en los 9** (Grafana ≥13 como piso). Nunca downgrade v2→v1: perdería constructos exclusivos de v2 (scenes, cursorSync, layout). Los v1 se convirtieron a v2 vía API de Grafana, no a mano.
- **Fase 1 (default):** bind del working tree; editar JSON → ~30 s, autocontenido. **Fase 2:** option `dashboards-sync` (sidecar git-sync) sirve el HEAD commiteado de este repo o de un repo de dashboards; activarla no requiere repo aparte.
- **Repo de dashboards aparte** solo si aparece un segundo dueño o confidencialidad; migrar = cambiar `DASHBOARDS_REPO_URL` + subpath del provider (~30 min, sin tocar uids). El token es de repo completo: dominios confidenciales de otros equipos ⇒ repo separado, no subcarpeta.
- Imports manuales de JSON solo como emergencia/backups, con commit de vuelta si el cambio se queda; nunca fuente de verdad.


**Batching en exporters, no processor.** El batching vive en los exporters push** (`sending_queue.batch` en `otlp_grpc/tempo` y `otlp_http/loki`, 5 s / 1024 ítems). El `batch` processor quedó fuera de los pipelines: deprecated en collector 0.167 y eliminado en v0.177 (~may 2027). En los exporters Prometheus (pull) no hay batching de envío porque no envían. Migración certificada neutra con rampa 25→300 (cero pérdida, cifras equivalentes).

Esta sección explica el *por qué* de las partes que parecen redundantes o arbitrarias. Los comentarios en los dos archivos del Collector (`otel-collector-config.yml` y `otel-collector-host.yml`) y en `loki-config.yml` solo apuntan aquí: el detalle de diseño vive en un único lugar.

### Cardinalidad en escritorio

CoreBank se ejecuta en el equipo de cada usuario, así que cualquier etiqueta que identifique a la máquina convierte cada métrica en una serie por PC: 194 procedimientos con 20 cortes ya son 4.200 series con una sola máquina, y 250 equipos multiplican ese volumen por 250. Por eso hay dos piezas que parecen duplicadas y no lo son. `transform/metricas` borra `service.instance.id` solo en métricas, porque el exportador de Prometheus deriva siempre los labels reservados `job` e `instance` desde `service.name` y `service.instance.id`, sin importar `resource_constant_labels`: sin ese paso, el GUID de cada arranque de cada PC entra como label `instance`. Y `resource_constant_labels` enumera las etiquetas una por una en lugar de usar `"*"`, porque con `"*"` también entraban `service.instance.id` y `host.name`.

Trazas y logs conservan ambos datos, que es donde sí sirve saber en qué equipo ocurrió algo, pero en Loki ya no como labels indexados. **Si agregas una etiqueta de identidad por máquina a las métricas, la corrección se pierde.**

### Calidad de la respuesta en la interfaz

Los paneles de duración de escritorio no usan umbrales elegidos por comodidad: cada tramo del histograma `core.ui_event.duration` marca un límite documentado de la percepción humana. Las bandas y sus fuentes —Instantánea, Fluida, Perceptible, Tolerable, Necesita feedback, Espera notable y Abandono— están en [Calidad de la respuesta en la interfaz](docs/calidad-respuesta-ui.md), que es la única referencia de esos umbrales en el repositorio.

La tabla de detalle y la dona de reparto usan **los mismos siete escalones de color**, para que un naranja signifique lo mismo en los dos paneles.

Tres cosas que rompen una consulta de estos paneles en silencio:

- **Las series desaparecen al cerrar la aplicación.** Una consulta instantánea no devuelve nada pasados cinco minutos. Los paneles usan `last_over_time(...[$__range])`, no `increase`.
- **Los tramos llevan decimal**: el de un segundo es `le="1.0"`, no `le="1"`.
- **Con pocas pulsaciones los percentiles exageran.** Son interpolación del tramo; la media es el valor exacto. El libro de SRE de Google explica el caso inverso: con volumen, la media esconde la cola.

### Índice de streams en Loki

En Loki un label de stream es una entrada de índice, así que la cardinalidad se paga igual que en Prometheus. `service.instance.id` es un GUID que el SDK de OpenTelemetry genera en cada arranque del proceso: no identifica al equipo ni al usuario, identifica esa ejecución. Como label abría un stream por apertura de la aplicación en cada PC, sin techo: mil equipos que abren cinco veces al día son unos cinco mil streams diarios. Se observaron tres GUIDs distintos en 24 horas con una sola máquina.

Por eso `limits_config.otlp_config` deja indexados solo `service.name` y `deployment.environment`, y guarda `service.instance.id` como metadata estructurada: se puede filtrar con `| service_instance_id="…"` sin crear un stream por arranque.

**`ignore_defaults: true` no es opcional.** Loki evalúa sus reglas de promoción por defecto *antes* que las del archivo, así que declarar únicamente la regla de `structured_metadata` no basta: el atributo sigue entrando como label. Hay que apagar los defaults y enumerar explícitamente lo que sí se indexa. Se comprobó empíricamente: sin ese flag, un registro de prueba seguía apareciendo con el GUID en los labels indexados.

Consecuencias que conviene tener presentes:

- **`host.name` tampoco se indexa.** Queda como metadata, así que un panel de errores por equipo con `sum by (host_name)` no es posible todavía: las agregaciones sobre logs necesitan labels. Si ese panel se necesita, se añade `host.name` a la lista de `index_label`; su cardinalidad está acotada por el parque de máquinas, no por arranques. Añadir un label después es barato; quitarlo de un índice ya inflado, no.
- **Los streams antiguos no se reescriben.** Durante la ventana de retención conviven registros con el GUID como label y registros con él como metadata. Un selector `{service_instance_id="…"}` solo encuentra los antiguos.
- **`query_range` mezcla la metadata estructurada en el objeto `stream` de la respuesta.** Ver `service_instance_id` ahí no significa que esté indexado. Para comprobarlo de verdad: `/loki/api/v1/series`, `/loki/api/v1/label/<nombre>/values` y probar el selector por label.

### Contadores que se reinician

La aplicación de escritorio arranca en cero cada vez, así que su acumulado baja y el gráfico miente: parece que la actividad se derrumbó cuando en realidad el proceso se reinició. El pipeline `metrics/apps` lo repara en dos pasos. Primero `cumulative_to_delta` convierte los acumulados en incrementos, usando el `start_time` para detectar el reinicio; la lista de métricas es explícita porque `match_type: strict` no admite comodines, e incluye solo las familias que emite CoreBank para no gastar entradas de `max_streams`, dejando fuera los gauge (memoria, conexiones activas) porque no son acumulados. Después `delta_to_cumulative` vuelve a sumar esos incrementos en un acumulado estable que ya no depende de la vida del proceso.

Ese acumulado vive en el Collector, no en la aplicación, con `max_stale: 168h`: un escritorio puede pasar horas o días cerrado, y un `max_stale` corto descartaría el total entre sesiones. El precio de esta decisión está en [Riesgos conocidos](#riesgos-conocidos): el estado vive en memoria y eso condiciona cómo se escala.

**Medido: la colisión temida no ocurre.** Con 5 instancias del generador, el collector reiniciado antes de la corrida y 150 s de estabilización, el acumulado reprodujo lo emitido (4 493 contra 4 822, −6,82 %, dentro de un ciclo de exportación pendiente). `cumulative_to_delta` separa las instancias por el start timestamp de la métrica, así que las etiquetas idénticas no las confunden. Dos alternativas se probaron y empeoran el resultado: sin el par el total oscila sin que se reinicie nada (817 → 724 → 939 → 810 con 5 instancias), y con `transform/metricas` movido al final se publica el acumulado de una sola instancia (−83,29 %). El orden actual se queda.

### Métricas de host

El pipeline `metrics/host` va vía `options/host-stats.yml`, activo por defecto (mismo patrón que `options/volume-exporter.yml`; desactivar con `MONITORING_HOST_STATS=0 bash scripts/02_launch_monitoring.sh`, que construye `docker compose -f compose.yml up -d otel-collector`). No pasa por la reparación de contadores, porque ni `docker_stats` ni `hostmetrics` se reinician con la aplicación. Ambos receptores viven en `config/otel-collector-host.yml`, no en el núcleo: son lo único del Collector atado a Docker. El override añade al servicio `otel-collector` el montaje del archivo de host, el socket de Docker, `/:/hostfs` y `user: "0:0"`. Lo que gana el despliegue: CPU, memoria, red y disco por contenedor (`docker_stats`) y por máquina (`hostmetrics`), que son los datos de los paneles de Recursos. Lo que cuesta: el socket de Docker montado en el collector y correrlo como root, así que conviene solo en un entorno controlado. `hostmetrics` lee `/proc` y `/sys` desde `/hostfs`; en Docker Desktop eso refleja la VM de Linux y no el Windows anfitrión, así que los valores de disco y red no son los del equipo real. Sin el override (desactivado con `MONITORING_HOST_STATS=0`) esos paneles quedan sin datos, que es el comportamiento esperado.

## Riesgos conocidos

Estas son las trampas del stack actual. Ninguna es un error: son consecuencias de decisiones que hoy funcionan y que dejarían de hacerlo en cuanto cambie el contexto.

**El pipeline de métricas no escala horizontalmente.** `delta_to_cumulative` guarda el acumulado en la memoria del proceso. Con una réplica todo es correcto; con dos o más, cada pod acumula su parte de cada métrica y los totales dejan de cuadrar. No habría error ni alerta: lo descubrirías por un reporte de negocio. Si algún día hace falta escalar, las salidas son separar roles dejando el pipeline con estado en una réplica, o mover el cálculo a PromQL con `increase()` para quedarse con un pipeline sin estado.

Aviso medido sobre esa segunda salida: **no funciona mientras `transform/metricas` borre `service.instance.id`.** Sin el par, el total oscila aunque nada se reinicie (817 → 724 → 939 → 810 con 5 instancias), porque todas escriben el mismo conjunto de etiquetas. Y con `transform` movido al final, el exporter publica el acumulado de una sola de ellas (−83,29 %). Un pipeline sin estado exige conservar hasta Prometheus una etiqueta que distinga emisor y agregar con `sum by (...)` en PromQL, lo que hoy es inasumible: solo el nombre de procedimiento genera ~390 series con 5 instancias, y la familia `_bucket` llega a 6 256. Queda viable la primera salida: el pipeline con estado en una sola réplica.

**gRPC no se balancea con un Service normal de Kubernetes.** OTLP gRPC mantiene una conexión HTTP/2 persistente por cliente, así que un `Service` ClusterIP manda todo el tráfico a un solo pod. Verías tres pods corriendo y solo uno trabajando. Para repartir de verdad hace falta un Service headless con el cliente en `round_robin`, una malla que balancee en capa 7, o una capa de agentes que distribuya.

**Atribuir un descarte del Collector.** Cuando las entradas y salidas no cuadran, la pérdida ya no es anónima: el grupo `collector-descartes` de `config/prometheus-rules.yml` alerta sobre cada contador de descarte observable y su etiqueta dice quién perdió los datos — `receiver` y `transport` (otlp/grpc o http), `processor` (memory_limiter). Cubre rechazos y fallos del receiver por señal y el rechazo del limitador de memoria; el detalle de expresiones está en el propio archivo. Lo que sigue sin ser observable: `otelcol_exporter_send_failed_*` (el descarte al enviar a Tempo o Loki) y `otelcol_processor_memory_limiter_refused_{spans,log_records}` (el descarte del limitador en trazas y logs) no aparecieron ni una vez en 24 h con carga de las tres señales, así que no tienen alerta. Dos matices al leerlas: estas familias se registran en el momento del primer descarte, no al arrancar —hasta que ocurre uno, la serie no existe y la alerta queda silenciosa sin que sea error—, y la primera muestra de una familia recién creada no entra en `increase()`, así que el primer lote de un descarte de estreno puede no contar en la ventana de 5 min.

**`max_streams: 5000` descarta en silencio.** Es el techo de series del acumulador: al alcanzarlo, las métricas nuevas se pierden sin aviso. Escalar réplicas no lo arregla, porque reparte el mismo problema; lo que lo arregla es recortar etiquetas. Es la señal a mirar antes de pensar en escalar cualquier cosa.

**`memory_limiter` depende de que `mem_limit` esté definido.** Configurado por porcentajes (75 % de tope, 20 % de spike), el Collector calcula los MiB leyendo el cgroup del contenedor, así que acompaña cualquier cambio de `mem_limit` sin editar el YAML. El riesgo aparece si alguien quita ese límite: el porcentaje pasaría a calcularse sobre la memoria total de la máquina o de la VM y el limitador dejaría de proteger nada. Y el cálculo ocurre **solo al arrancar**: un cambio de memoria en caliente (`docker update`, o el in-place resize de Kubernetes) mueve el cgroup pero no el tope del Collector, que sigue autolimitándose al valor viejo hasta que se reinicie el proceso.

Traducido a MiB con el `mem_limit: 512m` actual: el tope duro son 384 MiB y el blando 282 MiB, donde empieza a forzar GC (con el `mem_limit: 256m` anterior eran 192 y 141). En reposo, recién arrancado, el collector ocupa 39 MiB. Una ocupación del 67 % en reposo no es el estado normal: es la marca de agua alta de un proceso que ya procesó mucha telemetría, porque Go no devuelve memoria al sistema (`MADV_FREE`). Para saber cuánto ocupa de verdad, reinicia el collector y mide.

**Por qué 512m y `GOMEMLIMIT: 256MiB`.** Con `mem_limit: 256m` y sin `GOMEMLIMIT`, el collector trepaba hasta 255 de 256 MiB: a 200 instancias del generador perdía 1 359 708 ítems en cinco minutos y terminaba reiniciándose. Con 512m y `GOMEMLIMIT: 256MiB`, ese mismo nivel pierde cero, se queda en 243 MiB (47,5 %) y no se reinicia. El mérito no está en el MiB añadido, que casi no se usa: está en `GOMEMLIMIT`, que impide que el montículo trepe hasta el techo. Si algún día hace falta más capacidad, sube `GOMEMLIMIT` antes que `mem_limit`, y mantenlo por debajo del blando.

**La configuración no se recarga sola.** El Collector lee sus archivos al arrancar y no tiene recarga en caliente. Editar un YAML no cambia nada hasta reiniciar el proceso, y `docker compose up -d` **no** recrea el contenedor por un cambio de contenido, solo por un cambio en la definición del servicio. Para cambios de configuración: `docker compose restart otel-collector` o `./scripts/03_redeploy_monitoring.sh otel-collector`. En Kubernetes el equivalente es `kubectl rollout restart`, porque los ConfigMap tampoco reinician los pods por sí solos.

**El acumulado de contadores se pierde en cada reinicio del Collector.** `max_stale: 168h` tolera que un escritorio esté días apagado, pero no protege el estado del propio Collector: cada reinicio empieza de cero. En Compose pasa en cada redespliegue; en Kubernetes, en cada rollout y cada evicción.

**Las métricas de host no son portables.** `docker_stats` depende del socket de Docker, que no existe en un cluster con containerd, y `hostmetrics` con `/:/hostfs` expone el filesystem del host. Hoy el perfil vive en un override opcional (`options/host-stats.yml`) justamente por eso: el base queda portable y quien lo active asume el socket y el root.

**Solo los paneles de desktop están versionados.** Los dashboards de web, infraestructura y plataforma existen en disco pero no en git, así que en un clon nuevo solo aparecerá la carpeta `desktop`. `foldersFromFilesStructure` no crea carpetas vacías.

**El plugin de Grafana no está en git.** `config/grafana/plugins` está ignorado, así que la imagen local se construye desde el árbol de trabajo: un clon nuevo sin ejecutar `scripts/00_init.sh` produce una imagen sin el plugin Infinity. El síntoma no es un error de despliegue sino un desplegable de aplicaciones vacío en los dashboards de trazas.

**Los scripts de reseteo borran sin preguntar.** `scripts/04_reset_metrics.sh` elimina series, logs y trazas; `scripts/05_reset_all.sh` borra además dashboards, usuarios y preferencias de Grafana. No hay copia automática: el respaldo es responsabilidad de quien los ejecuta.

## Conectar un proyecto Docker

El servicio debe estar en la red externa `monitoring`:

```yaml
networks:
  monitor:
    name: monitoring
    external: true
```

Para logs con Loki, el proyecto declara `LOKI_REPORTING_ENABLED=true` y `LOKI_HOST=http://loki:3100`. Para telemetría completa por OTLP, declara `OTEL_ENABLED=true`, `OTEL_SERVICE_NAME` con el nombre que aparecerá en Grafana, `OTEL_EXPORTER_OTLP_ENDPOINT=http://otel-collector:4318` y un `OTEL_METRIC_EXPORT_INTERVAL` que no supere el `scrape_interval` de Prometheus, por ejemplo `15000`.

## Consultas esperadas

En Grafana Explore con Loki, la consulta base es `{app="qt-api"}` y los filtros sobre JSON permiten llegar al detalle de un usuario: `{app="qt-api"} | json | user_userId = "1"`. Con Prometheus, `sum(rate(http_server_request_duration_seconds_count[1m]))` da la tasa de peticiones; la métrica exacta depende de la instrumentación OpenTelemetry de cada API. Para histórico mensual o anual hay que usar el datasource VictoriaMetrics, que acepta PromQL y MetricsQL. Con Tempo se busca por `traceId` o por servicio, cuando la aplicación ya emita trazas.

## Validación

El compose se valida sin levantar nada:

```bash
docker compose --env-file .env -f compose.yml config
```

El Collector se valida contra su propia imagen, y esa validación es además la prueba de que el núcleo es portable:

```bash
MSYS_NO_PATHCONV=1 docker run --rm \
  -v "$(pwd -W)/config/otel-collector-config.yml:/a.yaml:ro" \
  otel/opentelemetry-collector-contrib:0.164.0 validate --config=/a.yaml
```

En Windows hacen falta las dos precauciones: `MSYS_NO_PATHCONV=1` porque Git Bash reescribe las rutas que empiezan por `/`, y `pwd -W` porque Docker necesita la ruta con letra de unidad. En Linux o macOS basta con `-v ./config/otel-collector-config.yml:/a.yaml:ro`.

El perfil de host no se puede validar de esa forma: `hostmetrics` exige que `/hostfs` exista y `docker_stats` el socket, y en un contenedor desechable no están. Ese perfil se valida levantándolo con el override (activo por defecto): `bash scripts/02_launch_monitoring.sh`, o `MONITORING_HOST_STATS=1 bash scripts/02_launch_monitoring.sh` para reactivarlo tras desactivarlo (o `scripts/03_redeploy_monitoring.sh otel-collector` para recrear solo el collector).

Para presupuestos de servidor menores existen perfiles de capacidad predefinidos, aplicables como override de compose y con su capacidad documentada en ops/s: ver [docs/perfiles-capacidad.md](docs/perfiles-capacidad.md).

Para el día a día: `docker compose ps` muestra el estado de los contenedores, `http://localhost:9090/targets` el de los targets de Prometheus, y `docker exec -it grafana wget -qO- http://loki:3100/ready` confirma que Loki responde desde dentro de la red.

## Comandos útiles

```bash
docker compose logs -f grafana          # o loki, prometheus, victoriametrics, otel-collector, tempo
docker compose restart otel-collector   # relee la configuración tras editarla
docker compose down                     # conserva los volúmenes
```

## Límites actuales

| Servicio | CPU | Memoria | Reserva |
| --- | --- | --- | --- |
| Grafana | `0.50` | `512m` | `256m` |
| Loki | `0.50` | `256m` | `128m` |
| Prometheus | `0.50` | `512m` | `256m` |
| VictoriaMetrics | `0.50` | `256m` | `128m` |
| OTel Collector | `0.50` | `512m` | `128m` |
| Tempo | `0.50` | `384m` | `192m` |

El compose base es el perfil **recommended**: presupuesto entero de 3 GiB de RAM y 3 núcleos de CPU, cuya suma de techos es 2432m y 3,0 núcleos. Existe un perfil de capacidad minimum (`profiles/minimum.yml`, presupuesto 2 GiB / 2 núcleos) y un perfil recommended explícito (`profiles/recommended.yml`, con los valores del base); se aplican como override de compose (o con `MONITORING_PROFILE=minimum bash scripts/02_launch_monitoring.sh`) y el detalle está en [docs/perfiles-capacidad.md](docs/perfiles-capacidad.md).
