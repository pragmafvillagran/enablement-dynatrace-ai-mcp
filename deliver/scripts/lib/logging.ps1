<#
  Logging común para los scripts de deliver/.
  - Cada acción se escribe en consola (con color) y en deliver/logs/<yyyyMMdd>-<script>.log
  - Formato de archivo: 2026-12-07T18:30:01.123-03:00 [INFO ] [deploy-local] mensaje
  - Si un script llama a otro (deploy-local -> send-deployment-event), ambos escriben en el
    mismo archivo: el primero define DELIVER_LOG_FILE y el segundo lo reutiliza.
  - Consola: solo hitos (INFO, OK, WARN, ERROR). El detalle (DEBUG, CMD) va solo al archivo.
    Para verlo todo en consola: $env:DELIVER_VERBOSE = '1'
  - Nunca registrar secretos: usar Protect-Secret para mostrar tokens enmascarados.
  Compatible con Windows PowerShell 5.1 y PowerShell 7.
#>

$script:LogScript = 'deliver'
$script:LogOwner = $false

function Initialize-Log([string] $ScriptName, $Parameters = $null) {
    $script:LogScript = $ScriptName
    if ($env:DELIVER_LOG_FILE) {
        $script:LogFile = $env:DELIVER_LOG_FILE
        $script:LogOwner = $false
    } else {
        $logDir = Join-Path (Resolve-Path "$PSScriptRoot/../..") 'logs'
        New-Item -ItemType Directory -Force -Path $logDir | Out-Null
        $script:LogFile = Join-Path $logDir ("{0}-{1}.log" -f (Get-Date -Format 'yyyyMMdd'), $ScriptName)
        $env:DELIVER_LOG_FILE = $script:LogFile
        $script:LogOwner = $true
        Add-Content -Path $script:LogFile -Encoding UTF8 -Value ('=' * 100)
    }
    $paramText = ''
    if ($Parameters -and $Parameters.Count) {
        # Nunca registrar valores de parámetros con nombre de secreto
        $paramText = (@($Parameters.Keys) | Sort-Object | ForEach-Object {
            $v = $Parameters[$_]
            if ($_ -match 'token|secret|password|key') { $v = Protect-Secret "$v" }
            "$_=$v"
        }) -join ' '
    }
    Write-Log DEBUG "Inicio $ScriptName"
    Write-Log DEBUG "Contexto: usuario=$env:USERNAME equipo=$env:COMPUTERNAME ps=$($PSVersionTable.PSVersion) | parámetros: $paramText"
}

function Complete-Log([bool] $Success = $true, [switch] $Quiet) {
    # -Quiet: el script ya mostró la ruta del log (p. ej. en su etapa "Log")
    if ($Success) { Write-Log DEBUG "Fin $script:LogScript" } else { Write-Log DEBUG "Fin $script:LogScript con errores" }
    if ($script:LogOwner) {
        Remove-Item Env:\DELIVER_LOG_FILE -ErrorAction SilentlyContinue
        if (-not $Quiet) { Write-Host "Log: $script:LogFile" -ForegroundColor DarkGray }
    }
}

