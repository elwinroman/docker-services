# Perfiles de capacidad del stack de observabilidad

El stack completo son seis servicios y su consumo no es igual en cualquier servidor. Los perfiles se nombran por su presupuesto entero con etiqueta en inglés: minimum (2 GiB de RAM / 2 núcleos), recommended (3 GiB / 3 núcleos) y maximum (4 GiB / 4 núcleos), y la suma de límites por servicio debe caber en ese presupuesto. Son overrides de compose que no tocan `compose.yml` base.

Regla de honestidad de las cifras: una capacidad solo dice «medido» si pasó la rampa de tres señales (métricas + trazas + logs) con el criterio de pérdida material, arrancando la escalera desde niveles bajos. **Toda la capacidad de los tres perfiles (minimum, recommended y maximum) está MEDIDA con fecha 2026-12-15**: rampa de tres señales, escalera desde 25, reset de métricas entre perfiles y collector fresco por perfil. Las secciones «Mediciones históricas» conservan cifras del reparto anterior (el antiguo mínimo/base, cuyo collector corría con 0,25 cores): como minimum y recommended nuevos dan 0,50 al collector, esas cifras NO aplican al reparto nuevo.

## Resumen medido (una fila por perfil)

| Perfil | Margen | Techo sin pérdida | Rotura | Cuello dominante |
| --- | --- | --- | --- | --- |
| Minimum | 200 ops/s | 600 ops/s (CPU collector 95 %) | 800 ops/s (pérdida 29,6 % + rechazos) | CPU del collector; Tempo al borde de memoria (99,6 % de su límite) |
| Recommended (base) | 400 ops/s | 800 ops/s (CPU collector 97 %) | 1000 ops/s (pérdida 27 %) | CPU del collector; Tempo al borde de memoria (98 % de su límite) |
| Maximum | 1000 ops/s | ≥1200 ops/s (CPU collector 97 %) | No alcanzada (≥1200) | CPU del collector |

Cifras MEDIDAS el 2026-12-15 (rampa de tres señales, escalera desde 25, reset de métricas entre perfiles, collector fresco por perfil). El detalle por perfil, con la escalera y los picos reales, está en «Detalle de la medición por perfil».

## Requisitos por perfil (estilo ficha de juego)

| Requisito | Minimum | Recommended (base) | Maximum |
| --- | --- | --- | --- |
| Archivo | `profiles/minimum.yml` | `compose.yml` (base) = `profiles/recommended.yml` | `profiles/maximum.yml` |
| RAM (techos) | 1856m ≤ 2 GiB | 2432m ≤ 3 GiB | 3072m ≤ 4 GiB |
| CPU (techos) | 1,75 núcleos ≤ 2,0 | 3,0 núcleos ≤ 3,0 | 4,0 núcleos ≤ 4,0 |
| Capacidad (3 señales, MEDIDA) | **margen 200 ops/s · techo sin pérdida 600 ops/s · rotura 800 ops/s** | **margen 400 ops/s · techo sin pérdida 800 ops/s · rotura 1000 ops/s** | **margen 1000 ops/s · techo sin pérdida ≥1200 ops/s · rotura no alcanzada (≥1200)** |
| Para quién | Servidores pequeños o pilotos | Operación normal de producción (default) | Crecimiento sostenido / picos de cierre de mes |

El perfil **recommended es el `compose.yml` base**: levantar sin override ya lo aplica. El `profiles/recommended.yml` existe como archivo explícito y sus valores son idénticos al base.

## Límites por servicio de cada perfil

