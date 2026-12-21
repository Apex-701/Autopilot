<#
Purpose:
  Upload hardware hash from OOBE, tag the device with an Autopilot Group Tag,
  wait for Autopilot import completion, wait for Autopilot device creation,
  wait for profile assignment, then reboots and begins autopilot enrollment.

Notes:
  - Designed for use from a PPKG during OOBE
  - Uses Graph v1.0 for import/device discovery
  - Uses Graph beta only for profile assignment confirmation
  - Sets deviceManagement/importedWindowsAutopilotDeviceIdentities.groupTag
    so the device can be targeted by an Azure AD dynamic group and/or
    used to scope/exclude Intune configuration profiles and app assignments
#>

$ErrorActionPreference = "Stop"

# ---------------------------
# CONFIG
# ---------------------------
$TenantId     = "Enter Tenant ID"
$ClientId     = "Enter Client/App ID"
$ClientSecret = "Enter app secret key"
$expectedTenantId = $TenantId
$GroupTag      = "Enter group tag"

# Autopilot Group Tag applied to this device at import time.
# Use this in an Azure AD dynamic device group membership rule, e.g.:
#   (device.devicePhysicalIDs -any (_ -eq "[OrderID]:GEEKOM PCs"))
# and then exclude that group from your standard config/app assignments,
# or scope kiosk-only policies to include it exclusively.

$ImportPollSeconds            = 30
$DevicePollSeconds            = 30
$AssignmentPollSeconds        = 30
$MaxImportWaitMinutes         = 45
$MaxDeviceWaitMinutes         = 20
$MaxAssignmentWaitMinutes     = 45
$PostAssignmentBufferSeconds  = 180
$consecutiveAssignedChecks = 0
$requiredAssignedChecks = 2

# ---------------------------
# LOGGING
# ---------------------------
$LogDir  = "C:\Temp\Autopilot"
$LogFile = Join-Path $LogDir "Autopilotlog.log"
$regPath = "HKLM:\SOFTWARE\Microsoft\Provisioning\Diagnostics\Autopilot"
$PostScriptPath = "C:\Temp\Autopilot\PostRebootCheck.ps1"


$scriptContent = @"
# Autopilot Post-Reboot Validator

`$expectedTenantId = "$TenantId"
`$regPath = "HKLM:\SOFTWARE\Microsoft\Provisioning\Diagnostics\Autopilot"
`$Log = "C:\Temp\Autopilot\PostRebootCheck.log"

New-Item -ItemType Directory -Path "C:\Temp\Autopilot" -Force | Out-Null

function Write-Log {
    param(`$msg)
    `$ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    "`$ts `$msg" | Out-File -Append `$Log
}

$marker = "C:\Temp\Autopilot\RebootCount.txt"

if (Test-Path $marker) {
    $count = [int](Get-Content $marker)
} else {
    $count = 0
}

$count++
Set-Content $marker $count

if ($count -ge 3) {
    Write-Log "Max reboot attempts reached. Cleaning up and exiting."

    Unregister-ScheduledTask -TaskName "AutopilotPostRebootCheck" -Confirm:$false

    exit 1
}



function Test-AutopilotProfileDownloaded {

    $regPath = "HKLM:\SOFTWARE\Microsoft\Provisioning\Diagnostics\Autopilot"

    if (Test-Path $regPath) {
        $props = Get-ItemProperty $regPath -ErrorAction SilentlyContinue

        $tenantId = $props.CloudAssignedTenantId
        $tenantDomain = $props.CloudAssignedTenantDomain

        if (
            -not [string]::IsNullOrWhiteSpace($tenantId) -and
            $tenantId -eq $expectedTenantId -and
            -not [string]::IsNullOrWhiteSpace($tenantDomain)
        ) {
            return $true
        }
    }

    $jsonPath = "C:\Windows\ServiceState\wmansvc"
    if (Test-Path $jsonPath) {
        $jsonFiles = Get-ChildItem $jsonPath -Filter *.json -ErrorAction SilentlyContinue
        if ($jsonFiles.Count -gt 0) {
            $content = Get-Content $jsonFiles[0].FullName -Raw

            if ($content -match $expectedTenantId) {
                return $true
            }
        }
    }

    return $false
}

