#requires -Version 7.0

$ErrorActionPreference = 'Stop'

foreach ($command in @('az', 'dotnet')) {
    if (-not (Get-Command $command -ErrorAction SilentlyContinue)) {
        throw "Required command '$command' was not found. See the deployment prerequisites in README.md."
    }
}

foreach ($variable in @('AZURE_ENV_NAME', 'AZURE_SUBSCRIPTION_ID', 'AZURE_LOCATION')) {
    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($variable))) {
        throw "Missing $variable. Configure it with 'azd env set $variable <value>' before running azd up."
    }
}

if ($env:AZURE_ENV_NAME -notmatch '^[a-zA-Z0-9_-]{1,64}$') {
    throw 'AZURE_ENV_NAME must contain 1-64 letters, numbers, underscores, or hyphens.'
}

$resourceGroupName = $env:AZURE_RESOURCE_GROUP
if ([string]::IsNullOrWhiteSpace($resourceGroupName)) {
    $resourceGroupName = "rg-expenseflow-$($env:AZURE_ENV_NAME)"
}

if ($resourceGroupName -notmatch '^[a-zA-Z0-9_().-]{1,90}$' -or $resourceGroupName.EndsWith('.')) {
    throw 'AZURE_RESOURCE_GROUP must be a valid Azure resource group name (1-90 letters, numbers, underscores, parentheses, hyphens, or periods, without a trailing period).'
}

$deploymentClientIpRanges = @()
if (-not [string]::IsNullOrWhiteSpace($env:AZURE_DEPLOYMENT_CLIENT_IP_RANGES)) {
    $deploymentClientIpRanges = @($env:AZURE_DEPLOYMENT_CLIENT_IP_RANGES.Split(',') | ForEach-Object {
            $range = $_.Trim()
            $parts = $range.Split('/')
            $address = $null
            $prefix = 0
            if ($parts.Count -gt 2 -or
                -not [Net.IPAddress]::TryParse($parts[0], [ref] $address) -or
                $address.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
                ($parts.Count -eq 2 -and (-not [int]::TryParse($parts[1], [ref] $prefix) -or $prefix -lt 0 -or $prefix -gt 32))) {
                throw "Invalid IPv4 address or CIDR range '$range' in AZURE_DEPLOYMENT_CLIENT_IP_RANGES."
            }
            if ($parts.Count -eq 2 -and $prefix -eq 31) {
                throw "Azure Storage does not support /31 firewall ranges. List the two individual IPv4 addresses instead of '$range'."
            }
            if ($parts.Count -eq 1 -or $prefix -eq 32) {
                $address.ToString()
            }
            else {
                "$($address.ToString())/$prefix"
            }
        })
}

$repositoryRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$deploymentPath = Join-Path $repositoryRoot ".azure/$($env:AZURE_ENV_NAME)/deployment"
New-Item -ItemType Directory -Force $deploymentPath | Out-Null
$parametersPath = Join-Path $deploymentPath 'main.parameters.json'
$healthModelDetailsMapPath = Join-Path $deploymentPath 'health-model-details.json'

$parameters = @{
    '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
    contentVersion = '1.0.0.0'
    parameters = @{
        deployments = @{
            value = @(
                @{
                    name = 'primary'
                    resourceGroupName = $resourceGroupName
                    location = $env:AZURE_LOCATION
                    environmentName = 'demo'
                }
            )
        }
        tags = @{ value = @{ 'azd-env-name' = $env:AZURE_ENV_NAME } }
        deploymentClientIpRanges = @{ value = $deploymentClientIpRanges }
    }
}
$parameters | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $parametersPath -Encoding utf8

$environmentHash = [Security.Cryptography.SHA256]::Create()
try {
    $deploymentSuffix = ([BitConverter]::ToString($environmentHash.ComputeHash([Text.Encoding]::UTF8.GetBytes($env:AZURE_ENV_NAME)))).Replace('-', '').Substring(0, 12).ToLowerInvariant()
}
finally {
    $environmentHash.Dispose()
}

$previousSubscription = az account show --query id --output tsv
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($previousSubscription)) {
    throw 'Could not determine the Azure CLI subscription. Run az login before azd up.'
}

try {
    az account set --subscription $env:AZURE_SUBSCRIPTION_ID
    if ($LASTEXITCODE -ne 0) {
        throw "Could not select Azure CLI subscription '$($env:AZURE_SUBSCRIPTION_ID)'."
    }

    & (Join-Path $PSScriptRoot 'Deploy-Infra.ps1') `
        -Location $env:AZURE_LOCATION `
        -ParametersFile $parametersPath `
        -InfraDeploymentName "expenseflow-$deploymentSuffix-infra" `
        -KeysDeploymentName "expenseflow-$deploymentSuffix-keys" `
        -HealthModelDetailsMapPath $healthModelDetailsMapPath

    & (Join-Path $PSScriptRoot 'Deploy-FunctionPackages.ps1') `
        -ResourceGroupName $resourceGroupName `
        -ArtifactsPath (Join-Path $deploymentPath 'function-packages') `
        -HealthModelDetailsMapPath $healthModelDetailsMapPath
}
finally {
    az account set --subscription $previousSubscription
    if ($LASTEXITCODE -ne 0) {
        throw "Could not restore Azure CLI subscription '$previousSubscription'."
    }
}

Write-Host "Deployment complete. Resource group: $resourceGroupName"
