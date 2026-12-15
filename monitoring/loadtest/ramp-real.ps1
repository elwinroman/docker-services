# ramp-real.ps1 - Corredor de rampa del generador contra el STACK REAL de monitoreo.
#
# A diferencia de rampa.ps1 (stack aislado), aquí el sujeto bajo prueba es el
# collector de producción (otel-collector). El generador se
# apunta a él por el puerto host 4317 y nada del stack real se toca: no se
# reinicia, no se reconfigura, no se escala.
#
# Para cada nivel de la escalera (1, 5, 25, 50, 250 por defecto):
#   1. alcanza el nivel con SIMULATED_INSTANCES x réplicas, prefiriendo
#      5 instancias x N réplicas antes que cientos de contenedores
#      (nivel 250 = 50 réplicas x SIMULATED_INSTANCES=5)
#   2. espera un periodo de estabilización (-SettleSeconds, 300 por defecto;
#      conviene que cubra la ventana de 5m de las consultas de pérdida,
#      rechazos y fallos, para que midan solo el nivel actual)
#   3. mide y verifica. CRITERIO DE MEMORIA: el cgroup de docker stats
#      (MemPerc/MemUsage del contenedor otel-collector), no el RSS
#      auto-reportado. Medido en el nivel 50: el collector se auto-reportaba
#      301.3 MiB de RSS mientras docker stats mostraba 153.7 MiB / 256 MiB
#      (60 %) y sin OOM kill: el RSS no refleja el consumo del cgroup.
#      El uso del cgroup OSCILA con el GC de Go: se toman 5 muestras separadas
#      ~5 s al final de la estabilización y se juzga la MEDIANA; una sola
#      muestra contra el 90 % daba veredictos que dependían del instante.
#
# Se eliminó el criterio de otelcol_exporter_queue_size: el exporter
# prometheus no mantiene cola de envío y esa métrica no existe (siempre
# N/D). El RSS se reporta solo como información secundaria.
#
# La pérdida solo es criterio de fallo cuando es MATERIAL frente al volumen
# de entrada de la MISMA ventana: falla si supera max(100 ítems, 0,1 % de la
# entrada). Medido: dos corridas en niveles 100 y 150 dieron exactamente
# 51.00 de pérdida y se marcaron FALLA, siendo 51 ítems sobre >850 000 de
# entrada no material; pérdidas reales de 238 375 y 1 359 708 sobre
# volúmenes comparables sí fallan. La pérdida no material se reporta como
# aviso, no se silencia.
#
# El contador de procedimientos NO es criterio de veredicto aquí: su
# comparación contra lo emitido es trabajo de integrity.ps1. El acumulado
# del collector NO se reinicia con cada vida nueva del generador: la identidad
# del stream lleva el start timestamp de la métrica (medido), así que la
# comparación sí es posible, pero se hace en integrity.ps1 y con el collector
# recién reiniciado, no aquí.
#
# Importante: contra el stack real, la carga sintética escribe en el
# Prometheus, Tempo y Loki de producción y no se puede retirar de forma
# selectiva: solo caduca con la retención.
#
# Ejemplos:
#   .\ramp-real.ps1                          # escalera completa 1, 5, 25, 50, 250
#   .\ramp-real.ps1 -Max 5                   # solo niveles 1 y 5
#   .\ramp-real.ps1 -Max 5 -SettleSeconds 150
#   .\ramp-real.ps1 -Niveles 100,150,200     # escalera explícita, sin repetir los niveles bajos
#   .\ramp-real.ps1 -Niveles "100,150,200"   # igual, citado cuando lo invoca otro shell
#
# Señales: el nivel de señales lo decide el entorno del que se invoca
# (SIGNALS_ENABLED o EMIT_TRACES/EMIT_LOGS; por defecto solo métricas).