Write-Log "Registry path exists: $(Test-Path $regPath)"

Write-Log "Post-reboot Autopilot check started"

$maxWait = 300
$elapsed = 0

while ($elapsed -lt $maxWait) {

    if (Test-AutopilotProfileDownloaded) {
        Write-Log "Autopilot profile detected. Device is ready."

        # Cleanup scheduled task after success
        Unregister-ScheduledTask -TaskName "AutopilotPostRebootCheck" -Confirm:$false
        New-Item "C:\Temp\Autopilot\APReady.tag" -ItemType File -Force | Out-Null

        exit 0
    }

    Start-Sleep -Seconds 15
    $elapsed += 15

    Write-Log "Waiting for Autopilot profile... ($elapsed sec)"
}

Write-Log "Autopilot profile NOT detected. Forcing SECOND reboot."

Start-Sleep -Seconds 10
shutdown /r /t 0

"@

New-Item -ItemType Directory -Path "C:\Temp\Autopilot" -Force | Out-Null
Set-Content -Path $PostScriptPath -Value $scriptContent -Force

$taskName = "AutopilotPostRebootCheck"

$action = New-ScheduledTaskAction `
    -Execute "powershell.exe" `
    -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$PostScriptPath`""

$trigger = New-ScheduledTaskTrigger -AtStartup

$principal = New-ScheduledTaskPrincipal `
    -UserId "SYSTEM" `
    -RunLevel Highest

Register-ScheduledTask `
    -TaskName $taskName `
    -Action $action `
    -Trigger $trigger `
    -Principal $principal `
    -Force

if (-not (Test-Path $LogDir)) {
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
}

Start-Transcript -Path $LogFile -Append | Out-Null

function Write-Log {
    param(
        [Parameter(Mandatory = $true)]
        [string]$Message
    )

    $ts = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    Write-Host "[$ts] $Message"
}

# ---------------------------
# HELPERS
# ---------------------------
function Ensure-MsalModule {
    if (-not (Get-Module -ListAvailable -Name MSAL.ps)) {
        Write-Log "MSAL.ps not found. Installing prerequisites."
        Install-PackageProvider -Name NuGet -Force | Out-Null
        Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
        Install-Module -Name MSAL.ps -Force -Scope AllUsers
    }

    Import-Module MSAL.ps -Force
}

function Get-GraphErrorText {
    param(
        [Parameter(Mandatory = $true)]
        $ErrorRecord
    )

    try {
        if ($ErrorRecord.Exception.Response) {
            $stream = $ErrorRecord.Exception.Response.GetResponseStream()
            if ($stream) {
                $reader = New-Object System.IO.StreamReader($stream)
                $body = $reader.ReadToEnd()
                if ($body) {
                    return $body
                }
            }
        }
    }
    catch {
    }

    return $ErrorRecord.Exception.Message
}

function Get-GraphAccessToken {
    param(
        [Parameter(Mandatory = $true)][string]$TenantId,
        [Parameter(Mandatory = $true)][string]$ClientId,
        [Parameter(Mandatory = $true)][string]$ClientSecret
    )

    $secureSecret = ConvertTo-SecureString $ClientSecret -AsPlainText -Force

    $authParams = @{
        TenantId     = $TenantId
        ClientId     = $ClientId
        ClientSecret = $secureSecret
    }

    $token = Get-MsalToken @authParams
    return $token.AccessToken
}

