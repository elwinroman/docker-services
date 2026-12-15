# Prueba de carga del collector de OpenTelemetry

Herramienta para medir el collector bajo una carga realista de la aplicación de escritorio, contra el stack que levanta el compose oficial de monitoreo (`monitoring/compose.yml`). Un solo modo: el real. Son pruebas de desarrollo contra un stack ya levantado; no se estresa una producción ajena. Todo vive en `monitoring/loadtest/`.

## Qué mide y por qué

La hipótesis que dio origen a este arnés: el pipeline de métricas de producción borra `service.instance.id` (`transform/metricas`) ANTES de `cumulative_to_delta`. Cuando varias instancias de la aplicación reportan el mismo juego de etiquetas, su identidad de stream en el procesador de deltas podría colisionar en un solo registro de estado y el total acumulado inflarse.

**Estado de esa hipótesis: medida y no confirmada.** Con 5 instancias, el collector reiniciado antes de la corrida y `-SettleSeconds 70`, el resultado fue 4 493 acumulados contra 4 822 emitidos (−6,82 %), diferencia que cabe dentro de un ciclo de exportación pendiente. `cumulative_to_delta` separa instancias por `start_time` y `delta_to_cumulative` suma sus deltas en un solo stream por etiquetas, así que **el orden actual del pipeline es correcto y no hay que arreglarlo**. Para provocarlo, el generador no emite "N veces más volumen": crea N instancias lógicas reales, cada una con su propio `MeterProvider`, `TracerProvider`, `LoggerProvider` y `service.instance.id` (uuid4), con `service.name=SolIntEls` y `deployment.environment=development` compartidos. La rampa escala el servicio loadgen (`--scale loadgen=N`) y mide en cada nivel la telemetría del collector.

## Las tres señales

Por defecto la prueba es solo de métricas. Con `SIGNALS_ENABLED=metrics,traces,logs` (o `EMIT_TRACES=1` / `EMIT_LOGS=1`) se activan trazas y logs sobre el mismo endpoint OTLP/gRPC. Las proporciones siguen el fingerprint medido de 7 días (6 213 623 puntos métricos : 49 288 spans : 10 logs), con la identidad real de la app en trazas y logs: `service.version=391` y `host.name=DR201J%04dBO` (uno distinto por instancia). Las métricas conservan su identidad original.

- **Trazas.** Un span raíz por evento de interfaz (`ui.click CRE.Presentacion.frmRegistroSolicitudCredito`), con `ui.event`, `ui.form`, `ui.control` (omitido en `load`/`close`), `ui.form.title`, `app.usuario.id` y `app.agencia.id`; un span hijo por llamada a procedimiento con `db.stored_procedure.name`, `db.namespace`, `db.system.name=mssql`, `server.address` y `server.port=1433`. Los hijos duran una fracción del padre y su suma queda por debajo del total. Cerca del 10 % de las raíces falla: el hijo en falta lleva `db.response.status_code` (p. ej. 50001), `error.type=System.Data.SqlClient.SqlException` y estado ERROR.
- **Logs.** Registros como los que Loki recibe de la aplicación real: `severity_text=Error`, `severity_number=17`, `error_type` (01/02), `error_origin=clsCNError.RegistrarError`, `exception_type`, `exception_message`, `exception_stacktrace`, `form`, `module`, `object`, `line`, `app_usuario_id`, `app_agencia_id` y `flags`, con `trace_id` y `span_id` del span fallido para que el log se una a la traza en Grafana.
- **Proporción de logs.** Un log cada 200 spans fallidos (`LOG_EVERY_N_FAILED_SPANS`, 200 por defecto). En una corrida corta a nivel 1 con la proporción real no saldría ningún log; para humo contra Loki conviene bajarlo (p. ej. a 1) y el proceso lo anuncia en el arranque.

## Cómo correrla

**Requisito:** la rampa necesita `OTEL_COLLECTOR_TOKEN` en `monitoring/.env` (el compose del generador lo interpola vía `--env-file ../.env`; sin la variable `docker compose` falla al validar). El generador manda el header de autenticación solo por `OTEL_EXPORTER_OTLP_HEADERS="Authorization=Bearer <token>"` (definida en `compose.real.yml`); no hace falta configurar nada más en el cliente OTel.

`compose.real.yml` levanta SOLO el generador: nada de collector ni Prometheus. La carga entra por OTLP/gRPC a `host.docker.internal:4317` (el collector de producción, que publica 4317/4318 en el host, con `bearertokenauth` en la entrada) y de ahí fluye al Prometheus real (métricas), Tempo (trazas) y Loki (logs).