| Servicio | Recommended (base) | Minimum | Maximum |
| --- | --- | --- | --- |
| otel-collector | 0.50 / 512m / 128m · GOMEMLIMIT 256MiB | 0.50 / 384m / 96m · GOMEMLIMIT 192MiB | 1.00 / 768m / 192m · GOMEMLIMIT 384MiB |
| prometheus | 0.50 / 512m / 256m | 0.25 / 384m / 192m | 0.75 / 768m / 384m |
| tempo | 0.50 / 384m / 192m | 0.25 / 256m / 128m | 0.75 / 512m / 256m |
| loki | 0.50 / 256m / 128m | 0.25 / 128m / 64m | 0.50 / 256m / 128m |
| victoriametrics | 0.50 / 256m / 128m | 0.25 / 192m / 96m | 0.50 / 256m / 128m |
| grafana | 0.50 / 512m / 256m | 0.25 / 512m / 256m | 0.50 / 512m / 256m |
| **Suma** | **3,0 núcleos / 2432m** | **1,75 núcleos / 1856m** | **4,0 núcleos / 3072m** |

El perfil maximum va dirigido a servidores con crecimiento sostenido de carga o picos de cierre de mes: da 1 núcleo completo al collector y sube Prometheus a 768m. Su capacidad está MEDIDA el 2026-12-15: techo sin pérdida ≥1200 ops/s sin rotura dentro de la escalera, con la CPU del collector como cuello dominante.

## Detalle de la medición por perfil

Medición del 2026-12-15. Todas las cifras de esta sección son MEDIDAS con la rampa de tres señales (métricas + trazas + logs); ops/s = instancias × 2. Ventanas de 5 minutos dentro de cada nivel, reset de métricas entre perfiles (nota de método más abajo) y collector fresco por perfil.

### Minimum (2 GiB / 2 núcleos; collector 0,50 CPU / 384m · GOMEMLIMIT 192MiB)

| Nivel | Resultado | CPU collector |
| --- | --- | --- |
| 25→50 ops/s | PASA | — |
| 50→100 ops/s | PASA | — |
| 100→200 ops/s | PASA | 0,033 |
| 200→400 ops/s | PASA, cero pérdida | 0,447 (89 % de su cuota 0,5) |
| 300→600 ops/s | PASA, cero pérdida | 0,477 (95 %) |
| 400→800 ops/s | **ROMPE**: pierde 1 255 804 ops (29,6 %) + rechazos | — |

**Veredicto MEDIDO: margen 200 ops/s; techo sin pérdida 600 ops/s (CPU collector 95 %); rotura 800 ops/s.**

Picos reales bajo la escalera:

| Servicio | Pico CPU | Pico memoria |
| --- | --- | --- |
| otel-collector | 0,53 | 322 MiB |
| prometheus | 0,24 | 351 MiB (91 % de su 384m) |
| tempo | 0,22 | 255 MiB (99,6 % de su 256m, al borde) |
| grafana | 0,09 | 325 MiB |
| victoriametrics | 0,06 | 126 MiB |
| loki | 0,01 | 59 MiB |

### Recommended (base) (3 GiB / 3 núcleos; collector 0,50 CPU / 512m · GOMEMLIMIT 256MiB)

| Nivel | Resultado | CPU collector |
| --- | --- | --- |
| 25→400 ops/s (niveles 25, 50, 100, 200, 400) | PASA | 0,062 en 200→400 |
| 300→600 ops/s | PASA, cero pérdida | 0,474 (95 %) |
| 400→800 ops/s | PASA, cero pérdida | 0,490 (97 %) |
| 500→1000 ops/s | **ROMPE**: pierde 1 525 912 de 5 644 749 ops (27 %) | — |
| 600→1200 ops/s | **ROMPE**: pérdida 87 % | — |

Rotura localizada en 1000 ops/s. **Veredicto MEDIDO: margen 400 ops/s (200 instancias, CPU 14 %); techo sin pérdida 800 ops/s (400 instancias, CPU 97 %); rotura 1000 ops/s.**

Picos reales bajo la escalera:

| Servicio | Pico CPU | Pico memoria |
| --- | --- | --- |
| otel-collector | 0,53 | 318 MiB |
| prometheus | 0,09 | 351 MiB (69 % de su 512m) |
| tempo | 0,13 | 376 MiB (98 % de su 384m, al borde) |
| grafana | 0,03 | 269 MiB |
| victoriametrics | 0,07 | 97 MiB |
| loki | 0,02 | 59 MiB |

**Corrida descartada:** una primera corrida de recommended quedó DESCARTADA porque `scripts/04_reset_metrics.sh` usaba `restart` (conservaba los límites de minimum); el script se corrigió para recrear los contenedores con el perfil. Solo la corrida corregida cuenta.

### Maximum (4 GiB / 4 núcleos; collector 1,00 CPU / 768m · GOMEMLIMIT 384MiB)

| Nivel | Resultado | CPU collector |
| --- | --- | --- |
| 25→800 ops/s (niveles 25, 50, 100, 200, 400, 800) | PASA | 0,123 en 400→800 |
| 500→1000 ops/s | PASA, cero pérdida | 0,496 (50 % de su cuota 1,0) |
| 600→1200 ops/s | PASA, cero pérdida | 0,973 (97 %) |

No rompió dentro de la escalera. **Veredicto MEDIDO: margen 1000 ops/s; techo sin pérdida ≥1200 ops/s (CPU collector 97 %); rotura no alcanzada (≥1200).**

Picos reales bajo la escalera:

| Servicio | Pico CPU | Pico memoria |
| --- | --- | --- |
| otel-collector | 1,03 | 438 MiB (57 % de su 768m) |
| prometheus | 0,55 | 366 MiB (48 % de su 768m) |
| tempo | 0,09 | 331 MiB (65 % de su 512m) |
| grafana | 0,04 | 269 MiB |
| victoriametrics | 0,06 | 97 MiB |
| loki | 0,02 | 58 MiB |

**Corrección del criterio de fallo:** el veredicto «FALLA solo CPU» que aparecía en la salida cruda en 500/1000 y 600/1200 era FALSO: el umbral fijo 0,44 correspondía a la cuota 0,5 del collector. `ramp-real.ps1` ahora escala el umbral con la cuota real (88 % de la cuota), con casos de test para cuota 1,0. Las cifras de arriba usan el umbral correcto.

## Nota de método de las mediciones

- **Rampa de tres señales:** cada nivel de la escalera emite métricas + trazas + logs a la vez; ops/s = instancias × 2.
- **Reset de métricas entre perfiles:** `scripts/04_reset_metrics.sh` se ejecuta entre perfiles y está corregido para **recrear** los contenedores con el perfil activo (no `restart`, que conservaría los límites del perfil anterior: así se descartó la primera corrida de recommended).
- **Ventanas de 5 minutos** dentro de cada nivel de la escalera.
- **Escalera desde 25:** arranca en niveles bajos (25→400 en minimum/recommended, 25→600 en maximum) y se extiende hacia arriba (600/800 y 1000/1200) hasta localizar el techo sin pérdida o la rotura.
- **Collector fresco por perfil:** cada perfil arranca con su collector recreado, sin estado heredado.
- **Disco por servicio:** el panel mide el tamaño real de los volúmenes de los cuatro servicios de datos con el sidecar `volume-exporter` (contenedor Alpine ligero que ejecuta `du -sk` sobre los volúmenes cada 60 s y los expone en `:9100`). Es necesario porque Loki/Tempo no exponen su tamaño y el scraper filesystem de hostmetrics filtra bind mounts (root≠/ en mountinfo). **Requiere el override opcional** `options/volume-exporter.yml` (activar con `MONITORING_VOLUME_EXPORTER=1 bash scripts/02_launch_monitoring.sh`, que construye `docker compose -f compose.yml -f options/volume-exporter.yml up -d prometheus volume-exporter`): sin él el sidecar y su job de scrape no existen y la dona de disco por servicio (113) queda sin datos, lo que es el comportamiento esperado sin override.
- **CPU/mem por contenedor y host (paneles de Recursos):** las series vienen del pipeline `metrics/host` del collector (`docker_stats` + `hostmetrics`), que no está en el base. **Requiere el override opcional** `options/host-stats.yml` (activar con `MONITORING_HOST_STATS=1 bash scripts/02_launch_monitoring.sh`, que construye `docker compose -f compose.yml -f options/host-stats.yml up -d otel-collector`): sin él esos paneles quedan sin datos, lo que es el comportamiento esperado. Detalles y coste (socket de Docker + root) en el README.

