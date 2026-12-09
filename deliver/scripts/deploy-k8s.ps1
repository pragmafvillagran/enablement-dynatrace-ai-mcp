<#
.SYNOPSIS
  Despliega una versión de la app en Kubernetes (Docker Desktop) y registra el deployment en Dynatrace.

.DESCRIPTION
  Etapas: 1 Build · 2 Despliegue · 3 Health check · 4 Retención · 5 Evento · 6 Log
  - Versión automática: lee app.kubernetes.io/version del Deployment y la incrementa con -Bump.
  - Despliegue: RollingUpdate sin corte (la versión nueva arranca antes de bajar la anterior).
  - Rollback: kubectl rollout undo (vuelve a la revisión anterior del Deployment).
  - Secretos: se crea el Secret ai-chat-env desde el .env (DT_SDLC_TOKEN nunca se incluye).
  - Retención: conserva las imágenes de las revisiones que Kubernetes guarda para rollback
    (revisionHistoryLimit) y elimina el resto de funcionario-rag:<semver>.
  Detalle completo en deliver/logs/<fecha>-deploy-k8s.log ($env:DELIVER_VERBOSE = '1' para consola).

.EXAMPLE
  .\deliver\scripts\deploy-k8s.ps1                                 # versión actual + patch
  .\deliver\scripts\deploy-k8s.ps1 -Bump minor -Fault latencia     # versión con regresión
  .\deliver\scripts\deploy-k8s.ps1 -Rollback                       # kubectl rollout undo
  .\deliver\scripts\deploy-k8s.ps1 -Version 1.2.0                  # versión explícita
#>
param(
    [string] $Version,
    [ValidateSet('patch', 'minor', 'major')]
    [string] $Bump = 'patch',
    [switch] $Rollback,                   # kubectl rollout undo (vuelve a la revisión anterior del Deployment)
    [string] $RollbackTo,                 # vuelve a una versión concreta (la que corría antes del deploy); usado por el pipeline
    [string] $Stage = 'demo',
    [string] $Product = 'ai-chat',
    [ValidateSet('none', 'latencia', 'timeout_vectorstore', 'error_llm', 'aleatorio')]
    [string] $Fault = 'none',
    [double] $FaultRate = 0.3,
    [int]    $Port = 8000,
    [switch] $Rebuild,
    [switch] $SkipEvent,
    [string] $Provider = 'kubernetes'     # origen del evento: kubernetes (local) | azure-devops (pipeline)
)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/lib/logging.ps1"
Initialize-Log 'deploy-k8s' $PSBoundParameters
$repoRoot = Resolve-Path "$PSScriptRoot/../.."
$manifest = Join-Path $repoRoot 'deliver/k8s/app.yaml'
$ns = 'ai-chat'
$deploy = 'funcionario-rag'
$semverRegex = '^v?(\d+)\.(\d+)\.(\d+)$'
$totalEtapas = 6

function ConvertTo-SemVer([string] $v) {
    if ($v -match $semverRegex) { return [version]::new([int]$Matches[1], [int]$Matches[2], [int]$Matches[3]) }
    return $null
}

function Get-KubeJson([string[]] $KubectlArgs) {
    # kubectl ... -o json como objeto; $null si el recurso no existe.
    # Se usa JSON (y no jsonpath) porque Windows PowerShell 5.1 altera las comillas de los argumentos.
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $raw = kubectl @KubectlArgs -o json 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $raw) { return $null }
        return (($raw -join "`n") | ConvertFrom-Json)
    } finally { $ErrorActionPreference = $prev }
}

function Get-K8sDeployment { return Get-KubeJson @('get', 'deployment', $deploy, '-n', $ns) }

function Get-K8sVersion {
    # Versión del Deployment (etiqueta del pod template); $null si no existe
    $d = Get-K8sDeployment
    if (-not $d) { return $null }
    $v = $d.spec.template.metadata.labels.'app.kubernetes.io/version'
    if (ConvertTo-SemVer "$v") { return "$v" }
    return $null
}

