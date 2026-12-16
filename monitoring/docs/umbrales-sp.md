# Umbrales de latencia de procedimientos almacenados

Evidencia para los umbrales del dashboard **Corebank / Resumen**. Los cortes no son arbitrarios: salen de la distribución real de producción. Documento hermano de [Calidad de la respuesta en la interfaz](calidad-respuesta-ui.md): los dos deciden los colores de los mismos dashboards.

## Fuente y fiabilidad

Query Store de **PRODUCCIÓN**, tres meses (agosto, septiembre y noviembre de 2026). Octubre se excluye: el archivo está vacío. Muestra final: **30.711 registros y 139.817.285 ejecuciones**, con dos filtros que evitan estadística engañosa: solo registros con `estimated_sp_calls_coverage_pct > 90` (sin el filtro, el porcentaje sobre 100 ms sube del 9,4 % al 17,3 %), y percentiles **ponderados por ejecuciones**, no por procedimiento (una función llamada 2,3 millones de veces pesa más que un procedimiento lentísimo ejecutado dos veces al mes).

Cuatro trampas conocidas de esos archivos, para quien repita el análisis: agosto tiene otra disposición de columnas (resolver **por nombre**, nunca por índice: la columna 13 son lecturas físicas, no duración); la hoja `18-19-20` de noviembre trae 13.660 celdas numéricas como texto (ordenan alfabéticamente; se arregla con Datos → Texto en columnas con punto decimal); octubre está vacío; y `Ranking SP Noviembre.xlsx` solo contiene los 56 peores procedimientos (mediana 670 ms frente a 6,8 ms del conjunto): sirve para priorizar, **no** para fijar umbrales. Para reproducir: columnas `procedure_name`, `estimated_duration_ms_per_sp_call`, `estimated_logical_reads_per_sp_call`, `total_execution_count`, `estimated_sp_calls_coverage_pct`; filtrar cobertura > 90, ordenar por duración y acumular ejecuciones hasta la fracción del percentil buscado.

## Bandas de lecturas lógicas

Duración en milisegundos por llamada, dentro de cada banda de `estimated_logical_reads_per_sp_call`. Cada orden de magnitud de lecturas multiplica la duración por 3 a 5; la banda de 10.000–20.000 lecturas es la que se percibe como lenta en pantalla (mediana 158 ms).

| Lecturas lógicas | SP | % de ejecuciones | p50 | p90 | p95 | p99 |
| --- | --- | --- | --- | --- | --- | --- |
| < 100 | 14.778 | 64,7 % | 1,1 | 2,1 | 3,2 | 20,5 |
| 100 – 1.000 | 6.651 | 15,4 % | 9 | 79 | 140 | 677 |
| 1.000 – 10.000 | 4.101 | 13,9 % | 51 | 293 | 331 | 561 |
| **10.000 – 20.000** | 903 | 1,1 % | **158** | **708** | **843** | 1.530 |
| 20.000 – 100.000 | 2.261 | 3,3 % | 176 | 652 | 822 | 4.061 |
| > 100.000 | 2.017 | 1,5 % | 1.907 | 5.792 | 6.524 | 11.430 |

## Cobertura de cada umbral

Porcentaje de **ejecuciones** por encima del corte, con los tres meses juntos.

| Umbral | % de ejecuciones | Lectura |
| --- | --- | --- |
| 10 ms | 27,74 % | más de una cuarta parte |
| 50 ms | 15,62 % | una de cada seis |
| **100 ms** | **9,42 %** | una de cada once |
| 150 ms | 7,02 % | |
| 200 ms | 5,51 % | |
| 300 ms | 3,97 % | |
| 500 ms | 2,28 % | |
| **1 s** | **1,45 %** | una de cada setenta |

## Estabilidad entre meses

Lo que valida un umbral no es su valor, sino que se sostenga en el tiempo: el porcentaje sobre 100 ms se mueve entre 9 y 11 %, así que el umbral no depende de un día malo. La subida suave de agosto a noviembre es información útil por sí misma.

| Mes | Ejecuciones | > 50 ms | > 100 ms | > 200 ms | > 1 s |
| --- | --- | --- | --- | --- | --- |
| Agosto | 54.378.509 | 13,98 % | 9,02 % | 5,47 % | 1,54 % |
| Septiembre | 62.029.548 | 15,92 % | 9,20 % | 5,24 % | 1,39 % |
| Noviembre | 23.409.228 | 18,61 % | 10,95 % | 6,32 % | 1,38 % |

## Decisión

| Elemento | Corte | Motivo |
| --- | --- | --- |
| Stat principal «Sobre 100 ms» | `le="0.1"` | 9,4 % estable entre meses; coincide con el inicio de la banda de 10.000–20.000 lecturas |
| Banda intermedia | 50 ms | 15,6 %: se ve en el reparto, no como alarma |
| Stat crítico | 1 s | 1,45 %: bloquea la pantalla del cajero |