param(
    # Nivel máximo de la escalera; 0 usa la escalera completa 1, 5, 25, 50, 250.
    [int]$Max = 0,
    # Escalera explícita de niveles, por ejemplo 100,150,200. Tiene prioridad
    # sobre -Max y evita repetir los niveles bajos en cada pasada.
    # Se recibe como TEXTO a propósito: `pwsh -File` entrega un solo argumento y
    # el binding a [int[]] lo convertía en un número con separadores de miles
    # (100,150,200 -> 100150200), que llegó a pedir 20 030 040 réplicas.
    [string]$Niveles = "",
    # Segundos de estabilización tras cada escalado.
    [int]$SettleSeconds = 300,
    # URL del Prometheus de producción (host, puerto 9090).
    [string]$PrometheusUrl = "http://localhost:9090",
    # Archivo compose del generador contra el stack real.
    [string]$ComposeFile = (Join-Path $PSScriptRoot "compose.real.yml"),
    # Contenedor del collector de producción.
    [string]$CollectorContainer = "otel-collector"
)

$ErrorActionPreference = "Stop"

# La escalera resuelta NO puede llamarse $niveles: colisiona (sin distinción
# de mayúsculas) con el parámetro [string]$Niveles, y la restricción de tipo
# del parámetro convertía el array resuelto en UN ÚNICO TEXTO ("1 5 25 50 250");
# foreach iteraba entonces una sola vez con toda la cadena y [math]::Min
# fallaba al convertirla (MethodArgumentConversionInvalidCastArgument, línea
# 188, reproducido con -Max 5). Se usa $escalera: siempre [int[]], ordenada y
# sin duplicados, por las tres rutas.
$escalera = @()
if ($Niveles.Trim().Length -gt 0) {
    # Se divide y se valida a mano: ver el comentario del parámetro.
    $lista = @()
    foreach ($parte in ($Niveles -split ',')) {
        $texto = $parte.Trim()
        if ($texto -eq "") { continue }
        $valor = 0
        if (-not [int]::TryParse($texto, [ref]$valor)) {
            Write-Host ("ERROR: valor no numérico en -Niveles: '{0}'" -f $texto)
            exit 2
        }
        if ($valor -lt 1 -or $valor -gt 2000) {
            Write-Host ("ERROR: nivel fuera del rango permitido (1..2000): {0}" -f $valor)
            exit 2
        }
        $lista += $valor
    }
    if ($lista.Count -eq 0) {
        Write-Host "ERROR: -Niveles no contiene ningún nivel válido."
        exit 2
    }
    $escalera = [int[]]@($lista | Sort-Object -Unique)
} elseif ($Max -gt 0) {
    # Escalera base recortada al máximo; -Max se añade al final si no está en
    # la escalera base (p. ej. -Max 10 -> 1, 5, 10). @() alrededor del pipeline
    # para que un único nivel no quede como escalar.
    $escalera = @(@(1, 5, 25, 50, 250) | Where-Object { $_ -le $Max })
    if ($escalera.Count -eq 0 -or $escalera[-1] -lt $Max) { $escalera += $Max }
    $escalera = [int[]]@($escalera | Sort-Object -Unique)
} else {
    $escalera = [int[]]@(1, 5, 25, 50, 250)
}

# Cinturón de seguridad: si algo no cuadra, aborta ANTES de llamar a docker.
if ($escalera.Count -eq 0) {
    Write-Host "ERROR: no se resolvió ninguna escalera de niveles."
    exit 2
}
foreach ($n in $escalera) {
    if ($n -lt 1 -or $n -gt 2000) {
        Write-Host ("ERROR: nivel fuera del rango permitido (1..2000) tras resolver la escalera: {0}" -f $n)
        exit 2
    }
}