```powershell
docker compose --env-file ../.env -f compose.real.yml up -d --scale loadgen=2
docker compose --env-file ../.env -f compose.real.yml logs -f loadgen
.\ramp-real.ps1                       # escalera 1, 5, 25, 50, 250
.\ramp-real.ps1 -Max 5 -SettleSeconds 150
.\ramp-real.ps1 -Niveles 100,150,200   # escalera explícita, sin repetir niveles bajos
```

La escalera alcanza cada nivel con `SIMULATED_INSTANCES` × réplicas, prefiriendo 5 instancias por réplica antes que cientos de contenedores (nivel 250 = 50 réplicas × 5 instancias). `-SettleSeconds` (300 por defecto; conviene que cubra la ventana de 5m de pérdida, rechazos y fallos) y `-PrometheusUrl` (el :9090 real) son los parámetros útiles.

Advertencia: contra el stack real la carga sintética ESCRIBE en el Prometheus, Tempo y Loki de producción y no se puede retirar de forma selectiva: solo caduca con la retención de cada almacén. Hoy no corre la aplicación real, de modo que las únicas series `core_*` del Prometheus de producción son sintéticas.

## Criterios de aceptación (rampa contra el stack real)

| Criterio                        | Umbral              | Fuente                                    |
| ------------------------------- | ------------------- | ----------------------------------------- |
| Memoria del collector           | mediana de 5 muestras < 90 % del límite del contenedor (hoy 512 MiB) | `docker stats` (cgroup), 5 muestras separadas 5 s |
| CPU del collector               | < 0,44 núcleos      | `rate(otelcol_process_cpu_seconds[1m])`   |
| Puntos perdidos                 | pérdida material: > max(100, 0,1 % de la entrada de la ventana) | `incoming/outgoing_items[5m]` + entrada (`Entr_5m`) |
| Rechazados y fallos (3 señales) | = 0                 | `otelcol_receiver_refused_*[5m]` / `otelcol_receiver_failed_*[5m]` |
| Uptime del collector            | monótono            | `otelcol_process_uptime`                  |
| OOMKilled / RestartCount        | false / sin cambios | `docker inspect otel-collector`           |

**La memoria se juzga sobre el cgroup de `docker stats`, no sobre el RSS auto-reportado, y por mediana de 5 muestras** (una sola muestra la domina el GC de Go y da falsos veredictos). Motivo medido: en el nivel 50 el collector se auto-reportó `otelcol_process_memory_rss` de 301,3 MiB mientras `docker stats` mostraba 153,7 MiB (entonces con límite de 256 MiB) y sin OOM kill. El RSS sobreestima el consumo real del cgroup; se imprime en la fila como información secundaria. **La pérdida se juzga material, no en cero absoluto**: un puñado de ítems sobre cientos de miles es ruido de bordes de ventana, no pérdida. El criterio `otelcol_exporter_queue_size` no se usa en la rampa: el exporter prometheus no mantiene cola; las colas que sí existen son las de los exporters OTLP (Tempo/Loki) y se vigilan en el tablero, no aquí.

## Verificación de integridad del acumulado

`integrity.ps1` compara lo emitido con lo acumulado en el Prometheus real: **emitido** = suma del máximo `sp=` acumulado que dejó cada contenedor loadgen en sus líneas por minuto (`docker compose -f compose.real.yml logs loadgen`); **acumulado** = `sum(core_data_access_sp_duration_seconds_count)` del :9090. Reporta ambos, la diferencia absoluta y la porcentual:

- Diferencia < 1 % → coherente: el acumulado reproduce lo emitido. Es el resultado medido del pipeline actual.
- Diferencia entre 1 % y 20 % → cabe dentro de un ciclo de exportación pendiente. No concluyas nada: repite con `-SettleSeconds` más alto.
- Acumulado superior al emitido en más del 20 % → colisión en el estado del procesador de deltas, o contenedores recreados a mitad de corrida.
- Acumulado inferior al emitido en más del 20 % → pérdida real en otra pieza (`memory_limiter`, desborde de `max_streams`).

Dos prerrequisitos, ambos aprendidos midiendo:

1. **Reiniciar el collector antes de la corrida** (`docker restart otel-collector`). `delta_to_cumulative` guarda el acumulado con `max_stale: 168h`, así que entre sesiones el total hereda estado y la comparación deja de significar nada. Una corrida dio 83 091 de acumulado cuando la carga física posible era ~1 500.
2. **`-SettleSeconds` mayor que el intervalo de exportación más el scrape.** Con 60 s de exportación, 70 s deja una cola que puede falsear un −7 %. El valor por defecto es 150.

