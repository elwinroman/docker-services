# signal-fidelity.ps1 - Fidelidad emitido vs recibido vs almacenado (trazas y logs).
#
# Complemento de integrity.ps1 (que contrasta la MÉTRICA de procedimientos
# contra el acumulado del Prometheus real). Este script hace el mismo rigor
# para las otras dos señales del arnés: TRAZAS contra Tempo y LOGS contra Loki,
# dentro de una ventana de tiempo acotada, con la carga corriendo.
#
# Qué COMPARA, por señal y dentro de la misma ventana [-VentanaMinutos]:
#
#   Trazas   1. Emitido:    delta del contador acumulado `spans=` que los
#                            procesos loadgen dejan en sus líneas por minuto
#                            (docker compose -f compose.real.yml logs -t
#                            loadgen; se suman TODAS las vidas por contenedor,
#                            mismo criterio de reinicio que integrity.ps1).
#            2. Recibido:    sum(increase(otelcol_receiver_accepted_spans[W]))
#                            del Prometheus real, con W recortado al uptime del
#                            collector si es menor que la ventana.
#            3. Almacenado:  TraceQL de métricas de Tempo,
#                            {resource.service.name="SolIntEls"} |
#                            count_over_time(), por el proxy de Grafana. Los
#                            endpoints de métricas de Tempo 3.1 ignoran los
#                            parámetros from/to (verificado): devuelven los
#                            cubos de 60 s de la última hora, y este script
#                            suma SOLO los cubos cuyo instante cae dentro de
#                            la ventana. Por eso -VentanaMinutos se limita a 60.
#
#   Logs     1. Emitido:    delta del contador acumulado `logs=` de las mismas
#                            líneas del generador (un log cada
#                            LOG_EVERY_N_FAILED_SPANS spans fallidos).
#            2. Recibido:    sum(increase(otelcol_receiver_accepted_log_records[W])).
#            3. Almacenado:  LogQL count_over_time({service_name="SolIntEls"}[W])
#                            de Loki por el proxy de Grafana.
#
#   La métrica de procedimientos NO se compara aquí: para eso está
#   integrity.ps1, que exige reiniciar el collector antes de la corrida y
#   contrasta totales contra el acumulado. Las líneas de este script sí muestran
#   los totales `sp=` del generador como contexto, sin veredicto.
#
# Qué NO compara y por qué la fidelidad exacta emitido-vs-almacenado no existe
# todavía:
#
#   - El generador cuenta los spans y logs en el momento de CREARLOS
#     (generator.py) y los almacenes los reciben tras el batching del
#     collector (batch: timeout 5s).
#   - El margen de la banda "coherente" no es cero porque las columnas llevan
#     cuantización distinta: el generador imprime contadores cada 60 s, el
#     batching del collector es de 5 s y el scrape de Prometheus de 15 s. La
#     ventana ya está alineada a minutos y su cola recortada 2 minutos para
#     que los cubos de Tempo estén asentados; el margen que queda cubre un
#     periodo de impresión de emisión en cada borde.
#   - Tempo cuenta SPANS almacenados, no trazas: una traza de 1-4 spans suma
#     1-4 en el contador. El emitido `spans=` es también de spans: las unidades
#     coinciden a propósito.
#   - Si el collector lleva menos tiempo arriba que la ventana, "recibido" se
#     recorta al uptime menos el scrape y la ventana de TODAS las columnas se
#     recalcula igual: las cuatro cifras siempre cubren el mismo intervalo.
#   - Los cubos más frescos de Tempo tardan de 1 a 2 minutos en aparecer
#     completos (verificado en vivo): por eso el fin de la ventana queda 2
#     minutos antes de la última línea del generador y el veredicto habla de
#     una ventana ya asentada, no de "ahora mismo".
#   - El contador de logs aceptados solo existe en Prometheus tras el primer
#     registro; con cero logs emitidos en la ventana la fila de logs se marca
#     "no aplicable" y no genera veredicto.
#   - Todo span con service.name=SolIntEls que entre en Tempo en la ventana
#     cuenta como almacenado, sea del arnés o de otra fuente: hoy no corre la
#     aplicación real, pero si hubiera otra fuente la diferencia se infla por
#     arriba y así se declara en la interpretación.
#
# Prerrequisitos:
#
#   1. El generador contra el stack real levantado
#      (docker compose -f compose.real.yml up -d, SIGNALS_ENABLED con traces y
#      logs). Sin líneas [loadgen] no hay emitido y el script termina con error.
#   2. Grafana arriba en -GrafanaUrl (por defecto http://localhost:3000): las
#      consultas de Tempo y Loki van por su proxy de datasources, con las
#      credenciales leídas de `docker inspect grafana` POR NOMBRE de variable
#      (GF_SECURITY_ADMIN_USER / GF_SECURITY_ADMIN_PASSWORD). Las credenciales
#      nunca se imprimen ni se escriben en archivos.
#   3. Prometheus real accesible en -PrometheusUrl (:9090) para "recibido" y el
#      uptime del collector. Si falla, la fila "Recibido" queda N/D y la
#      comparación sigue con emitido contra almacenado.
#   4. Carga con las tres señales y ventanas de prueba acotadas: este script
#      consulta SIEMPRE con filtro de tiempo, nunca la historia completa.
#
# Bandas de interpretación, por señal, sobre |almacenado - emitido| / emitido:
#
#   Coherente: la diferencia cabe en el margen declarado arriba (< 2 periodos
#              de impresión por minuto de emisión).
#   Inconclusa (< 20 %): repite con -VentanaMinutos mayor antes de concluir.
#   Almacenado > emitido (>= 20 %): hay señal almacenada que el generador no
#              declara: otra fuente en la ventana, o la ventana de emitido
#              quedó más corta que la de almacenado.
#   Emitido > almacenado (>= 20 %): pérdida real entre el generador y el
#              almacén: revisar otelcol_receiver_refused_* / _failed_* y el
#              memory_limiter del collector.
#
# Salida: exit 0 si no hay evidencia de pérdida (coherente, inconclusa o fila
# no aplicable); exit 2 si una consulta de infraestructura falla o si alguna
# señal cae en las bandas de pérdida o exceso.
#
# Ejemplo:
#   .\signal-fidelity.ps1
#   .\signal-fidelity.ps1 -VentanaMinutos 30