# Umbrales de aceptación. La memoria se juzga sobre el cgroup: mediana de 5
# muestras contra el 90 % del límite DEL CONTENEDOR, que se lee de docker stats
# en cada medición y no se fija aquí. Si cambia mem_limit en compose.yml, el
# criterio acompaña solo. CPU en
# núcleos. El resto: pérdida material (ver UMBRAL_PERDIDA_*), cero
# rechazos, cero fallos, uptime monótono y sin OOM kill.
$PORCENTAJE_MEMORIA = 90.0
# 88 % de la cuota de CPU del collector (0.5 en minimum y recommended).
$UMBRAL_CPU = 0.44
# La pérdida solo falla cuando es MATERIAL frente al volumen de entrada de la
# misma ventana: se exige superar el MAYOR entre el umbral absoluto (100
# ítems) y el relativo (0,1 % de la entrada de la ventana). Medido: 51 ítems
# sobre >850 000 de entrada no son material (dieron falsos FALLA en niveles
# 100 y 150); pérdidas reales de 238 375 y 1 359 708 sobre volúmenes
# comparables sí fallan.
$UMBRAL_PERDIDA_ABSOLUTA = 100.0
$UMBRAL_PERDIDA_RELATIVO = 0.001
$UMBRAL_RECHAZADOS = 1.0
$UMBRAL_FALLOS = 1.0

function Get-PromValor {
    # Ejecuta una consulta instantánea contra el Prometheus real y devuelve
    # el primer valor, o $null si no hay series (se reporta N/D, no fallo).
    param([string]$Consulta)
    $url = "$PrometheusUrl/api/v1/query?query=" + [uri]::EscapeDataString($Consulta)
    try {
        $respuesta = Invoke-RestMethod -Uri $url -TimeoutSec 30
    } catch {
        Write-Host ("AVISO: la consulta contra Prometheus falló: {0}" -f $Consulta)
        return $null
    }
    if ($respuesta.status -ne "success" -or @($respuesta.data.result).Count -eq 0) {
        return $null
    }
    return [double]$respuesta.data.result[0].value[1]
}

function Format-Valor {
    param($Valor, [string]$Formato)
    if ($null -eq $Valor) { return "N/D" }
    return ("{0:$Formato}" -f $Valor)
}

function Get-CgroupCollector {
    # Memoria del collector según docker stats (cgroup del contenedor):
    # uso en MiB, límite en MiB y porcentaje. Es la medida autoritativa.
    $salida = docker stats --no-stream --format "{{.MemUsage}}|{{.MemPerc}}|{{.CPUPerc}}" $CollectorContainer
    if (-not $salida) { return $null }
    $campos = ($salida -split "\|")
    # MemUsage llega como "153.7MiB / 256MiB"; MemPerc como "60.04%".
    $partes = ($campos[0] -split "/")
    $uso = [double]($partes[0].Trim() -replace "[A-Za-z]+$", "")
    $limite = [double]($partes[1].Trim() -replace "[A-Za-z]+$", "")
    $porcentaje = [double]($campos[1].Trim() -replace "%", "")
    return @{
        UsoMib = $uso
        LimiteMib = $limite
        Porcentaje = $porcentaje
        CpuPerc = $campos[2].Trim()
    }
}

function Get-EstadoCollector {
    # OOMKilled y RestartCount del collector de producción.
    $bruto = docker inspect $CollectorContainer --format "{{.State.OOMKilled}} {{.RestartCount}}"
    $partes = $bruto -split "\s+"
    return @{
        OOMKilled = [bool]::Parse($partes[0])
        RestartCount = [int]$partes[1]
    }
}

function Get-ResumenMemoria {
    # Pura: recibe las muestras del cgroup (hashtables de Get-CgroupCollector)
    # y devuelve la MEDIANA con su límite, más mínimo, máximo y nº de
    # muestras. La mediana manda: el GC de Go hace oscilar el uso y una sola
    # lectura contra el 90 % daba veredictos que dependían del instante.
    param([object[]]$Muestras)
    $limpias = @($Muestras | Where-Object { $null -ne $_ })
    if ($limpias.Count -eq 0) { return $null }
    $ordenadas = @($limpias | Sort-Object { [double]$_.UsoMib })
    $mediana = $ordenadas[[int][math]::Floor(($ordenadas.Count - 1) / 2)]
    $usos = @($limpias | ForEach-Object { [double]$_.UsoMib })
    $minimo = ($usos | Measure-Object -Minimum).Minimum
    $maximo = ($usos | Measure-Object -Maximum).Maximum
    return [pscustomobject]@{
        UsoMib    = [double]$mediana.UsoMib
        LimiteMib = [double]$mediana.LimiteMib
        MinMib    = [double]$minimo
        MaxMib    = [double]$maximo
        Muestras  = $limpias.Count
    }
}

