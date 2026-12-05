[CmdletBinding()]
param (
    [string]$Location = "eastus",
    [string]$ResourceGroup = "rg-winserver-lab",
    [string]$VmName = "winlab-core-01",
    [string]$AdminUsername = "labadmin",
    [Parameter(Mandatory = $false)]
    [SecureString]$AdminPassword,
    [string[]]$PreferredSizes = @(
        "Standard_D2as_v5",
        "Standard_D2s_v5",
        "Standard_B2s",
        "Standard_B2ms"
    ),
    [string]$Image = "MicrosoftWindowsServer:WindowsServer:2025-datacenter-core-smalldisk:latest",
    [switch]$CheckOnly,
    [switch]$StopLab,
    [switch]$TearDown
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

if ($TearDown) {
    Write-Host "Deleting resource group '$ResourceGroup'..." -ForegroundColor Yellow
    az group delete --name $ResourceGroup --yes --no-wait
    return
}

if ($StopLab) {
    Write-Host "Deallocating VM '$VmName' in '$ResourceGroup'..." -ForegroundColor Yellow
    az vm deallocate --resource-group $ResourceGroup --name $VmName --output table
    return
}

Write-Host "Querying 2-vCPU VM SKUs in '$Location'..." -ForegroundColor Cyan

$rawSkus = az vm list-skus `
    --location $Location `
    --resource-type virtualMachines `
    --query "[?resourceType=='virtualMachines']" | ConvertFrom-Json

$twoVcpuSkus = foreach ($sku in $rawSkus) {
    $vcpuCap = ($sku.capabilities | Where-Object { $_.name -eq "vCPUs" } | Select-Object -First 1).value
    $memCap  = ($sku.capabilities | Where-Object { $_.name -eq "MemoryGB" } | Select-Object -First 1).value

    if ($vcpuCap -eq "2") {
        $locInfo = $sku.locationInfo | Where-Object { $_.location -eq $Location } | Select-Object -First 1
        $activeRestrictions = @($sku.restrictions | Where-Object {
            $_.type -eq "Location" -or
            $_.type -eq "Zone" -or
            $_.reasonCode -eq "NotAvailableForSubscription"
        })

        $reasons = ($activeRestrictions | ForEach-Object {
            if ($_.type -eq "Zone" -and $_.restrictionInfo.zones) {
                "$($_.reasonCode) (zones: $($_.restrictionInfo.zones -join ','))"
            }
            else {
                "$($_.reasonCode) ($($_.type))"
            }
        } | Select-Object -Unique) -join "; "

        $isRestricted = $activeRestrictions.Count -gt 0

        [PSCustomObject]@{
            Name         = $sku.name
            MemoryGB     = [double]$memCap
            Available    = (-not $isRestricted)
            Zones        = if ($locInfo -and $locInfo.zones) { ($locInfo.zones -join ",") } else { "none" }
            Restrictions = if ($reasons) { $reasons } else { "None" }
        }
    }
}

$availableTwoVcpu = $twoVcpuSkus | Where-Object { $_.Available } | Sort-Object Name

$matchedPreferred = foreach ($pref in $PreferredSizes) {
    $hit = $availableTwoVcpu | Where-Object { $_.Name -eq $pref } | Select-Object -First 1
    if ($hit) { $hit }
}

Write-Host "`nPreferred 2-vCPU SKUs available in '$Location':" -ForegroundColor Green
if ($matchedPreferred) {
    $matchedPreferred | Format-Table Name, MemoryGB, Zones, Restrictions -AutoSize
}
else {
    Write-Warning "None of your PreferredSizes were unrestricted in '$Location'."
}

if ($CheckOnly) {
    Write-Host "All unrestricted 2-vCPU SKUs in '$Location':" -ForegroundColor Cyan
    $availableTwoVcpu | Format-Table Name, MemoryGB, Zones -AutoSize

Write-Host "Current regional vCPU usage summary in '$Location':" -ForegroundColor Cyan
    $usage = az vm list-usage --location $Location | ConvertFrom-Json
    $usage |
        Where-Object { $_.currentValue -gt 0 -or $_.limit -gt 0 } |
        Select-Object @{Name = "Family"; Expression = { $_.name.localizedValue }}, @{Name = "Current"; Expression = { $_.currentValue }}, @{Name = "Limit"; Expression = { $_.limit }} |
        Format-Table -AutoSize
    return
}

if (-not $matchedPreferred) {
    throw "No unrestricted SKU found in PreferredSizes for '$Location'. Run with -CheckOnly to pick another 2-vCPU size and pass -PreferredSizes <size>."
}

$chosenSize = $matchedPreferred[0].Name
Write-Host "Deploying '$VmName' using SKU '$chosenSize' in '$Location'..." -ForegroundColor Yellow

if (-not $AdminPassword) {
    $AdminPassword = Read-Host "Enter local administrator password (12+ chars, upper/lower/number/symbol)" -AsSecureString
}
$BSTR = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($AdminPassword)
try {
    $plainPassword = [System.Runtime.InteropServices.Marshal]::PtrToStringAuto($BSTR)
}
finally {
    [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($BSTR)
}

az group create --name $ResourceGroup --location $Location --output none

az vm create `
    --resource-group $ResourceGroup `
    --name $VmName `
    --location $Location `
    --image $Image `
    --size $chosenSize `
    --admin-username $AdminUsername `
    --admin-password $plainPassword `
    --public-ip-sku Standard `
    --os-disk-delete-option Delete `
    --nic-delete-option Delete `
    --output table
