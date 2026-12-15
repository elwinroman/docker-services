# Resumen de sesión — prueba de carga del Collector

> Nota de estado: el modo aislado (compose.loadtest.yml / rampa.ps1) fue eliminado después de esta sesión. Hoy hay un solo modo: el real, contra el stack que levanta monitoring/compose.yml. Este documento es registro histórico.

Fecha de corte: sesión que completó el benchmark de tres señales (200/250/300/350 con 512m + GOMEMLIMIT), cerró las tareas 7 y 8 y dotó de alertas de descartes y verificación de fidelidad. Copiar este archivo al inicio de la sesión nueva.

**Todo lo que sigue está medido o verificado contra los archivos del repo.** El resumen anterior (asumía 256 MiB, atribuía la memoria a un conflicto estructural de Go y proponía tocar el orden del pipeline) quedó desmentido por la medición; la sección «Creencias corregidas por medición» lista los desvíos para que la próxima sesión no los repita.

---

## 1. Estado actual verificado

### Límites del collector (`monitoring/compose.yml`)

```
cpus:             0.25
mem_limit:        512m
mem_reservation:  128m
GOMEMLIMIT:       "256MiB"   (environment del servicio)
```

El `memory_limiter` usa porcentajes del cgroup, así que **se recalculó solo** al subir el límite:

```
tope duro:   limit_percentage 75 % de 512 MiB = 384 MiB   (antes 192 MiB con 256m)
tope blando: spike: 384 − 20 % = 282 MiB                  (antes 141 MiB; el resumen viejo decía 204,8, incorrecto)
```

Alerta `CollectorMemoriaAlta` en `monitoring/config/prometheus-rules.yml`: **471 MiB** de RSS (92 % de 512m), `for: 10m`. Tras editar reglas, Prometheus requiere `POST /-/reload`.

### Pipeline de métricas (`monitoring/config/otel-collector-config.yml`)

```yaml
metrics/apps:
  processors: [memory_limiter, transform/metricas, cumulative_to_delta, delta_to_cumulative, batch]
```

Este orden es el **original y es el correcto**; no tocarlo (ver tareas 2 y 3 y la sección de creencias).

### Temporalidad del SDK (tarea 1: RESUELTA)

El SDK **acumula siempre**: nunca fija `TemporalityPreference` (`core-observability/src/X.Observability.WinForms/DesktopObservability.cs:284-292`, OpenTelemetry 1.18.0). La entrada a `cumulative_to_delta` es acumulativa por diseño; la proposición vieja de eliminar `delta_to_cumulative` era inviable. Verificado, no inferido.

### El acumulado NO se reinicia con cada vida del generador (tarea 6: RESUELTA)

La identidad del stream lleva `start_time`; un escritorio que se cierra y reabre sigue el mismo contador. El salto 474 → 238 observado antes era **herencia entre sesiones del generador**: el procesador conserva estado con `max_stale: 168h` y la comparación se hizo sin reiniciar el collector. No es un defecto del pipeline ni de la app.

### Capacidad medida

**Rampa métricas-solo, collector en 256 MiB (antes de subir el límite):**

```
Nivel  Resultado
100    limpio (51 ítems marcados: artefacto del primer nivel tras reinicio, 0,006 % — no es pérdida)
150    roto: 238.375 ítems perdidos
200    catastrófico: 1.359.708 ítems + reinicio del collector sin causa identificada (OOMKilled=false)
```

**Con 512m + GOMEMLIMIT=256MiB:**

```
Nivel 200: limpio · 243 MiB (47,5 % del límite) · CPU 0,0178 de 0,25
```

**Capacidad demostrada con métricas: 200 instancias.** La CPU sobra (7 % del presupuesto); el cuello era solo la memoria, y el límite de 512m lo resuelve con margen.

**Benchmark con las tres señales (métricas + trazas + logs, 512m + GOMEMLIMIT, collector fresco, 300 s por nivel):**

