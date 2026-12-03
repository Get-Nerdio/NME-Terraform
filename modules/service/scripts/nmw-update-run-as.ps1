param
(
    [Parameter(Mandatory = $true)]
    [String] $sourceUri,
    [Parameter(Mandatory = $false)]
    [String] $azureEnv = "AzureCloud",
    [Parameter(Mandatory = $false)]
    [ValidateSet("Credentials", "Connection", "ManagedIdentity")]
    [string] $authType = "Connection"
)

Set-PSDebug -Strict
$ErrorActionPreference = 'stop'

$subscriptionId = Get-AutomationVariable -Name 'subscriptionId'
$resourceGroupName = Get-AutomationVariable -Name 'resourceGroupName'
$webAppName = Get-AutomationVariable -Name 'webAppName'

$mgmtUri = "https://management.azure.com"
$scmUriSuffix = ".scm.azurewebsites.net"

if ($azureEnv -eq "AzureUSGovernment") {
    $mgmtUri = "https://management.usgovcloudapi.net"
    $scmUriSuffix = ".scm.azurewebsites.us"
}

function Get-AuthHeader {
    if (-not (Get-Command Get-AzAccessToken).Parameters.AsSecureString) {
        return 'Bearer {0}' -f (Get-AzAccessToken).Token
    }

    $tokenPtr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR((Get-AzAccessToken -AsSecureString).Token)
    try {
        return 'Bearer {0}' -f [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($tokenPtr)
    } finally {
        [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($tokenPtr)
    }
}

function Get-AuthInfo {
    Param(
        [Parameter(Mandatory = $true)]
        [string]$SubscriptionId,
        [Parameter(Mandatory = $true)]
        [string]$ResourceGroupName,
        [Parameter(Mandatory = $true)]
        [string]$Name
    )
    $apiUri = "$mgmtUri/subscriptions/" + $SubscriptionId + "/resourceGroups/" + $ResourceGroupName + "/providers/Microsoft.Web/sites/" + $Name + "/publishxml?api-version=2016-08-01"
    $result = Invoke-RestMethod -Uri $apiUri -Headers @{Authorization = Get-AuthHeader} -Method POST -ContentType "application/json" -Body @{format = "WebDeploy" }
    [xml]$publishSettings = $result.InnerXml
    $website = $publishSettings.SelectSingleNode("//publishData/publishProfile[@publishMethod='MSDeploy']")
    $username = $webSite.userName
    $password = $webSite.userPWD
    $base64AuthInfo = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(("{0}:{1}" -f $username, $password)))
    return $base64AuthInfo
}

function Get-ApiUri {
    Param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [string]$Method
    )

    $apiUri = "https://" + $Name + $scmUriSuffix + "/api/" + $Method
    return $apiUri
}

function Start-WebAppJob {
    Param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [string]$AuthInfo
    )

    $apiUri = Get-ApiUri -Name $Name -Method "jobs/continuous/provision/start"
    Invoke-RestMethod -Uri $apiUri -Headers @{Authorization = ("Basic {0}" -f $AuthInfo) } -Method Post -DisableKeepAlive -ContentType ''
}

function Stop-WebAppJob {
    Param(
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [string]$AuthInfo
    )

    $apiUri = Get-ApiUri -Name $Name -Method "jobs/continuous/provision/stop"
    Invoke-RestMethod -Uri $apiUri -Headers @{Authorization = ("Basic {0}" -f $AuthInfo) } -Method Post -DisableKeepAlive -ContentType ''
}

function Publish-WebApp {
    Param(
        [Parameter(Mandatory = $true)]
        [string]$ArchivePath,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [string]$AuthInfo
    )

    $apiUri = Get-ApiUri -Name $Name -Method "publish?type=zip&clean=True"
    $timeOutMs = 900000

    $request = [System.Net.HttpWebRequest]::Create($apiUri)
    $request.Method = 'POST'
    $request.Headers.Add('Authorization', ("Basic {0}" -f $AuthInfo))
    $request.ContentType = 'multipart/form-data'
    $request.Timeout = $timeOutMs
    $request.ReadWriteTimeout = $timeOutMs
    $request.AllowWriteStreamBuffering = $false
    $request.SendChunked = $false
    $request.KeepAlive = $false

    $fileStream = [System.IO.File]::OpenRead($ArchivePath)
    try {
        $request.ContentLength = $fileStream.Length
        $requestStream = $request.GetRequestStream()
        try {
            $fileStream.CopyTo($requestStream, 81920)
        }
        finally {
            $requestStream.Dispose()
        }
    }
    finally {
        $fileStream.Dispose()
    }

    $response = $request.GetResponse()
    try {
        $reader = New-Object System.IO.StreamReader($response.GetResponseStream())
        try {
            $reader.ReadToEnd()
        }
        finally {
            $reader.Dispose()
        }
    }
    finally {
        $response.Dispose()
    }
}

