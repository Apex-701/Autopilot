<#
Purpose:
  Collects and uploads the hardware hash from an in-use PC to Intune Autopilot
  in preparation for a later wipe-and-enroll. Does NOT reboot, sysprep, or
  trigger any enrollment flow. Safe to run on a live production machine.

Notes:
  - Run as Administrator (SYSTEM or elevated user)
  - Requires outbound HTTPS to graph.microsoft.com
  - Uses Graph v1.0 only; no beta endpoint needed
  - After this completes, the device will appear in Autopilot devices in Intune
    and can be targeted with a deployment profile before the reset is performed
#>

$ErrorActionPreference = "Stop"

# ---------------------------
# CONFIG
# ---------------------------
$TenantId     = "Enter Tenant ID"
$ClientId     = "Enter Cleint (App) ID"
$ClientSecret = "Enter app secret key"

$ImportPollSeconds    = 30
$MaxImportWaitMinutes = 45

# ---------------------------
# LOGGING
# ---------------------------
$LogDir  = "C:\Temp\Autopilot"
$LogFile = Join-Path $LogDir "HashUpload.log"

New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
Start-Transcript -Path $LogFile -Append | Out-Null

function Write-Log {
    param([Parameter(Mandatory)][string]$Message)
    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Write-Host "[$ts] $Message"
}

# ---------------------------
# HELPERS
# ---------------------------
function Ensure-MsalModule {
    if (-not (Get-Module -ListAvailable -Name MSAL.ps)) {
        Write-Log "MSAL.ps not found. Installing..."
        Install-PackageProvider -Name NuGet -Force -ErrorAction SilentlyContinue | Out-Null
        Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
        Install-Module -Name MSAL.ps -Force -Scope AllUsers
    }
    Import-Module MSAL.ps -Force
}

function Get-GraphErrorText {
    param([Parameter(Mandatory)]$ErrorRecord)
    try {
        $response = $ErrorRecord.Exception.Response
        if ($response) {
            $stream = $response.GetResponseStream()
            if ($stream) {
                $body = (New-Object System.IO.StreamReader($stream)).ReadToEnd()
                if ($body) { return $body }
            }
        }
    } catch {}
    return $ErrorRecord.Exception.Message
}

function Get-GraphAccessToken {
    param(
        [Parameter(Mandatory)][string]$TenantId,
        [Parameter(Mandatory)][string]$ClientId,
        [Parameter(Mandatory)][string]$ClientSecret
    )
    $secureSecret = ConvertTo-SecureString $ClientSecret -AsPlainText -Force
    $token = Get-MsalToken -TenantId $TenantId -ClientId $ClientId -ClientSecret $secureSecret
    return $token.AccessToken
}

function Invoke-GraphRequest {
    param(
        [Parameter(Mandatory)][string]$AccessToken,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][ValidateSet("GET","POST")][string]$Method,
        $Body = $null
    )
    $headers = @{
        "Authorization" = "Bearer $AccessToken"
        "Accept"        = "application/json"
        "Content-Type"  = "application/json"
    }
    try {
        if ($null -ne $Body) {
            return Invoke-RestMethod -Headers $headers -Uri $Uri -Method $Method -Body ($Body | ConvertTo-Json -Depth 10)
        } else {
            return Invoke-RestMethod -Headers $headers -Uri $Uri -Method $Method
        }
    } catch {
        $detail = Get-GraphErrorText -ErrorRecord $_
        Write-Log "Graph request failed: $Method $Uri — $detail"
        throw
    }
}

function Get-AutopilotHardwareInfo {
    $session = $null
    try {
        $session = New-CimSession
        $serial = (Get-CimInstance -CimSession $session -ClassName Win32_BIOS).SerialNumber

        $devDetail = Get-CimInstance `
            -CimSession $session `
            -Namespace "root/cimv2/mdm/dmmap" `
            -ClassName "MDM_DevDetail_Ext01" `
            -Filter "InstanceID='Ext' AND ParentID='./DevDetail'"

        if (-not $devDetail)                   { throw "MDM_DevDetail_Ext01 was not returned." }
        if (-not $devDetail.DeviceHardwareData) { throw "DeviceHardwareData was empty." }

        [PSCustomObject]@{
            SerialNumber       = $serial
            HardwareIdentifier = $devDetail.DeviceHardwareData
        }
    } finally {
        if ($session) { $session | Remove-CimSession }
    }
}

