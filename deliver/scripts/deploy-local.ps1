<#
.SYNOPSIS
  Despliega una versión de la app con docker compose y registra el deployment en Dynatrace.

.DESCRIPTION
  Etapas: 1 Build · 2 Despliegue · 3 Health check · 4 Retención · 5 Evento · 6 Log
  Consola: una línea de resumen por etapa. Detalle completo en deliver/logs/<fecha>-deploy-local.log
  ($env:DELIVER_VERBOSE = '1' para ver el detalle también en consola).

  Versión automática (por defecto): toma la versión que está corriendo (/health) o, si la app
  no responde, la mayor imagen funcionario-rag:<semver> local, y la incrementa según -Bump.
  Una versión es inmutable: si la imagen funcionario-rag:<Version> ya existe, no se reconstruye.
  Cada deploy exitoso se registra en deliver/.history (ignorado por Git) para poder hacer rollback.
  Retención: tras un deploy exitoso se conservan las -Keep imágenes más recientes (por defecto 3),
  nunca la versión desplegada ni la anterior, y se eliminan las imágenes sin nombre (<none>).

.EXAMPLE
  .\deliver\scripts\deploy-local.ps1                                  # 1.0.0 -> 1.0.1
  .\deliver\scripts\deploy-local.ps1 -Bump minor -Fault latencia      # 1.0.1 -> 1.1.0 con regresión
  .\deliver\scripts\deploy-local.ps1 -Rollback                        # vuelve a la versión anterior
  .\deliver\scripts\deploy-local.ps1 -Version 1.0.0                   # versión explícita
#>
param(
    [string] $Version,
    [ValidateSet('patch', 'minor', 'major')]
    [string] $Bump = 'patch',
    [switch] $Rollback,
    [string] $Stage = 'demo',
    [ValidateSet('none', 'latencia', 'timeout_vectorstore', 'error_llm', 'aleatorio')]
    [string] $Fault = 'none',
    [double] $FaultRate = 0.3,
    [int]    $Port = 8000,
    [switch] $Rebuild,
    [switch] $SkipEvent,
    [int]    $Keep = 3          # versiones de imagen que se conservan para rollback (mínimo 2)
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lib/logging.ps1"
Initialize-Log 'deploy-local' $PSBoundParameters
$repoRoot = Resolve-Path "$PSScriptRoot/../.."
$historyFile = Join-Path $repoRoot 'deliver/.history'
$semverRegex = '^v?(\d+)\.(\d+)\.(\d+)$'
$totalEtapas = 6

function ConvertTo-SemVer([string] $v) {
    if ($v -match $semverRegex) { return [version]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]) }
    return $null
}

function Get-RunningVersion {
    try {
        $h = Invoke-RestMethod -Uri "http://localhost:$Port/health" -TimeoutSec 3
        if (ConvertTo-SemVer $h.version) { return $h.version }
    } catch { }
    return $null
}

function Get-LatestImageVersion {
    $tags = docker images funcionario-rag --format '{{.Tag}}'
    $versions = @($tags | Where-Object { ConvertTo-SemVer $_ } | ForEach-Object { ConvertTo-SemVer $_ })
    if ($versions.Count -eq 0) { return $null }
    return ($versions | Sort-Object -Descending | Select-Object -First 1).ToString()
}

function Get-History {
    if (-not (Test-Path $historyFile)) { return @() }
    return @(Get-Content $historyFile | Where-Object { $_ -match $semverRegex })
}

