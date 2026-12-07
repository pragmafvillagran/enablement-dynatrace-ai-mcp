<#
.SYNOPSIS
  Limpia la app de Docker: detiene Docker Compose y elimina todas las imágenes funcionario-rag.

.DESCRIPTION
  Solo toca las imágenes de la app. No ejecuta docker system prune -a, que en Docker Desktop
  borraría también las imágenes del cluster de Kubernetes.
  -ResetHistory borra además deliver/.history (historial de versiones de Docker Compose).

.EXAMPLE
  .\deliver\scripts\reset-images.ps1
  .\deliver\scripts\reset-images.ps1 -ResetHistory
#>
param([switch] $ResetHistory)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lib/logging.ps1"
Initialize-Log 'reset-images' $PSBoundParameters
$repoRoot = Resolve-Path "$PSScriptRoot/../.."
$total = 4

try {
    Push-Location $repoRoot
    try {
        # [1] Detener Docker Compose
        $code = Invoke-Logged docker @('compose', 'down')
        if ($code -ne 0) { Write-Stage 1 $total 'Compose' 'ADVERTENCIA' "docker compose down terminó con código $code" }
        else { Write-Stage 1 $total 'Compose' 'OK' 'app de Docker Compose detenida' }
    } finally { Pop-Location }

    # [2] Eliminar imágenes funcionario-rag
    $tags = @(docker images funcionario-rag --format '{{.Tag}}' | Where-Object { $_ -and $_ -ne '<none>' })
    $ids = @(docker images funcionario-rag -q | Sort-Object -Unique)
    if ($ids.Count -eq 0) {
        Write-Stage 2 $total 'Imágenes' 'OMITIDO' 'no hay imágenes funcionario-rag'
    } else {
        $fallidas = 0
        foreach ($id in $ids) {
            if ((Invoke-Logged docker @('rmi', '-f', $id)) -ne 0) { $fallidas++ }
        }
        if ($fallidas) { Write-Stage 2 $total 'Imágenes' 'ADVERTENCIA' "$fallidas imagen(es) no se pudieron eliminar (ver log)" }
        else { Write-Stage 2 $total 'Imágenes' 'OK' "eliminadas: $($tags -join ', ')" }
    }

    # [3] Imágenes sin nombre
    Invoke-Logged docker @('image', 'prune', '-f') | Out-Null
    $quedan = @(docker images funcionario-rag -q)
    if ($quedan.Count) { Write-Stage 3 $total 'Verificación' 'ADVERTENCIA' "quedan $($quedan.Count) imagen(es) funcionario-rag" }
    else { Write-Stage 3 $total 'Verificación' 'OK' 'no queda ninguna imagen funcionario-rag' }

    # [4] Historial de Docker Compose
    $historyFile = Join-Path $repoRoot 'deliver/.history'
    if ($ResetHistory -and (Test-Path $historyFile)) {
        Remove-Item $historyFile -Force
        Write-Stage 4 $total 'Historial' 'OK' 'deliver/.history eliminado'
    } else {
        Write-Stage 4 $total 'Historial' 'OMITIDO' $(if ($ResetHistory) { 'no existía deliver/.history' } else { 'usa -ResetHistory para borrarlo' })
    }

    Write-Host "Log: $script:LogFile" -ForegroundColor DarkGray
    Complete-Log $true -Quiet
} catch {
    Write-Log ERROR $_.Exception.Message
    Complete-Log $false
    exit 1
}
