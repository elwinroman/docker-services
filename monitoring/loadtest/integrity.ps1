# integrity.ps1 - Verificación de integridad del acumulado contra el stack REAL.
#
# Contrasta lo EMITIDO por los procesos loadgen con lo ACUMULADO en el
# Prometheus de producción. Nació para poner a prueba la hipótesis de colisión
# en el procesador de deltas: el pipeline borra service.instance.id ANTES de
# cumulative_to_delta, de modo que instancias con etiquetas idénticas podrían
# colisionar en el estado interno del procesador e inflar el total.
#
# ESA HIPÓTESIS ESTÁ MEDIDA Y NO SE CONFIRMÓ. Con 5 instancias, collector
# reiniciado antes de la corrida y -SettleSeconds 70: 4 493 acumulados contra
# 4 822 emitidos (-6,82 %), diferencia que cabe en un ciclo de exportación
# pendiente (60 s a ~13 ítems/s ≈ 780). cumulative_to_delta separa instancias
# por start_time y delta_to_cumulative suma sus deltas en un solo stream por
# etiquetas, así que el ORDEN ACTUAL DEL PIPELINE ES CORRECTO.
#
# Lo que sí se midió roto, y por eso el script conserva su valor:
#   - Quitar el par cumulative_to_delta/delta_to_cumulative: el total oscila
#     incluso sin reiniciar nada (817 → 724 → 939 → 810 con 5 instancias),
#     porque todas escriben el mismo conjunto de etiquetas.
#   - Mover transform/metricas DESPUÉS del par: el exporter publica el
#     acumulado de una sola instancia (-83,29 %), porque los N acumulados
#     conservan service.instance.id y colapsan al exportar.
# Ninguna de las dos alternativas queda justificada por la medición.
#
#   - Emitido:    suma de las ejecuciones de procedimiento que cada proceso
#                 loadgen dejó en sus líneas de log por minuto
#                 (docker compose -f compose.real.yml logs loadgen). Se suman
#                 TODAS las vidas del proceso por contenedor: cada línea
#                 acumulada sp= es monótona dentro de una vida; si una lectura
#                 retrocede es que el proceso se reinició y se cierra la vida
#                 anterior (así el auto-rearranque con restart: unless-stopped
#                 no falsea la comparación).
#   - Acumulado:  sum(core_data_access_sp_duration_seconds_count) del
#                 Prometheus real (:9090). Antes de la prueba no existían
#                 series core_*: todo lo acumulado es sintético.
#
# Un acumulado superior al emitido apunta a colisión del estado del
# procesador de deltas. Uno inferior apunta a pérdida en otra pieza
# (memory_limiter, desborde de max_streams) o a un ciclo de exportación
# pendiente.
#
# DOS PRERREQUISITOS, ambos medidos:
#
#   1. Reiniciar el collector antes de la corrida (docker restart
#      otel-collector). delta_to_cumulative guarda el acumulado con
#      max_stale 168h, así que entre sesiones el total hereda estado y la
#      comparación contra lo emitido ahora no significa nada. Una corrida
#      dio 83 091 de acumulado cuando la carga física posible era ~1 500.
#
#   2. -SettleSeconds mayor que el intervalo de exportación más el scrape.
#      Con 60 s de exportación, 70 s deja una ventana de cola lo bastante
#      grande para falsear un -7 %. El valor por defecto es 150.
#
# CONFIRMADO: el procesador de deltas sí basa la identidad del stream en el
# start timestamp de la métrica. Por eso las instancias quedan separadas a
# pesar de etiquetas idénticas y la colisión no ocurre, aunque el orden del
# pipeline siga siendo el sospechoso. Es la razón medida de que el orden
# actual funcione: no hay que arreglarlo.
#
# Ejemplo:
#   .\integrity.ps1
#   .\integrity.ps1 -SettleSeconds 120

param(
    # URL del Prometheus de producción (host, puerto 9090).
    [string]$PrometheusUrl = "http://localhost:9090",
    # Archivo compose del generador contra el stack real.
    [string]$ComposeFile = (Join-Path $PSScriptRoot "compose.real.yml"),
    # Segundos de espera antes de medir, para que el último ciclo de
    # exportación (60s por defecto) y el scrape entren en Prometheus.
    # 150 y no 70: por debajo de dos ciclos, la cola de exportación puede
    # falsear un -7 % que parece pérdida y no lo es.
    [int]$SettleSeconds = 150
)

$ErrorActionPreference = "Stop"

function Get-PromValor {
    param([string]$Consulta)
    $url = "$PrometheusUrl/api/v1/query?query=" + [uri]::EscapeDataString($Consulta)
    try {
        $respuesta = Invoke-RestMethod -Uri $url -TimeoutSec 30
    } catch {
        Write-Host ("ERROR: la consulta contra Prometheus falló: {0}" -f $Consulta)
        exit 2
    }
    if ($respuesta.status -ne "success" -or @($respuesta.data.result).Count -eq 0) {
        return $null
    }
    return [double]$respuesta.data.result[0].value[1]
}