param(
    # URL de Grafana, cuyo proxy de datasources se usa para Tempo y Loki.
    [string]$GrafanaUrl = "http://localhost:3000",
    # Prometheus real (host, puerto 9090) para "recibido" y uptime del collector.
    [string]$PrometheusUrl = "http://localhost:9090",
    # Archivo compose del generador contra el stack real.
    [string]$ComposeFile = (Join-Path $PSScriptRoot "compose.real.yml"),
    # Ventana de comparación en minutos. Corta y acotada a propósito: el
    # benchmark escribe datos mientras se consulta.
    [int]$VentanaMinutos = 15,
    # UIDs de los datasources de Grafana (provisionados).
    [string]$TempoUid = "P214B5B846CF3925F",
    [string]$LokiUid = "P8E80F9AEF21F6940"
)

if ($VentanaMinutos -lt 2 -or $VentanaMinutos -gt 60) {
    Write-Host "ERROR: -VentanaMinutos debe estar entre 2 y 60: Tempo expone cubos"
    Write-Host "de 60 s de la última hora, y la ventana de todas las columnas es la misma."
    exit 2
}

$ErrorActionPreference = "Stop"
$inv = [System.Globalization.CultureInfo]::InvariantCulture

function Get-GrafanaCredencial {
    # Lee las credenciales de Grafana del contenedor, por NOMBRE de variable.
    # Nunca se imprimen ni se escriben en archivos.
    $envs = docker inspect grafana --format "{{range .Config.Env}}{{println .}}{{end}}" 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    $usuario = $null
    $clave = $null
    foreach ($linea in $envs) {
        if ($linea -match "^GF_SECURITY_ADMIN_USER=(.+)$") { $usuario = $Matches[1] }
        if ($linea -match "^GF_SECURITY_ADMIN_PASSWORD=(.+)$") { $clave = $Matches[1] }
    }
    if (-not $usuario -or -not $clave) { return $null }
    return @{
        Cabecera = @{
            Authorization = "Basic " + [Convert]::ToBase64String(
                [Text.Encoding]::ASCII.GetBytes("$usuario`:$clave"))
        }
    }
}

