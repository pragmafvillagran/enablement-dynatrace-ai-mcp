<#
.SYNOPSIS
  Pipeline Observability: envía a Dynatrace un SDLC event de pipeline (run) o de tarea (build, deployment,
  validation), según el estándar de eventos SDLC de Dynatrace.

.DESCRIPTION
  - Pipeline:  event.category = pipeline, event.type = run,  event.status = started | finished
  - Tarea:     event.category = task,     event.type = build | test | deployment | validation, event.status = started | finished
  Datos del CI (pipeline, run, URL, commit) desde lib/ci-context.ps1: funciona igual en Azure DevOps, TeamCity o local.
  Token: DT_SDLC_TOKEN (openpipeline.events_sdlc). Mismo endpoint que el evento de deployment.
  Un evento que no se puede enviar NO hace fallar el pipeline (advertencia), salvo con -Strict.

.EXAMPLE
  .\deliver\scripts\send-pipeline-event.ps1 -Category pipeline -Type run -Status started
  .\deliver\scripts\send-pipeline-event.ps1 -Category task -Type build -Status finished -Outcome success -StartTime $t0 -TaskName 'docker build'
  .\deliver\scripts\send-pipeline-event.ps1 -Category pipeline -Type run -Status finished -Outcome failed -Version 1.0.6
#>
param(
    [Parameter(Mandatory = $true)] [ValidateSet('pipeline', 'task')] [string] $Category,
    [Parameter(Mandatory = $true)] [ValidateSet('run', 'build', 'test', 'deployment', 'validation')] [string] $Type,
    [Parameter(Mandatory = $true)] [ValidateSet('started', 'finished')] [string] $Status,
    [string] $Outcome,                       # pipeline: succeeded | failed | canceled   ·  tarea: success | failure
    [datetime] $StartTime,
    [datetime] $EndTime,
    [string] $TaskName,
    [string] $Version,
    [string] $ServiceName = 'ai-chat-service-fvillagran',
    [string] $Stage = 'demo',
    [hashtable] $Extra = @{},                # campos adicionales (p. ej. resultado del quality gate)
    [switch] $Strict
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lib/logging.ps1"
. "$PSScriptRoot/lib/ci-context.ps1"
Initialize-Log 'send-pipeline-event' $PSBoundParameters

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

$descripcion = "$Category/$Type/$Status"
try {
    $envUrl = Get-Setting 'DT_ENV_URL'
    if (-not $envUrl) {
        $otlp = Get-Setting 'DT_ENDPOINT'
        if ($otlp) { $envUrl = $otlp -replace '/api/v2/otlp/?$', '' }
    }
    $token = Get-Setting 'DT_SDLC_TOKEN'
    if (-not $envUrl) { throw 'Falta la URL del ambiente: define DT_ENV_URL o DT_ENDPOINT.' }
    if (-not $token)  { throw 'Falta el token: define DT_SDLC_TOKEN (scope openpipeline.events_sdlc).' }

    $ci = Get-CiContext
    $ahora = (Get-Date).ToUniversalTime()
    if (-not $PSBoundParameters.ContainsKey('StartTime')) {
        $StartTime = $(if ($Category -eq 'pipeline' -and $ci.StartTime) { $ci.StartTime } else { $ahora })
    }
    if (-not $PSBoundParameters.ContainsKey('EndTime')) { $EndTime = $ahora }
    $inicioNs = ConvertTo-UnixNs $StartTime
    $finNs    = $(if ($Status -eq 'finished') { ConvertTo-UnixNs $EndTime } else { $inicioNs })

    $event = [ordered]@{
        'event.category'             = $Category
        'event.type'                 = $Type
        'event.status'               = $Status
        'event.provider'             = $ci.Provider
        'start_time'                 = $inicioNs
        'end_time'                   = $finNs
        'cicd.pipeline.name'         = $ci.PipelineName
        'cicd.pipeline.id'           = $ci.PipelineId
        'cicd.pipeline.run.id'       = $ci.RunId
        'cicd.pipeline.run.url.full' = $ci.RunUrl
        'cicd.pipeline.run.number'   = $ci.RunNumber
        'vcs.ref.head.name'          = $ci.Branch
        'vcs.ref.head.revision'      = $ci.Commit
        'vcs.repository.url.full'    = $ci.RepoUrl
        'service.name'               = $ServiceName
        'deployment.release_stage'   = $Stage
    }
    if ($ci.CommitTime) { $event['ext.vcs.commit.timestamp'] = $ci.CommitTime }
    if ($Version)       { $event['deployment.release_version'] = $Version; $event['deployment.release_build_version'] = $ci.RunNumber }
    if ($Status -eq 'finished') { $event['duration'] = [long]($finNs - $inicioNs) }
    if ($Category -eq 'pipeline') {
        if ($Outcome) { $event['cicd.pipeline.run.outcome'] = $Outcome }
    } else {
        $event['task.name'] = $(if ($TaskName) { $TaskName } else { $Type })
        if ($Outcome) { $event['task.outcome'] = $Outcome }
    }
    foreach ($k in $Extra.Keys) { $event[$k] = $Extra[$k] }
    # Sin campos vacíos
    foreach ($k in @($event.Keys)) { if ($null -eq $event[$k] -or "$($event[$k])" -eq '') { $event.Remove($k) } }

    $uri  = "$($envUrl.TrimEnd('/'))/platform/ingest/v1/events.sdlc"
    $body = $event | ConvertTo-Json -Compress -Depth 5
    Write-Log DEBUG "POST $uri"
    Write-Log DEBUG "Evento: $body"
    for ($intento = 1; $intento -le 3; $intento++) {
        try {
            Invoke-RestMethod -Method Post -Uri $uri -Headers @{ Authorization = "Api-Token $token" } `
                -ContentType 'application/json; charset=utf-8' -Body $body | Out-Null
            $detalle = $(if ($Outcome) { " ($Outcome)" } else { '' })
            Write-Log OK "Evento SDLC $descripcion$detalle enviado a Dynatrace en el intento $intento"
            break
        } catch {
            $codigo = $null
            if ($_.Exception.Response) { $codigo = [int]$_.Exception.Response.StatusCode }
            if ($codigo -eq 401 -or $codigo -eq 403) { throw "Dynatrace rechazó el token (HTTP $codigo): necesita el scope openpipeline.events_sdlc." }
            if ($intento -eq 3) { throw }
            Start-Sleep -Seconds (5 * $intento)
        }
    }
    Complete-Log $true
    exit 0
} catch {
    # La observabilidad del pipeline no debe romper el pipeline
    Write-Log WARN "No se pudo enviar el evento SDLC $descripcion : $($_.Exception.Message)"
    if ($env:TF_BUILD) { Write-Host "##vso[task.logissue type=warning]Evento SDLC $descripcion no enviado: $($_.Exception.Message)" }
    Complete-Log (-not $Strict)
    if ($Strict) { exit 1 } else { exit 0 }
}