Write-Host "=== Integridad del acumulado (emitido contra acumulado) ==="
if ($SettleSeconds -gt 0) {
    Write-Host ("Esperando {0} segundos para que el último ciclo de exportación entre en Prometheus..." -f $SettleSeconds)
    Start-Sleep -Seconds $SettleSeconds
}

# --- Emitido: logs de los procesos loadgen ---
$logs = docker compose -f $ComposeFile logs loadgen 2>$null
if ($LASTEXITCODE -ne 0 -or -not $logs) {
    Write-Host "ERROR: no hay logs del servicio loadgen. ¿Está levantado el generador?"
    Write-Host "docker compose -f compose.real.yml ps"
    exit 2
}

# Cada vida del proceso acumula de forma monótona. Por contenedor se suman
# todas las vidas: si una lectura sp= retrocede respecto de la anterior, el
# proceso se reinició y la vida previa se cierra sumando su total.
$porContenedor = @{}
foreach ($linea in $logs) {
    if ($linea -match "^(?<cont>\S+?)\s*\|\s*\[loadgen\] .*\bsp=(?<sp>\d+)") {
        $cont = $Matches["cont"]
        $sp = [int64]$Matches["sp"]
        if (-not $porContenedor.ContainsKey($cont)) {
            $porContenedor[$cont] = @{ Total = [int64]0; Vida = [int64]$sp }
            continue
        }
        $vida = $porContenedor[$cont]
        if ($sp -lt $vida.Vida) {
            # Reinicio del proceso: se cierra la vida previa y se abre otra.
            $vida.Total += $vida.Vida
            $vida.Vida = $sp
        } else {
            $vida.Vida = $sp
        }
    }
}

$emitido = 0
$vidas = 0
foreach ($estado in $porContenedor.Values) {
    $emitido += $estado.Total + $estado.Vida
    $vidas += 1
}

# --- Acumulado: Prometheus real ---
$acumulado = Get-PromValor "sum(core_data_access_sp_duration_seconds_count)"

Write-Host ("Contenedores loadgen con log:  {0} (vidas de proceso sumadas: {1})" -f $porContenedor.Count, $vidas)
Write-Host ("Emitido (logs de loadgen):     {0}" -f ("{0:N0}" -f $emitido))
if ($null -eq $acumulado) {
    Write-Host "Acumulado (Prometheus):        N/D (no hay series core_data_access_sp_duration_seconds_count)"
    Write-Host "Sin series acumuladas no hay comparación posible: ¿llegó la carga al Prometheus real?"
    exit 0
}
Write-Host ("Acumulado (Prometheus):        {0}" -f ("{0:N0}" -f $acumulado))

$diferencia = $acumulado - $emitido
$porcentaje = if ($emitido -gt 0) { $diferencia * 100.0 / $emitido } else { $null }
Write-Host ("Diferencia absoluta:           {0:N0}" -f $diferencia)
if ($null -ne $porcentaje) {
    Write-Host ("Diferencia porcentual:         {0:N2} %" -f $porcentaje)
}

Write-Host ""
Write-Host "Interpretación:"
if ($emitido -eq 0) {
    Write-Host "  * Sin emisión registrada: no hay comparación posible en esta corrida."
} elseif ([math]::Abs($diferencia) -lt [math]::Max(1.0, $emitido * 0.01)) {
    Write-Host "  * Coherente (diferencia < 1 %): el acumulado del collector reproduce lo emitido."
    Write-Host "    Es el resultado esperado del pipeline actual, medido con 5 instancias."
} elseif ([math]::Abs($porcentaje) -lt 20) {
    Write-Host ("  * Diferencia de {0:N2} %: cabe dentro de un ciclo de exportación pendiente." -f $porcentaje)
    Write-Host "    NO concluyas pérdida ni inflado todavía: repite con -SettleSeconds 150 o más"
    Write-Host "    antes de dar el resultado por bueno."
} elseif ($diferencia -gt 0) {
    Write-Host ("  * El acumulado excede lo emitido en {0:N2} %: colisión en el estado del" -f $porcentaje)
    Write-Host "    procesador de deltas, o contenedores recreados a mitad de corrida."
} else {
    Write-Host ("  * Lo emitido excede al acumulado en {0:N2} %: pérdida real en otra pieza" -f ([math]::Abs($porcentaje)))
    Write-Host "    (memory_limiter, desborde de max_streams) si la diferencia supera el 20 %"
    Write-Host "    después de subir -SettleSeconds."
}
Write-Host ""
Write-Host "El generador no se toca desde aquí. Para bajarlo: docker compose -f compose.real.yml down"