# Perfiles de capacidad del stack de observabilidad

Seis servicios; el consumo depende del servidor. Los perfiles se nombran por presupuesto entero con etiqueta en inglés: **minimum** (2 GiB / 2 núcleos), **recommended** (3 GiB / 3 núcleos, base) y **maximum** (4 GiB / 4 núcleos). Son overrides de compose (`profiles/*.yml`); el `compose.yml` base es recommended. La suma de límites por servicio cabe en el presupuesto.

Regla de honestidad: una capacidad solo dice «medida» si pasó la rampa de tres señales (métricas + trazas + logs) con criterio de pérdida material, escalera desde niveles bajos y reset entre perfiles. Todas las cifras de abajo están medidas (2026-12-15/16), con bearer token activo en la última campaña. ops/s = instancias × 2.

## Capacidad medida (conclusiones)

| Perfil | Cores | RAM | Margen (ops/s) | Techo sin pérdida (ops/s) | Rotura (ops/s) | Para quién |
| --- | --- | --- | --- | --- | --- | --- |
| Minimum | 0.65 | 1.8 GiB | 200 | 400 | 600 | Dev / pilotos pequeños |
| Recommended (base) | 1.20 | 2.6 GiB | 400 | 600 | 800 | Operación normal de producción |
| Maximum | 1.70 | 2.75 GiB | 1000 | ≥1200 | no alcanzada (>1200) | Picos / cierre de mes |

- **Margen** = último nivel con CPU holgada y cero pérdida. **Techo sin pérdida** = último nivel con cero pérdida material aunque la CPU esté al 99-100 % (sin margen para picos). **Rotura** = primer nivel con pérdida material.
- El cuello dominante es la **CPU del collector** en los tres perfiles. En recommended, por encima de ~1000 ops/s el cuello pasa a ser la **memoria** del collector (llega al 100 % de su límite en pico extremo).
- Recommended cubre el tráfico real medido (~73 ops/s de media laboral, picos estimados ~365 ops/s) con margen de sobra. Maximum conserva ≥1200 ops/s con 0.50 cores de collector.
- El bearer token de entrada no añade costo medible: cero rechazos por auth en toda la campaña (401 sin token / 200 con token verificado aparte).
- Cero reinicios y cero OOM en los seis servicios en todas las rampas.

## Límites por servicio

| Servicio | Recommended (base) | Minimum | Maximum |
| --- | --- | --- | --- |
| otel-collector | 0.25 / 512m / 128m · GOMEMLIMIT 256MiB | 0.10 / 384m / 96m · GOMEMLIMIT 192MiB | 0.50 / 768m / 192m · GOMEMLIMIT 384MiB |
| prometheus | 0.25 / 512m / 256m | 0.10 / 384m / 192m | 0.50 / 768m / 384m |
| tempo | 0.25 / 384m / 192m | 0.10 / 256m / 128m | 0.25 / 512m / 256m |
| loki | 0.10 / 256m / 128m | 0.05 / 128m / 64m | 0.10 / 256m / 128m |
| victoriametrics | 0.10 / 256m / 128m | 0.05 / 192m / 96m | 0.10 / 256m / 128m |
| grafana | 0.25 / 512m / 256m | 0.25 / 512m / 256m | 0.25 / 512m / 256m |
| **Suma** | **1.20 cores / 2432m** | **0.65 cores / 1856m** | **1.70 cores / 3072m** |

Formato: CPU / mem_limit / mem_reservation. `GOMEMLIMIT` debe quedar por debajo del 55 % del `mem_limit` (blando del `memory_limiter` = 75 % duro − 20 % spike); si el montículo vivo lo supera, sube `GOMEMLIMIT` antes que `mem_limit`.

## Aplicar

```bash
docker compose -f compose.yml up -d                                        # recommended (base)
MONITORING_PROFILE=minimum bash scripts/02_launch_monitoring.sh           # minimum
MONITORING_PROFILE=maximum bash scripts/03_redeploy_monitoring.sh         # maximum
```

Advertencias y problemas conocidos (recreación de contenedores y pérdida del acumulador, GOMEMLIMIT, Grafana ≥512m, techos vs picos, distroless, MSYS, reload de reglas): [DEPLOYMENT.md → Problemas conocidos](../DEPLOYMENT.md#problemas-conocidos).

Método de medición: rampa de tres señales con `loadtest/ramp-real.ps1`, ventanas de 5 m, mediana de cgroup para memoria, pérdida material (> max(100 ítems, 0,1 % de la entrada)); reset de métricas entre perfiles con `scripts/04_reset_metrics.sh`.
