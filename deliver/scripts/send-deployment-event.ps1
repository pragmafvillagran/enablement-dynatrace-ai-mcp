<#
.SYNOPSIS
  Envía a Dynatrace un SDLC event "deployment finished".
  Lo usan deploy-local.ps1 y, más adelante, el pipeline de Azure DevOps.

.DESCRIPTION
  Endpoint: https://<env-id>.live.dynatrace.com/platform/ingest/v1/events.sdlc
  Token:    access token con scope openpipeline.events_sdlc
  Lee la configuración desde variables de entorno o, si no están, desde el .env de la raíz del repo:
  Archivos: .env.deliver (secretos de delivery) y luego .env.
  URL: DT_ENV_URL, o se deriva de DT_ENDPOINT. Token: DT_SDLC_TOKEN, o se reutiliza DT_API_TOKEN. Compatible con Windows PowerShell 5.1 y PowerShell 7.
#>
param(
    [Parameter(Mandatory = $true)] [string] $Version,
    [Parameter(Mandatory = $true)] [string] $ServiceName,
    [string] $Stage = 'demo',
    [ValidateSet('succeeded', 'failed')] [string] $Status = 'succeeded',
    [string] $Provider = 'local-docker',
    [long]   $StartTimeNs = 0,
    [long]   $EndTimeNs = 0,
    [string] $Fault = 'none',
    [string] $PreviousVersion = '',
    [string] $BuildVersion = '',
    [switch] $IsRollback
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lib/logging.ps1"
. "$PSScriptRoot/lib/ci-context.ps1"
Initialize-Log 'send-deployment-event' $PSBoundParameters

function Get-DotEnvValue([string] $name) {
    # .env.deliver: secretos de delivery que NO deben llegar al contenedor (no lo lee docker compose).
    # .env: configuración de la app (DT_ENDPOINT, DT_API_TOKEN, ...).
    $root = Resolve-Path "$PSScriptRoot/../.."
    foreach ($file in @('.env.deliver', '.env')) {
        $envFile = Join-Path $root $file
        if (-not (Test-Path $envFile)) { continue }
        foreach ($line in Get-Content $envFile) {
            if ($line -match "^\s*$name\s*=\s*(.*)\s*$") { return $Matches[1].Trim('"', "'", ' ') }
        }
    }
    return $null
}

function Get-Setting([string] $name) {
    $value = [Environment]::GetEnvironmentVariable($name)
    $origen = 'variable de entorno'
    if (-not $value) { $value = Get-DotEnvValue $name; $origen = 'archivo .env.deliver/.env' }
    if ($value) { $script:Origenes[$name] = $origen }
    return $value
}
$script:Origenes = @{}

try {

# URL del ambiente: DT_ENV_URL o, si no existe, se deriva de DT_ENDPOINT (.../api/v2/otlp)
$envUrl = Get-Setting 'DT_ENV_URL'
if (-not $envUrl) {
    $otlp = Get-Setting 'DT_ENDPOINT'
    if ($otlp) { $envUrl = $otlp -replace '/api/v2/otlp/?$', '' }
}
# Token: DT_SDLC_TOKEN dedicado o, si no existe, el mismo DT_API_TOKEN de AI Observability
# (ese token necesita además el scope openpipeline.events_sdlc)
$token = Get-Setting 'DT_SDLC_TOKEN'
if (-not $token) { $token = Get-Setting 'DT_API_TOKEN' }

if ($envUrl) { Write-Log DEBUG "URL del ambiente: $envUrl" }
if ($token) {
    $nombreToken = $(if ($script:Origenes.ContainsKey('DT_SDLC_TOKEN')) { 'DT_SDLC_TOKEN' } else { 'DT_API_TOKEN' })
    Write-Log DEBUG "Token: $nombreToken ($($script:Origenes[$nombreToken])) = $(Protect-Secret $token)"
    if ($nombreToken -eq 'DT_API_TOKEN') { Write-Log WARN 'Se usa DT_API_TOKEN: se recomienda un DT_SDLC_TOKEN separado en .env.deliver' }
}
if (-not $envUrl) {
    throw 'Falta la URL del ambiente: define DT_ENV_URL (p. ej. https://<tenant>.live.dynatrace.com) o DT_ENDPOINT.'
}
if (-not $token) {
    throw 'Falta el token: define DT_SDLC_TOKEN (scope openpipeline.events_sdlc) o DT_API_TOKEN.'
}

$nowNs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * 1000000
if ($EndTimeNs -eq 0)   { $EndTimeNs = $nowNs }
if ($StartTimeNs -eq 0) { $StartTimeNs = $EndTimeNs }

# Trazabilidad al código: commit y repositorio actuales (si Git está disponible)
$commit = $null; $repoUrl = $null
try {
    $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    $commit  = (git -C (Resolve-Path "$PSScriptRoot/../..") rev-parse HEAD 2>$null)
    $repoUrl = (git -C (Resolve-Path "$PSScriptRoot/../..") config --get remote.origin.url 2>$null)
} catch { } finally { $ErrorActionPreference = $prevEap }
Write-Log DEBUG "Commit: $commit | Repositorio: $repoUrl"

$event = [ordered]@{
    'event.type'                     = 'deployment'
    'event.status'                   = 'finished'
    'event.category'                 = 'task'
    'event.provider'                 = $Provider
    'cicd.deployment.name'           = $ServiceName
    'cicd.deployment.release_stage'  = $Stage
    'cicd.deployment.status'         = $Status
    'task.outcome'                   = $(if ($Status -eq 'succeeded') { 'success' } else { 'failure' })
    'event.version'                  = $Version           # columna "version" del dashboard Release Monitoring
    'start_time'                     = $StartTimeNs
    'end_time'                       = $EndTimeNs
    # Campos para correlacionar el evento con las trazas de esa versión
    'service.name'                   = $ServiceName
    'deployment.release_version'     = $Version
    'deployment.release_stage'       = $Stage
    'demo.fault'                     = $Fault
    # Distingue un despliegue normal de una vuelta atrás
    'deployment.rollback'            = [bool]$IsRollback
    'deployment.previous_version'    = $PreviousVersion
    'deployment.release_build_version' = $BuildVersion
}
if ($commit)  { $event['vcs.ref.head.revision'] = "$commit" }   # columna "commit" del dashboard

# Contexto del CI (Azure DevOps, TeamCity o local): pipeline, run, URL, commit y su fecha (lead time)
$ci = Get-CiContext
if ($ci.Provider -ne 'local') {
    $event['cicd.pipeline.name']         = $ci.PipelineName
    $event['cicd.pipeline.run.id']       = $ci.RunId
    $event['cicd.pipeline.run.number']   = $ci.RunNumber
    $event['cicd.pipeline.run.url.full'] = $ci.RunUrl
    $event['vcs.ref.head.name']          = $ci.Branch
    Write-Log DEBUG "Pipeline ($($ci.Provider)): $($ci.PipelineName) #$($ci.RunNumber) ($($ci.RunUrl))"
}
if ($ci.Commit)     { $event['vcs.ref.head.revision'] = $ci.Commit }
if ($ci.CommitTime) { $event['ext.vcs.commit.timestamp'] = $ci.CommitTime } else { Write-Log WARN "Sin fecha del commit ($($ci.Commit)): el lead time no se podrá calcular para este despliegue" }
if ($repoUrl) { $event['vcs.repository.url.full'] = "$repoUrl" }

$uri = "$($envUrl.TrimEnd('/'))/platform/ingest/v1/events.sdlc"
$body = $event | ConvertTo-Json -Compress
Write-Log DEBUG "POST $uri"
Write-Log DEBUG "Evento: $body"
$headers = @{ Authorization = "Api-Token $token" }

$maxIntentos = 3
for ($intento = 1; $intento -le $maxIntentos; $intento++) {
    try {
        Invoke-RestMethod -Method Post -Uri $uri -Headers $headers -ContentType 'application/json; charset=utf-8' -Body $body | Out-Null
        $env:DELIVER_EVENT_ATTEMPT = "$intento"
        $nivelOk = $(if ($script:LogOwner) { 'OK' } else { 'DEBUG' })   # si lo llama deploy-local, él muestra la etapa
        Write-Log $nivelOk "Evento de deployment '$Status' enviado a Dynatrace en el intento $intento"
        Complete-Log $true
        return
    } catch {
        $codigo = $null
        if ($_.Exception.Response) { $codigo = [int]$_.Exception.Response.StatusCode }
        if ($codigo -eq 401 -or $codigo -eq 403) {
            Write-Log ERROR "Dynatrace rechazó el token (HTTP $codigo): necesita el scope openpipeline.events_sdlc."
            throw
        }
        if ($intento -lt $maxIntentos) {
            Write-Log WARN "Intento $intento de $maxIntentos falló ($($_.Exception.Message)). Reintentando en $(5 * $intento) s"
            Start-Sleep -Seconds (5 * $intento)
        } else {
            Write-Log ERROR "No se pudo enviar el evento a Dynatrace tras $maxIntentos intentos: $($_.Exception.Message)"
            throw
        }
    }
}
} catch {
    Write-Log ERROR $_.Exception.Message
    Complete-Log $false
    throw
}