Todos los cortes son **buckets exactos** del histograma del SDK, no valores interpolados: `0.005, 0.01, 0.025, 0.05, 0.075, 0.1, 0.15, 0.2, 0.25, 0.4, 0.5, 0.75, 1, 1.5, 2, 2.5, 5, 10, 20, 30, 60, 120`.

## Colores del stat «Sobre 100 ms»

Los umbrales de color se calibran contra la línea base observada, no contra un número redondo: un color siempre encendido no informa de nada. Antes estaban en amarillo 2 % y rojo 10 %, calibrados para otro corte: con una línea base de 9,4 % el panel vivía en ámbar permanente y se ponía rojo en noviembre sin que nada fuera mal.

| Color | Desde | Motivo |
| --- | --- | --- |
| Verde | 0 % | cubre todo lo observado: 9,0 / 9,2 / 11,0 % |
| Amarillo | 12 % | por encima de cualquier mes registrado |
| Rojo | 15 % | claramente anómalo |

Resto de la configuración del panel: unidad `percentunit` con 1 decimal y rango fijo 0–100 %; sparkline de área (`graphMode: area`), porque un 9 % sostenido y un 9 % que viene de un pico de 30 % son el mismo número y problemas distintos; la descripción del panel lleva la referencia de producción para comparar sin abrir este documento.

## Umbral fijo y percentil no son lo mismo

| Medida | Pregunta | Fórmula |
| --- | --- | --- |
| Sobre 100 ms | qué fracción tardó más de 100 ms | `1 - bucket{le="0.1"} / count` |
| P95 | qué duración no supera el 95 % | `histogram_quantile(0.95, ...)` |

La primera fija el tiempo y pregunta cuántos; la segunda fija cuántos y pregunta el tiempo. Un percentil se mueve con el tráfico: si el sistema mejora, el p95 baja solo y el indicador mejora sin que nadie haya hecho nada; un umbral fijo no se mueve, así que sirve para comparar meses y alertar. Por eso el stat usa umbral fijo y los paneles de detalle (Los 10 más lentos, Detalle por procedimiento) usan p95. El 9,4 % de este documento es la misma medida que el stat —fracción por encima de un corte—, no un percentil: por eso son comparables directamente.

## Bandas propuestas para el reparto

Cinco bandas en lugar de un corte binario; los cuatro límites son buckets exactos. Son las que traduce la columna **Estado (p95)** de *Detalle por procedimiento* (un p95 de 30 ms se lee «Aceptable», uno de 2 s «Crítico»), con la misma paleta que el resto de paneles: un naranja significa lo mismo en toda la pila.

| Banda | Rango | % de ejecuciones | Color |
| --- | --- | --- | --- |
| Rápido | ≤ 10 ms | 72,3 % | verde |
| Aceptable | 10 – 50 ms | 12,1 % | verde claro |
| Perceptible | 50 – 100 ms | 6,2 % | amarillo |
| Lento | 100 ms – 1 s | 8,0 % | naranja |
| Crítico | > 1 s | 1,45 % | rojo |

Cada banda se calcula restando buckets acumulados:

```promql
# Perceptible: entre 50 y 100 ms
(sum(increase(core_data_access_sp_duration_seconds_bucket{service_name="SolIntEls",le="0.1"}[$__range]))
 - sum(increase(core_data_access_sp_duration_seconds_bucket{service_name="SolIntEls",le="0.05"}[$__range])))
/ sum(increase(core_data_access_sp_duration_seconds_count{service_name="SolIntEls"}[$__range]))
```

El reparto da grado de pertenencia en lugar de un veredicto binario: si crece la franja naranja el problema es de volumen de trabajo; si crece la roja, de bloqueos. Ponderar por lecturas lógicas sería lo correcto en teoría, pero el SDK no emite esa métrica; las bandas de duración son el sustituto honesto, porque la correlación es tan fuerte que la banda de 100 ms–1 s captura casi exactamente la franja de 10.000–100.000 lecturas.

## Lo que el umbral no dice

Ordenar por latencia esconde el dolor real: el tiempo acumulado (duración × llamadas) de noviembre concentra 890 horas de espera al mes en un solo procedimiento, y ningún umbral lo revela. Aparece al ordenar por `core_data_access_sp_duration_seconds_sum`, que es lo que hace el panel «Los que más pesan». El SDK no emite lecturas lógicas, así que ponderar por trabajo real exigiría `SET STATISTICS IO` o `SqlStatistics` por comando; las bandas de esta página se construyeron con Query Store, no con Prometheus.

| Procedimiento | Horas al mes |
| --- | --- |
| `GEN_ObtenerMenuExpediente_SP` | 890 |
| `CRE_ObtenerDatosExternosRCC_SP` | 419 |
| `CRE_ObtenerTipoGrupoArchivoCheckList_SP` | 186 |
| `CRE_SIGTasaPromedioPonderada_SP` | 157 |
| `CRE_PerfilamientoClientes_SP` | 147 |