## Nota de riesgo: Tempo al borde de su límite

MEDIDO: en pico Tempo llega al **99,6 % de su límite en minimum** (255 de 256 MiB) y al **98 % en recommended** (376 de 384 MiB). En maximum queda holgado (65 %). Si se opera cerca del techo del perfil, la **primera corrección candidata es subir Tempo** antes que ningún otro servicio.

## Mediciones históricas del perfil anterior (NO aplican al reparto nuevo)

Las cifras siguientes se midieron bajo el reparto anterior, donde el collector corría con 0,25 cores (el antiguo mínimo, precursor del minimum actual con collector 0,25; el minimum nuevo le da 0,50). Se conservan como referencia del comportamiento de los servicios, no como capacidad de los perfiles nuevos, cuya capacidad medida está arriba.

Medición del antiguo base con tres señales (ola de 350 instancias, 700 ops/s): el cuello era la CPU del Collector, que con 0,25 cores se clavaba al 100 % a partir de 300 instancias. Techos declarados del antiguo base: 2,6 GiB / 2,75 núcleos; con margen 500 ops/s (250 instancias, CPU 76 %); techo sin pérdida 600 ops/s (300, CPU clavada); 700 ops/s perdía 2,48 %.

Medición del antiguo mínimo (ola de 250 instancias, tres señales, collector fresco, 300 s por nivel, sin reinicios ni OOM):

| Servicio | Pico CPU | Pico memoria |
| --- | --- | --- |
| otel-collector | 0,27 | 264 MiB |
| prometheus | 0,14 | 355 MiB (92 % de su 384m) |
| tempo | 0,08 | 256 MiB (100 % de su 256m, sin OOM pero sin margen) |
| grafana | 0,05 | 357 MiB |
| victoriametrics | 0,06 | 147 MiB |
| loki | 0,02 | 59 MiB |

**Nota de riesgo histórico: Tempo al 100 % de su límite en el pico** del antiguo mínimo. La medición nueva del 2026-12-15 confirma el patrón en el minimum actual (99,6 %) y en el recommended (98 %): ver «Nota de riesgo: Tempo al borde de su límite».

## Techos frente a picos reales (medición histórica del antiguo base)

La suma de techos no es lo que el servidor va a ver. En la ola de 350 instancias del reparto anterior, los picos reales de los seis servicios sumaron **~0,5 núcleos y ~1,7 GiB**. Con la medición del 2026-12-15 los picos por perfil están en las tablas de «Detalle de la medición por perfil».

Los dos números sirven para cosas distintas: los **techos** son la cifra conservadora para pedir presupuesto al que aprovisiona el servidor; los **picos** son lo esperado en operación bajo la carga medida.

**No se recomienda sobrecomprometer CPU** aprovechando esa holgura, como sí puede hacerse con aplicaciones independientes que no coinciden en el tiempo: en un stack de observabilidad los picos están **correlacionados**, porque la misma ola de telemetría toca a los seis servicios a la vez. Una capa de carga que duplica el tráfico del Collector no lo estresa solo a él: engorda también la cola de Tempo, el scrape de Prometheus y la escritura en Loki, de modo que los picos crecen juntos y la suma de techos es de facto el piso real del consumo simultáneo.

## Cómo aplicar y revertir

Los perfiles son overrides de compose: se aplican pasando los dos archivos juntos.

