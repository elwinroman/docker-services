# Perfiles de capacidad del stack de observabilidad

El stack completo son seis servicios y su consumo no es igual en cualquier servidor. Los perfiles se nombran por su presupuesto entero con etiqueta en inglés: minimum (2 GiB de RAM / 2 núcleos) y recommended (3 GiB / 3 núcleos), y la suma de límites por servicio debe caber en ese presupuesto. Son overrides de compose que no tocan `compose.yml` base.

Regla de honestidad de las cifras: una capacidad solo dice «medido» si pasó la rampa de tres señales (métricas + trazas + logs) con el criterio de pérdida material, arrancando la escalera desde niveles bajos. **Toda capacidad de los perfiles minimum y recommended está PENDIENTE DE MEDIR desde 0.** Las cifras de ops/s que aparecen abajo son mediciones históricas del reparto anterior (el antiguo mínimo, cuyo collector corría con 0,25 cores): como el minimum nuevo da 0,50 al collector, esas cifras NO aplican al reparto nuevo.

## Requisitos por perfil (estilo ficha de juego)

| Requisito | Minimum | Recommended (base) |
| --- | --- | --- |
| Archivo | `compose.profile-minimum.yml` | `compose.yml` (base) = `compose.profile-recommended.yml` |
| RAM (techos) | 1856m ≤ 2 GiB | 2432m ≤ 3 GiB |
| CPU (techos) | 1,75 núcleos ≤ 2,0 | 3,0 núcleos ≤ 3,0 |
| Capacidad (3 señales) | **PENDIENTE DE MEDIR desde 0** | **PENDIENTE DE MEDIR desde 0** |
| Para quién | Servidores pequeños o pilotos | Operación normal de producción (default) |

El perfil **recommended es el `compose.yml` base**: levantar sin override ya lo aplica. El `compose.profile-recommended.yml` existe como archivo explícito y sus valores son idénticos al base.

## Límites por servicio de cada perfil

| Servicio | Recommended (base) | Minimum |
| --- | --- | --- |
| otel-collector | 0.50 / 512m / 128m · GOMEMLIMIT 256MiB | 0.50 / 384m / 96m · GOMEMLIMIT 192MiB |
| prometheus | 0.50 / 512m / 256m | 0.25 / 384m / 192m |
| tempo | 0.50 / 384m / 192m | 0.25 / 256m / 128m |
| loki | 0.50 / 256m / 128m | 0.25 / 128m / 64m |
| victoriametrics | 0.50 / 256m / 128m | 0.25 / 192m / 96m |
| grafana | 0.50 / 512m / 256m | 0.25 / 512m / 256m |
| **Suma** | **3,0 núcleos / 2432m** | **1,75 núcleos / 1856m** |

## Mediciones históricas del perfil anterior (NO aplican al reparto nuevo)

Las cifras siguientes se midieron bajo el reparto anterior, donde el collector corría con 0,25 cores (el antiguo mínimo, precursor del minimum actual con collector 0,25; el minimum nuevo le da 0,50). Se conservan como referencia del comportamiento de los servicios, no como capacidad de los perfiles nuevos.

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

**Nota de riesgo histórico: Tempo al 100 % de su límite en el pico** del antiguo mínimo. En el minimum actual Tempo conserva 256m, así que la advertencia sigue siendo candidata a revisión cuando se mida el perfil: si se usa en producción con ese tráfico, subir Tempo a 320m (+64 MiB, sigue cabiendo en 2 GiB: 1920m) es la primera corrección candidata.

## Techos frente a picos reales (medición histórica del antiguo base)

La suma de techos no es lo que el servidor va a ver. Medido bajo la ola de 350 instancias (700 ops/s), los picos reales de los seis servicios sumaron **~0,5 núcleos y ~1,7 GiB**:

| Servicio | Pico CPU | Pico memoria |
| --- | --- | --- |
| otel-collector | 0,27 | 341 MiB |
| prometheus | 0,10 | 454 MiB |
| tempo | 0,01 | 364 MiB |
| grafana | 0,03 | 344 MiB |
| victoriametrics | 0,07 | 126 MiB |
| loki | 0,02 | 68 MiB |
| **Total** | **~0,5 núcleos** | **~1,7 GiB** |

