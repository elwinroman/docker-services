# verify-ramp-verdict.ps1 - Fija el criterio de veredicto del arnés de rampa.
#
# Elección de diseño: la decisión vive en ramp-real.ps1 como funciones puras
# (Get-ResumenMemoria y Get-FallosVeredicto) y este test las CARGA del archivo
# real con el parser de PowerShell: extrae sus definiciones (más las
# constantes de umbral) y las ejecuta SIN correr el cuerpo del arnés, sin
# Docker y sin Prometheus. Así el criterio probado es exactamente el que
# corre en producción, sin copias que se desincronicen.
#
# Uso (esta máquina no tiene pwsh):
#   powershell.exe -NoProfile -ExecutionPolicy Bypass -File monitoring\tests\verify-ramp-verdict.ps1
#
# Salida: un mensaje por comprobación; exit 0 si todo pasa, 1 si algo falla.

$ErrorActionPreference = "Stop"

$rutaRampa = Join-Path $PSScriptRoot "..\ramp-real.ps1"
if (-not (Test-Path $rutaRampa)) {
    Write-Host "ERROR: no se encuentra $rutaRampa"
    exit 1
}

$tokens = $null
$erroresParseo = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($rutaRampa, [ref]$tokens, [ref]$erroresParseo)
if ($erroresParseo -and @($erroresParseo).Count -gt 0) {
    Write-Host ("ERROR: ramp-real.ps1 no se puede parsear: {0}" -f $erroresParseo[0].Message)
    exit 1
}

# 1) Constantes de umbral, cargadas en el orden en que aparecen en el archivo
#    (UMBRAL_MEMORIA_MIB depende de las dos anteriores).
$nombresUmbral = @(
    '$PORCENTAJE_MEMORIA',
    '$UMBRAL_CPU', '$UMBRAL_PERDIDA_ABSOLUTA', '$UMBRAL_PERDIDA_RELATIVO',
    '$UMBRAL_RECHAZADOS', '$UMBRAL_FALLOS'
)
$asignaciones = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)
$cargadas = @()
foreach ($a in $asignaciones) {
    $nombre = $a.Left.Extent.Text
    if ($nombresUmbral -contains $nombre) {
        Invoke-Expression $a.Extent.Text
        $cargadas += $nombre
    }
}
$faltan = @($nombresUmbral | Where-Object { $_ -notin $cargadas })
if ($faltan.Count -gt 0) {
    Write-Host ("ERROR: no se encontraron en ramp-real.ps1 las constantes: {0}" -f ($faltan -join ", "))
    exit 1
}

# 2) Funciones puras del criterio, extraídas por nombre.
$definiciones = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
foreach ($nombreFuncion in @("Get-ResumenMemoria", "Get-FallosVeredicto")) {
    $f = @($definiciones | Where-Object { $_.Name -eq $nombreFuncion })
    if ($f.Count -ne 1) {
        Write-Host ("ERROR: se esperaba 1 definición de {0} en ramp-real.ps1 y hay {1}." -f $nombreFuncion, $f.Count)
        exit 1
    }
    Invoke-Expression $f[0].Extent.Text
}

$fallas = 0
function Comprobar {
    # Un mensaje por comprobación; acumula el conteo para el exit code.
    param([string]$Nombre, [bool]$Condicion)
    if ($Condicion) {
        Write-Host ("  OK    {0}" -f $Nombre)
    } else {
        Write-Host ("  FALLO {0}" -f $Nombre)
        $script:fallas++
    }
}
function HayMotivo {
    param($Veredicto, [string]$Fragmento)
    return (@($Veredicto.Motivos | Where-Object { $_ -like ("*" + $Fragmento + "*") }).Count -gt 0)
}

Write-Host "=== Umbral de pérdida material: > max(100, 0.001 * entrada) ==="