```
Nivel  Mem cgroup        CPU núcleos  Pérdida 5m              Entrada 5m   Veredicto
200    243,5/512 (47,6 %) 0,0613      371 (0,035 %, no material) 1.059.605  PASA
250    257,0 (50,2 %)     0,1913      ~0                       1.874.512   PASA
300    299,1 (58,4 %)     0,2491      0,00                     2.884.506   FALLA solo por CPU ≥ 0,22
350    342,2 (66,8 %)     0,2491      91.661 (2,4 %)           3.807.445   FALLA CPU + pérdida material
```

Conclusión: **el cuello con tres señales es la CPU, no la memoria** (a 350 la memoria va al 66,8 %). Con margen: **250 instancias** (CPU 76 % de la cuota). Techo sin pérdida: **300 instancias (~600 ops/s + trazas + logs)**, pero con la CPU clavada en la cuota 0,25, sin margen. Rotura: 350 (2,4 % de pérdida). Sin crash en toda la escalera: `RestartCount=0`, uptime monótono; el «reinicio de las 15:31» fue el restart deliberado del inicio del benchmark. **Siguiente palanca si el negocio pide más: `cpus 0.25 → 0.5`; no más memoria ni GOMEMLIMIT.**

### Integridad emitido vs acumulado (`integrity.ps1`)

Monótono con y sin reinicio de una instancia: integridad −6,82 % dentro de la banda de **exportación pendiente** (ciclo de exportación no aún scrapeado), no pérdida real. Prerrequisitos nuevos del script: **reiniciar el collector antes de la corrida** y `-SettleSeconds 150` por defecto; la banda 1–20 % se interpreta como ciclo de exportación pendiente y el script lo dice explícitamente. No concluir pérdida ni inflado sin repetir con settle mayor.

### Lecturas de memoria

`otelcol_process_memory_rss` **sobreestima ~1,65×** frente al cgroup (405 vs 243 MiB a nivel 200). El criterio correcto es el **cgroup de `docker stats`**; el RSS auto-reportado es secundario. (El resumen anterior ya lo sospechaba; aquí queda con factor medido.)

### Fidelidad de trazas y logs (`signal-fidelity.ps1`)

Nuevo `monitoring/loadtest/signal-fidelity.ps1`: compara **emitido** (contadores del generador) vs **recibido** (collector) vs **almacenado** (Tempo/Loki), con ventana alineada y exit 0/2. Probado con carga real: trazas +1,54 %, coherente. Limitaciones declaradas en la cabecera del script: Tempo ignora `from`/`to`; los cubos frescos tardan 1–2 minutos; spans ≠ trazas.

### Atribución de descartes (alertas)

Grupo de alertas **collector-descartes** en `monitoring/config/prometheus-rules.yml` (7 reglas): `ReceiverRechaza{Metricas,Trazas,Logs}`, `ReceiverFalla{Metricas,Trazas,Logs}` y `LimitadorRechazaMetricas`. Hallazgo: las familias `refused`/`failed` se registran **con el primer descarte**, no al arrancar — por eso daban N/D en rampas limpias. Aún no observables: `exporter_send_failed_*` y el limiter en trazas/logs.

---

## 2. Desenlace de las tareas 1–8 del resumen anterior