function Invoke-GraphRequest {
    param(
        [Parameter(Mandatory = $true)][string]$AccessToken,
        [Parameter(Mandatory = $true)][string]$Uri,
        [Parameter(Mandatory = $true)][ValidateSet("GET","POST","PATCH","DELETE")][string]$Method,
        [Parameter(Mandatory = $false)]$Body = $null
    )

    $headers = @{
        "Authorization" = "Bearer $AccessToken"
        "Accept"        = "application/json"
        "Content-Type"  = "application/json"
    }

    try {
        if ($null -ne $Body) {
            $jsonBody = $Body | ConvertTo-Json -Depth 10
            return Invoke-RestMethod -Headers $headers -Uri $Uri -Method $Method -Body $jsonBody
        }
        else {
            return Invoke-RestMethod -Headers $headers -Uri $Uri -Method $Method
        }
    }
    catch {
        $detail = Get-GraphErrorText -ErrorRecord $_
        Write-Log "Graph request failed: $Method $Uri"
        Write-Log "Graph error detail: $detail"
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

        if (-not $devDetail) {
            throw "MDM_DevDetail_Ext01 was not returned."
        }

        if (-not $devDetail.DeviceHardwareData) {
            throw "DeviceHardwareData was empty."
        }

        [PSCustomObject]@{
            SerialNumber       = $serial
            HardwareIdentifier = $devDetail.DeviceHardwareData
        }
    }
    finally {
        if ($session) {
            $session | Remove-CimSession
        }
    }
}