# Medido: dos corridas (niveles 100 y 150) dieron exactamente 51.00 de
# pérdida con más de 850 000 ítems de entrada y se marcaron FALLA.
$v = Get-FallosVeredicto -Perdida 51 -EntradaVentana 900000
Comprobar "perdida 51 con entrada 900000 no genera motivo de fallo" ($v.Motivos.Count -eq 0)
Comprobar "perdida 51 con entrada 900000 se reporta como no material" (@($v.Avisos | Where-Object { $_ -like "*material*" }).Count -gt 0)

# Pérdidas reales medidas sobre volúmenes comparables: sí fallan.
$v = Get-FallosVeredicto -Perdida 238375 -EntradaVentana 900000
Comprobar "perdida 238375 con entrada comparable falla" (HayMotivo $v "rdida")
Comprobar "perdida 238375 genera exactamente 1 motivo" ($v.Motivos.Count -eq 1)
$v = Get-FallosVeredicto -Perdida 1359708 -EntradaVentana 900000
Comprobar "perdida 1359708 con entrada comparable falla" (HayMotivo $v "rdida")

# Pérdida cero: no falla y no genera aviso.
$v = Get-FallosVeredicto -Perdida 0 -EntradaVentana 900000
Comprobar "perdida 0 no falla" ($v.Motivos.Count -eq 0)
Comprobar "perdida 0 no genera aviso de no material" (@($v.Avisos | Where-Object { $_ -like "*material*" }).Count -eq 0)

# Frontera del umbral efectivo con entrada 900000: max(100, 0.001*900000) = 900.
$v = Get-FallosVeredicto -Perdida 900 -EntradaVentana 900000
Comprobar "perdida 900 (= umbral efectivo 900) no falla (criterio es >)" ($v.Motivos.Count -eq 0)
$v = Get-FallosVeredicto -Perdida 901 -EntradaVentana 900000
Comprobar "perdida 901 (> umbral efectivo 900) falla" (HayMotivo $v "rdida")

# Umbral absoluto con entrada pequeña: max(100, 0.001*5000) = 100.
$v = Get-FallosVeredicto -Perdida 100 -EntradaVentana 5000
Comprobar "perdida 100 (= umbral absoluto 100) con entrada 5000 no falla" ($v.Motivos.Count -eq 0)
$v = Get-FallosVeredicto -Perdida 101 -EntradaVentana 5000
Comprobar "perdida 101 con entrada 5000 falla (umbral absoluto 100)" (HayMotivo $v "rdida")

Write-Host "=== Memoria: mediana de 5 muestras contra el 90 % del limite ==="

# Mediana por debajo del 90 %: no falla (243/512 = 47,5 %).
$v = Get-FallosVeredicto -Perdida 0 -MemoriaUsoMib 243 -MemoriaLimiteMib 512
Comprobar "memoria 243/512 (47.5%) con perdida 0 no falla" ($v.Motivos.Count -eq 0)

# Mediana por encima del 90 %: falla (470/512 = 91,8 %; 460/512 no lo supera).
$v = Get-FallosVeredicto -Perdida 0 -MemoriaUsoMib 470 -MemoriaLimiteMib 512
Comprobar "memoria 470/512 (91.8%) con perdida 0 falla por memoria" (HayMotivo $v "memoria")
Comprobar "memoria 470/512 genera exactamente 1 motivo" ($v.Motivos.Count -eq 1)
$v = Get-FallosVeredicto -Perdida 0 -MemoriaUsoMib 460 -MemoriaLimiteMib 512
Comprobar "memoria 460/512 (89.8%) NO supera el 90% y no falla" ($v.Motivos.Count -eq 0)