function Write-Log {
    param(
        [ValidateSet('DEBUG', 'INFO', 'OK', 'WARN', 'ERROR', 'CMD')] [string] $Level = 'INFO',
        [string] $Message = ''
    )
    $ts = Get-Date -Format 'yyyy-MM-ddTHH:mm:ss.fffzzz'
    $line = '{0} [{1,-5}] [{2}] {3}' -f $ts, $Level, $script:LogScript, $Message
    if ($script:LogFile) {
        # El archivo puede estar tomado por otro proceso (otra ejecución, el editor): se reintenta y,
        # si sigue ocupado, se pierde esa línea del archivo pero el script continúa.
        for ($i = 1; $i -le 3; $i++) {
            try { Add-Content -Path $script:LogFile -Encoding UTF8 -Value $line -ErrorAction Stop; break }
            catch { if ($i -lt 3) { Start-Sleep -Milliseconds 200 } }
        }
    }

    # DEBUG y CMD solo van al archivo, salvo modo detallado
    if (($Level -eq 'DEBUG' -or $Level -eq 'CMD') -and $env:DELIVER_VERBOSE -ne '1') { return }

    $short = '{0} {1}' -f (Get-Date -Format 'HH:mm:ss'), $Message
    switch ($Level) {
        'OK'    { Write-Host $short -ForegroundColor Green }
        'WARN'  { Write-Host $short -ForegroundColor Yellow }
        'ERROR' { Write-Host $short -ForegroundColor Red }
        'CMD'   { Write-Host "  $Message" -ForegroundColor DarkGray }
        'DEBUG' { Write-Host $short -ForegroundColor DarkGray }
        default { Write-Host $short -ForegroundColor Cyan }
    }
}

function Invoke-Logged {
    <#
      Ejecuta un comando externo (docker, kubectl...), registra el comando, cada línea de
      salida (stdout y stderr) y el código de salida. Devuelve el código de salida.
      En PS 5.1 la salida de error de un programa externo redirigida con 2>&1 se convierte en
      error; por eso se baja ErrorActionPreference solo durante la ejecución.
    #>
    param([Parameter(Mandatory = $true)] [string] $Command, [string[]] $Arguments = @())
    Write-Log DEBUG "Ejecutando: $Command $($Arguments -join ' ')"
    $salida = New-Object System.Collections.Generic.List[string]
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $Command @Arguments 2>&1 | ForEach-Object {
            $text = $(if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.Exception.Message } else { "$_" })
            if ($text.Trim()) { Write-Log CMD $text; $salida.Add($text) }
        }
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    if ($code -eq 0) {
        Write-Log DEBUG "$Command terminó con código 0"
    } else {
        Write-Log ERROR "$Command $($Arguments -join ' ') terminó con código $code. Últimas líneas:"
        if ($env:DELIVER_VERBOSE -ne '1') {
            $salida | Select-Object -Last 15 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
        }
    }
    return $code
}

function Write-Stage {
    <#
      Línea de resumen de una etapa: [1/6] Build          OK      detalle
      Status: OK | OMITIDO | ADVERTENCIA | FALLA
    #>
    param([int] $Step, [int] $Total, [string] $Name, [string] $Status, [string] $Detail = '')
    $nivel = switch ($Status) { 'OK' { 'OK' } 'FALLA' { 'ERROR' } 'ADVERTENCIA' { 'WARN' } default { 'INFO' } }
    $texto = '[{0}/{1}] {2,-14} {3,-12} {4}' -f $Step, $Total, $Name, $Status, $Detail
    if ($script:LogFile) {
        $ts = Get-Date -Format 'yyyy-MM-ddTHH:mm:ss.fffzzz'
        Add-Content -Path $script:LogFile -Encoding UTF8 -Value ('{0} [{1,-5}] [{2}] {3}' -f $ts, $nivel, $script:LogScript, $texto)
    }
    $color = switch ($Status) { 'OK' { 'Green' } 'FALLA' { 'Red' } 'ADVERTENCIA' { 'Yellow' } default { 'DarkGray' } }
    Write-Host ('[{0}/{1}] ' -f $Step, $Total) -NoNewline -ForegroundColor DarkGray
    Write-Host ('{0,-14} ' -f $Name) -NoNewline
    Write-Host ('{0,-12} ' -f $Status) -NoNewline -ForegroundColor $color
    Write-Host $Detail
}

function Format-Seconds([double] $Seconds) {
    return ('{0:N1} s' -f $Seconds)
}

function Protect-Secret([string] $Value) {
    if (-not $Value) { return '(vacío)' }
    if ($Value.Length -le 10) { return '***' }
    return $Value.Substring(0, 7) + '***'
}
