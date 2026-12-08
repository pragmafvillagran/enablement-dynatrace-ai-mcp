<#
.SYNOPSIS
  Release Validation: pide al Site Reliability Guardian que valide una release y, con -Wait,
  espera su decisión (Release or Not Release).

.DESCRIPTION
  1. Envía a Dynatrace un SDLC event "validation.triggered" (token DT_SDLC_TOKEN, scope openpipeline.events_sdlc).
     Un Workflow lo recibe y ejecuta el guardian "ai-chat release gate" sobre la versión y la ventana indicadas.
  2. Con -Wait consulta Grail (Query API de la plataforma, token DT_PLATFORM_TOKEN con
     storage:events:read y storage:buckets:read) hasta encontrar el resultado de ESTA validación,
     identificada por el buildId que viaja en execution_context.
  3. Decide:  pass -> exit 0  |  warning -> exit 0 (en Azure Pipelines: Succeeded with issues)
              fail -> exit 1  |  sin veredicto en el tiempo máximo -> exit 1 (fail closed)

.EXAMPLE
  .\deliver\scripts\trigger-validation.ps1 -Version 1.0.3 -Minutes 180 -Wait
#>
param(
    [Parameter(Mandatory = $true)] [string] $Version,
    [string] $ServiceName = 'ai-chat-service-fvillagran',
    [string] $Stage = 'demo',
    [string] $Provider = 'azure-devops',      # debe calzar con el filtro del trigger del Workflow
    [double] $Minutes = 10,                    # ventana: los últimos N minutos (si no se dan From/To)
    [datetime] $From,
    [datetime] $To,
    [switch] $Wait,                            # esperar el veredicto del guardian
    [int] $TimeoutMinutes = 6,
    [int] $PollSeconds = 15
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lib/logging.ps1"
Initialize-Log 'trigger-validation' $PSBoundParameters

function Get-DotEnvValue([string] $name) {
    $root = Resolve-Path "$PSScriptRoot/../.."
    foreach ($file in @('.env.deliver', '.env')) {
        $envFile = Join-Path $root $file
        if (-not (Test-Path $envFile)) { continue }
        foreach ($line in Get-Content $envFile) {
            if ($line -match "^\s*$name\s*=\s*(.*)\s*$") { return (($Matches[1] -replace '\s+#.*$', '').Trim('"', "'", ' ')) }
        }
    }
    return $null
}
function Get-Setting([string] $name) {
    $value = [Environment]::GetEnvironmentVariable($name)
    if (-not $value) { $value = Get-DotEnvValue $name }
    return $value
}

# Consulta DQL contra la Query API de la plataforma (https://<env>.apps.dynatrace.com)
function Invoke-Dql([string] $AppsUrl, [string] $Token, [string] $Query) {
    $headers = @{ Authorization = "Bearer $Token" }
    $body = @{ query = $Query; requestTimeoutMilliseconds = 30000 } | ConvertTo-Json -Compress
    $resp = Invoke-RestMethod -Method Post -Uri "$AppsUrl/platform/storage/query/v1/query:execute" `
        -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $body
    $limite = (Get-Date).AddSeconds(60)
    while ($resp.state -ne 'SUCCEEDED') {
        if ($resp.state -in @('FAILED', 'CANCELLED')) { throw "La consulta DQL terminó en estado $($resp.state)" }
        if ((Get-Date) -gt $limite) { throw 'La consulta DQL no terminó a tiempo' }
        $tokenConsulta = [uri]::EscapeDataString($resp.requestToken)
        $resp = Invoke-RestMethod -Method Get -Headers $headers `
            -Uri "$AppsUrl/platform/storage/query/v1/query:poll?request-token=$tokenConsulta&request-timeout-milliseconds=10000"
    }
    $notif = $resp.result.metadata.grail.notifications
    if ($notif) {
        foreach ($n in @($notif)) { Write-Log WARN "Grail: $($n.severity) $($n.notificationType): $($n.message)" }
    }
    Write-Log DEBUG ("Grail: {0} registros, escaneados {1} bytes" -f @($resp.result.records).Count, $resp.result.metadata.grail.scannedBytes)
    return $resp.result.records   # quien llama usa @(...) para tener siempre un arreglo
}

function Get-Icono([string] $estado) {
    switch ($estado) { 'pass' { [char]0x2705 } 'warning' { [char]0x26A0 } 'fail' { [char]0x274C } default { '-' } }
}

