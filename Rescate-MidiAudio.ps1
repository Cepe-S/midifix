<#
.SYNOPSIS
    Herramienta de rescate para problemas MIDI/audio en Windows.

.DESCRIPTION
    Limpia procesos de DAW/plugins bloqueados, intenta reparar servicios
    multimedia de Windows, purga instancias PnP de audio/MIDI que parecen
    retenidas y puede generar un reporte de diagnostico para compartir.

    Ejecuta con PowerShell como Administrador para aplicar reparaciones:
        powershell -ExecutionPolicy Bypass -File .\Rescate-MidiAudio.ps1

    Simula los cambios sin modificar nada:
        powershell -ExecutionPolicy Bypass -File .\Rescate-MidiAudio.ps1 -WhatIf

    Solo genera diagnostico:
        powershell -ExecutionPolicy Bypass -File .\Rescate-MidiAudio.ps1 -DiagnosticoSolo

.NOTES
    Este script no instala drivers ni modifica paquetes de controladores.
    Solo quita instancias PnP colgadas y reinicia/inicia servicios cuando
    corresponde. Desconecta tus controladores MIDI antes de usar
    -ForzarPurgaUsb.
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch]$DiagnosticoSolo,
    [switch]$GenerarReporte,
    [switch]$OmitirPurgaUsb,
    [switch]$ForzarPurgaUsb,
    [switch]$ReiniciarAudio,
    [switch]$SinPausas,

    [string[]]$ProcesosObjetivo = @(
        "FL64",
        "FL",
        "Analog Lab V",
        "Analog Lab",
        "Arturia Software Center",
        "MIDI Control Center",
        "vgm"
    ),

    [string[]]$PatronesDispositivos = @(
        "M-Audio",
        "Arturia",
        "MicroFreak",
        "MiniLab",
        "KeyLab",
        "CODEC",
        "MIDI"
    ),

    [string[]]$ServiciosCriticos = @(
        "AudioEndpointBuilder",
        "Audiosrv",
        "MidiSrv"
    ),

    [string[]]$ServiciosOpcionales = @(
        "vgc"
    ),

    [string]$LogPath = (Join-Path ([System.IO.Path]::GetTempPath()) ("midi-audio-rescate-{0}.log" -f (Get-Date -Format "yyyyMMdd-HHmmss"))),
    [string]$ReportePath = (Join-Path ([System.IO.Path]::GetTempPath()) ("midi-audio-diagnostico-{0}.txt" -f (Get-Date -Format "yyyyMMdd-HHmmss")))
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = "Continue"

function Initialize-OutputFile {
    param([Parameter(Mandatory = $true)][string]$Path)

    $parent = Split-Path -Path $Path -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) {
        New-Item -Path $parent -ItemType Directory -Force | Out-Null
    }
}

function Write-Log {
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet("INFO", "OK", "WARN", "ERROR")][string]$Level = "INFO",
        [ConsoleColor]$Color = [ConsoleColor]::Gray
    )

    $line = "[{0}] [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    Write-Host $Message -ForegroundColor $Color
    Add-Content -LiteralPath $script:LogPath -Value $line -Encoding UTF8
}

function Write-Section {
    param([Parameter(Mandatory = $true)][string]$Title)

    Write-Host ""
    Write-Host $Title -ForegroundColor Yellow
    Add-Content -LiteralPath $script:LogPath -Value "" -Encoding UTF8
    Add-Content -LiteralPath $script:LogPath -Value ("=== {0} ===" -f $Title) -Encoding UTF8
}

function Pause-IfNeeded {
    if (-not $SinPausas -and [Environment]::UserInteractive) {
        Write-Host ""
        Read-Host "Presiona Enter para continuar" | Out-Null
    }
}

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal -ArgumentList $identity
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Test-CommandAvailable {
    param([Parameter(Mandatory = $true)][string]$Name)

    return [bool](Get-Command -Name $Name -ErrorAction SilentlyContinue)
}

function Stop-BlockedProcesses {
    param([Parameter(Mandatory = $true)][string[]]$Names)

    Write-Section "[1/4] Cerrando procesos que pueden bloquear MIDI/audio"

    $foundAny = $false
    foreach ($name in ($Names | Sort-Object -Unique)) {
        $processes = Get-Process -Name $name -ErrorAction SilentlyContinue
        if (-not $processes) {
            continue
        }

        $foundAny = $true
        foreach ($process in $processes) {
            $label = "{0} (PID {1})" -f $process.ProcessName, $process.Id
            if ($PSCmdlet.ShouldProcess($label, "Stop-Process -Force")) {
                try {
                    Stop-Process -Id $process.Id -Force -ErrorAction Stop
                    Write-Log "  -> Cerrado: $label" "OK" Green
                }
                catch {
                    Write-Log "  [!] No se pudo cerrar $($label): $($_.Exception.Message)" "WARN" Magenta
                }
            }
        }
    }

    if (-not $foundAny) {
        Write-Log "  -> No habia procesos objetivo abiertos." "INFO" Gray
    }
}