function Get-RevisionVersions {
    # Versiones de las ReplicaSets que Kubernetes conserva (destinos posibles de rollback)
    $rs = Get-KubeJson @('get', 'rs', '-n', $ns, '-l', "app.kubernetes.io/name=$deploy")
    if (-not $rs) { return @() }
    return @($rs.items | ForEach-Object { $_.metadata.labels.'app.kubernetes.io/version' } |
        Where-Object { ConvertTo-SemVer $_ } | Sort-Object -Unique)
}

function Get-LatestImageVersion {
    $tags = docker images funcionario-rag --format '{{.Tag}}'
    $versions = @($tags | Where-Object { ConvertTo-SemVer $_ } | ForEach-Object { ConvertTo-SemVer $_ })
    if ($versions.Count -eq 0) { return $null }
    return ($versions | Sort-Object -Descending | Select-Object -First 1).ToString()
}

function Get-HighestKnownVersion {
    # Versión más alta conocida: la que corre, las imágenes locales y las revisiones del Deployment
    # (incluye versiones rechazadas y revertidas). Así una versión rechazada nunca se vuelve a usar.
    $candidatas = New-Object System.Collections.Generic.List[version]
    foreach ($v in @((Get-K8sVersion), (Get-LatestImageVersion))) {
        $sv = ConvertTo-SemVer "$v"; if ($sv) { $candidatas.Add($sv) }
    }
    $rs = Get-KubeJson @('get', 'replicasets', '-n', $ns, '-l', "app.kubernetes.io/name=$deploy")
    if ($rs) {
        foreach ($item in @($rs.items)) {
            $sv = ConvertTo-SemVer "$($item.metadata.labels.'app.kubernetes.io/version')"; if ($sv) { $candidatas.Add($sv) }
        }
    }
    if ($candidatas.Count -eq 0) { return $null }
    return ($candidatas | Sort-Object -Descending | Select-Object -First 1).ToString()
}