```bash
# Aplicar el perfil minimum
docker compose -f compose.yml -f profiles/minimum.yml up -d
# ...o con el script (afecta a todos los servicios del up)
MONITORING_PROFILE=minimum bash scripts/02_launch_monitoring.sh

# El recommended ya es el base; el override explícito existe para declarar el presupuesto
docker compose -f compose.yml -f profiles/recommended.yml up -d

# Volver al perfil base (recommended): un up -d con la definición base recrea los
# contenedores con sus valores originales; no hace falta down ni borrar volúmenes
docker compose -f compose.yml up -d
```

Comprobar los valores efectivos que resultarían de la fusión, sin levantar nada:

```bash
docker compose -f compose.yml -f profiles/minimum.yml config
docker compose -f compose.yml -f profiles/recommended.yml config
```

## Advertencia: aplicar un perfil RECREA los contenedores

`docker compose up -d` con un override detecta que la definición del servicio cambió (memoria, CPU, environment) y recrea los seis contenedores. Dos consecuencias concretas:

- **El estado del acumulador `delta_to_cumulative` se pierde.** Vive en la memoria del Collector (ver [Contadores que se reinician](../README.md#contadores-que-se-reinician)): tras aplicar un perfil, los totales acumulados empiezan de cero hasta que las aplicaciones vuelvan a emitir. No hay aviso ni alerta.
- **`max_stale` no sobrevive al reinicio.** La tolerancia de 168 h a escritorios apagados protege los contadores de las aplicaciones, no el estado del propio Collector: cada recreación arranca con el acumulador vacío.

Por eso el reset entre perfiles de la medición usa **recreación** con el perfil activo (`scripts/04_reset_metrics.sh` corregido) y no `restart`: recrear es lo que aplica el perfil, aunque pierda el acumulador.

## La regla de GOMEMLIMIT

El `memory_limiter` del Collector se configura por porcentajes (tope duro 75 % del `mem_limit`, spike 20 %), así que su límite blando —donde empieza a forzar GC y a descartar— es el **55 %** del `mem_limit`. `GOMEMLIMIT` debe quedar **por debajo de ese blando**, para que el GC de Go actúe antes que el limitador empiece a descartar datos. Si el montículo vivo superara `GOMEMLIMIT`, Go entraría en GC continuo: en ese caso se sube `GOMEMLIMIT` antes que `mem_limit`.

Derivados de la regla:

| mem_limit | Blando (55 %) | GOMEMLIMIT usado |
| --- | --- | --- |
| 384m | ~211 MiB | 192MiB (perfil minimum) |
| 512m | ~282 MiB | 256MiB (perfil recommended y base) |
| 768m | ~422 MiB | 384MiB (perfil maximum) |

## Notas de dimensionado
- **Por qué el collector usa 512m y no 256m (recommended):** con 256m se perdían datos a 150-200 instancias (el collector llegaba a 255 de 256 MiB y se reiniciaba). Con 512m + `GOMEMLIMIT 256MiB` la rampa de tres señales quedó sin pérdida hasta 300 instancias. Es la cifra que justifica el default, y la medición del 2026-12-15 lo confirma: cero pérdida hasta 800 ops/s con la CPU del collector al 97 %.
- **Grafana no baja de 512m.** Medido en reposo ya usa 344–400 MiB: cualquier límite por debajo de 512m lo pone al borde del OOM sin tráfico real. Los dos perfiles lo dejan igual.
- **Capacidad de los tres perfiles: MEDIDA el 2026-12-15** con la rampa de tres señales, escalera desde 25, reset de métricas entre perfiles y collector fresco por perfil. Minimum: margen 200 / techo 600 / rotura 800 ops/s. Recommended: margen 400 / techo 800 / rotura 1000 ops/s. Maximum: margen 1000 / techo ≥1200 / rotura no alcanzada. El cuello dominante es la CPU del collector en los tres; la memoria de Tempo queda al borde en minimum (99,6 %) y recommended (98 %).