function Invoke-GrafanaJson {
    param([string]$Ruta, [hashtable]$Parametros)
    $pares = @()
    foreach ($k in $Parametros.Keys) {
        $pares += "$k=" + [uri]::EscapeDataString([string]$Parametros[$k])
    }
    $url = $GrafanaUrl.TrimEnd("/") + $Ruta + "?" + ($pares -join "&")
    try {
        return Invoke-RestMethod -Uri $url -Headers $script:credencial.Cabecera -TimeoutSec 60
    } catch {
        Write-Host ("ERROR: la consulta contra Grafana falló: {0}" -f $Ruta)
        Write-Host $_.Exception.Message
        return $null
    }
}

function Get-PromValor {
    # Valor instantáneo de una consulta PromQL en un momento dado, o $null.
    param([string]$Consulta, [long]$Tiempo = 0)
    $url = "$PrometheusUrl/api/v1/query?query=" + [uri]::EscapeDataString($Consulta)
    if ($Tiempo -gt 0) { $url += "&time=$Tiempo" }
    try {
        $respuesta = Invoke-RestMethod -Uri $url -TimeoutSec 30
    } catch {
        Write-Host ("ERROR: la consulta contra Prometheus falló: {0}" -f $Consulta)
        return "__error__"
    }
    if ($respuesta.status -ne "success" -or @($respuesta.data.result).Count -eq 0) {
        return $null
    }
    return [double]$respuesta.data.result[0].value[1]
}