function Get-MatchingMediaDevices {
    param(
        [Parameter(Mandatory = $true)][string[]]$Patterns,
        [string[]]$Classes = @("MEDIA", "AudioEndpoint")
    )

    $regex = ($Patterns | ForEach-Object { [regex]::Escape($_) }) -join "|"
    if (-not $regex) {
        return @()
    }

    if (-not (Test-CommandAvailable -Name "Get-PnpDevice")) {
        return @()
    }

    $devices = foreach ($class in $Classes) {
        Get-PnpDevice -Class $class -ErrorAction SilentlyContinue
    }

    return @(
        $devices |
            Where-Object {
                $_.FriendlyName -and (
                    $_.FriendlyName -match $regex -or
                    $_.InstanceId -match $regex
                )
            } |
            Sort-Object -Property InstanceId -Unique
    )
}

function Remove-StaleMediaDevices {
    param(
        [Parameter(Mandatory = $true)][string[]]$Patterns,
        [switch]$ForcePresentDevices
    )

    Write-Section "[2/4] Revisando instancias PnP de MIDI/audio retenidas"

    if (-not (Test-CommandAvailable -Name "pnputil.exe")) {
        Write-Log "  [!] pnputil.exe no esta disponible; se omite la purga PnP." "WARN" Magenta
        return
    }

    $devices = Get-MatchingMediaDevices -Patterns $Patterns -Classes @("MEDIA")
    if (-not $devices) {
        Write-Log "  -> No se encontraron dispositivos MIDI/audio que coincidan con los patrones configurados." "INFO" Gray
        return
    }

    foreach ($device in $devices) {
        $status = [string]$device.Status
        $isPresentAndHealthy = $status -eq "OK"
        $label = "{0} [{1}]" -f $device.FriendlyName, $device.InstanceId

        if ($isPresentAndHealthy -and -not $ForcePresentDevices) {
            Write-Log "  [omitido] $($device.FriendlyName) esta activo (Status=OK). Usa -ForzarPurgaUsb si ya desconectaste el cable y quieres removerlo." "WARN" DarkYellow
            continue
        }

        if ($PSCmdlet.ShouldProcess($label, "pnputil /remove-device /force")) {
            try {
                $output = & pnputil.exe /remove-device "$($device.InstanceId)" /force 2>&1 | Out-String
                if ($LASTEXITCODE -eq 0 -and $output -notmatch "(?i)failed|denied|denegado|error") {
                    Write-Log "  -> Removido: $($device.FriendlyName) (Status previo: $status)" "OK" Green
                }
                else {
                    $cleanOutput = ($output -replace "\s+", " ").Trim()
                    if (-not $cleanOutput) {
                        $cleanOutput = "pnputil devolvio codigo $LASTEXITCODE"
                    }
                    Write-Log "  [!] No se pudo remover $($device.FriendlyName): $cleanOutput" "WARN" Magenta
                }
            }
            catch {
                Write-Log "  [!] Error removiendo $($device.FriendlyName): $($_.Exception.Message)" "WARN" Magenta
            }
        }
    }
}

function Repair-MultimediaServices {
    param(
        [Parameter(Mandatory = $true)][string[]]$CriticalServices,
        [Parameter(Mandatory = $true)][string[]]$OptionalServices,
        [switch]$RestartAudio
    )

    Write-Section "[3/4] Comprobando servicios multimedia de Windows"

    foreach ($serviceName in ($CriticalServices | Sort-Object -Unique)) {
        $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
        if (-not $service) {
            Write-Log "  [!] Servicio no encontrado: $serviceName" "WARN" Magenta
            continue
        }

        if ($RestartAudio -and $service.Status -eq "Running") {
            if ($PSCmdlet.ShouldProcess($serviceName, "Restart-Service -Force")) {
                try {
                    Restart-Service -Name $serviceName -Force -ErrorAction Stop
                    $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
                    Write-Log "  -> Reiniciado: $serviceName ($($service.Status))" "OK" Green
                    continue
                }
                catch {
                    Write-Log "  [!] No se pudo reiniciar $($serviceName): $($_.Exception.Message)" "WARN" Magenta
                }
            }
        }

        if ($service.Status -ne "Running") {
            if ($PSCmdlet.ShouldProcess($serviceName, "Start-Service")) {
                try {
                    Start-Service -Name $serviceName -ErrorAction Stop
                    $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
                    Write-Log "  -> Iniciado: $serviceName ($($service.Status))" "OK" Green
                }
                catch {
                    Write-Log "  [!] No se pudo iniciar $($serviceName): $($_.Exception.Message)" "WARN" Magenta
                }
            }
        }
        else {
            Write-Log "  -> Servicio OK: $serviceName ($($service.Status))" "INFO" Gray
        }
    }

    if ($OptionalServices.Count -gt 0) {
        Write-Log "  Servicios opcionales detectados solo para referencia:" "INFO" Gray
        foreach ($serviceName in ($OptionalServices | Sort-Object -Unique)) {
            $service = Get-Service -Name $serviceName -ErrorAction SilentlyContinue
            if ($service) {
                Write-Log "    - $serviceName ($($service.Status))" "INFO" Gray
            }
            else {
                Write-Log "    - $serviceName no instalado" "INFO" DarkGray
            }
        }
    }
}