function Get-FallosVeredicto {
    # Decision PURA del veredicto: recibe los valores ya medidos y devuelve la
    # lista de motivos de fallo (Motivos) más avisos informativos que no
    # cambian el veredicto (Avisos). No llama a Docker ni a Prometheus: así el
    # criterio se fija con tests/verify-ramp-verdict.ps1 (dentro de loadtest), que
    # carga esta definición con el parser de PowerShell y la ejecuta sin
    # arrancar el arnés. Los umbrales se leen de las constantes del script.
    param(
        # Memoria: mediana de las muestras del cgroup (Get-ResumenMemoria).
        [Nullable[double]]$MemoriaUsoMib = $null,
        [Nullable[double]]$MemoriaLimiteMib = $null,
        [Nullable[double]]$MemoriaMinMib = $null,
        [Nullable[double]]$MemoriaMaxMib = $null,
        [int]$MuestrasMemoria = 0,
        [Nullable[double]]$CpuNucleos = $null,
        # Cuota de CPU del contenedor; el umbral escala con ella (88 % de la cuota).
        [double]$CuotaCpu = 0.5,
        [Nullable[double]]$Perdida = $null,
        # Volumen de entrada de la misma ventana de 5m que la pérdida.
        [Nullable[double]]$EntradaVentana = $null,
        [Nullable[double]]$Rechazados = $null,
        [Nullable[double]]$FallosRecepcion = $null,
        [Nullable[double]]$Uptime = $null,
        [Nullable[double]]$UptimeAnterior = $null,
        [bool]$OOMKilled = $false,
        [int]$RestartCount = 0,
        [int]$RestartCountBase = 0,
        [bool]$StatsDisponibles = $true,
        [string]$ContenedorMemoria = "collector"
    )

    $motivos = @()
    $avisos = @()

    # Memoria: solo el cgroup, juzgada por la MEDIANA contra el 90 % del
    # límite. El resto de criterios no cambia.
    if (-not $StatsDisponibles) {
        $motivos += "docker stats sin datos para $ContenedorMemoria"
    } elseif ($null -ne $MemoriaUsoMib -and $null -ne $MemoriaLimiteMib -and $MemoriaLimiteMib -gt 0) {
        $porcentajeMem = $MemoriaUsoMib / $MemoriaLimiteMib * 100.0
        if ($porcentajeMem -ge $PORCENTAJE_MEMORIA) {
            $motivos += ("memoria cgroup mediana {0:N1} MiB ({1:N1} %) >= {2} % del límite" -f $MemoriaUsoMib, $porcentajeMem, $PORCENTAJE_MEMORIA)
        }
    }

    # CPU en núcleos, umbral sin cambios.
    $umbralCpu = $UMBRAL_CPU * ($CuotaCpu / 0.5)
    if ($null -ne $CpuNucleos -and $CpuNucleos -ge $umbralCpu) {
        $motivos += ("CPU {0:N4} núcleos >= {1}" -f $CpuNucleos, $umbralCpu)
    }

    # Pérdida MATERIAL: falla solo si supera el mayor entre el umbral absoluto
    # y el relativo al volumen de entrada de la misma ventana.
    if ($null -ne $Perdida) {
        $umbralEfectivo = $UMBRAL_PERDIDA_ABSOLUTA
        if ($null -ne $EntradaVentana) {
            $relativo = $UMBRAL_PERDIDA_RELATIVO * $EntradaVentana
            if ($relativo -gt $umbralEfectivo) { $umbralEfectivo = $relativo }
        }
        $textoEntrada = "N/D"
        if ($null -ne $EntradaVentana) { $textoEntrada = "{0:N0}" -f $EntradaVentana }
        if ($Perdida -gt $umbralEfectivo) {
            $motivos += ("pérdida {0:N0} > umbral material {1:N0} (entrada {2})" -f $Perdida, $umbralEfectivo, $textoEntrada)
        } elseif ($Perdida -ne 0) {
            # No material pero no cero: se reporta, no se silencia.
            $avisos += ("pérdida no material ({0:N0} de {1}, por debajo del umbral {2:N0})" -f $Perdida, $textoEntrada, $umbralEfectivo)
        }
    }

    # Rechazados por señal: spans + puntos métricos + registros de log.
    if ($null -ne $Rechazados -and $Rechazados -ge $UMBRAL_RECHAZADOS) {
        $motivos += ("rechazados {0:N2} != 0" -f $Rechazados)
    }
    # Fallos de recepción por señal (entre el cliente y el collector).
    if ($null -ne $FallosRecepcion -and $FallosRecepcion -ge $UMBRAL_FALLOS) {
        $motivos += ("fallos de recepción {0:N2} != 0" -f $FallosRecepcion)
    }
    if ($null -ne $Uptime -and $null -ne $UptimeAnterior -and $UptimeAnterior -ge 0 -and $Uptime -lt $UptimeAnterior) {
        $motivos += ("uptime se reinició: {0:N0} < {1:N0}" -f $Uptime, $UptimeAnterior)
    }
    if ($OOMKilled) {
        $motivos += "collector con OOMKilled=true"
    }
    if ($RestartCount -gt $RestartCountBase) {
        $motivos += ("el collector se reinició: RestartCount {0} > {1}" -f $RestartCount, $RestartCountBase)
    }

    # Oscilación de memoria visible solo cuando el veredicto es PASA.
    if ($motivos.Count -eq 0 -and $MuestrasMemoria -gt 0 -and $null -ne $MemoriaMinMib -and $null -ne $MemoriaMaxMib) {
        $avisos += ("memoria cgroup: mediana {0:N1} MiB, mínimo {1:N1}, máximo {2:N1} en {3} muestras" -f $MemoriaUsoMib, $MemoriaMinMib, $MemoriaMaxMib, $MuestrasMemoria)
    }

    return [pscustomobject]@{
        Motivos = @($motivos)
        Avisos  = @($avisos)
    }
}

