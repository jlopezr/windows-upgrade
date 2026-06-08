#requires -Version 5.1

<#
Actualiza paquetes de winget uno a uno, con lista de exclusion.

Uso:
  .\windows-update.ps1
  .\windows-update.ps1 -WhatIfOnly
  .\windows-update.ps1 -IncludeUnknown
  .\windows-update.ps1 -ParserTest

Notas:
  - Excluye paquetes editando $ExcludedIds.
  - Para paquetes que abren instalador propio, usa $InteractiveIds.
  - Para testear solo el parser, usa:
      .\windows-update.ps1 -ParserTest

  - Si winget trunca IDs con "...", ejecuta antes:
      mode con: cols=300
#>

param(
    [switch]$WhatIfOnly,
    [switch]$IncludeUnknown,
    [switch]$ParserTest
)

# Mejora la salida Unicode y reduce problemas de mojibake.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

# Intenta ampliar el ancho de consola para evitar que winget trunque columnas.
try {
    $rawUi = $Host.UI.RawUI
    $buffer = $rawUi.BufferSize
    $window = $rawUi.WindowSize

    if ($buffer.Width -lt 300) {
        $rawUi.BufferSize = New-Object System.Management.Automation.Host.Size(300, $buffer.Height)
    }

    if ($window.Width -lt 160) {
        $rawUi.WindowSize = New-Object System.Management.Automation.Host.Size(160, $window.Height)
    }
} catch {
    Write-Warning "No se ha podido ampliar el ancho de la consola. Winget podria truncar columnas."
}

# Excluye por Id exacto de winget.
# Puedes ver los Id con:
#   winget upgrade
$ExcludedIds = @(
    "Meta.Oculus",
    "XBMCFoundation.Kodi",
    "Nvidia.CUDA",
    "Obsidian.Obsidian",
    "Anaconda.Miniconda3"
)

# Excluye tambien por texto en el nombre.
$ExcludedNamePatterns = @(
    # "Visual Studio",
    # "NVIDIA",
    # "SQL Server"
)

# Paquetes que quieres lanzar sin --silent ni --disable-interactivity.
# Util para instaladores que muestran ventana propia.
$InteractiveIds = @(
    "Microsoft.VisualStudio.2022.Community"
)

function Test-IsExcluded {
    param(
        [string]$Name,
        [string]$Id
    )

    if ($ExcludedIds -contains $Id) {
        return $true
    }

    foreach ($pattern in $ExcludedNamePatterns) {
        if ($Name -like "*$pattern*") {
            return $true
        }
    }

    return $false
}

function Get-TestWingetUpgradeOutput {
    return @"
Nombre                             Id                                  Versión              Disponible           Origen
-----------------------------------------------------------------------------------------------------------------------
Microsoft Teams                    Microsoft.Teams                     26106.1911.4707.3286 26120.3106.4722.3411 winget
Visual Studio Community 2022       Microsoft.VisualStudio.2022.Community < 17.14.33         17.14.33             winget
Microsoft Visual C++ v14 Redistri  Microsoft.VCRedist.2015+.x86        14.50.35719.0        14.51.36231.0        winget
Microsoft Visual C++ v14 Redistri  Microsoft.VCRedist.2015+.x64        14.50.35719.0        14.51.36231.0        winget
Miniconda3 py310_25.1.1-2 Python   Anaconda.Miniconda3                 py310_25.1.1-2       py313_26.3.2-2       winget
Lens 2026.5.181248-latest          Mirantis.Lens                       2026.5.181248-latest 2026.5.250609-latest winget
10 actualizaciones disponibles.
"@
}

function Get-ColumnValue {
    param(
        [string]$Line,
        [int]$Start,
        [object]$End = $null
    )

    if ([string]::IsNullOrEmpty($Line)) {
        return ""
    }

    if ($Start -lt 0 -or $Start -ge $Line.Length) {
        return ""
    }

    # Importante: no usamos [Nullable[int]] para End.
    # En Windows PowerShell, al pasar -End $null puede acabar tratado como 0,
    # y entonces la ultima columna, Origen, queda vacia.
    if ($null -eq $End) {
        return $Line.Substring($Start).Trim()
    }

    $endIndex = [int]$End
    $length = [Math]::Min($endIndex, $Line.Length) - $Start

    if ($length -le 0) {
        return ""
    }

    return $Line.Substring($Start, $length).Trim()
}