# ---------------------------
# MAIN
# ---------------------------
try {
    Write-Log "===== Autopilot import script started ====="

    Ensure-MsalModule

    try {
        Write-Log "Authenticating to Microsoft Graph"
        $AccessToken = Get-GraphAccessToken -TenantId $TenantId -ClientId $ClientId -ClientSecret $ClientSecret
        Write-Log "Successfully acquired Graph token"
    }
    catch {
        Write-Log "Authentication failed: $($_.Exception.Message)"
        throw
    }

    Write-Log "Collecting hardware information"
    $hw = Get-AutopilotHardwareInfo
    $Serial = $hw.SerialNumber
    $Hash   = $hw.HardwareIdentifier

    Write-Log "Serial Number: $Serial"
    Write-Log "Group Tag to be applied: $GroupTag"

    # 1) Create imported Autopilot device record
    $importUri = "https://graph.microsoft.com/v1.0/deviceManagement/importedWindowsAutopilotDeviceIdentities"

    $importBody = @{
        serialNumber       = $Serial
        hardwareIdentifier = $Hash
        groupTag           = $GroupTag
    }

    Write-Log "Uploading hardware hash to importedWindowsAutopilotDeviceIdentities with groupTag '$GroupTag'"
    $importResponse = Invoke-GraphRequest -AccessToken $AccessToken -Uri $importUri -Method POST -Body $importBody

    if (-not $importResponse.id) {
        throw "Graph import response did not include an imported device ID."
    }

    $ImportedDeviceId = $importResponse.id
    Write-Log "Imported device record created. Imported ID: $ImportedDeviceId"

    # 2) Wait for import processing to finish
    $importElapsed = 0
    $importComplete = $false

    while ($importElapsed -lt ($MaxImportWaitMinutes * 60)) {
        Start-Sleep -Seconds $ImportPollSeconds
        $importElapsed += $ImportPollSeconds

        $importCheckUri = "https://graph.microsoft.com/v1.0/deviceManagement/importedWindowsAutopilotDeviceIdentities/$ImportedDeviceId"
        $importCheck = Invoke-GraphRequest -AccessToken $AccessToken -Uri $importCheckUri -Method GET

        $importState        = $importCheck.state
        $deviceImportStatus = $importState.deviceImportStatus
        $deviceErrorCode    = $importState.deviceErrorCode
        $deviceErrorName    = $importState.deviceErrorName

        Write-Log "Import status after $importElapsed sec: status='$deviceImportStatus' errorCode='$deviceErrorCode' errorName='$deviceErrorName'"

        if ($null -ne $deviceErrorCode -and [int]$deviceErrorCode -ne 0) {
            throw "Autopilot import failed. ErrorCode=$deviceErrorCode ErrorName=$deviceErrorName"
        }

        if ($deviceImportStatus -eq "complete") {
            $importComplete = $true
            break
        }
    }

    if (-not $importComplete) {
        throw "Timed out waiting for Autopilot import to complete."
    }

    Write-Log "Autopilot import completed successfully."

    # 3) Wait for actual windowsAutopilotDeviceIdentity to appear
    $deviceElapsed = 0
    $apDevice = $null

    while ($deviceElapsed -lt ($MaxDeviceWaitMinutes * 60)) {
        Start-Sleep -Seconds $DevicePollSeconds
        $deviceElapsed += $DevicePollSeconds

        $deviceUri = "https://graph.microsoft.com/v1.0/deviceManagement/windowsAutopilotDeviceIdentities"
        $deviceResult = Invoke-GraphRequest -AccessToken $AccessToken -Uri $deviceUri -Method GET

        $apDevice = $deviceResult.value | Where-Object { $_.serialNumber -eq $Serial } | Select-Object -First 1

        if ($apDevice) {
            Write-Log "Autopilot device object found after $deviceElapsed sec. Device ID: $($apDevice.id)"
            Write-Log "Autopilot device groupTag reported by Graph: $($apDevice.groupTag)"
            break
        }

        Write-Log "Autopilot device object not present yet after $deviceElapsed sec."
    }

    if (-not $apDevice) {
        throw "Timed out waiting for windowsAutopilotDeviceIdentity to appear."
    }

Write-Log "AssignmentPollSeconds=$AssignmentPollSeconds"
Write-Log "MaxAssignmentWaitMinutes=$MaxAssignmentWaitMinutes"
Write-Log "RequiredAssignedChecks=$requiredAssignedChecks"

# 4) Wait for deployment profile assignment using beta
$assignmentElapsed = 0
$profileAssigned = $false
$consecutiveAssignedChecks = 0

$assignedStates = @(
    "assignedInSync",
    "assignedOutOfSync",
    "assignedUnkownSyncState"
)

while ($assignmentElapsed -lt ($MaxAssignmentWaitMinutes * 60)) {
    Start-Sleep -Seconds $AssignmentPollSeconds
    $assignmentElapsed += $AssignmentPollSeconds

    $betaUri = "https://graph.microsoft.com/beta/deviceManagement/windowsAutopilotDeviceIdentities/$($apDevice.id)"
    $betaResult = Invoke-GraphRequest -AccessToken $AccessToken -Uri $betaUri -Method GET

    $assignmentStatus = ([string]$betaResult.deploymentProfileAssignmentStatus).Trim()
    $assignmentDetail = ([string]$betaResult.deploymentProfileAssignmentDetailedStatus).Trim()
    $assignedDateTime = ([string]$betaResult.deploymentProfileAssignedDateTime).Trim()

    Write-Log "Assignment check after $assignmentElapsed sec: status='$assignmentStatus' detail='$assignmentDetail' assignedDateTime='$assignedDateTime'"

    if ($assignmentStatus -eq "failed") {
        throw "Autopilot profile assignment failed. Detailed status: $assignmentDetail"
    }

    $hasRealAssignedDate = $false
    if (-not [string]::IsNullOrWhiteSpace($assignedDateTime)) {
        try {
            $parsedAssignedDate = [datetime]$assignedDateTime
            if ($parsedAssignedDate -gt [datetime]"2000-01-01T00:00:00Z") {
                $hasRealAssignedDate = $true
                Write-Log "Detected valid assignment timestamp: $parsedAssignedDate"
            }
        }
        catch {
            Write-Log "Failed to parse assignedDateTime"
        }
    }

    if (($assignmentStatus -in $assignedStates) -or $hasRealAssignedDate) {
        $consecutiveAssignedChecks++
        Write-Log "Assignment confirmed $consecutiveAssignedChecks/$requiredAssignedChecks times"

        if ($consecutiveAssignedChecks -ge $requiredAssignedChecks) {
            $profileAssigned = $true
            break
        }
    }
    else {
        $consecutiveAssignedChecks = 0
        Write-Log "Assignment not ready yet. Continuing to wait."
    }
}

if (-not $profileAssigned) {
    throw "Timed out waiting for deployment profile assignment."
}

# ---------------------------
# FINALIZATION FLOW
# ---------------------------

Write-Log "Autopilot assignment confirmed. Waiting $PostAssignmentBufferSeconds seconds before first reboot."
Start-Sleep -Seconds $PostAssignmentBufferSeconds

Write-Log "Triggering FIRST reboot to initiate Autopilot profile download"
Stop-Transcript | Out-Null
shutdown /r /t 0
exit 0
}

catch {
    Write-Log "Fatal error: $($_.Exception.Message)"
    Stop-Transcript | Out-Null
    exit 1
}