Write-Host "=== Rampa de carga contra el stack REAL (collector de produccion) ==="
Write-Host ("Prometheus: {0}   Compose: {1}" -f $PrometheusUrl, $ComposeFile)
Write-Host ("Niveles: {0}   Estabilización: {1}s por nivel" -f ($escalera -join ", "), $SettleSeconds)
Write-Host "Criterio de memoria: cgroup de docker stats, mediana de 5 muestras (< 90 % del límite del contenedor, leído de docker stats); el RSS solo se reporta."
Write-Host "Criterio de pérdida: material (> max(100 ítems, 0,1 % de la entrada de la ventana)); la no material se reporta como aviso."

try {
    $ping = Invoke-RestMethod -Uri "$PrometheusUrl/api/v1/query?query=up" -TimeoutSec 15
    Write-Host ("Prometheus responde (status: {0})." -f $ping.status)
} catch {
    Write-Host "ERROR: no se puede consultar el Prometheus de producción en $PrometheusUrl"
    exit 2
}

$estado = Get-EstadoCollector
if ($estado.OOMKilled) {
    Write-Host "ERROR: el collector ya arrancó con OOMKilled=true; no se empieza la rampa."
    exit 2
}
$reinicioBase = $estado.RestartCount

$encabezado = "{0,-6} {1,-11} {2,-9} {3,-9} {4,-9} {5,-9} {6,-9} {7,-11} {8,-9} {9,-8} {10,-8} {11,-9} {12,-5}"
Write-Host ""
Write-Host ($encabezado -f "Nivel", "Mem_cgroup", "Mem_%", "CPU_%", "CPU_1m", "RSS_MiB", "Perd_5m", "Entr_5m", "Rech_5m", "Fallo_5m", "Uptime_s", "OOMK/R", "Res")
Write-Host ("-" * 125)