# Suma el "value" de todas las series de una respuesta de Loki (LogQL vector).
function Get-LokiSuma {
    param([string]$QueryLogql, [long]$DuracionSegundos, [long]$Tiempo)
    $url = "$GrafanaUrl/api/datasources/proxy/uid/$LokiUid/loki/api/v1/query"
    try {
        $respuesta = Invoke-RestMethod -Uri $url -Headers $script:credencial.Cabecera `
            -Body @{ query = $QueryLogql; time = "$Tiempo" } -TimeoutSec 60
    } catch {
        Write-Host "ERROR: la consulta contra Loki falló: $QueryLogql"
        Write-Host $_.Exception.Message
        return "__error__"
    }
    if ($respuesta.status -ne "success") { return "__error__" }
    $suma = 0.0
    foreach ($serie in $respuesta.data.result) { $suma += [double]$serie.value[1] }
    return $suma
}

# Conteo de spans almacenados en Tempo dentro de la ventana. Los endpoints de
# métricas de Tempo 3.1 ignoran from/to (verificado contra v3.1.1): devuelven
# los cubos de 60 s de la última hora. Este script suma solo los cubos cuyo
# instante cae dentro de la ventana [inicio, fin]; el cubo del borde inicial
# puede arrastrar hasta un minuto de señal previa.
function Get-TempoSpans {
    param([long]$DesdeEpoch, [long]$HastaEpoch)
    $q = '{resource.service.name="SolIntEls"} | count_over_time()'
    $respuesta = Invoke-GrafanaJson "/api/datasources/proxy/uid/$TempoUid/api/metrics/query_range" @{
        q = $q; step = "60s"
    }
    if ($null -eq $respuesta) { return "__error__" }
    if (@($respuesta.series).Count -eq 0) { return 0.0 }
    $suma = 0.0
    foreach ($muestra in $respuesta.series[0].samples) {
        if ($null -eq $muestra.value) { continue }
        $tSeg = [long]([double]($muestra.timestampMs / 1000.0))
        if ($tSeg -gt $DesdeEpoch -and $tSeg -le $HastaEpoch) {
            $suma += [double]$muestra.value
        }
    }
    return $suma
}

# ---------------------------------------------------------------------------
# 1. Emitido: contadores acumulados de las líneas por minuto del generador.
# ---------------------------------------------------------------------------

Write-Host "=== Fidelidad de señales: emitido vs recibido vs almacenado (trazas y logs) ==="
$huboErrorInfra = $false

$credencial = Get-GrafanaCredencial
if ($null -eq $credencial) {
    Write-Host "ERROR: no se pudieron leer GF_SECURITY_ADMIN_USER/PASSWORD de 'docker inspect grafana'."
    Write-Host "¿Está levantado el stack de monitoreo (docker ps)?"
    exit 2
}

$logs = docker compose -f $ComposeFile logs -t loadgen 2>$null
if ($LASTEXITCODE -ne 0 -or -not $logs) {
    Write-Host "ERROR: no hay logs del servicio loadgen. ¿Está levantado el generador?"
    Write-Host "docker compose -f compose.real.yml ps"
    exit 2
}

# Cada línea con contadores: [loadgen] min=N ... sp= ui= errores= spans=
# spans_err= logs= (también la línea final "Fin:"). La marca de tiempo de
# docker es RFC3339 UTC. Las líneas van ordenadas por contenedor; dentro de un
# contenedor, el contador es monótono por vida: si retrocede, el proceso se
# reinició y se abre otra vida.
$regex = '^(?<cont>\S+?)\s*\|\s*(?<ts>\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.\d+)?Z?\s+\[loadgen\] .*\bsp=(?<sp>\d+)\s+ui=(?<ui>\d+)\s+errores=(?<err>\d+)\s+spans=(?<spans>\d+)\s+spans_err=(?<serr>\d+)\s+logs=(?<logs>\d+)\s*$'

# Por contenedor: lista de muestras (época UTC, sp, spans, logs) en orden.
$porContenedor = @{}
$lineasUtil = 0
foreach ($linea in $logs) {
    if ($linea -notmatch $regex) { continue }
    $lineasUtil += 1
    $dt = [datetime]::ParseExact(
        $Matches["ts"], "yyyy-MM-ddTHH:mm:ss", $inv,
        [System.Globalization.DateTimeStyles]::AssumeUniversal -bor `
            [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    $epoca = ([DateTimeOffset]$dt).ToUnixTimeSeconds()
    $muestra = @{
        t     = $epoca
        sp    = [int64]$Matches["sp"]
        spans = [int64]$Matches["spans"]
        logs  = [int64]$Matches["logs"]
    }
    $cont = $Matches["cont"]
    if (-not $porContenedor.ContainsKey($cont)) { $porContenedor[$cont] = @() }
    $porContenedor[$cont] += $muestra
}

if ($lineasUtil -eq 0) {
    Write-Host "ERROR: ninguna línea del generador lleva contadores (¿sigue sin min=1 la corrida?)."
    exit 2
}

# Totales acumulados (contexto, mismo criterio de vidas que integrity.ps1) y
# márgenes de la ventana anclados a las marcas del propio generador.
$totalVidas = 0
$totales = @{ sp = [int64]0; spans = [int64]0; logs = [int64]0 }
$ultimoEpoch = [long]0
$primerEpoch = [long]0
foreach ($muestras in $porContenedor.Values) {
    $vidaPrev = $null
    foreach ($m in $muestras) {
        if ($vidaPrev -eq $null -or $m.spans -lt $vidaPrev.spans) {
            $totalVidas += 1
        }
        $vidaPrev = $m
        if ($m.t -gt $ultimoEpoch) { $ultimoEpoch = $m.t }
        if ($primerEpoch -eq 0 -or $m.t -lt $primerEpoch) { $primerEpoch = $m.t }
    }
    $totales.sp += $muestras[-1].sp
    $totales.spans += $muestras[-1].spans
    $totales.logs += $muestras[-1].logs
}

Write-Host ("Contenedores loadgen con log:  {0} (vidas de proceso sumadas: {1})" -f $porContenedor.Count, $totalVidas)
Write-Host ("Totales del generador (vida actual, contexto): sp={0:N0} spans={1:N0} logs={2:N0}" -f $totales.sp, $totales.spans, $totales.logs)

# ---------------------------------------------------------------------------
# 2. Ventana efectiva: alineada a límites de minuto y con la cola recortada.
#
# Los cubos de 60 s de Tempo tardan de 1 a 2 minutos en aparecer completos
# (verificado en vivo): el cubo más fresco de la respuesta puede faltar o
# estar incompleto. Por eso TODAS las columnas cubren el mismo intervalo
# [inicio, fin] alineado a los minutos del reloj, y fin queda 2 minutos antes
# de la última línea del generador: los cubos que se suman ya están
# asentados. A cambio, el veredicto habla de una ventana que terminó hace un
# par de minutos, no de "ahora mismo".
# ---------------------------------------------------------------------------

$ventanaSegundos = [long]($VentanaMinutos * 60)
$colaSegundos = 120

# fin: último límite de minuto que deja los cubos de Tempo asentados.
$finEpoch = [long]([math]::Floor(($ultimoEpoch - $colaSegundos) / 60.0) * 60)
# inicio: primer límite de minuto por encima del arranque bruto de la ventana.
$inicioEpoch = [long]([math]::Ceiling(($finEpoch - $ventanaSegundos) / 60.0) * 60)

$uptime = Get-PromValor "otelcol_process_uptime"
if ($uptime -eq "__error__") { $huboErrorInfra = $true; $uptime = $null }
$recorteAviso = ""
if ($null -ne $uptime) {
    # Deja un margen de scrape (15 s) para que increase() no extrapole el
    # contador por encima de lo realmente recibido, y recorta el INICIO de la
    # ventana a un límite de minuto para no desalinear las columnas.
    $disponible = [long]$uptime - 15
    if (($finEpoch - $inicioEpoch) -gt $disponible) {
        if ($disponible -lt 180) {
            Write-Host ("El collector lleva {0:N0} s arriba: no deja ventana útil." -f $uptime)
            Write-Host "Espera a que la carga lleve unos minutos y repite."
            exit 2
        }
        $inicioEpoch = [long]([math]::Floor(($finEpoch - $disponible) / 60.0) * 60)
        $recorteAviso = " (inicio recortado al uptime del collector)"
    }
}
$ventanaEfectiva = $finEpoch - $inicioEpoch
if ($ventanaEfectiva -lt 120) {
    Write-Host "La ventana alineada quedó menor de 2 minutos: repite con -VentanaMinutos mayor."
    exit 2
}

# Delta emitido dentro de la ventana, por contador, respetando las vidas:
# para cada vida, última muestra dentro de la ventana menos la muestra
# inmediatamente anterior de la MISMA vida (aunque caiga antes de la ventana),
# o cero si la vida empezó dentro de la ventana. Los contadores se imprimen
# cada 60 s: el borde de la ventana lleva ese margen de cuantización.
function Get-EmitidoVentana {
    param([long]$DesdeEpoch, [long]$HastaEpoch, [string]$Campo)
    $suma = [int64]0
    foreach ($muestras in $porContenedor.Values) {
        $vidaPrev = $null
        foreach ($m in $muestras) {
            if ($vidaPrev -eq $null -or $m.spans -lt $vidaPrev.spans) {
                # Nueva vida: la base es cero.
                $vidaPrev = $null
            }
            if ($m.t -gt $DesdeEpoch -and $m.t -le $HastaEpoch) {
                $base = 0
                if ($vidaPrev -ne $null) { $base = $vidaPrev.$Campo }
                $suma += $m.$Campo - $base
            }
            $vidaPrev = $m
        }
    }
    return $suma
}

$emitidoSpans = Get-EmitidoVentana -DesdeEpoch $inicioEpoch -HastaEpoch $finEpoch -Campo "spans"
$emitidoLogs = Get-EmitidoVentana -DesdeEpoch $inicioEpoch -HastaEpoch $finEpoch -Campo "logs"
$emitidoSp = Get-EmitidoVentana -DesdeEpoch $inicioEpoch -HastaEpoch $finEpoch -Campo "sp"
$ventanaEfectiva = $finEpoch - $inicioEpoch

Write-Host ("Ventana de comparación:          {0} s ({1:yyyy-MM-dd HH:mm:ss} → {2:yyyy-MM-dd HH:mm:ss} UTC){3}" -f $ventanaEfectiva, ([DateTimeOffset]::FromUnixTimeSeconds($inicioEpoch).UtcDateTime), ([DateTimeOffset]::FromUnixTimeSeconds($finEpoch).UtcDateTime), $recorteAviso)
Write-Host ("Emitido en la ventana (loadgen): sp={0:N0} spans={1:N0} logs={2:N0}" -f $emitidoSp, $emitidoSpans, $emitidoLogs)
Write-Host ""

# ---------------------------------------------------------------------------
# 3. Recibido y almacenado, por señal, sobre la MISMA ventana.
# ---------------------------------------------------------------------------

function Format-Fila {
    param([string]$Etiqueta, [object]$Valor)
    if ($null -eq $Valor) {
        Write-Host ("{0,-32} N/D" -f $Etiqueta)
    } else {
        Write-Host ("{0,-32} {1:N0}" -f $Etiqueta, [double]$Valor)
    }
}

function Get-Diferencia {
    param([object]$Almacenado, [object]$Emitido)
    if ($null -eq $Almacenado -or $null -eq $Emitido) { return $null }
    $a = [double]$Almacenado
    $e = [double]$Emitido
    return @{ Absoluta = ($a - $e); Porcentaje = if ($e -gt 0) { ($a - $e) * 100.0 / $e } else { $null } }
}

function Show-Veredicto {
    param([string]$Senal, [object]$Diferencia, [double]$Emitido, [double]$VentanaMin)
    if ($null -eq $Diferencia.Absoluta) {
        Write-Host ("  * {0}: sin veredicto, falta una de las dos cifras." -f $Senal)
        return "inaplicable"
    }
    $d = $Diferencia.Absoluta
    $pct = $Diferencia.Porcentaje
    if ($pct -ne $null) {
        Write-Host ("Diferencia (almacenado - emitido): {0:N0} ({1:N2} %)" -f $d, $pct)
    }
    # Margen declarado en la cabecera: un periodo de impresión por minuto de
    # emisión dentro de la ventana (cuantización de los contadores), más el
    # batching (5 s) y el scrape (15 s).
    $margen = 1.5 * ($Emitido / [math]::Max(1.0, $VentanaMin)) + 100.0
    if ([math]::Abs($d) -le $margen) {
        Write-Host ("  * Coherente: la diferencia cabe en el margen de impresión/batching de la ventana (±{0:N0})." -f $margen)
        return "coherente"
    } elseif ($null -ne $pct -and [math]::Abs($pct) -lt 20) {
        Write-Host ("  * Inconcluso ({0:N2} %): repite con -VentanaMinutos mayor antes de concluir." -f $pct)
        return "inconcluso"
    } elseif ($d -gt 0) {
        Write-Host ("  * El almacenado excede lo emitido en {0:N2} %: hay señal en la ventana que el" -f $pct)
        Write-Host "    generador no declara (otra fuente con service.name=SolIntEls, o emitido recortado)."
        return "exceso"
    } else {
        Write-Host ("  * Pérdida real de {0:N2} %: lo emitido no llegó al almacén. Revisar" -f ([math]::Abs($pct)))
        Write-Host "    otelcol_receiver_refused_* / _failed_* y el memory_limiter del collector."
        return "perdida"
    }
}

# --- Trazas ---
Write-Host "--- Trazas ---"
Format-Fila "Emitido (logs loadgen):" $emitidoSpans

$recibidoSpans = Get-PromValor ("sum(increase(otelcol_receiver_accepted_spans[{0}s]))" -f $ventanaEfectiva) $finEpoch
if ($recibidoSpans -eq "__error__") { $huboErrorInfra = $true; $recibidoSpans = $null }
Format-Fila "Recibido (collector):" $recibidoSpans

$almacenadoSpans = Get-TempoSpans -DesdeEpoch $inicioEpoch -HastaEpoch $finEpoch
if ($almacenadoSpans -eq "__error__") { $huboErrorInfra = $true; $almacenadoSpans = $null }
elseif ($almacenadoSpans -eq 0.0) {
    Write-Host "  (Tempo no devolvió series: o cero spans en la ventana, o sin bloques consultables aún)"
}
Format-Fila "Almacenado consultable (Tempo):" $almacenadoSpans

$veredictoSpans = Show-Veredicto "trazas" (Get-Diferencia $almacenadoSpans $emitidoSpans) $emitidoSpans ($ventanaEfectiva / 60.0)
Write-Host ""

# --- Logs ---
Write-Host "--- Logs ---"
if ($emitidoLogs -eq 0) {
    Write-Host ("Emitido (logs loadgen):          0")
    Write-Host ("  * Sin logs emitidos en la ventana (LOG_EVERY_N_FAILED_SPANS=200 por defecto):")
    Write-Host "    baja LOG_EVERY_N_FAILED_SPANS para humo si quieres ejercitar la señal."
    $veredictoLogs = "inaplicable"
    # Aunque el generador no emitiera, se comprueba si el almacén tiene
    # registros en la ventana: un valor por encima de cero delata otra fuente
    # (una sesión previa con LOG_EVERY_N_FAILED_SPANS bajo, por ejemplo).
    $recibidoLogs = Get-PromValor ("sum(increase(otelcol_receiver_accepted_log_records[{0}s]))" -f $ventanaEfectiva) $finEpoch
    if ($recibidoLogs -eq "__error__") { $huboErrorInfra = $true; $recibidoLogs = $null }
    if ($null -ne $recibidoLogs) { Format-Fila "Recibido (collector):" $recibidoLogs }
    $queryLoki = 'count_over_time({service_name="SolIntEls"}[' + $ventanaEfectiva + 's])'
    $almacenadoLogs = Get-LokiSuma $queryLoki $ventanaEfectiva $finEpoch
    if ($almacenadoLogs -eq "__error__") { $huboErrorInfra = $true; $almacenadoLogs = $null }
    Format-Fila "Almacenado consultable (Loki):" $almacenadoLogs
    if ($null -ne $almacenadoLogs -and [double]$almacenadoLogs -gt 0) {
        Write-Host ("  * OJO: hay {0:N0} registros almacenados en la ventana que el generador no" -f [double]$almacenadoLogs)
        Write-Host "    declara: otra fuente con service.name=SolIntEls o una sesión previa."
    } elseif ($null -eq $almacenadoLogs) {
        Write-Host "  * Loki no respondió la consulta: no se puede comprobar el almacén."
    } else {
        Write-Host "  * Sin registros almacenados en la ventana: coherente con la ausencia de emisión."
    }
} else {
    Format-Fila "Emitido (logs loadgen):" $emitidoLogs
    $recibidoLogs = Get-PromValor ("sum(increase(otelcol_receiver_accepted_log_records[{0}s]))" -f $ventanaEfectiva) $finEpoch
    if ($recibidoLogs -eq "__error__") { $huboErrorInfra = $true; $recibidoLogs = $null }
    if ($null -eq $recibidoLogs) {
        Write-Host "Recibido (collector):            N/D (el contador no existe aún: no se ha aceptado ningún registro)"
    } else {
        Format-Fila "Recibido (collector):" $recibidoLogs
    }
    $queryLoki = 'count_over_time({service_name="SolIntEls"}[' + $ventanaEfectiva + 's])'
    $almacenadoLogs = Get-LokiSuma $queryLoki $ventanaEfectiva $finEpoch
    if ($almacenadoLogs -eq "__error__") { $huboErrorInfra = $true; $almacenadoLogs = $null }
    Format-Fila "Almacenado consultable (Loki):" $almacenadoLogs
    $veredictoLogs = Show-Veredicto "logs" (Get-Diferencia $almacenadoLogs $emitidoLogs) $emitidoLogs ($ventanaEfectiva / 60.0)
}
Write-Host ""

# --- Diagnóstico de rechazos y fallos del collector en la ventana ---
$diagnostico = @(
    @{ Nombre = "spans rechazados"; Query = "otelcol_receiver_refused_spans" },
    @{ Nombre = "spans fallidos";   Query = "otelcol_receiver_failed_spans" },
    @{ Nombre = "logs rechazados";  Query = "otelcol_receiver_refused_log_records" },
    @{ Nombre = "logs fallidos";    Query = "otelcol_receiver_failed_log_records" }
)
foreach ($item in $diagnostico) {
    $valor = Get-PromValor ("sum(increase({0}[{1}s]))" -f $item.Query, $ventanaEfectiva) $finEpoch
    if ($valor -eq "__error__") { $huboErrorInfra = $true; $valor = $null }
    if ($null -eq $valor) {
        Write-Host ("Diagnóstico {0,-22} N/D (sin series en la ventana: bien, o sin carga de esa señal)" -f ($item.Nombre + ":"))
    } else {
        Write-Host ("Diagnóstico {0,-22} {1:N0}" -f ($item.Nombre + ":"), [double]$valor)
    }
}
Write-Host ""

# ---------------------------------------------------------------------------
# 4. Salida.
# ---------------------------------------------------------------------------

if ($veredictoSpans -eq "perdida" -or $veredictoSpans -eq "exceso" -or `
    $veredictoLogs -eq "perdida" -or $veredictoLogs -eq "exceso") {
    exit 2
}
if ($huboErrorInfra) {
    Write-Host "ERROR: una o más consultas de infraestructura fallaron; los resultados son parciales."
    exit 2
}
exit 0