function Invoke-CommandWithRetries {
    Param(
        [Parameter(Mandatory = $true)]
        [int]$MaxTries,
        [Parameter(Mandatory = $true)]
        [int]$SleepSeconds,
        [Parameter(Mandatory = $true)]
        [string]$ScriptName,
        [Parameter(Mandatory = $true)]
        [ScriptBlock]$ScriptToRun
    )

    $lastOutput = $null
    $success = $false
    for ($attempt = 1; ($attempt -le $MaxTries) -and !$success; $attempt++) {
        try {
            if ($attempt -ne 1) {
                Write-Output "Sleep for $SleepSeconds seconds...`r`n"
                Start-Sleep -Seconds $SleepSeconds
            }
            $lastOutput = Invoke-Command -ScriptBlock $ScriptToRun
            $success = $true
        }
        catch {
            Write-Output "$ScriptName attempt $attempt of $MaxTries failed with exception:`r`n$($_.Exception.Message)`r`n"
        }
    }

    Write-Output @{
        Success = $success
        Output  = $lastOutput
    }
}

function Start-AppServiceWithRetries {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ResourceGroupName,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [int]$MaxTries,
        [Parameter(Mandatory = $true)]
        [int]$SleepSeconds
    )

    Write-Output "Starting App Service..."
    $startAppServiceResult = $null
    Invoke-CommandWithRetries -MaxTries $MaxTries -SleepSeconds $SleepSeconds -ScriptName "Start App Service" `
        -ScriptToRun {
        $webApp = Get-AzWebApp -ResourceGroupName $ResourceGroupName -Name $Name
        if ($webApp.State -eq "Stopped") {
            $webApp = Start-AzWebApp -ResourceGroupName $ResourceGroupName -Name $Name
            Write-Output "Attempted to start web app"
        }
        else {
            $webApp = Restart-AzWebApp -ResourceGroupName $ResourceGroupName -Name $Name
            Write-Output "Attempted to restart web app"
        }
        Write-Output "Waiting 120 seconds..."
        Start-Sleep -Seconds 120
        Write-Output "Checking App Service status..."

        if ([System.Version]$webApp.SiteConfig.MinTlsVersion -ge "1.3") {
            $webApp = Get-AzWebApp -ResourceGroupName $ResourceGroupName -Name $Name
            if ($webApp.State -ne "Running") {
                throw "Unexpected App Service status: $($webApp.State)"
            }
        }
        else {
            Invoke-WebRequest -Uri "https://$($webApp.DefaultHostName)" -UseBasicParsing
        }
        return $webApp
    } | `
        ForEach-Object { if ($_ -is [string]) { Write-Output $_ } else { $startAppServiceResult = $_ } }

    if ($startAppServiceResult.Success) {
        Write-Output "Successfully started App Service`r`n"
    }
    else {
        Write-Output "Failed to start App Service`r`n"
    }
    Write-Output $startAppServiceResult.Output
}

function Start-ProvisionWebJobWithRetries {
    param (
        [Parameter(Mandatory = $true)]
        [string]$AuthInfo,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [int]$MaxTries,
        [Parameter(Mandatory = $true)]
        [int]$SleepSeconds
    )

    Write-Output "Starting provision web job.."
    $startWebJobResult = $null
    Invoke-CommandWithRetries -MaxTries $MaxTries -SleepSeconds $SleepSeconds -ScriptName "Start provision web job" `
        -ScriptToRun { Start-WebAppJob -AuthInfo $AuthInfo -Name $Name } | `
        ForEach-Object { if ($_ -is [string]) { Write-Output $_ } else { $startWebJobResult = $_ } }

    if ($startWebJobResult.Success) {
        Write-Output "Successfully started provision web job`r`n"
    }
    else {
        Write-Output "Failed to start provision web job`r`n"
    }
    Write-Output $startWebJobResult.Output
}

function Publish-AppWithRetries {
    param (
        [Parameter(Mandatory = $true)]
        [string]$ArchivePath,
        [Parameter(Mandatory = $true)]
        [string]$Name,
        [Parameter(Mandatory = $true)]
        [string]$AuthInfo,
        [Parameter(Mandatory = $true)]
        [int]$MaxTries,
        [Parameter(Mandatory = $true)]
        [int]$SleepSeconds
    )

    Write-Output "Publishing..."
    $publishResult = $null
    Invoke-CommandWithRetries -MaxTries $MaxTries -SleepSeconds $SleepSeconds -ScriptName "Publish web app" `
        -ScriptToRun { Publish-WebApp -ArchivePath $ArchivePath -AuthInfo $AuthInfo -Name $Name -Verbose } | `
        ForEach-Object { if ($_ -is [string]) { Write-Output $_ } else { $publishResult = $_ } }

    if ($publishResult.Success) {
        Write-Output "Successfully published`r`n"
    }
    else {
        Write-Output "Failed to publish`r`n"
    }
    Write-Output $publishResult.Output
}