try {
    $envUrl = Get-Setting 'DT_ENV_URL'
    if (-not $envUrl) {
        $otlp = Get-Setting 'DT_ENDPOINT'
        if ($otlp) { $envUrl = $otlp -replace '/api/v2/otlp/?$', '' }
    }
    $token = Get-Setting 'DT_SDLC_TOKEN'
    if (-not $envUrl) { throw 'Falta la URL del ambiente: define DT_ENV_URL o DT_ENDPOINT.' }
    if (-not $token)  { throw 'Falta el token: define DT_SDLC_TOKEN (scope openpipeline.events_sdlc).' }
    $envUrl = $envUrl.TrimEnd('/')
    Write-Log DEBUG "URL del ambiente: $envUrl | Token SDLC: $(Protect-Secret $token)"

    $platformToken = $null; $appsUrl = $null
    if ($Wait) {
        $platformToken = Get-Setting 'DT_PLATFORM_TOKEN'
        if (-not $platformToken) { throw 'Falta DT_PLATFORM_TOKEN (platform token con storage:events:read y storage:buckets:read) para leer el resultado.' }
        # Las APIs de plataforma usan el dominio "apps" (https://<env>.apps.dynatrace.com)
        $appsUrl = $envUrl -replace '\.live\.dynatrace\.com', '.apps.dynatrace.com'
        $tokenId = (($platformToken -split '\.')[0..1]) -join '.'
        Write-Log INFO "Platform token en uso: $tokenId (Token ID público; compáralo con Platform tokens)"
        Write-Log DEBUG "URL de plataforma: $appsUrl"
    }

    # Ventana de validación (UTC, ISO 8601)
    if (-not $PSBoundParameters.ContainsKey('To'))   { $To = Get-Date }
    if (-not $PSBoundParameters.ContainsKey('From')) { $From = $To.AddMinutes(-$Minutes) }
    $desde = $From.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    $hasta = $To.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')

    # Identificador de esta validación: el build del pipeline, o local-<fecha.hora>
    $build = $(if ($env:BUILD_BUILDNUMBER) { $env:BUILD_BUILDNUMBER } else { 'local-' + (Get-Date -Format 'yyyyMMdd.HHmmss') })

    $event = [ordered]@{
        'event.type'                 = 'validation.triggered'
        'event.provider'             = $Provider
        'service.name'               = $ServiceName
        'deployment.release_version' = $Version
        'deployment.release_stage'   = $Stage
        'timeframe.from'             = $desde
        'timeframe.to'               = $hasta
        'execution_context'          = [ordered]@{ buildId = $build; version = $Version }
    }
    $runUrl = $null
    if ($env:BUILD_BUILDID) {
        $runUrl = "{0}{1}/_build/results?buildId={2}" -f $env:SYSTEM_COLLECTIONURI, $env:SYSTEM_TEAMPROJECT, $env:BUILD_BUILDID
        $event['cicd.pipeline.name']         = "$env:BUILD_DEFINITIONNAME"
        $event['cicd.pipeline.run.id']       = "$env:BUILD_BUILDID"
        $event['cicd.pipeline.run.url.full'] = $runUrl
        # El guardian devuelve execution_context en su resultado: así el dashboard enlaza al pipeline
        $event['execution_context']['runUrl'] = $runUrl
    }

    # ---------------------------------------------------------------- 1. Solicitar la validación
    $uri  = "$envUrl/platform/ingest/v1/events.sdlc"
    $body = $event | ConvertTo-Json -Compress -Depth 5
    Write-Log DEBUG "POST $uri"
    Write-Log DEBUG "Evento: $body"
    $maxIntentos = 3
    for ($intento = 1; $intento -le $maxIntentos; $intento++) {
        try {
            Invoke-RestMethod -Method Post -Uri $uri -Headers @{ Authorization = "Api-Token $token" } `
                -ContentType 'application/json; charset=utf-8' -Body $body | Out-Null
            Write-Log OK "Validación de la $Version solicitada (ventana $desde a $hasta, build $build, intento $intento)"
            break
        } catch {
            $codigo = $null
            if ($_.Exception.Response) { $codigo = [int]$_.Exception.Response.StatusCode }
            if ($codigo -eq 401 -or $codigo -eq 403) { throw "Dynatrace rechazó el token SDLC (HTTP $codigo): necesita el scope openpipeline.events_sdlc." }
            if ($intento -eq $maxIntentos) { throw }
            Write-Log WARN "Intento $intento falló ($($_.Exception.Message)). Reintentando en $(5 * $intento) s"
            Start-Sleep -Seconds (5 * $intento)
        }
    }

    if (-not $Wait) { Complete-Log $true; exit 0 }

    # ---------------------------------------------------------------- 2. Esperar el veredicto
    $buildDql = $build -replace '"', ''
    $consulta = @"
fetch events, from: now() - 2h
| filter event.kind == "SDLC_EVENT"
      and event.provider == "dynatrace.site.reliability.guardian"
      and event.type == "validation" and event.status == "finished"
| filter contains(dt.srg.execution_context, "$buildDql")
| sort timestamp desc
| limit 1
| fields result = validation.result, task = task.id, guardian = dt.srg.name, summary = dt.srg.validation.summary
"@
    Write-Log INFO "Esperando el veredicto del Site Reliability Guardian (máximo $TimeoutMinutes min)"
    $limite = (Get-Date).AddMinutes($TimeoutMinutes)
    $validacion = $null
    $intentoLectura = 0
    while (-not $validacion -and (Get-Date) -lt $limite) {
        Start-Sleep -Seconds $PollSeconds
        $intentoLectura++
        try {
            $registros = @(Invoke-Dql $appsUrl $platformToken $consulta)   # @(): PS 5.1 desenvuelve arreglos de 1 elemento
            if ($registros.Count -gt 0) { $validacion = $registros[0] }
            else { Write-Log DEBUG 'Aún sin resultado' }
            # Diagnóstico (una vez, al minuto): ¿el token puede leer eventos del guardian?
            # Grail no da error por falta de permisos de datos: devuelve vacío.
            if (-not $validacion -and $intentoLectura -eq 4) {
                $diag = @(Invoke-Dql $appsUrl $platformToken @'
fetch events, from: now() - 2h
| filter event.kind == "SDLC_EVENT"
| summarize sdlc = count(), guardian = countIf(event.provider == "dynatrace.site.reliability.guardian")
'@)
                $sdlc = $(if ($diag.Count) { $diag[0].sdlc } else { 0 })
                $srg  = $(if ($diag.Count) { $diag[0].guardian } else { 0 })
                Write-Log INFO "Diagnóstico: el platform token ve $sdlc eventos SDLC y $srg del guardian en las últimas 2 h"
                if ([int]$sdlc -eq 0) {
                    Write-Log WARN 'El platform token no ve ningún evento SDLC: falta permiso de lectura de datos (storage:events:read, storage:buckets:read) o el token pertenece a un usuario sin acceso a esos datos.'
                }
            }
        } catch {
            $codigo = $null
            if ($_.Exception.Response) { $codigo = [int]$_.Exception.Response.StatusCode }
            if ($codigo -eq 401 -or $codigo -eq 403) { throw "Dynatrace rechazó el platform token (HTTP $codigo): necesita storage:events:read y storage:buckets:read." }
            Write-Log WARN "Consulta del resultado falló ($($_.Exception.Message)); se reintenta"
        }
    }

    if (-not $validacion) {
        $resultado = 'sin-veredicto'
        Write-Log ERROR "Sin veredicto del guardian en $TimeoutMinutes min: NOT RELEASE (fail closed). Revisa el Workflow y su historial de ejecuciones."
        $objetivos = @()
    } else {
        $resultado = "$($validacion.result)"
        # Detalle por objetivo (mismo task.id)
        $consultaObj = @"
fetch events, from: now() - 2h
| filter event.kind == "SDLC_EVENT"
      and event.provider == "dynatrace.site.reliability.guardian"
      and event.type == "validation.objective" and task.id == "$($validacion.task)"
| fields objetivo = dt.srg.objective
"@
        $objetivos = @()
        try {
            foreach ($r in @(Invoke-Dql $appsUrl $platformToken $consultaObj)) { $objetivos += ($r.objetivo | ConvertFrom-Json) }
        } catch { Write-Log WARN "No se pudo leer el detalle por objetivo: $($_.Exception.Message)" }
    }

    # ---------------------------------------------------------------- 3. Decidir
    $decision = $(if ($resultado -in @('pass', 'warning')) { 'RELEASE' } else { 'NOT RELEASE' })
    $nivel = $(switch ($resultado) { 'pass' { 'OK' } 'warning' { 'WARN' } default { 'ERROR' } })
    Write-Log $nivel ("Quality gate: {0} {1} -> {2} (v{3}, build {4})" -f (Get-Icono $resultado), $resultado.ToUpper(), $decision, $Version, $build)
    foreach ($o in ($objetivos | Sort-Object name)) {
        $op = $(if ($o.comparisonOperator -eq 'GREATER_THAN_OR_EQUAL') { '<' } else { '>' })
        $valor = [math]::Round([double]$o.value, 2)
        Write-Log INFO ("  {0} {1,-28} {2,8} {3,-8} (warning {4} {5}, fail {4} {6})" -f (Get-Icono $o.status), $o.name, $valor, "$($o.unit)", $op, $o.warning, $o.target)
    }

    # Resumen en la pestaña "Summary" de la ejecución en Azure DevOps
    if ($env:TF_BUILD) {
        $md = New-Object System.Text.StringBuilder
        $titulo = $(if ($decision -eq 'RELEASE') { "## :rocket: RELEASE - v$Version" } else { "## :no_entry: NOT RELEASE - v$Version" })
        [void]$md.AppendLine($titulo)
        [void]$md.AppendLine("")
        [void]$md.AppendLine("Resultado del **Site Reliability Guardian**: **$($resultado.ToUpper())** · build ``$build`` · ventana $desde a $hasta")
        [void]$md.AppendLine("")
        if ($objetivos.Count) {
            [void]$md.AppendLine("| Objetivo | Estado | Valor | Warning | Fail |")
            [void]$md.AppendLine("|---|---|---|---|---|")
            foreach ($o in ($objetivos | Sort-Object name)) {
                $op = $(if ($o.comparisonOperator -eq 'GREATER_THAN_OR_EQUAL') { '<' } else { '>' })
                [void]$md.AppendLine(("| {0} | {1} {2} | {3} {4} | {5} {6} | {5} {7} |" -f $o.name, (Get-Icono $o.status), $o.status, [math]::Round([double]$o.value, 2), "$($o.unit)", $op, $o.warning, $o.target))
            }
            [void]$md.AppendLine("")
        }
        [void]$md.AppendLine("[Abrir Site Reliability Guardian]($appsUrl/ui/apps/dynatrace.site.reliability.guardian)")
        $resumen = Join-Path (Resolve-Path "$PSScriptRoot/..") 'logs/quality-gate.md'
        New-Item -ItemType Directory -Force -Path (Split-Path $resumen) | Out-Null
        [IO.File]::WriteAllText($resumen, $md.ToString(), (New-Object System.Text.UTF8Encoding $false))
        Write-Host "##vso[task.uploadsummary]$resumen"
        Write-Host "##vso[task.setvariable variable=gateResult;isOutput=true]$resultado"
        if ($resultado -eq 'warning') {
            Write-Host "##vso[task.logissue type=warning]Quality gate en WARNING: la versión $Version avanza con advertencia"
            Write-Host '##vso[task.complete result=SucceededWithIssues;]'
        }
        if ($decision -eq 'NOT RELEASE') {
            Write-Host "##vso[task.logissue type=error]Quality gate: NOT RELEASE para la versión $Version ($resultado)"
        }
    }

    # Pipeline Observability: evento SDLC de la tarea validation (desde el inicio del tráfico hasta el veredicto)
    if ($env:TF_BUILD -or $env:TEAMCITY_VERSION) {
        & "$PSScriptRoot/send-pipeline-event.ps1" -Category task -Type validation -Status finished `
            -Outcome $(if ($decision -eq 'RELEASE') { 'success' } else { 'failure' }) `
            -StartTime $From -TaskName 'quality gate (Site Reliability Guardian)' -Version $Version `
            -Extra @{ 'validation.result' = $resultado; 'ext.release.decision' = $decision } | Out-Null
        $global:LASTEXITCODE = 0
    }

    Complete-Log ($decision -eq 'RELEASE')
    if ($decision -eq 'RELEASE') { exit 0 } else { exit 1 }
} catch {
    Write-Log ERROR $_.Exception.Message
    Complete-Log $false
    exit 1
}