function Get-WingetUpgrades {
    $args = @(
        "upgrade",
        "--accept-source-agreements",
        "--disable-interactivity"
    )

    if ($IncludeUnknown) {
        $args += "--include-unknown"
    }

    if ($ParserTest) {
        Write-Host "Usando salida simulada para testear el parser..." -ForegroundColor Yellow
        $output = Get-TestWingetUpgradeOutput
    } else {
        $output = & winget @args 2>&1 | Out-String
    }

    $lines = $output -split "`r?`n"

    $packages = @()
    $headerLine = $null
    $separatorIndex = -1

    # Buscamos la linea separadora de guiones.
    # La linea anterior sera la cabecera.
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i].TrimEnd()

        if ($line -match "^-{5,}") {
            if ($i -gt 0) {
                $headerLine = $lines[$i - 1].TrimEnd()
                $separatorIndex = $i
                break
            }
        }
    }

    if ($null -eq $headerLine -or $separatorIndex -lt 0) {
        Write-Warning "No se ha encontrado la cabecera de la tabla de winget."
        return $packages
    }

    # Detecta los inicios de columnas usando directamente la cabecera real.
    # La cabecera define donde empieza cada columna; el final de cada columna
    # es justo antes del inicio de la siguiente.
    #
    # Ejemplo:
    #   Nombre                             Id                                 Versión          Disponible       Origen
    #
    # Nota: buscamos por nombre de columna para evitar inferencias por regex
    # sobre espacios y mantener el parser estrictamente posicional.
    $idxName = $headerLine.IndexOf("Nombre")
    $idxId = $headerLine.IndexOf("Id")
    $idxVersion = $headerLine.IndexOf("Versión")
    $idxAvailable = $headerLine.IndexOf("Disponible")
    $idxSource = $headerLine.IndexOf("Origen")

    if ($idxVersion -lt 0) {
        # Por si la salida de winget llega sin acento o con otra codificacion.
        $idxVersion = $headerLine.IndexOf("Version")
    }

    if ($idxName -lt 0 -or
        $idxId -lt 0 -or
        $idxVersion -lt 0 -or
        $idxAvailable -lt 0 -or
        $idxSource -lt 0) {
        Write-Warning "La cabecera de winget no contiene todas las columnas esperadas: $headerLine"
        return $packages
    }

    if (-not ($idxName -lt $idxId -and
              $idxId -lt $idxVersion -and
              $idxVersion -lt $idxAvailable -and
              $idxAvailable -lt $idxSource)) {
        Write-Warning "Las columnas de la cabecera no estan en el orden esperado: $headerLine"
        Write-Warning "Indices detectados: Name=$idxName Id=$idxId Version=$idxVersion Available=$idxAvailable Source=$idxSource"
        return $packages
    }

    $columnStarts = @(
        $idxName,
        $idxId,
        $idxVersion,
        $idxAvailable,
        $idxSource
    )

    if ($ParserTest) {
        Write-Host ""
        Write-Host "Cabecera detectada:" -ForegroundColor DarkCyan
        Write-Host $headerLine
        Write-Host ""
        Write-Host "Inicios de columna detectados:" -ForegroundColor DarkCyan
        Write-Host "Name=$($columnStarts[0]) Id=$($columnStarts[1]) Version=$($columnStarts[2]) Available=$($columnStarts[3]) Source=$($columnStarts[4])"
        Write-Host ""
    }

    for ($i = $separatorIndex + 1; $i -lt $lines.Count; $i++) {
        $line = $lines[$i].TrimEnd()

        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }

        # Filtra resumen final en español/inglés:
        #   "10 actualizaciones disponibles."
        #   "10 upgrades available."
        if ($line -match "^\d+\s+.*(disponibles|available)") {
            continue
        }

        $name = Get-ColumnValue -Line $line -Start $columnStarts[0] -End $columnStarts[1]
        $id = Get-ColumnValue -Line $line -Start $columnStarts[1] -End $columnStarts[2]
        $version = Get-ColumnValue -Line $line -Start $columnStarts[2] -End $columnStarts[3]
        $available = Get-ColumnValue -Line $line -Start $columnStarts[3] -End $columnStarts[4]
        $source = Get-ColumnValue -Line $line -Start $columnStarts[4] -End $null

        if ([string]::IsNullOrWhiteSpace($name) -or
            [string]::IsNullOrWhiteSpace($id) -or
            [string]::IsNullOrWhiteSpace($available) -or
            [string]::IsNullOrWhiteSpace($source)) {
            Write-Warning "No he podido interpretar esta linea de winget: $line"
            Write-Warning "Longitud de linea: $($line.Length). Indices: Name=$($columnStarts[0]) Id=$($columnStarts[1]) Version=$($columnStarts[2]) Available=$($columnStarts[3]) Source=$($columnStarts[4])"
            continue
        }

        # Si winget trunca una columna con puntos suspensivos, el Id puede estar incompleto.
        # No es seguro usar --id --exact con un Id truncado.
        if ($id -match "…|ÔÇª|\.\.\.") {
            Write-Warning "Winget ha truncado el Id de esta linea. Aumenta el ancho de la terminal o ejecuta 'mode con: cols=300': $line"
            continue
        }

        $packages += [PSCustomObject]@{
            Name      = $name
            Id        = $id
            Version   = $version
            Available = $available
            Source    = $source
        }
    }

    return $packages
}