Write-Output "Downloading package"

$packageZipPath = Join-Path -Path $env:TEMP -ChildPath ((New-Guid).ToString() + '.zip')
$packageDestPath = Join-Path -Path $env:TEMP -ChildPath (New-Guid)
$packageDestVersionPath = Join-Path -Path $packageDestPath -ChildPath 'version.txt'
$packageDestAppPath = Join-Path -Path $packageDestPath -ChildPath 'app.zip'
$packageScriptsPath = Join-Path -Path $packageDestPath -ChildPath 'nwm-scripts.psm1'

$webClient = New-Object System.Net.WebClient
try {
    $webClient.DownloadFile($sourceUri, $packageZipPath)
}
finally {
    $webClient.Dispose()
}

$size = (Get-Item -Path $packageZipPath).Length

Write-Output "Package downloaded: $size bytes"

Expand-Archive -Path $packageZipPath -DestinationPath $packageDestPath

if (Test-Path -Path $packageDestVersionPath) {
    Write-Output "Package info"
    Get-Content -Path $packageDestVersionPath | Write-Output
}

Import-Module -Name $packageScriptsPath

switch ($authType) {
    "Credentials" {
        Write-Output "Use automation credentials"
        $runAsCreds = Get-AutomationPSCredential -Name 'runAsCreds'
        Connect-AzAccount -Subscription $subscriptionId -Credential $runAsCreds -Environment $azureEnv
        break
    }
    "Connection" {
        Write-Output "Use automation connection (Run As account)"
        $connection = Get-AutomationConnection -Name AzureRunAsConnection
        Connect-AzAccount -ServicePrincipal -Tenant $connection.TenantID -Subscription $subscriptionId -ApplicationId $connection.ApplicationID -CertificateThumbprint $connection.CertificateThumbprint -Environment $azureEnv
        break
    }
    "ManagedIdentity" {
        Write-Output "Use managed identity"
        Connect-AzAccount -Identity -Subscription $subscriptionId -Environment $azureEnv
        break
    }
    Default {
        throw "Unknown auth type: $authType"
    }
}

NWM-Before-Publish -rg $resourceGroupName -appName $webAppName

Write-Output "Get App Service $webAppName"
Get-AzWebApp -ResourceGroupName $resourceGroupName -Name $webAppName

$authInfo = Get-AuthInfo -SubscriptionId $subscriptionId -ResourceGroupName $resourceGroupName -Name $webAppName

Write-Output "Stopping provision web job.."
$stopProvisionWebJobResult = $null
Invoke-CommandWithRetries -MaxTries 5 -SleepSeconds 30 -ScriptName "Stop provision web job" `
    -ScriptToRun { Stop-WebAppJob -AuthInfo $authInfo -Name $webAppName } | `
    ForEach-Object { if ($_ -is [string]) { Write-Output $_ } else { $stopProvisionWebJobResult = $_ } }

if (!$stopProvisionWebJobResult.Success) {
    Write-Output "Failed to stop provision web job, trying to start it back"

    Start-ProvisionWebJobWithRetries -AuthInfo $authInfo -Name $webAppName -MaxTries 3 -SleepSeconds 30

    throw "Failed to stop provision web job"
}
else {
    Write-Output "Successfully stopped provision web job`r`n"
    Write-Output $stopProvisionWebJobResult.Output
}


Write-Output "Stopping web app..."
$stopWebAppResult = $null
Invoke-CommandWithRetries -MaxTries 5 -SleepSeconds 30 -ScriptName "Stop web app" `
    -ScriptToRun { Stop-AzWebApp -ResourceGroupName $resourceGroupName -Name $webAppName } | `
    ForEach-Object { if ($_ -is [string]) { Write-Output $_ } else { $stopWebAppResult = $_ } }

if (!$stopWebAppResult.Success) {
    Write-Output "Failed to stop web app, trying to start App Service and provision web job"

    Start-AppServiceWithRetries -ResourceGroupName $resourceGroupName -Name $webAppName -MaxTries 3 -SleepSeconds 30

    Start-ProvisionWebJobWithRetries -AuthInfo $authInfo -Name $webAppName -MaxTries 3 -SleepSeconds 30

    throw "Failed to stop web app"
}
else {
    Write-Output "Successfully stopped web app`r`n"
    Write-Output $stopWebAppResult.Output
}

Publish-AppWithRetries -ArchivePath $packageDestAppPath -AuthInfo $authInfo -Name $webAppName -MaxTries 5 -SleepSeconds 30

Start-AppServiceWithRetries -ResourceGroupName $resourceGroupName -Name $webAppName -MaxTries 5 -SleepSeconds 30

Start-ProvisionWebJobWithRetries -AuthInfo $authInfo -Name $webAppName -MaxTries 5 -SleepSeconds 30

NWM-After-Publish -rg $resourceGroupName -appName $webAppName
