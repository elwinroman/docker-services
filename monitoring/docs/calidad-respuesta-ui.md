# Calidad de la respuesta en la interfaz

Cuánto tarda el trabajo que dispara cada gesto del usuario, y cómo interpretar ese tiempo. La métrica responde a una pregunta concreta: **¿la aplicación se siente ágil, y qué control lo estropea?** Documento hermano de [Umbrales de latencia de procedimientos almacenados](umbrales-sp.md): los dos deciden los colores de los mismos dashboards. Para conectar los dispatchers, vea la guía `docs/guides/winforms-consumer.md` del repositorio del SDK (`core-observability`). Aquí se trata la métrica de duración: qué mide, de dónde salen sus umbrales y cómo leerla sin engañarse.

## La métrica

| | |
|---|---|
| Nombre | `core.ui_event.duration` |
| Tipo | histograma, en segundos |
| Etiquetas | `ui.event`, `ui.form`, y `ui.control` cuando el evento es de control |
| Cuándo se registra | al terminar el callback del evento, **también si lanzó una excepción** |

El cronómetro envuelve **únicamente el callback de la aplicación**. Contar el evento, abrir el span y aplicar metadatos quedan fuera: si se incluyeran, un control parecería lento por culpa de la observabilidad. El contador `core.ui_event.count` se emite **antes** del callback, a propósito. Si el trabajo se cuelga para siempre, el gesto ya quedó contado; la duración, no. Las etiquetas son las mismas del contador, sin `status`. Así la cardinalidad del histograma no añade combinaciones nuevas: solo multiplica las existentes por los tramos.

## Los umbrales y de dónde salen

Los tramos del histograma no son números redondos elegidos por comodidad. Cada uno marca un límite documentado de la percepción humana.

| Banda | Rango | Qué le pasa al usuario | Fuente |
|---|---|---|---|
| Instantánea | < 100 ms | El resultado parece causado por él, no por la máquina | Nielsen [1] |
| Fluida | 100–400 ms | Nadie espera a nadie; la productividad se mantiene | Doherty, IBM 1982 [2] |
| Perceptible | 0.4–1 s | Nota el retardo pero conserva el hilo de la tarea | Nielsen [1] |
| Tolerable | 1–2 s | Límite aceptable para tareas simples y frecuentes | Miller 1968, Shneiderman 1984 [4] |
| Necesita feedback | 2–5 s | Debe ver que algo ocurre: cursor de espera o progreso | Microsoft [5] |
| Espera notable | 5–10 s | La atención se va; puede ponerse a hacer otra cosa | Microsoft [6]; Nielsen [1] |
| Abandono | > 10 s | Frustración; puede abandonar la tarea | Nielsen [1]; Microsoft [6] |

Las siete bandas anteriores son las que usa el panel. Además, la métrica guarda dos cortes **dentro** de la banda Instantánea que no crean banda propia: **16 ms**, una imagen a 60 fps, y **50 ms**, la respuesta ideal de RAIL y el punto donde una tarea empieza a considerarse larga. Sirven para que el detalle numérico distinga lo invisible de lo que ya se percibe. En las trazas medidas, casi la mitad del tráfico de interfaz termina por debajo de 100 ms, y sin esos cortes todo caía en un solo cubo. Dos matices que conviene conocer: **Microsoft parte en 300 ms donde aquí se usa 400 ms.** Ambos son defendibles: 300 ms describe percepción, 400 ms describe productividad. Se eligió el de Doherty porque el sistema es una herramienta de trabajo, y la productividad es lo que importa. La diferencia son 100 ms dentro de la misma zona perceptual: no cambia ninguna decisión. **Shneiderman no propone un número universal.** Su modelo de 1987 [4] tiene cuatro niveles según la complejidad de la tarea. Los 2 segundos son el límite para tareas simples y frecuentes, no para un cierre contable.

## Por qué estos cortes y no otros

Los 14 tramos de una acción suelta son: `0.016, 0.05, 0.1, 0.4, 1, 2, 5, 7.5, 10, 15, 30, 60, 120, 300` segundos. **La escala es geométrica, no lineal.** Cada corte multiplica al anterior por un factor acotado —de 1.33 a 4, el mayor entre 0.1 y 0.4 porque ahí solo interesa saber si se mantuvo la productividad—, de modo que el error relativo de un cuantil es parecido en 200 ms que en 40 minutos. Una escala de anchos fijos no puede cubrir de 100 ms a 2 horas sin gastar cientos de tramos. **Solo sobreviven los cortes que marcan una decisión.** Se sacrificó la resolución fina bajo 1 segundo —había cortes en 50, 250 y 500 ms— porque en un sistema interno de atención al cliente ese detalle no cambia qué se hace. A cambio se añadió el de 2 segundos, que sí lo cambia: dice cuántas acciones necesitan un indicador de progreso. **El techo de una acción es 5 minutos**, un tramo de margen sobre los 120 segundos máximos medidos. Una acción suelta no dura horas; lo que dura horas es un flujo completo.

**Por eso hay dos listas de cortes, no una.** `core.ui_event.duration` tiene unas 96 combinaciones de evento, formulario y control: cada corte sobrante se paga en todas ellas. `core.ui_operation.duration`, pensada para flujos completos, tiene pocas combinaciones —un nombre por operación— y conserva la cola hasta 2 horas (`UiMetrics.DurationBoundaries`). La cola larga va donde es barata. Sin un techo suficiente, lo que se cuelga cae en el tramo sin fondo, donde no se puede interpolar nada: un cuelgue de 40 minutos y uno de 15 segundos saldrían iguales. Sin una vista que aplique estos cortes, el instrumento usaría los de OpenTelemetry por defecto: `0, 5, 10, 25…` en segundos. Son la misma escalera geométrica, pero pensada para milisegundos. Toda operación de menos de 5 segundos caería en un solo tramo y sus cuantiles no distinguirían 200 ms de 4 s.