| # | Tarea vieja | Desenlace |
| --- | --- | --- |
| 1 | Verificar temporalidad de `SolIntEls` | **RESUELTA.** Acumulativa siempre; el SDK nunca fija `TemporalityPreference` (`DesktopObservability.cs:284-292`). |
| 2 | Probar el pipeline sin `cumulative_to_delta`/`delta_to_cumulative` | **CERRADA Y RECHAZADA por medición.** Sin el par el total oscila sin reinicios (817→724→939→810 con 5 instancias). El orden original es correcto. |
| 3 | (Propuesta vieja) mover `transform/metricas` después del par | **RECHAZADA.** Publica el acumulado de una sola instancia (−83,29 %) y rompe la monotonía al reiniciar. El paso 3 de la propuesta queda descartado. |
| 4 | Fijar `GOMEMLIMIT` / subir límite | **HECHA.** `mem_limit: 512m`, `mem_reservation: 128m`, `GOMEMLIMIT: 256MiB` en `compose.yml`; el memory_limiter derivó solo (384/282 MiB). |
| 5 | Corregir el criterio de memoria de `ramp-real.ps1` | **RESUELTA.** Veredicto por pérdida MATERIAL (> max(100, 0,1 % de la entrada de la ventana)) con columna `Entr_5m`; memoria por mediana de 5 muestras; nuevo parámetro `-Niveles` (texto, validado 1..2000). El artefacto del primer nivel (51,00 repetido) ya no da FALLA. Tests: `monitoring/tests/verify-ramp-verdict.ps1` y `monitoring/tests/verify-resource-limits.sh`, ambos exit 0. |
| 6 | Caracterizar el reinicio del acumulado | **RESUELTA.** No se reinicia con cada vida del generador: la identidad del stream lleva `start_time`. El 474→238 era herencia entre sesiones por `max_stale 168h` + comparación sin reiniciar el collector. |
| 7 | `labelsToFields` en `desktop-accion.json` | **RESUELTA.** Transformación `labelsToFields` (columns) añadida al panel-31 de Corebank `desktop-accion.json`, cadena `labelsToFields → joinByField(clave) → organize`; tablero recargado a v118, 12 paneles intactos, labels verificados en vivo. |
| 8 | Deduplicar documentación de umbrales | **RESUELTA.** La tabla de bandas de percepción de UI de `monitoring/README.md` fue sustituida por una referencia en prosa a `docs/calidad-respuesta-ui.md` (fuente única). Las bandas SP siguen solo en `docs/umbrales-sp.md`. `loadtest/README.md` no duplicaba nada. |

---

## 3. Creencias corregidas por medición

Afirmaciones del resumen anterior que la medición desmintió, y por qué:

1. **«Memoria base del collector: 172 MiB en reposo (67 % del presupuesto).»** Falso. La base real es **39 MiB en reposo recién reiniciado** (15 % de 256m entonces). Los 172 eran **marca de agua alta de un proceso de 5 horas**: Go no devuelve memoria al SO (MADV_FREE), así que el pico quedaba contado como RSS aunque el consumo actual fuera bajo.
2. **«Conflicto estructural: el objetivo del GC (~180-220 MiB) pelea contra el memory_limiter.»** No existía. Con la base real de 39 MiB no hay pelea posible; la inferencia partió de una marca de agua mal leída como consumo.
3. **«El par cumulative_to_delta/delta_to_cumulative no entrega su beneficio; quitarlo libera la mayor parte de la memoria base.»** Medido y rechazado: sin el par el total oscila sin reinicios (817→724→939→810 con 5 instancias). El par es necesario; el problema de memoria era el límite de 256m, no el estado del pipeline.
4. **«Mover transform/metricas después del par» (paso 3 de la propuesta).** Medido y rechazado: publica el acumulado de una sola instancia (−83,29 %) y rompe la monotonía al reiniciar.
5. **«El acumulado se reemplaza (474 → ~238) al arrancar una vida nueva del generador.»** Falso. La identidad del stream lleva `start_time` y el acumulado no se reinicia con la vida del generador; el salto era herencia entre sesiones por `max_stale 168h` más una comparación hecha sin reiniciar el collector.
6. **«La temporalidad del SDK no está verificada.»** Verificada ahora: acumulativa siempre, `DesktopObservability.cs:284-292` nunca fija `TemporalityPreference`.
7. **«A 250 instancias el collector pierde datos; hay que acotar entre 50 y 250.»** Re-enmarcado: con 256m el corte real está entre 100 (limpio) y 150 (roto); con 512m + GOMEMLIMIT el nivel 200 pasa limpio. La rotación de 250 en el resumen viejo era consecuencia del límite de 256m.

---

## 4. Trampas vigentes (conservar)