# ---------------------------
# MAIN
# ---------------------------
try {
    Write-Log "===== Autopilot hash upload started ====="
    Write-Log "Machine: $env:COMPUTERNAME"

    Ensure-MsalModule

    Write-Log "Authenticating to Microsoft Graph..."
    $AccessToken = Get-GraphAccessToken -TenantId $TenantId -ClientId $ClientId -ClientSecret $ClientSecret
    Write-Log "Token acquired."

    Write-Log "Collecting hardware info..."
    $hw     = Get-AutopilotHardwareInfo
    $Serial = $hw.SerialNumber
    $Hash   = $hw.HardwareIdentifier
    Write-Log "Serial Number: $Serial"

    # ----------------------------
    # 1) Upload hardware hash
    # ----------------------------
    Write-Log "Uploading hardware hash to Intune..."
    $importResponse = Invoke-GraphRequest `
        -AccessToken $AccessToken `
        -Uri "https://graph.microsoft.com/v1.0/deviceManagement/importedWindowsAutopilotDeviceIdentities" `
        -Method POST `
        -Body @{ serialNumber = $Serial; hardwareIdentifier = $Hash }

    if (-not $importResponse.id) { throw "Import response did not include an ID." }
    $ImportedDeviceId = $importResponse.id
    Write-Log "Import record created. ID: $ImportedDeviceId"

    # ----------------------------
    # 2) Wait for import to process
    # ----------------------------
    Write-Log "Waiting for import to process (poll=${ImportPollSeconds}s, max=${MaxImportWaitMinutes}min)..."

    $importElapsed  = 0
    $importComplete = $false

    while ($importElapsed -lt ($MaxImportWaitMinutes * 60)) {
        Start-Sleep -Seconds $ImportPollSeconds
        $importElapsed += $ImportPollSeconds

        $importCheck = Invoke-GraphRequest `
            -AccessToken $AccessToken `
            -Uri "https://graph.microsoft.com/v1.0/deviceManagement/importedWindowsAutopilotDeviceIdentities/$ImportedDeviceId" `
            -Method GET

        $status    = $importCheck.state.deviceImportStatus
        $errorCode = $importCheck.state.deviceErrorCode
        $errorName = $importCheck.state.deviceErrorName

        Write-Log "Status @ ${importElapsed}s: '$status' (errorCode='$errorCode' errorName='$errorName')"

        if ($null -ne $errorCode -and [int]$errorCode -ne 0) {
            throw "Import failed. ErrorCode=$errorCode ErrorName=$errorName"
        }

        if ($status -eq "complete") {
            $importComplete = $true
            break
        }
    }

    if (-not $importComplete) { throw "Timed out waiting for import to complete." }

    # ----------------------------
    # Marker for Intune Win32 detection (only reached on confirmed import)
    # ----------------------------
    $MarkerKey = 'HKLM:\SOFTWARE\MSP\Autopilot'
    New-Item -Path $MarkerKey -Force | Out-Null
    Set-ItemProperty -Path $MarkerKey -Name 'HashUploaded' -Value (Get-Date -Format s)
    Set-ItemProperty -Path $MarkerKey -Name 'Serial' -Value $Serial
    Write-Log "Detection marker written to $MarkerKey"

    # ----------------------------
    # DONE
    # ----------------------------
    Write-Log "===== Hash upload complete ====="
    Write-Log "Serial '$Serial' is now registered in Autopilot."
    Write-Log "Next steps:"
    Write-Log "  1. Reset the device via Intune remote action or manually (Settings > Recovery > Reset this PC)"
    Write-Log "  2. At OOBE, the Autopilot profile will apply automatically"
    Write-Log "  3. Tech can press Win+5x at OOBE first to start pre-provisioning"
    Write-Log "Log saved to: $LogFile"

    Stop-Transcript | Out-Null
    exit 0

} catch {
    Write-Log "FATAL: $($_.Exception.Message)"
    Stop-Transcript | Out-Null
    exit 1
}
