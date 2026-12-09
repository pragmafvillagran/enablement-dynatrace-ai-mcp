<#
  Contexto de CI/CD para los eventos SDLC: detecta dónde corre el script y entrega siempre los mismos datos.
    - Azure DevOps : variables BUILD_* / SYSTEM_* (TF_BUILD=True)
    - TeamCity     : variables TEAMCITY_VERSION, BUILD_NUMBER, BUILD_VCS_NUMBER y, si se definen como
                     parámetros env. del build, TEAMCITY_SERVER_URL, TEAMCITY_BUILD_ID, TEAMCITY_BUILDCONF_NAME
    - Local        : git del repositorio y número local-<fecha.hora>
  Para llevar esto a otra herramienta de CI basta con agregar su bloque aquí.
  Compatible con Windows PowerShell 5.1 y PowerShell 7.
#>

# Raíz del repo, calculada al cargar este archivo (dentro de una función, $PSScriptRoot apunta al script
# que la llama y no a lib/, por eso se fija aquí)
$script:CiRepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../../..')).Path

function Get-GitValue([string[]] $GitArgs) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $out = git -C $script:CiRepoRoot @GitArgs 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        return "$out".Trim()
    } catch { return $null } finally { $ErrorActionPreference = $prev; $global:LASTEXITCODE = 0 }
}

function Get-CiContext {
    $ctx = [ordered]@{
        Provider     = 'local'     # azure-devops | teamcity | local
        PipelineName = $null
        PipelineId   = $null
        RunId        = $null
        RunNumber    = $null
        RunUrl       = $null
        Branch       = $null
        Commit       = $null
        CommitTime   = $null       # ISO 8601 UTC: base del lead time for changes
        RepoUrl      = $null
        StartTime    = $null       # inicio del run (si la herramienta lo informa)
    }
    if ($env:TF_BUILD) {
        $ctx.Provider     = 'azure-devops'
        $ctx.PipelineName = "$env:BUILD_DEFINITIONNAME"
        $ctx.PipelineId   = "$env:SYSTEM_DEFINITIONID"
        $ctx.RunId        = "$env:BUILD_BUILDID"
        $ctx.RunNumber    = "$env:BUILD_BUILDNUMBER"
        $ctx.RunUrl       = "{0}{1}/_build/results?buildId={2}" -f $env:SYSTEM_COLLECTIONURI, $env:SYSTEM_TEAMPROJECT, $env:BUILD_BUILDID
        $ctx.Branch       = "$env:BUILD_SOURCEBRANCHNAME"
        $ctx.Commit       = "$env:BUILD_SOURCEVERSION"
        $ctx.RepoUrl      = "$env:BUILD_REPOSITORY_URI"
        if ($env:SYSTEM_PIPELINESTARTTIME) {
            try { $ctx.StartTime = ([datetimeoffset]::Parse($env:SYSTEM_PIPELINESTARTTIME)).UtcDateTime } catch { }
        }
    } elseif ($env:TEAMCITY_VERSION) {
        $ctx.Provider     = 'teamcity'
        $ctx.PipelineName = "$env:TEAMCITY_BUILDCONF_NAME"
        $ctx.PipelineId   = "$env:TEAMCITY_BUILDCONF_ID"
        $ctx.RunId        = "$env:TEAMCITY_BUILD_ID"
        $ctx.RunNumber    = "$env:BUILD_NUMBER"
        if ($env:TEAMCITY_SERVER_URL -and $env:TEAMCITY_BUILD_ID) {
            $ctx.RunUrl = "{0}/viewLog.html?buildId={1}" -f $env:TEAMCITY_SERVER_URL.TrimEnd('/'), $env:TEAMCITY_BUILD_ID
        }
        $ctx.Branch       = "$env:TEAMCITY_BRANCH"
        $ctx.Commit       = "$env:BUILD_VCS_NUMBER"
    } else {
        $ctx.RunNumber    = 'local-' + (Get-Date -Format 'yyyyMMdd.HHmmss')
    }
    if (-not $ctx.Commit)  { $ctx.Commit  = Get-GitValue @('rev-parse', 'HEAD') }
    if (-not $ctx.Branch)  { $ctx.Branch  = Get-GitValue @('rev-parse', '--abbrev-ref', 'HEAD') }
    if (-not $ctx.RepoUrl) { $ctx.RepoUrl = Get-GitValue @('config', '--get', 'remote.origin.url') }
    # Fecha del commit (base del lead time for changes): del commit del run o, si no está disponible, de HEAD
    $t = $null
    if ($ctx.Commit) { $t = Get-GitValue @('show', '-s', '--format=%cI', $ctx.Commit) }
    if (-not $t)     { $t = Get-GitValue @('log', '-1', '--format=%cI') }
    if ($t) { try { $ctx.CommitTime = ([datetimeoffset]::Parse("$t".Trim())).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ') } catch { } }
    return $ctx
}

function ConvertTo-UnixNs([datetime] $Fecha) {
    return ([datetimeoffset]$Fecha.ToUniversalTime()).ToUnixTimeMilliseconds() * 1000000
}