Medido con collector limpio: el acumulado del collector no se reinicia con cada vida nueva del generador, porque la identidad del stream lleva el start timestamp de la métrica. Eso es justamente lo que hace correcto al orden actual del pipeline. Para contener la comparación, cubre vidas completas sin recrear contenedores a mitad de corrida.
## Fidelidad de trazas y logs (emitido contra almacenado)

`signal-fidelity.ps1` hace para Tempo y Loki lo que `integrity.ps1` hace para la métrica de procedimientos: contrasta lo que el generador declara haber emitido contra lo que el collector recibió y contra lo que queda consultable en cada almacén, dentro de una ventana acotada (con la carga corriendo; nunca consulta la historia completa):

- **Emitido**: delta de los contadores acumulados `spans=` y `logs=` que dejan las líneas por minuto del generador (mismo criterio de vidas ante reinicios que `integrity.ps1`).
- **Recibido**: `sum(increase(otelcol_receiver_accepted_spans/logs[W]))` del Prometheus real.
- **Almacenado**: TraceQL de métricas de Tempo (`{resource.service.name="SolIntEls"} | count_over_time()`) y LogQL `count_over_time({service_name="SolIntEls"}[W])` de Loki, por el proxy de datasources de Grafana (las credenciales se leen de `docker inspect grafana` por NOMBRE de variable y jamás se imprimen).

La ventana de TODAS las columnas es la misma: alineada a límites de minuto y terminando 2 minutos antes de la última línea del generador, porque los cubos de 60 s de Tempo tardan de 1 a 2 minutos en aparecer completos (los endpoints de métricas de Tempo 3.1 ignoran `from`/`to`; el script agrega los cubos por su propio instante, y por eso `-VentanaMinutos` va de 2 a 60). El margen de la banda "coherente" no es cero: los contadores del generador se imprimen cada 60 s. Con cero logs en la ventana (el perfil real emite uno cada 200 spans fallidos) la fila de logs se marca no aplicable; si Loki tiene registros en la ventana que el generador no declaró, lo señala.

```powershell
# Carga con las tres señales corriendo (compose.real.yml):
.\signal-fidelity.ps1                    # ventana de 15 minutos, veredicto por señal
.\signal-fidelity.ps1 -VentanaMinutos 30
```

Exit 0 si no hay evidencia de pérdida; exit 2 si falla una consulta de infraestructura o alguna señal cae en las bandas de pérdida o exceso. La métrica de procedimientos no se compara aquí: para eso está `integrity.ps1`.

## Consultas de comprobación

`sum(core_data_access_sp_duration_seconds_count)` y `sum(increase(otelcol_receiver_accepted_spans[5m]))` contra el :9090. En Tempo (datasource `P214B5B846CF3925F`), `service.name=SolIntEls` devuelve el árbol raíz `ui.<evento> <forma>` con hijos de procedimiento; en Loki (`P8E80F9AEF21F6940`), los registros llevan `error_type` y el `trace_id` de la traza fallida.

## Variables del generador

`SIMULATED_INSTANCES` (1), `OPS_PER_SECOND_PER_INSTANCE` (2), `OTEL_EXPORT_INTERVAL_SECONDS` (60), `DURATION_SECONDS` (0 = indefinido), `SIGNALS_ENABLED` (`metrics,traces,logs`; manda sobre los siguientes), `EMIT_TRACES`, `EMIT_LOGS` (0/1), `LOG_EVERY_N_FAILED_SPANS` (200). `OTEL_EXPORTER_OTLP_ENDPOINT` no tiene valor por defecto: sin ella el proceso aborta. `compose.real.yml` la apunta al collector del stack levantado.

## Cómo desmontarlo

```powershell
# Solo quita los loadgen; el stack monitoring queda intacto
docker compose --env-file ../.env -f compose.real.yml down
```

Tras la corrida, `docker ps` sigue mostrando los contenedores del proyecto `monitoring` en `Up`, con `OOMKilled=false` y el `RestartCount` del collector sin cambios.

## Estructura

```
loadtest/
├── compose.real.yml                        punto de entrada (solo el generador)
├── ramp-real.ps1                          corredor de rampa
├── integrity.ps1 / signal-fidelity.ps1    verificaciones de métricas / trazas+logs
├── generator/     Dockerfile, generator.py, requirements.txt (contexto de build)
├── tests/         verify-ramp-verdict.ps1 (prueba del criterio de veredicto)
└── docs/          session-summary.md (registro histórico)
```

No hay config propia del collector: la prueba corre contra el stack que levanta `monitoring/compose.yml`, con su config y sus límites. Nada que mantener alineado. La prueba del veredicto vive en `tests/` y se ejecuta con `powershell -File tests/verify-ramp-verdict.ps1`.
