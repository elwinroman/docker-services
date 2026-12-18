# Despliegue del stack de observabilidad

Guía operativa para levantar y operar `monitoring/compose.yml`. Las decisiones de diseño (dashboards, batching, perfiles) viven en [README.md](README.md#decisiones-de-diseño); la evidencia de capacidades en [docs/perfiles-capacidad.md](docs/perfiles-capacidad.md).

## Requisitos

- Internet solo en el paso 1 (descarga de plugins). Después el arranque no necesita egreso.
- Puertos publicados al host (el real lo decide `.env`): `3000` Grafana, `4317`/`4318` Collector OTLP, `9090` Prometheus, `8428` VictoriaMetrics. Loki, Tempo y los endpoints de scrape del Collector (`9464`/`8888`) no publican puerto: solo red interna.
- Recursos por perfil (capacidad medida con rampa de tres señales):

| Perfil | Presupuesto | Margen / techo sin pérdida / rotura |
| --- | --- | --- |
| `minimum` | 2 GiB / 2 núcleos | 200 / 600 / 800 ops/s |
| `recommended` (base) | 3 GiB / 3 núcleos | 400 / 800 / 1000 ops/s |
| `maximum` | 4 GiB / 4 núcleos | 1000 / ≥1200 / no alcanzada |

## Paso 0: `.env`

```bash
cp .env.example .env   # 00_init.sh lo hace solo si no existe
```

Ajustar antes del primer arranque: `GF_SECURITY_ADMIN_USER/PASSWORD` (siempre antes de exponer Grafana), `OTEL_COLLECTOR_TOKEN` (obligatorio, ver abajo), y solo si aplica: puertos (`*_PORT`), retenciones (`PROMETHEUS_RETENTION`/`_SIZE`, `VICTORIAMETRICS_RETENTION`, `LOKI_RETENTION_PERIOD`, `TEMPO_TRACE_RETENTION`), `GF_SERVER_ROOT_URL`/`SERVE_FROM_SUB_PATH` (proxy/subpath), `GF_SMTP_*` (correo). Las retenciones solo aplican al arrancar el contenedor: cambiarlas exige recrearlo.

## Paso 1: plugins de Grafana

```bash
bash scripts/00_init.sh
```

Crea `.env` si falta y descarga en `config/grafana/plugins/` seis plugins con versión fija (Infinity, exploretraces, lokiexplore, metricsdrilldown, pyroscope, advisor). No están en git: `grafana/Dockerfile` los copia al construir la imagen local `monitoring-grafana` (tag en `compose.yml`). Si falla, el build posterior falla con `COPY not found`; reejecutar descarga solo lo que falta.

## Paso 2: red externa

```bash
bash scripts/01_create_environment.sh
```

Crea la red Docker externa `monitoring` (idempotente). Sin ella ningún contenedor arranca; es también la red de los proyectos que envían telemetría.

## Paso 3: levantar

```bash
bash scripts/02_launch_monitoring.sh
```

Levanta 7 contenedores (6 servicios + `volume-exporter`). Ajustes opcionales:

| Qué | Por defecto | Cambiar |
| --- | --- | --- |
| Perfil | `recommended` | `MONITORING_PROFILE=minimum\|maximum` |
| CPU/mem por contenedor y host | activo | `MONITORING_HOST_STATS=0` |
| Disco por servicio | activo | `MONITORING_VOLUME_EXPORTER=0` |

Aplicar/quitar un perfil o extra **recrea contenedores** (ver Problemas conocidos).

## Paso 4: verificación

1. `http://localhost:9090/targets`: todos los jobs `UP` (prometheus, victoriametrics, otel-collector-apps, otel-collector-self, loki, tempo; + volume-exporter si activo).
2. `http://localhost:3000`: login con las credenciales de `.env`; carpetas `Corebank` y `stack` provisionadas; datasources con UID fijo.
3. `docker compose logs otel-collector | grep "Everything is ready"`.
4. Consultas clave en `:9090`: `up`, `max(otelcol_process_uptime)`, `volume_size_bytes` (solo con el extra activo).

Si no llega telemetría de una app: que su proyecto esté en la red `monitoring` y apunte a `otel-collector:4318` (HTTP) o `4317` (gRPC).

## Seguridad de la entrada OTLP (bearer token)

gRPC `4317` y HTTP `4318` exigen `Authorization: Bearer <token>`; sin header o token inválido → 401/403. El token vive solo en `.env` como `OTEL_COLLECTOR_TOKEN` (gitignoreado); sin él el compose no valida (fail-fast).

```bash
printf 'OTEL_COLLECTOR_TOKEN=%s\n' "$(openssl rand -hex 32)" >> .env   # una vez
```

Clientes: `OTEL_EXPORTER_OTLP_HEADERS="Authorization=Bearer <token>"` (el SDK OTel la aplica en gRPC y HTTP; un cliente Docker la interpola con `--env-file .env`). Rotación: regenerar (sustituyendo la línea), recrear el collector y actualizar clientes; entre regeneración y actualización los envíos viejos se rechazan (sin periodo de gracia).

## Operación posterior

| Operación | Comando | Qué se pierde |
| --- | --- | --- |
| Redeploy puntual | `bash scripts/03_redeploy_monitoring.sh [servicio]` | Nada persistente (conserva volúmenes). `PRUNE_IMAGES=true` limpia dangling. |
| Reset de métricas | `bash scripts/04_reset_metrics.sh` | Volúmenes de Prometheus/VM/Loki/Tempo; conserva Grafana. Reinicia el collector (acumulador en memoria). |
| Reset total | `bash scripts/05_reset_all.sh` (`--si` salta confirmación) | **Todo**, incluido `grafana-data`. Pide escribir `BORRAR`. Dashboards se re-provisionan desde el repo. |

Toda recreación del collector pierde el acumulado de `delta_to_cumulative`. Medición de capacidad: [loadtest/README.md](loadtest/README.md).

## Problemas conocidos

- **Collector sin shell** (distroless): `docker exec` falla; diagnosticar con `docker compose logs` y métricas `otelcol_*`.
- **Git Bash:** `MSYS_NO_PATHCONV=1` en `docker run -v /a:/b` (reescribe rutas); `pwd -W` para la ruta con letra de unidad.
- **Prometheus recarga reglas en caliente:** `curl -X POST http://localhost:9090/-/reload`; el resto de su config exige recrear.
- **`GOMEMLIMIT` < 55 % del `mem_limit`** (blando del limiter = 75 % − 20 %). Si el montículo vivo lo supera, subir `GOMEMLIMIT` antes que `mem_limit`.
- **Recrear pierda el acumulador:** aplicar perfil/extra o recrear el collector vacía `delta_to_cumulative` (`max_stale: 168h` no sobrevive al reinicio); los totales reinician hasta que las apps re-emitan. Sin alerta: planificar fuera de ventanas de medición.
- **Grafana no baja de 512m** (en reposo usa 344–400 MiB).
- **Techos de perfil = cifra conservadora de presupuesto**; los picos reales son menores (mídelos en paneles de Recursos antes de ajustar a la baja).

## Dashboards: fase 1 y fase 2

**Dependencia de paneles a options.** En `infra-health`, las filas «Recursos» y «Disco» nacen colapsadas y sus paneles muestran el option que los alimenta cuando no hay datos:

| Paneles | Métrica | Option |
| --- | --- | --- |
| CPU/Memoria por contenedor, CPU/Memoria/Disco del host | `container_*`, `system_*` | `MONITORING_HOST_STATS=1` |
| Disco por servicio | `volume_size_bytes` | `MONITORING_VOLUME_EXPORTER=1` |


- **Fase 1 (default, option apagada):** bind de `monitoring/dashboards/` de este repo; editar JSON → ~30 s, sin repo externo ni token.
- **Fase 2 (option `dashboards-sync`):** sidecar git-sync sirve el HEAD commiteado cada 30 s; agregar/editar = commit (~1 min), sin deploy. No requiere repo aparte: puede servir desde este repo.

```bash
# .env (repo agnóstico: este repo o el de dashboards si infra lo crea)
DASHBOARDS_REPO_URL=https://<gitlab-host>/<grupo>/<repo>.git
DASHBOARDS_REPO_REF=main
DASHBOARDS_REPO_TOKEN=<token read_repository>
MONITORING_DASHBOARDS_SYNC=1 bash scripts/03_redeploy_monitoring.sh grafana
```

Estructura: `monitoring/dashboards/<carpeta-grafana>/*.json`; el path se ajusta en `config/grafana/provisioning/dashboards-sync.yaml`. Migrar a un repo aparte = cambiar URL + subpath (uids intactos). Import manual de JSON solo como emergencia/backup, con commit de vuelta si se queda. Decisiones y guardrails: [README](README.md#decisiones-de-diseño).

## Seguridad y exposición de puertos

Solo se expone lo que un cliente externo consume; el control es el firewall + gateway (inbound bloqueado por defecto). El compose publica al host, no al exterior.

| Puerto | Expuesto vía gateway | Consumidor |
| --- | --- | --- |
| 3000 | Sí | Usuarios (Grafana) |
| 4317 / 4318 | Sí | Apps (OTLP) |
| 9090 / 8428 | No | Solo host (diagnóstico/histórico) |
| 3100 / 3200 / 9100 / 9464 / 8888 | No | Solo red interna |

El gateway acepta solo 3000 y 4317/4318, con TLS y credenciales. Capa extra opcional: publicar 9090/8428 como `127.0.0.1:…` (solo dentro de la máquina); motivo: `--web.enable-lifecycle` habilita `/-/quit` en Prometheus, que apaga el proceso con un POST si fuera alcanzable desde la red.