## Cómo leer la media y los percentiles

**La media es exacta.** Sale de `_sum` dividido por `_count`, valores que el SDK acumula con la medición real. No pasa por los tramos. **Los percentiles son interpolados.** `histogram_quantile` localiza el tramo donde cae el percentil y reparte dentro de él como si los valores estuvieran uniformes. No lo están. Con pocas muestras la diferencia es grande. Un caso real medido en desarrollo:

| | |
|---|---|
| Pulsaciones de `btnDesembolso` | 1 |
| Duración real | 38.96 s |
| Media reportada | **38.96 s** |
| p50 / p90 / p95 / p99 reportados | 45.00 / 57.00 / 58.50 / 59.70 s |

Ninguno de esos cuatro percentiles ocurrió. Son puntos repartidos dentro del tramo de 30 a 60 segundos, porque una sola medición no le dice al histograma dónde cayó. **Regla práctica:** con pocas pulsaciones, fíese de la media. Los percentiles ganan valor con volumen. **Y con volumen, la media engaña al revés.** El libro de SRE de Google lo dice con un ejemplo: un servicio con latencia media de 100 ms a 1000 peticiones por segundo puede tener el 1 % de las peticiones en 5 segundos [7]. La media esconde la cola; el p99 la muestra. Por eso la tabla lleva las dos cosas.

## Cómo consultarla

Tres detalles que hacen fallar una consulta en silencio. **Las series desaparecen al cerrar la aplicación.** Una consulta instantánea no devuelve nada pasados cinco minutos, e `increase` puede dar cero aunque haya observaciones. Use `last_over_time` sobre el rango:

```promql
sum by (ui_event, ui_control) (
  last_over_time(core_ui_event_duration_seconds_sum{service_name="SolIntEls"}[$__range])
)
```

**Los valores de `le` llevan decimal.** El tramo de un segundo es `le="1.0"`, no `le="1"`. Consultar `le="1"` devuelve vacío sin avisar. **Para agrupar por evento y control a la vez**, `label_join` crea una clave compuesta, porque las uniones de tabla de Grafana admiten un solo campo:

```promql
label_join(
  last_over_time(core_ui_event_duration_seconds_bucket{service_name="SolIntEls"}[$__range]),
  "clave", " | ", "ui_event", "ui_control"
)
```

La clave debe aparecer en el `sum by`; la agregación solo conserva lo que se nombra. Y en una unión de varias consultas, **las columnas visibles deben venir de una sola**: si todas las traen, Grafana las duplica con sufijos numéricos y los renombrados posteriores fallan.

## Qué preguntan los paneles

| Pregunta | Dónde |
|---|---|
| ¿Cómo se reparten las acciones entre las bandas de percepción? | reparto por bandas |
| ¿Qué control concreto lo estropea? | tabla por evento y control, con la columna `Calidad (p90)` |
| ¿Qué pasa dentro de un control cuando se pulsa mil veces? | dashboard *Un control en detalle* |

Los colores de la tabla y los del reparto usan los mismos umbrales, de modo que un naranja significa lo mismo en los dos sitios. Los dashboards son `obs-desktop-accion` y `obs-desktop-control`.

## Una consecuencia para la aplicación

La guía de Microsoft [5] pide cursor de espera a partir de 2 segundos y barra de progreso a partir de 8; su guía de diálogos [8] pide feedback cuando la operación pasa de 5 segundos. La banda **«Necesita feedback 2–5 s»** mide exactamente cuántas acciones caen ahí. Y las bandas superiores señalan operaciones que, según ese criterio, deberían mostrar progreso y probablemente no lo muestran.

## Referencias

1. Nielsen, J. *Response Times: The 3 Important Limits* (1993), NN/g. https://www.nngroup.com/articles/response-times-3-important-limits/
2. *Doherty Threshold*, Laws of UX. Sobre el informe de IBM de 1982 *The Economic Value of Rapid Response Time*. https://lawsofux.com/doherty-threshold/
3. *RAIL*, Google. Responder a la entrada en menos de 100 ms. https://web.dev/articles/rail
4. Shneiderman, B. *Response Time and Display Rate in Human Performance with Computers* (1984); modelo de cuatro niveles por complejidad de tarea (1987). Resumen de las guías: https://flylib.com/books/en/1.491.1.13/1/
5. Microsoft. *Progress Indicators: Design Guidelines*. 0–2 s sin indicador, 2–7 s cursor de espera, 8 s o más barra de progreso. https://learn.microsoft.com/en-us/previous-versions/windows/desktop/bb246408(v=vs.85)
6. Microsoft. *Explore user experience strategies for mitigating performance concerns*. Tabla de seis bandas de percepción. https://learn.microsoft.com/en-us/power-platform/architecture/key-concepts/performance/ux-strategies
7. Google. *SRE Book*, cap. Monitoring Distributed Systems; y *SRE Workbook*, Monitoring. Percentiles frente a la media aritmética. https://sre.google/sre-book/monitoring-distributed-systems/ y https://sre.google/workbook/monitoring/
8. Microsoft. *Windows 7 Dialog Boxes (Design basics)*. Feedback de progreso por encima de 5 segundos. https://learn.microsoft.com/en-us/windows/win32/uxguide/win-dialog-box