function Add-ReportBlock {
    param(
        [Parameter(Mandatory = $true)][System.Collections.Generic.List[string]]$Report,
        [Parameter(Mandatory = $true)][string]$Title,
        [AllowNull()]$Content
    )

    $Report.Add("")
    $Report.Add("[$Title]")
    $Report.Add("--------------------------------------")

    if ($null -eq $Content) {
        $Report.Add("Sin datos.")
        return
    }

    $text = ($Content | Out-String).TrimEnd()
    if ([string]::IsNullOrWhiteSpace($text)) {
        $Report.Add("Sin datos.")
    }
    else {
        $Report.Add($text)
    }
}

function New-MidiAudioDiagnosticReport {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string[]]$Patterns,
        [Parameter(Mandatory = $true)][string[]]$CriticalServices,
        [Parameter(Mandatory = $true)][string[]]$OptionalServices
    )

    Write-Section "[4/4] Generando reporte de diagnostico"
    Initialize-OutputFile -Path $Path

    $report = New-Object "System.Collections.Generic.List[string]"
    $report.Add("--- REPORTE DE DIAGNOSTICO MIDI/AUDIO ---")
    $report.Add("Fecha: {0}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"))
    $report.Add("Equipo: {0}" -f $env:COMPUTERNAME)
    $report.Add("Usuario: {0}\{1}" -f $env:USERDOMAIN, $env:USERNAME)
    $report.Add("Administrador: {0}" -f (Test-IsAdministrator))
    $report.Add("PowerShell: {0}" -f $PSVersionTable.PSVersion)
    $report.Add("Log de reparacion: {0}" -f $script:LogPath)

    $os = if (Test-CommandAvailable -Name "Get-CimInstance") {
        Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction SilentlyContinue |
            Select-Object Caption, Version, BuildNumber, OSArchitecture, LastBootUpTime
    }
    Add-ReportBlock -Report $report -Title "SISTEMA OPERATIVO" -Content ($os | Format-List)

    $soundDevices = if (Test-CommandAvailable -Name "Get-CimInstance") {
        Get-CimInstance -ClassName Win32_SoundDevice -ErrorAction SilentlyContinue |
            Select-Object Name, Manufacturer, Status, PNPDeviceID
    }
    Add-ReportBlock -Report $report -Title "DISPOSITIVOS DE SONIDO (WMI)" -Content ($soundDevices | Format-Table -AutoSize)

    $serviceNames = @($CriticalServices + $OptionalServices) | Sort-Object -Unique
    $services = foreach ($serviceName in $serviceNames) {
        Get-Service -Name $serviceName -ErrorAction SilentlyContinue |
            Select-Object Name, DisplayName, Status, StartType
    }
    Add-ReportBlock -Report $report -Title "SERVICIOS MULTIMEDIA" -Content ($services | Format-Table -AutoSize)

    $asioKeys = @(
        "HKLM:\SOFTWARE\ASIO",
        "HKLM:\SOFTWARE\WOW6432Node\ASIO"
    )
    $asio = foreach ($key in $asioKeys) {
        if (Test-Path -LiteralPath $key) {
            Get-ChildItem -LiteralPath $key -ErrorAction SilentlyContinue |
                Select-Object @{Name = "RegistryPath"; Expression = { $_.Name }}
        }
    }
    Add-ReportBlock -Report $report -Title "DRIVERS ASIO EN REGISTRO" -Content ($asio | Format-Table -AutoSize)

    $matchingDevices = Get-MatchingMediaDevices -Patterns $Patterns |
        Select-Object FriendlyName, Status, Class, InstanceId
    Add-ReportBlock -Report $report -Title "DISPOSITIVOS MIDI/AUDIO COINCIDENTES" -Content ($matchingDevices | Format-Table -AutoSize -Wrap)

    $allMediaDevices = if (Test-CommandAvailable -Name "Get-PnpDevice") {
        foreach ($class in @("MEDIA", "AudioEndpoint", "USB")) {
            Get-PnpDevice -Class $class -ErrorAction SilentlyContinue |
                Select-Object FriendlyName, Status, Class, InstanceId
        }
    }
    Add-ReportBlock -Report $report -Title "HARDWARE PNP MEDIA/AUDIO/USB" -Content ($allMediaDevices | Format-Table -AutoSize -Wrap)

    $events = if (Test-CommandAvailable -Name "Get-WinEvent") {
        foreach ($logName in @("Application", "System")) {
            Get-WinEvent -FilterHashtable @{ LogName = $logName; Level = 2 } -MaxEvents 30 -ErrorAction SilentlyContinue |
                Where-Object {
                    $_.ProviderName -match "Application Error|Windows Error Reporting|Kernel-PnP|UserPnp|Audio|Service Control Manager" -or
                    $_.Message -match "MIDI|audio|ASIO|PnP|USB|driver|controlador"
                } |
                Select-Object TimeCreated, LogName, ProviderName, Id, @{Name = "Message"; Expression = { ($_.Message -replace "\s+", " ").Trim() }}
        }
    }
    Add-ReportBlock -Report $report -Title "ERRORES RECIENTES DE EVENT LOG" -Content ($events | Format-List)

    $report.Add("")
    $report.Add("--- FIN DEL REPORTE ---")

    Set-Content -LiteralPath $Path -Value $report -Encoding UTF8
    Write-Log "  -> Reporte guardado en: $Path" "OK" Green
}

