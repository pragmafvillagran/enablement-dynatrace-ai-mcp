<#
.SYNOPSIS
  Golden path: asegura que el servicio tenga su dashboard en Dynatrace. Si no existe, lo crea desde la plantilla.

.DESCRIPTION
  1. Lee la plantilla deliver/dashboards/templates/service-dashboard.json y reemplaza los marcadores
     __SERVICE__, __NAMESPACE__, __WORKLOAD__, __PRODUCT__ y __OWNER__.
  2. Busca un dashboard con el nombre "PRAGMA - SERVICE - <SERVICIO>" (API de Documents de la plataforma).
  3. Si no existe, lo crea. Si existe, no lo toca (respeta personalizaciones del equipo).
  Token: DT_PLATFORM_TOKEN con document:documents:read y document:documents:write.
  Un error aquí NO hace fallar el despliegue (advertencia).

.EXAMPLE
  .\deliver\scripts\ensure-service-dashboard.ps1 -Service ai-chat-service-fvillagran -Owner ia_team
#>
param(
    [string] $Service   = 'ai-chat-service-fvillagran',
    [string] $Namespace = 'ai-chat',
    [string] $Workload  = 'funcionario-rag',
    [string] $Product   = 'ai-chat',
    [string] $Owner     = 'ia_team',
    [string] $Template  = "$PSScriptRoot/../dashboards/templates/service-dashboard.json"
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lib/logging.ps1"
Initialize-Log 'ensure-service-dashboard' $PSBoundParameters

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

$nombre = "PRAGMA - SERVICE - $($Service.ToUpper())"
try {
    $envUrl = Get-Setting 'DT_ENV_URL'
    if (-not $envUrl) {
        $otlp = Get-Setting 'DT_ENDPOINT'
        if ($otlp) { $envUrl = $otlp -replace '/api/v2/otlp/?$', '' }
    }
    $token = Get-Setting 'DT_PLATFORM_TOKEN'
    if (-not $envUrl) { throw 'Falta la URL del ambiente: define DT_ENV_URL o DT_ENDPOINT.' }
    if (-not $token)  { throw 'Falta DT_PLATFORM_TOKEN (document:documents:read y document:documents:write).' }
    $appsUrl = $envUrl.TrimEnd('/') -replace '\.live\.dynatrace\.com', '.apps.dynatrace.com'
    $headers = @{ Authorization = "Bearer $token" }
    $api = "$appsUrl/platform/document/v1/documents"

    # ---- 1. ¿Ya existe?
    $existente = $null
    $filtro = [uri]::EscapeDataString("type == 'dashboard' and name == '$($nombre -replace "'", "\'")'")
    $resp = Invoke-RestMethod -Method Get -Headers $headers -Uri "$api`?filter=$filtro&page-size=100"
    foreach ($doc in @($resp.documents)) { if ($doc.name -eq $nombre) { $existente = $doc; break } }
    if ($existente) {
        $url = "$appsUrl/ui/apps/dynatrace.dashboards/dashboard/$($existente.id)"
        Write-Log OK "Dashboard '$nombre' ya existe: no se modifica ($url)"
        if ($env:TF_BUILD) { Write-Host "##vso[task.setvariable variable=serviceDashboardUrl]$url" }
        Complete-Log $true
        exit 0
    }

    # ---- 2. Plantilla con los datos del servicio
    $contenido = [IO.File]::ReadAllText((Resolve-Path $Template), [Text.Encoding]::UTF8)
    $contenido = $contenido.Replace('__TITLE__', $nombre).Replace('__SERVICE__', $Service).Replace('__NAMESPACE__', $Namespace)
    $contenido = $contenido.Replace('__WORKLOAD__', $Workload).Replace('__PRODUCT__', $Product).Replace('__OWNER__', $Owner)
    $null = $contenido | ConvertFrom-Json   # valida que sigue siendo JSON

    # ---- 3. Crear (multipart/form-data, compatible con Windows PowerShell 5.1)
    $limite = [guid]::NewGuid().ToString('N')
    $nl = "`r`n"
    $cuerpo = New-Object System.Text.StringBuilder
    foreach ($campo in @(@('name', $nombre), @('type', 'dashboard'), @('isPrivate', 'false'))) {
        [void]$cuerpo.Append("--$limite$nl")
        [void]$cuerpo.Append("Content-Disposition: form-data; name=`"$($campo[0])`"$nl$nl")
        [void]$cuerpo.Append("$($campo[1])$nl")
    }
    [void]$cuerpo.Append("--$limite$nl")
    [void]$cuerpo.Append("Content-Disposition: form-data; name=`"content`"; filename=`"dashboard.json`"$nl")
    [void]$cuerpo.Append("Content-Type: application/json$nl$nl")
    [void]$cuerpo.Append($contenido)
    [void]$cuerpo.Append("$nl--$limite--$nl")
    $bytes = [Text.Encoding]::UTF8.GetBytes($cuerpo.ToString())

    $creado = Invoke-RestMethod -Method Post -Headers $headers -Uri $api -ContentType "multipart/form-data; boundary=$limite" -Body $bytes
    $url = "$appsUrl/ui/apps/dynatrace.dashboards/dashboard/$($creado.id)"
    Write-Log OK "Dashboard '$nombre' creado desde la plantilla: $url"
    if ($env:TF_BUILD) {
        Write-Host "##vso[task.setvariable variable=serviceDashboardUrl]$url"
        Write-Host "##vso[task.logissue type=warning]Golden path: se creó el dashboard del servicio $Service -> $url"
    }
    Complete-Log $true
    exit 0
} catch {
    $codigo = $null
    if ($_.Exception.Response) { $codigo = [int]$_.Exception.Response.StatusCode }
    $motivo = $_.Exception.Message
    if ($codigo -eq 401 -or $codigo -eq 403) { $motivo = "Dynatrace rechazó el platform token (HTTP $codigo): necesita document:documents:read y document:documents:write." }
    Write-Log WARN "No se pudo asegurar el dashboard '$nombre': $motivo"
    if ($env:TF_BUILD) { Write-Host "##vso[task.logissue type=warning]Dashboard del servicio no creado: $motivo" }
    Complete-Log $false
    exit 0     # la observabilidad no bloquea el despliegue
}