$uptimeAnterior = -1.0

foreach ($n in $escalera) {
    # 5 instancias lógicas por réplica: nivel 250 = 50 réplicas x 5 instancias.
    $instancias = [math]::Min(5, $n)
    $replicas = [math]::Max(1, [math]::Ceiling($n / 5))
    Write-Host ""
    Write-Host (">>> Nivel {0} : {1} réplicas x SIMULATED_INSTANCES={2}..." -f $n, $replicas, $instancias)
    $env:SIMULATED_INSTANCES = "$instancias"
    # --env-file ../.env: la interpolación de OTEL_EXPORTER_OTLP_HEADERS (token
    # de la entrada OTLP) vive en monitoring/.env; relativo a loadtest/.
    docker compose --env-file (Join-Path $PSScriptRoot "..\.env") -f $ComposeFile up -d --scale "loadgen=$replicas"
    if ($LASTEXITCODE -ne 0) {
        Write-Host "ERROR: docker compose falló al escalar al nivel $n."
        exit 2
    }
    Write-Host ("Estabilizando {0} segundos..." -f $SettleSeconds)
    Start-Sleep -Seconds $SettleSeconds

    # Memoria por MEDIANA: el uso del cgroup oscila con el GC de Go; una sola
    # muestra contra el 90 % daba veredictos que dependían del instante. Se
    # toman 5 muestras separadas ~5 s al final de la estabilización.
    Write-Host ("Memoria: tomando 5 muestras del cgroup (5 s entre muestras)...")
    $muestrasMem = @()
    for ($i = 0; $i -lt 5; $i++) {
        $muestra = Get-CgroupCollector
        if ($null -ne $muestra) { $muestrasMem += $muestra }
        if ($i -lt 4) { Start-Sleep -Seconds 5 }
    }
    $resumenMem = Get-ResumenMemoria -Muestras $muestrasMem
    # La tabla muestra la mediana; el porcentaje se recalcula sobre ella.
    $cgroup = $null
    if ($null -ne $resumenMem) {
        $cgroup = @{
            UsoMib     = $resumenMem.UsoMib
            LimiteMib  = $resumenMem.LimiteMib
            Porcentaje = $resumenMem.UsoMib / $resumenMem.LimiteMib * 100.0
            CpuPerc    = $muestrasMem[-1].CpuPerc
        }
    }
    $rssBytes = Get-PromValor "max(otelcol_process_memory_rss)"
    # CPU en núcleos: contador propio del collector (sin sufijo _total en 0.164).
    $cpu = Get-PromValor "max(rate(otelcol_process_cpu_seconds[1m]))"
    # Cuota real del contenedor: el umbral de CPU escala con ella (88 %).
    $nano = docker inspect $CollectorContainer --format '{{.HostConfig.NanoCpus}}' 2>$null
    $cuota = if ($nano -and [double]$nano -gt 0) { [double]$nano / 1e9 } else { 0.5 }
    # Pérdida: ítems que entran menos los que salen en la ventana de 5m.
    $perdida = Get-PromValor "sum(increase(otelcol_processor_incoming_items[5m])) - sum(increase(otelcol_processor_outgoing_items[5m]))"
    # Volumen de entrada de la MISMA ventana: materialidad de la pérdida.
    $entrada = Get-PromValor "sum(increase(otelcol_processor_incoming_items[5m]))"
    # Rechazados por señal: spans + puntos métricos + registros de log.
    # Cada señal se suma con `or vector(0)`: las familias refused/failed se
    # registran perezosamente (nacen con el primer descarte de ESA señal), y sin
    # esto una familia inexistente vaciaba la suma entera y daba N/D aunque
    # hubiera rechazos reales en otra señal.
    $rechazados = Get-PromValor "(sum(increase(otelcol_receiver_refused_spans[5m])) or vector(0)) + (sum(increase(otelcol_receiver_refused_metric_points[5m])) or vector(0)) + (sum(increase(otelcol_receiver_refused_log_records[5m])) or vector(0))"
    # Fallos de recepción por señal (entre el cliente y el collector).
    $fallos = Get-PromValor "(sum(increase(otelcol_receiver_failed_spans[5m])) or vector(0)) + (sum(increase(otelcol_receiver_failed_metric_points[5m])) or vector(0)) + (sum(increase(otelcol_receiver_failed_log_records[5m])) or vector(0))"
    $uptime = Get-PromValor "max(otelcol_process_uptime)"

    $estado = Get-EstadoCollector
    $rssMib = if ($null -eq $rssBytes) { $null } else { $rssBytes / 1MB }

    # Veredicto contra los umbrales: la decisión es la función PURA
    # Get-FallosVeredicto, fijada por tests/verify-ramp-verdict.ps1 (dentro de loadtest).
    $memUso = $null; $memLimite = $null; $memMin = $null; $memMax = $null; $memMuestras = 0
    if ($null -ne $resumenMem) {
        $memUso = $resumenMem.UsoMib
        $memLimite = $resumenMem.LimiteMib
        $memMin = $resumenMem.MinMib
        $memMax = $resumenMem.MaxMib
        $memMuestras = $resumenMem.Muestras
    }
    $paramVeredicto = @{
        MemoriaUsoMib     = $memUso
        MemoriaLimiteMib  = $memLimite
        MemoriaMinMib     = $memMin
        MemoriaMaxMib     = $memMax
        MuestrasMemoria   = $memMuestras
        CpuNucleos        = $cpu
        CuotaCpu          = $cuota
        Perdida           = $perdida
        EntradaVentana    = $entrada
        Rechazados        = $rechazados
        FallosRecepcion   = $fallos
        Uptime            = $uptime
        UptimeAnterior    = $uptimeAnterior
        OOMKilled         = $estado.OOMKilled
        RestartCount      = $estado.RestartCount
        RestartCountBase  = $reinicioBase
        StatsDisponibles  = ($null -ne $cgroup)
        ContenedorMemoria = $CollectorContainer
    }
    $veredictoData = Get-FallosVeredicto @paramVeredicto
    $fallosVeredicto = @($veredictoData.Motivos)
    $veredicto = if ($fallosVeredicto.Count -gt 0) { "FALLA" } else { "PASA" }
    $celdaMem = if ($null -ne $cgroup) { "{0:N1}/{1:N0}MiB" -f $cgroup.UsoMib, $cgroup.LimiteMib } else { "N/D" }
    $celdaMemPct = if ($null -ne $cgroup) { "{0:N1}" -f $cgroup.Porcentaje } else { "N/D" }
    $celdaCpuPerc = if ($null -ne $cgroup) { $cgroup.CpuPerc } else { "N/D" }
    $celdas = @(
        $n,
        $celdaMem,
        $celdaMemPct,
        $celdaCpuPerc,
        (Format-Valor $cpu "N4"),
        (Format-Valor $rssMib "N1"),
        (Format-Valor $perdida "N2"),
        (Format-Valor $entrada "N0"),
        (Format-Valor $rechazados "N2"),
        (Format-Valor $fallos "N2"),
        (Format-Valor $uptime "N0"),
        ("{0}/{1}" -f $estado.OOMKilled, $estado.RestartCount),
        $veredicto
    )
    Write-Host ($encabezado -f $celdas)

    if ($fallosVeredicto.Count -gt 0) {
        foreach ($f in $fallosVeredicto) { Write-Host ("    * {0}" -f $f) }
    }
    foreach ($a in @($veredictoData.Avisos)) { Write-Host ("    · {0}" -f $a) }
    if ($null -eq $cpu) { Write-Host "    * otelcol_process_cpu_seconds sin datos" }
    if ($null -eq $rssMib) { Write-Host "    * otelcol_process_memory_rss sin datos (informativo)" }

    $uptimeAnterior = $uptime
}

Write-Host ""
Write-Host "=== Rampa terminada ==="
Write-Host "Para bajar el generador (el stack real queda intacto): docker compose --env-file ../.env -f compose.real.yml down"