Los dos números sirven para cosas distintas: los **techos** son la cifra conservadora para pedir presupuesto al que aprovisiona el servidor; los **picos** son lo esperado en operación bajo la carga medida.

**No se recomienda sobrecomprometer CPU** aprovechando esa holgura, como sí puede hacerse con aplicaciones independientes que no coinciden en el tiempo: en un stack de observabilidad los picos están **correlacionados**, porque la misma ola de telemetría toca a los seis servicios a la vez. Una capa de carga que duplica el tráfico del Collector no lo estresa solo a él: engorda también la cola de Tempo, el scrape de Prometheus y la escritura en Loki, de modo que los picos crecen juntos y la suma de techos es de facto el piso real del consumo simultáneo.

## Cómo aplicar y revertir

Los perfiles son overrides de compose: se aplican pasando los dos archivos juntos.

```bash
# Aplicar el perfil minimum
docker compose -f compose.yml -f compose.profile-minimum.yml up -d

# El recommended ya es el base; el override explícito existe para declarar el presupuesto
docker compose -f compose.yml -f compose.profile-recommended.yml up -d

# Volver al perfil base (recommended): un up -d con la definición base recrea los
# contenedores con sus valores originales; no hace falta down ni borrar volúmenes
docker compose -f compose.yml up -d
```

Comprobar los valores efectivos que resultarían de la fusión, sin levantar nada:

```bash
docker compose -f compose.yml -f compose.profile-minimum.yml config
docker compose -f compose.yml -f compose.profile-recommended.yml config
```

## Advertencia: aplicar un perfil RECREA los contenedores

`docker compose up -d` con un override detecta que la definición del servicio cambió (memoria, CPU, environment) y recrea los seis contenedores. Dos consecuencias concretas:

- **El estado del acumulador `delta_to_cumulative` se pierde.** Vive en la memoria del Collector (ver [Contadores que se reinician](../README.md#contadores-que-se-reinician)): tras aplicar un perfil, los totales acumulados empiezan de cero hasta que las aplicaciones vuelvan a emitir. No hay aviso ni alerta.
- **`max_stale` no sobrevive al reinicio.** La tolerancia de 168 h a escritorios apagados protege los contadores de las aplicaciones, no el estado del propio Collector: cada recreación arranca con el acumulador vacío.

## La regla de GOMEMLIMIT

El `memory_limiter` del Collector se configura por porcentajes (tope duro 75 % del `mem_limit`, spike 20 %), así que su límite blando —donde empieza a forzar GC y a descartar— es el **55 %** del `mem_limit`. `GOMEMLIMIT` debe quedar **por debajo de ese blando**, para que el GC de Go actúe antes que el limitador empiece a descartar datos. Si el montículo vivo superara `GOMEMLIMIT`, Go entraría en GC continuo: en ese caso se sube `GOMEMLIMIT` antes que `mem_limit`.

Derivados de la regla:

| mem_limit | Blando (55 %) | GOMEMLIMIT usado |
| --- | --- | --- |
| 384m | ~211 MiB | 192MiB (perfil minimum) |
| 512m | ~282 MiB | 256MiB (perfil recommended y base) |

## Notas de dimensionado
- **Por qué el collector usa 512m y no 256m (recommended):** con 256m se perdían datos a 150-200 instancias (el collector llegaba a 255 de 256 MiB y se reiniciaba). Con 512m + `GOMEMLIMIT 256MiB` la rampa de tres señales quedó sin pérdida hasta 300 instancias. Es la cifra que justifica el default.
- **Grafana no baja de 512m.** Medido en reposo ya usa 344–400 MiB: cualquier límite por debajo de 512m lo pone al borde del OOM sin tráfico real. Los dos perfiles lo dejan igual.
- **Capacidad de minimum y recommended: PENDIENTE DE MEDIR desde 0.** Las mediciones históricas de arriba corresponden al reparto anterior con collector 0,25; el minimum actual le da 0,50, así que su escalera hay que medirla de nuevo con la rampa de tres señales desde niveles bajos. Igual para el recommended tras el cambio de límites de loki y victoriametrics.