Initialize-OutputFile -Path $LogPath
$script:LogPath = $LogPath
Set-Content -LiteralPath $script:LogPath -Value ("Log iniciado: {0}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss")) -Encoding UTF8

Clear-Host
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "   SANTIAGO - S.O.S. RESCATE MIDI & AUDIO (PRO)" -ForegroundColor Cyan
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host ""
Write-Log "Log: $script:LogPath" "INFO" Gray

$isAdmin = Test-IsAdministrator
if (-not $isAdmin -and -not $DiagnosticoSolo) {
    Write-Log "[CRITICO] Debes ejecutar PowerShell como Administrador para reparar MIDI/audio." "ERROR" Red
    Write-Log "Cierra esta ventana, clic derecho en PowerShell y elige 'Ejecutar como administrador'." "WARN" Yellow
    Pause-IfNeeded
    exit 1
}

if ($DiagnosticoSolo) {
    Write-Log "Modo diagnostico: no se aplicaran reparaciones." "INFO" Cyan
    New-MidiAudioDiagnosticReport -Path $ReportePath -Patterns $PatronesDispositivos -CriticalServices $ServiciosCriticos -OptionalServices $ServiciosOpcionales
    Pause-IfNeeded
    exit 0
}

Stop-BlockedProcesses -Names $ProcesosObjetivo

if ($OmitirPurgaUsb) {
    Write-Section "[2/4] Purga USB omitida"
    Write-Log "  -> Se omitio por parametro -OmitirPurgaUsb." "INFO" Gray
}
else {
    Remove-StaleMediaDevices -Patterns $PatronesDispositivos -ForcePresentDevices:$ForzarPurgaUsb
}

Repair-MultimediaServices -CriticalServices $ServiciosCriticos -OptionalServices $ServiciosOpcionales -RestartAudio:$ReiniciarAudio

if ($GenerarReporte) {
    New-MidiAudioDiagnosticReport -Path $ReportePath -Patterns $PatronesDispositivos -CriticalServices $ServiciosCriticos -OptionalServices $ServiciosOpcionales
}

Write-Host ""
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host "     REPARACION COMPLETA. DESCONECTA/RECONECTA MIDI." -ForegroundColor Green
Write-Host "==========================================================" -ForegroundColor Cyan
Write-Host ""
Write-Log "Reparacion finalizada. Si el problema sigue, reinicia el DAW o Windows y genera un reporte." "OK" Green

if (-not $GenerarReporte -and -not $SinPausas -and [Environment]::UserInteractive) {
    Write-Host "Si el problema persiste, presiona D para generar un reporte de diagnostico." -ForegroundColor Yellow
    Write-Host "Presiona cualquier otra tecla para salir." -ForegroundColor Gray
    $selection = Read-Host "Seleccion"
    if ($selection -eq "d" -or $selection -eq "D") {
        New-MidiAudioDiagnosticReport -Path $ReportePath -Patterns $PatronesDispositivos -CriticalServices $ServiciosCriticos -OptionalServices $ServiciosOpcionales
        Write-Host ""
        Write-Host "Copia el archivo de reporte o su contenido y pegalo en el chat:" -ForegroundColor Yellow
        Write-Host $ReportePath -ForegroundColor White
        Pause-IfNeeded
    }
}