function Remove-OldImages([string] $deployed) {
    # Devuelve @{ Kept = [...]; Removed = [...] }
    $limite = [Math]::Max(2, $Keep)
    $protect = @($deployed)
    $hist = Get-History
    for ($i = $hist.Count - 1; $i -ge 0; $i--) {
        if ($hist[$i] -ne $deployed) { $protect += $hist[$i]; break }   # la anterior: destino del rollback
    }
    $tags = @(docker images funcionario-rag --format '{{.Tag}}' | Where-Object { ConvertTo-SemVer $_ })
    $ordered = @($tags | Sort-Object { ConvertTo-SemVer $_ } -Descending)
    $keepSet = @($ordered | Select-Object -First $limite) + $protect
    $removed = @()
    foreach ($tag in $ordered) {
        if ($keepSet -notcontains $tag) {
            Write-Log DEBUG "Retención: eliminando imagen funcionario-rag:$tag"
            if ((Invoke-Logged docker @('rmi', "funcionario-rag:$tag")) -eq 0) { $removed += $tag }
        }
    }
    Invoke-Logged docker @('image', 'prune', '-f') | Out-Null
    return @{ Kept = @($ordered | Where-Object { $removed -notcontains $_ }); Removed = $removed }
}

try {
    # --- Resolver la versión a desplegar ---
    $current = Get-RunningVersion
    Write-Log DEBUG "Versión en ejecución: $(if ($current) { $current } else { '(ninguna o no responde)' })"
    if ($Rollback) {
        $history = Get-History
        $reference = $(if ($current) { $current } elseif ($history.Count) { $history[-1] } else { $null })
        $previous = $null
        for ($i = $history.Count - 1; $i -ge 0; $i--) {
            if ($history[$i] -ne $reference) { $previous = $history[$i]; break }
        }
        if (-not $previous) { throw 'No hay una versión anterior en deliver/.history para hacer rollback.' }
        $Version = $previous
        $modo = 'rollback'
    } elseif (-not $Version) {
        $base = $(if ($current) { $current } else { Get-LatestImageVersion })
        $sv = ConvertTo-SemVer $base
        if (-not $sv) {
            $Version = '1.0.0'
        } else {
            switch ($Bump) {
                'major' { $Version = "$($sv.Major + 1).0.0" }
                'minor' { $Version = "$($sv.Major).$($sv.Minor + 1).0" }
                default { $Version = "$($sv.Major).$($sv.Minor).$($sv.Build + 1)" }
            }
        }
        $modo = "bump $Bump"
    } else {
        $modo = 'versión explícita'
    }
    $Version = $Version.TrimStart('v')
    $desde = $(if ($current) { $current } else { '(nada)' })

    if ($Rollback) {
        Write-Log WARN "ROLLBACK funcionario-rag: $desde -> $Version | stage $Stage | falla $Fault"
    } else {
        Write-Log INFO "Despliegue funcionario-rag: $desde -> $Version ($modo) | stage $Stage | falla $Fault"
    }

    Push-Location $repoRoot
    try {
        $env:APP_VERSION = $Version
        $env:DEPLOYMENT_ENV = $Stage
        $env:DEMO_FAULT = $Fault
        $env:DEMO_FAULT_RATE = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $FaultRate)
        $env:APP_PORT = "$Port"
        Write-Log DEBUG "Variables de despliegue: APP_VERSION=$Version DEPLOYMENT_ENV=$Stage DEMO_FAULT=$Fault DEMO_FAULT_RATE=$($env:DEMO_FAULT_RATE)"
        $inicioNs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * 1000000

        # [1] Build
        $imageId = docker images -q "funcionario-rag:$Version"   # vacío si no existe (sin stderr)
        if ($imageId -and -not $Rebuild) {
            Write-Stage 1 $totalEtapas 'Build' 'OMITIDO' "funcionario-rag:$Version ya existe (versión inmutable)"
        } else {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $code = Invoke-Logged docker @('compose', 'build')
            $sw.Stop()
            if ($code -ne 0) {
                Write-Stage 1 $totalEtapas 'Build' 'FALLA' "funcionario-rag:$Version (código $code)"
                throw "El build de funcionario-rag:$Version falló (código $code)"
            }
            $accion = $(if ($imageId) { 'reconstruida' } else { 'construida' })
            Write-Stage 1 $totalEtapas 'Build' 'OK' "funcionario-rag:$Version $accion ($(Format-Seconds $sw.Elapsed.TotalSeconds))"
        }

        # [2] Despliegue
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $code = Invoke-Logged docker @('compose', 'up', '-d', '--no-build', '--force-recreate')
        $sw.Stop()
        if ($code -ne 0) {
            Write-Stage 2 $totalEtapas 'Despliegue' 'FALLA' "docker compose up (código $code)"
            throw "docker compose up falló (código $code)"
        }
        Write-Stage 2 $totalEtapas 'Despliegue' 'OK' "contenedor funcionario-rag recreado ($(Format-Seconds $sw.Elapsed.TotalSeconds))"

        # [3] Health check
        Write-Log DEBUG "Esperando health check en http://localhost:$Port/health"
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $info = $null
        for ($i = 0; $i -lt 60; $i++) {
            Start-Sleep -Seconds 3
            try {
                $info = Invoke-RestMethod -Uri "http://localhost:$Port/health" -TimeoutSec 5
                if ($info.version -eq $Version) { break }
            } catch { }
            $info = $null
        }
        $sw.Stop()
        $finNs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * 1000000
        $status = $(if ($info) { 'succeeded' } else { 'failed' })

        if ($info) {
            Write-Stage 3 $totalEtapas 'Health check' 'OK' "$($info.service_name) v$($info.version) responde, falla=$($info.demo_fault) ($(Format-Seconds $sw.Elapsed.TotalSeconds))"
            $serviceName = $info.service_name
            $history = Get-History
            if (-not $history.Count -or $history[-1] -ne $Version) {
                Add-Content -Path $historyFile -Value $Version
                Write-Log DEBUG "Versión $Version agregada a deliver/.history"
            }
        } else {
            Write-Stage 3 $totalEtapas 'Health check' 'FALLA' "v$Version no respondió en /health en $(Format-Seconds $sw.Elapsed.TotalSeconds)"
            $serviceName = 'ai-chat-service'
        }

        # [4] Retención
        if ($info) {
            $ret = Remove-OldImages $Version
            $detalle = "se conservan $($ret.Kept -join ', ')"
            if ($ret.Removed.Count) { $detalle += " | eliminadas $($ret.Removed -join ', ')" }
            Write-Stage 4 $totalEtapas 'Retención' 'OK' $detalle
        } else {
            Write-Stage 4 $totalEtapas 'Retención' 'OMITIDO' 'el despliegue falló: no se elimina ninguna imagen'
        }

        # [5] Evento
        if ($SkipEvent) {
            Write-Stage 5 $totalEtapas 'Evento' 'OMITIDO' 'parámetro -SkipEvent'
        } else {
            Remove-Item Env:\DELIVER_EVENT_ATTEMPT -ErrorAction SilentlyContinue
            try {
                & "$PSScriptRoot/send-deployment-event.ps1" -Version $Version -ServiceName $serviceName -Stage $Stage `
                    -Status $status -StartTimeNs $inicioNs -EndTimeNs $finNs -Fault $Fault `
                    -PreviousVersion $(if ($current) { $current } else { '' }) -IsRollback:$Rollback
                $intento = $env:DELIVER_EVENT_ATTEMPT
                $estadoEvento = $(if ($intento -eq '1') { 'OK' } else { 'ADVERTENCIA' })
                $tipo = $(if ($Rollback) { 'rollback' } else { 'deployment' })
                Write-Stage 5 $totalEtapas 'Evento' $estadoEvento "$tipo '$status' enviado a Dynatrace en el intento $intento"
            } catch {
                Write-Stage 5 $totalEtapas 'Evento' 'FALLA' $_.Exception.Message
                throw
            }
        }
        if ($status -eq 'failed') { throw "El despliegue de la versión $Version falló" }
    } finally {
        Pop-Location
    }

    # [6] Log
    Write-Stage 6 $totalEtapas 'Log' 'OK' $script:LogFile
    Complete-Log $true -Quiet
} catch {
    Write-Log ERROR $_.Exception.Message
    Write-Stage 6 $totalEtapas 'Log' 'OK' "$script:LogFile (ver detalle del error)"
    Complete-Log $false -Quiet
    exit 1
}