if (-not $ParserTest) {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
        throw "No encuentro winget en el PATH. Abre PowerShell normal de usuario o revisa la instalacion de App Installer."
    }
}

if ($ParserTest) {
    Write-Host "Testeando parser de winget..." -ForegroundColor Cyan
} else {
    Write-Host "Buscando actualizaciones con winget..." -ForegroundColor Cyan
}

$packages = Get-WingetUpgrades

if ($ParserTest) {
    Write-Host ""
    Write-Host "Resultado del parser:" -ForegroundColor Cyan
    $packages | Format-Table Name, Id, Version, Available, Source -AutoSize
    Write-Host ""
    Write-Host "Total parseado: $($packages.Count)" -ForegroundColor Cyan
    exit 0
}

if (-not $packages -or $packages.Count -eq 0) {
    Write-Host "No hay actualizaciones disponibles." -ForegroundColor Green
    exit 0
}

$toUpgrade = @()
$excluded = @()

foreach ($pkg in $packages) {
    if (Test-IsExcluded -Name $pkg.Name -Id $pkg.Id) {
        $excluded += $pkg
    } else {
        $toUpgrade += $pkg
    }
}

Write-Host ""
Write-Host "Actualizaciones detectadas: $($packages.Count)"
Write-Host "Excluidas: $($excluded.Count)"
Write-Host "A actualizar: $($toUpgrade.Count)"
Write-Host ""

if ($excluded.Count -gt 0) {
    Write-Host "Excluidas:" -ForegroundColor Yellow
    $excluded | Format-Table Name, Id, Version, Available, Source -AutoSize
}

if ($toUpgrade.Count -eq 0) {
    Write-Host "No queda ningun paquete para actualizar despues de aplicar exclusiones." -ForegroundColor Green
    exit 0
}

Write-Host "Paquetes que se actualizaran:" -ForegroundColor Cyan
$toUpgrade | Format-Table Name, Id, Version, Available, Source -AutoSize

if ($WhatIfOnly) {
    Write-Host "Modo simulacion: no se ha actualizado nada." -ForegroundColor Yellow
    exit 0
}

$logDir = Join-Path $PSScriptRoot "winget-upgrade-logs"
New-Item -ItemType Directory -Path $logDir -Force | Out-Null

$results = @()

foreach ($pkg in $toUpgrade) {
    Write-Host ""
    Write-Host "Actualizando: $($pkg.Name) [$($pkg.Id)] $($pkg.Version) -> $($pkg.Available)" -ForegroundColor Cyan

    $safeId = $pkg.Id -replace '[\\/:*?"<>|]', '_'
    $logFile = Join-Path $logDir "$safeId.log"

    $wingetArgs = @(
        "upgrade",
        "--id", $pkg.Id,
        "--exact",
        "--accept-package-agreements",
        "--accept-source-agreements",
        "--log", $logFile
    )

    if ($InteractiveIds -notcontains $pkg.Id) {
        $wingetArgs += "--silent"
        $wingetArgs += "--disable-interactivity"
    } else {
        Write-Host "Modo interactivo para: $($pkg.Id)" -ForegroundColor Yellow
    }

    & winget @wingetArgs
    $exitCode = $LASTEXITCODE

    $status = if ($exitCode -eq 0) { "OK" } else { "ERROR $exitCode" }

    $results += [PSCustomObject]@{
        Name   = $pkg.Name
        Id     = $pkg.Id
        From   = $pkg.Version
        To     = $pkg.Available
        Status = $status
        Log    = $logFile
    }

    if ($exitCode -eq 0) {
        Write-Host "OK: $($pkg.Name)" -ForegroundColor Green
    } else {
        Write-Warning "Fallo $($pkg.Name). Codigo: $exitCode. Log: $logFile"
    }
}

Write-Host ""
Write-Host "Resumen:" -ForegroundColor Cyan
$results | Format-Table Name, Id, From, To, Status -AutoSize

$summaryFile = Join-Path $logDir "summary.csv"
$results | Export-Csv -Path $summaryFile -NoTypeInformation -Encoding UTF8

Write-Host ""
Write-Host "Resumen guardado en: $summaryFile"