function Update-AppSecret {
    # Secret ai-chat-env desde el .env: sin comentarios, sin comentarios al final de línea y sin DT_SDLC_TOKEN
    $envFile = Join-Path $repoRoot '.env'
    if (-not (Test-Path $envFile)) {
        # En el pipeline el checkout no trae el .env (está en .gitignore): se usa el Secret que ya existe
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try { kubectl get secret ai-chat-env -n $ns 2>$null | Out-Null; $existe = ($LASTEXITCODE -eq 0) } finally { $ErrorActionPreference = $prev }
        if ($existe) {
            Write-Log WARN "No hay .env en ${repoRoot}: se mantiene el Secret ai-chat-env existente en el cluster"
            return 0
        }
        throw "No existe $envFile ni el Secret ai-chat-env en el cluster"
    }
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("ai-chat-env-{0}.env" -f [guid]::NewGuid())
    $claves = @()
    try {
        $lineas = foreach ($l in Get-Content $envFile) {
            if ($l -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
                $k = $Matches[1]; $v = $Matches[2]
                if ($k -eq 'DT_SDLC_TOKEN') { continue }
                $v = ($v -replace '\s+#.*$', '').Trim().Trim('"', "'")
                $claves += $k
                "$k=$v"
            }
        }
        [IO.File]::WriteAllLines($tmp, [string[]]$lineas)
        Write-Log DEBUG "Secret ai-chat-env con claves: $($claves -join ', ')"
        $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        try {
            $yaml = kubectl create secret generic ai-chat-env -n $ns --from-env-file=$tmp --dry-run=client -o yaml 2>$null
            if ($LASTEXITCODE -ne 0) { throw "kubectl create secret falló: $yaml" }
            $yaml | kubectl apply -f - 2>&1 | ForEach-Object { Write-Log CMD "$_" }
            if ($LASTEXITCODE -ne 0) { throw 'kubectl apply del Secret falló' }
        } finally { $ErrorActionPreference = $prev }
    } finally {
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
    return $claves.Count
}

try {
    # --- Resolver la versión a desplegar ---
    $current = Get-K8sVersion
    Write-Log DEBUG "Versión en Kubernetes: $(if ($current) { $current } else { '(sin despliegue)' })"
    $esRollback = [bool]($Rollback -or $RollbackTo)
    # En Azure Pipelines: versión previa para que la etapa Rollback sepa a cuál volver
    if ($env:TF_BUILD) { Write-Host "##vso[task.setvariable variable=previousVersion;isOutput=true]$current" }

    if ($RollbackTo) {
        $Version = $RollbackTo.TrimStart('v')
        if ($current -eq $Version) {
            Write-Log WARN "Ya está corriendo la versión ${Version}: no hay nada que revertir"
            Complete-Log $true
            exit 0
        }
        $modo = 'rollback'
    } elseif ($Rollback) {
        if (-not $current) { throw 'No hay un Deployment en Kubernetes para hacer rollback.' }
        $modo = 'rollback'
    } elseif (-not $Version) {
        # Base = versión más alta conocida (no la que corre): tras un rollback, el siguiente intento
        # es una versión nueva y no se reutiliza el número de la versión rechazada.
        $base = Get-HighestKnownVersion
        if ($current -and $base -and $base -ne $current) {
            Write-Log INFO "Versión en ejecución $current; versión más alta conocida $base (rechazada o revertida): se continúa desde $base"
        }
        $sv = ConvertTo-SemVer $base
        if (-not $sv) { $Version = '1.0.0' }
        elseif (-not $current) { $Version = $base }       # primer despliegue en K8s: usa la última imagen local
        else {
            switch ($Bump) {
                'major' { $Version = "$($sv.Major + 1).0.0" }
                'minor' { $Version = "$($sv.Major).$($sv.Minor + 1).0" }
                default { $Version = "$($sv.Major).$($sv.Minor).$($sv.Build + 1)" }
            }
        }
        $modo = $(if ($current) { "bump $Bump" } else { 'primer despliegue' })
    } else {
        $modo = 'versión explícita'
    }
    $desde = $(if ($current) { $current } else { '(nada)' })

    if ($Rollback) {
        Write-Log WARN "ROLLBACK Kubernetes $ns/$deploy desde $desde (kubectl rollout undo)"
    } elseif ($RollbackTo) {
        Write-Log WARN "ROLLBACK Kubernetes $ns/${deploy}: $desde -> $Version (versión previa al deploy) | stage $Stage"
    } else {
        $Version = $Version.TrimStart('v')
        Write-Log INFO "Despliegue Kubernetes $ns/${deploy}: $desde -> $Version ($modo) | stage $Stage | falla $Fault"
    }

    Push-Location $repoRoot
    try {
        $inicioNs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * 1000000

        # [1] Build
        if ($Rollback) {
            Write-Stage 1 $totalEtapas 'Build' 'OMITIDO' 'rollback: se reutiliza la imagen de la revisión anterior'
        } else {
            $imageId = docker images -q "funcionario-rag:$Version"
            if ($imageId -and -not $Rebuild) {
                Write-Stage 1 $totalEtapas 'Build' 'OMITIDO' "funcionario-rag:$Version ya existe (versión inmutable)"
            } else {
                $env:APP_VERSION = $Version
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $inicioBuild = Get-Date
                $code = Invoke-Logged docker @('compose', 'build')
                $sw.Stop()
                # Pipeline Observability: evento SDLC de la tarea build (solo dentro de un CI)
                if ($env:TF_BUILD -or $env:TEAMCITY_VERSION) {
                    $resultadoBuild = $(if ($code -eq 0) { 'success' } else { 'failure' })
                    & "$PSScriptRoot/send-pipeline-event.ps1" -Category task -Type build -Status finished `
                        -Outcome $resultadoBuild -StartTime $inicioBuild -TaskName "docker build funcionario-rag:$Version" -Version $Version | Out-Null
                    $global:LASTEXITCODE = 0
                }
                if ($code -ne 0) {
                    Write-Stage 1 $totalEtapas 'Build' 'FALLA' "funcionario-rag:$Version (código $code)"
                    throw "El build de funcionario-rag:$Version falló (código $code)"
                }
                Write-Stage 1 $totalEtapas 'Build' 'OK' "funcionario-rag:$Version construida ($(Format-Seconds $sw.Elapsed.TotalSeconds))"
            }
        }

        # [2] Despliegue
        # Build: número de la ejecución del pipeline, o local-<fecha.hora> si se despliega a mano
        $build = $(if ($env:BUILD_BUILDNUMBER) { $env:BUILD_BUILDNUMBER } else { 'local-' + (Get-Date -Format 'yyyyMMdd.HHmm') })
        $sw = [Diagnostics.Stopwatch]::StartNew()
        if ($Rollback) {
            $code = Invoke-Logged kubectl @('rollout', 'undo', "deployment/$deploy", '-n', $ns)
            if ($code -ne 0) { Write-Stage 2 $totalEtapas 'Despliegue' 'FALLA' 'kubectl rollout undo'; throw 'kubectl rollout undo falló' }
            if ($env:TF_BUILD) { Write-Host "##vso[task.setvariable variable=applied;isOutput=true]true" }
        } else {
            $faultRateTxt = [string]::Format([Globalization.CultureInfo]::InvariantCulture, '{0}', $FaultRate)
            $yaml = (Get-Content $manifest -Raw) `
                -replace '__VERSION__', $Version -replace '__STAGE__', $Stage -replace '__PRODUCT__', $Product `
                -replace '__FAULT_RATE__', $faultRateTxt -replace '__FAULT__', $Fault -replace '__PORT__', "$Port" `
                -replace '__BUILD__', $build `
                -replace '__CHANGE_CAUSE__', "deploy-k8s $Version ($modo) falla=$Fault"
            $tmpYaml = Join-Path ([IO.Path]::GetTempPath()) ("ai-chat-{0}.yaml" -f [guid]::NewGuid())
            try {
                [IO.File]::WriteAllText($tmpYaml, $yaml)
                # El namespace debe existir antes del Secret
                $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
                try { kubectl get namespace $ns 2>$null | Out-Null; $nsExiste = ($LASTEXITCODE -eq 0) } finally { $ErrorActionPreference = $prev }
                if (-not $nsExiste) { Invoke-Logged kubectl @('create', 'namespace', $ns) | Out-Null }
                $nClaves = Update-AppSecret
                Write-Log DEBUG "Secret ai-chat-env actualizado ($nClaves claves)"
                $code = Invoke-Logged kubectl @('apply', '-f', $tmpYaml)
            } finally {
                Remove-Item $tmpYaml -Force -ErrorAction SilentlyContinue
            }
            if ($code -ne 0) { Write-Stage 2 $totalEtapas 'Despliegue' 'FALLA' 'kubectl apply'; throw 'kubectl apply falló' }
            # Desde aquí el cluster cambió: si algo falla después, corresponde rollback
            if ($env:TF_BUILD) { Write-Host "##vso[task.setvariable variable=applied;isOutput=true]true" }
        }
        $code = Invoke-Logged kubectl @('rollout', 'status', "deployment/$deploy", '-n', $ns, '--timeout=300s')
        $sw.Stop()
        if ($code -ne 0) {
            Write-Stage 2 $totalEtapas 'Despliegue' 'FALLA' "el rollout no terminó en 300 s ($(Format-Seconds $sw.Elapsed.TotalSeconds))"
            throw 'kubectl rollout status falló'
        }
        if ($Rollback) { $Version = Get-K8sVersion }
        $revision = (Get-K8sDeployment).metadata.annotations.'deployment.kubernetes.io/revision'
        Write-Stage 2 $totalEtapas 'Despliegue' 'OK' "rolling update a $Version (build $build) completado, revisión $revision ($(Format-Seconds $sw.Elapsed.TotalSeconds))"

        # [3] Health check (a través del Service en localhost)
        Write-Log DEBUG "Health check en http://localhost:$Port/health"
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $info = $null
        for ($i = 0; $i -lt 40; $i++) {
            try {
                $info = Invoke-RestMethod -Uri "http://localhost:$Port/health" -TimeoutSec 5
                if ($info.version -eq $Version) { break }
            } catch { }
            $info = $null
            Start-Sleep -Seconds 3
        }
        $sw.Stop()
        $finNs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() * 1000000
        $status = $(if ($info) { 'succeeded' } else { 'failed' })
        if ($info) {
            Write-Stage 3 $totalEtapas 'Health check' 'OK' "$($info.service_name) v$($info.version) responde en :$Port, falla=$($info.demo_fault) ($(Format-Seconds $sw.Elapsed.TotalSeconds))"
            $serviceName = $info.service_name
        } else {
            Write-Stage 3 $totalEtapas 'Health check' 'FALLA' "v$Version no respondió en http://localhost:$Port/health"
            $serviceName = 'ai-chat-service'
        }

        # [4] Retención: conservar las imágenes de las revisiones guardadas por Kubernetes
        if ($info) {
            $protegidas = @(Get-RevisionVersions) + @($Version) | Sort-Object -Unique
            $tags = @(docker images funcionario-rag --format '{{.Tag}}' | Where-Object { ConvertTo-SemVer $_ })
            $removed = @()
            foreach ($tag in $tags) {
                if ($protegidas -notcontains $tag) {
                    if ((Invoke-Logged docker @('rmi', "funcionario-rag:$tag")) -eq 0) { $removed += $tag }
                }
            }
            Invoke-Logged docker @('image', 'prune', '-f') | Out-Null
            $kept = @($tags | Where-Object { $removed -notcontains $_ } | Sort-Object { ConvertTo-SemVer $_ } -Descending)
            $detalle = "se conservan $($kept -join ', ') (revisiones de rollback)"
            if ($removed.Count) { $detalle += " | eliminadas $($removed -join ', ')" }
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
                    -Status $status -StartTimeNs $inicioNs -EndTimeNs $finNs -Fault $Fault -Provider $Provider `
                    -PreviousVersion $(if ($current) { $current } else { '' }) -IsRollback:$esRollback `
                    -BuildVersion $build
                $intento = $env:DELIVER_EVENT_ATTEMPT
                $estadoEvento = $(if ($intento -eq '1') { 'OK' } else { 'ADVERTENCIA' })
                $tipo = $(if ($esRollback) { 'rollback' } else { 'deployment' })
                Write-Stage 5 $totalEtapas 'Evento' $estadoEvento "$tipo '$status' enviado a Dynatrace en el intento $intento"
            } catch {
                # La app ya quedó desplegada y sana: un evento que no llega no justifica un rollback.
                # Se marca como advertencia (y en Azure Pipelines como "Succeeded with issues").
                Write-Stage 5 $totalEtapas 'Evento' 'ADVERTENCIA' "no se envió a Dynatrace: $($_.Exception.Message)"
                if ($env:TF_BUILD) {
                    Write-Host "##vso[task.logissue type=warning]Evento SDLC no enviado a Dynatrace: $($_.Exception.Message)"
                    Write-Host '##vso[task.complete result=SucceededWithIssues;]'
                }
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

# Éxito explícito: quien llama (el pipeline) no debe recibir un $LASTEXITCODE vacío
exit 0