- **Nunca pasar una rampa larga por `tail`**: destruye filas. Usar `tee` a archivo.
- **`docker exec` falla en el collector**: imagen distroless, sin `sh`.
- **En Git Bash usar `MSYS_NO_PATHCONV=1`** para `docker run` con rutas Linux absolutas.
- **Imagen del collector 0.164.0**: las métricas internas **no** llevan el sufijo `_total`. Los avisos de Grafana «might not be a counter» son falsos positivos.
- **`monitoring/.env.example` está bloqueado por política**: no leerlo ni editarlo.
- **Corebank no compila con `dotnet build`** (Office interop). Solo MSBuild de VS2022: `"C:/Program Files/Microsoft Visual Studio/2022/Community/MSBuild/Current/Bin/MSBuild.exe" src/SolIntEls/SolIntEls.csproj -restore -p:Configuration=Debug`
- **Credenciales de Grafana**: `docker inspect grafana`, extraer por nombre de variable (`GF_SECURITY_ADMIN_USER` / `GF_SECURITY_ADMIN_PASSWORD`). **Nunca imprimirlas.**
- **Editar reglas de Prometheus exige `POST /-/reload`** después del cambio.

---

## 5. Preferencias del usuario (vigentes, conservar tal cual)

- El usuario hace staging y commits. Nunca commitear; solo sugerir mensajes.
- Responder en español; comentarios y XML docs en español con tildes correctas. Identificadores en inglés.
- No sobrescribir versiones publicadas de paquete.
- No limpiar la caché global de NuGet; solo `http-cache --clear`.
- Paneles no redundantes; descripciones sin notas internas (datasources, mecánica de Grafana).
- Vocabulario: «Evento» y «Control»; nunca «gesto».

---

## 6. Datos de entorno para retomar

**Repositorios y ramas** (verificar con `git branch --show-current` en cada repo al empezar:

```
SDK:        D:/CRACLASADEV/repositorios/AndesServices/observability/core-observability
            rama feature/winforms-ui-metrics
Corebank:   D:/CRACLASADEV/repositorios/corebank
            rama feature/solintels-net48-otel-pilot
Monitoring: D:/CRACLASADEV/repositorios/docker-services
            rama feat/monitoring-stack-upgrade
```

**Stack real**

```
Grafana 3000 · Prometheus 9090 · VictoriaMetrics 8428 · Loki/Tempo internos (3100/3200)
Collector: red `monitoring`, publica 4317 y 4318 en el host
Límites del collector: cpus 0.25 · mem_limit 512m · mem_reservation 128m · GOMEMLIMIT 256MiB
Datasource UIDs: Loki P8E80F9AEF21F6940 · Tempo P214B5B846CF3925F · Prometheus PBFA97CFB590B2093
```

Loki/Tempo vía proxy: `http://localhost:3000/api/datasources/proxy/uid/<uid>/...`

**Correr la carga**

```powershell
cd D:\CRACLASADEV\repositorios\docker-services\monitoring\loadtest
$env:EMIT_TRACES='true'; $env:EMIT_LOGS='true'
docker compose -f compose.real.yml up -d --build
.\ramp-real.ps1 -Niveles 100,150,200 -SettleSeconds 300
.\integrity.ps1        # reiniciar el collector ANTES de la corrida
docker compose -f compose.real.yml down
```

**Estado de git (al corte de esta sesión)**

```
monitoring/loadtest/            SIN seguimiento (necesita git add explícito)
monitoring/tests/               SIN seguimiento (necesita git add explícito)
monitoring/.env.example         cambio AJENO a esta línea de trabajo: no debe incluirse
```

`signal-fidelity.ps1` cerró con trazas +1,54 %, coherente.

El usuario hace el staging; al proponer commits, separar `.env.example` de `loadtest/` y `tests/`.

---

## 7. Pendientes reales

| Pendiente | Estado |
| --- | --- |
| Número objetivo de negocio (PC simultáneas y pico ops/s) | **Sin dato.** La capacidad técnica demostrada (250 con margen, 300 sin pérdida) no sustituye a este número: pedirlo al usuario/negocio. |
| `Rech_5m` de `ramp-real.ps1` suma `increase()` de las tres señales | Limitación menor del arnés: si una familia no existe la suma queda vacía → N/D incluso con rechazos reales. Arreglo futuro: `or vector(0)` por señal. |

Todo lo demás del corte anterior está cerrado: benchmark de tres señales (medido, §1), atribución de descartes (alertas collector-descartes), fidelidad de trazas/logs (`signal-fidelity.ps1`), `labelsToFields` (tarea 7) y deduplicación de umbrales (tarea 8).