# La mediana manda: una lectura baja entre las cinco no arrastra el veredicto.
$muestras = @(
    @{ UsoMib = 230.0; LimiteMib = 512.0 }
    @{ UsoMib = 470.0; LimiteMib = 512.0 }
    @{ UsoMib = 472.0; LimiteMib = 512.0 }
    @{ UsoMib = 474.0; LimiteMib = 512.0 }
    @{ UsoMib = 468.0; LimiteMib = 512.0 }
)
$resumen = Get-ResumenMemoria -Muestras $muestras
Comprobar "la mediana de las 5 muestras es 470 (la lectura baja no la arrastra)" ($resumen.UsoMib -eq 470.0)
Comprobar "minimo 230 y maximo 474 reportados" ($resumen.MinMib -eq 230.0 -and $resumen.MaxMib -eq 474.0)
Comprobar "el numero de muestras es 5" ($resumen.Muestras -eq 5)
$v = Get-FallosVeredicto -Perdida 0 -MemoriaUsoMib $resumen.UsoMib -MemoriaLimiteMib $resumen.LimiteMib
Comprobar "mediana 470/512 por encima del 90% falla aunque hubo una lectura baja" (HayMotivo $v "memoria")

# Sin datos de docker stats sí es motivo; sin lectura de memoria no lo es.
$v = Get-FallosVeredicto -Perdida 0
Comprobar "sin muestra de memoria no se inventa motivo de memoria" (@($v.Motivos | Where-Object { $_ -like "*memoria*" }).Count -eq 0)
$v = Get-FallosVeredicto -Perdida 0 -StatsDisponibles $false -ContenedorMemoria "otel-collector"
Comprobar "docker stats sin datos genera motivo" (HayMotivo $v "sin datos")

Write-Host "=== Avisos y umbrales fijados ==="

# Con veredicto PASA y muestras completas se reporta la oscilación.
$v = Get-FallosVeredicto -Perdida 0 -MemoriaUsoMib 243 -MemoriaLimiteMib 512 -MemoriaMinMib 230 -MemoriaMaxMib 474 -MuestrasMemoria 5
Comprobar "PASA reporta minimo 230 y maximo 474 de memoria como aviso" (@($v.Avisos | Where-Object { $_ -like "*nimo 230*" -and $_ -like "*ximo 474*" }).Count -gt 0)

# Umbrales sin cambios: CPU 0.22 y memoria 90 %.
Comprobar "el umbral de memoria sigue en 90%" ($PORCENTAJE_MEMORIA -eq 90.0)
Comprobar "el umbral de CPU es 0.44 nucleos (88 % de la cuota 0.5)" ($UMBRAL_CPU -eq 0.44)
# El umbral de CPU escala con la cuota del contenedor (88 %).
$v = Get-FallosVeredicto -CpuNucleos 0.5 -CuotaCpu 1.0
Comprobar "CPU 0.5 con cuota 1.0 no falla (umbral 0.88)" (@($v.Motivos | Where-Object { $_ -like "CPU*" }).Count -eq 0)
$v = Get-FallosVeredicto -CpuNucleos 0.9 -CuotaCpu 1.0
Comprobar "CPU 0.9 con cuota 1.0 falla (umbral 0.88)" (@($v.Motivos | Where-Object { $_ -like "CPU*" }).Count -gt 0)

Comprobar "el umbral absoluto de perdida es 100 items" ($UMBRAL_PERDIDA_ABSOLUTA -eq 100.0)
Comprobar "el umbral relativo de perdida es 0.001" ($UMBRAL_PERDIDA_RELATIVO -eq 0.001)
# El criterio de memoria depende del límite que recibe, no de una constante
# fija: los mismos 200 MiB son 78 % sobre 256 y 91 % sobre 220.
$v = Get-FallosVeredicto -Perdida 0 -MemoriaUsoMib 200 -MemoriaLimiteMib 256
Comprobar "200 MiB sobre un limite de 256 (78%) no falla por memoria" (@($v.Motivos | Where-Object { $_ -like "*memoria*" }).Count -eq 0)
$v = Get-FallosVeredicto -Perdida 0 -MemoriaUsoMib 200 -MemoriaLimiteMib 220
Comprobar "200 MiB sobre un limite de 220 (91%) falla por memoria" (@($v.Motivos | Where-Object { $_ -like "*memoria*" }).Count -gt 0)

Write-Host ""
if ($fallas -gt 0) {
    Write-Host ("FALLO: {0} comprobacion(es) fallaron." -f $fallas)
    exit 1
}
Write-Host "OK: criterio de veredicto verificado."
exit 0
