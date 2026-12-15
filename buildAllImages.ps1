#Requires -Version 7.0
# This script builds the base image (nipm_base, or nipm_base_gocd with -IncludeGoCD), then the LabVIEW images for each requested year.
# The LabVIEW images are built in chains, one per year and bitness, which run in parallel (up to -MaxParallel).
# Within a chain the images are built in series: the 32-bit cRIO and FPGA images build on the 32-bit base image's
# layers, while the 64-bit image shares nothing with them beyond the base image (bitness is used from the first RUN).
# Output from each build is printed with a "[<year> <x86|x64>]" prefix and also written to logs\<image>_<tag>.log.
# Each LabVIEW version's settings (feeds, licensing and activation versions) are in versions\<year>.psd1.
# The serial numbers are masked in the printed output and the log files.
#
# Examples:
#   .\buildAllImages.ps1 -LABVIEW_SERIAL_NUMBER "A123B456" -IncludeGoCD -Context windows
#   .\buildAllImages.ps1 -LABVIEW_SERIAL_NUMBER "A123B456" -IncludeGoCD -Registry registry.example.org -Push
#   .\buildAllImages.ps1 -LABVIEW_SERIAL_NUMBER "A123B456" -IncludeGoCD -Years 2021 -TagVersion 261214b-ltsc2019
#   .\buildAllImages.ps1 -SerialNumbers @{ '2019' = 'A123B456'; '2021' = 'C789D012'; '2021_FPGA' = 'E345F678' } -IncludeGoCD

# The validate pattern here protects against picking up '-LABVIEW_SERIAL_NUMBER="blah"' via positional parameter
[CmdletBinding(PositionalBinding=$false)]
Param(
  # Default serial number, for every LabVIEW version and product without a more specific entry in -SerialNumbers.
  # Only versions with Licensing = 'serial' (in versions\<year>.psd1) need one.
  [ValidatePattern("^[0-9A-z]*$")]
  [string]
  $LABVIEW_SERIAL_NUMBER,

  # Serial numbers for particular versions and products, keyed by '<year>' or '<year>_<product>', where the product
  # is LabVIEW, RealTime or FPGA. For each product the most specific entry is used: '<year>_<product>', then '<year>',
  # then -LABVIEW_SERIAL_NUMBER. For example @{ '2019' = 'A123B456'; '2021' = 'C789D012'; '2021_FPGA' = 'E345F678' }.
  [hashtable] $SerialNumbers = @{},

  # LabVIEW versions to build. Each needs a settings file, versions\<year>.psd1. Default: every version there.
  [string[]] $Years,

  # Tag of mcr.microsoft.com/windows/servercore to build on. It must not be newer than the OS of the host
  # running the containers (ltsc2019 for a Windows 10 host; see the README).
  [string] $BaseOS = "ltsc2019",

  # Tag for the built images. Defaults to the date and base OS, for example 261214-ltsc2019.
  # Each image is also tagged 'latest' locally, but only this tag is pushed.
  [string] $TagVersion,

  # Registry to tag the images for (and push to), as host or host:port, for example registry.example.org.
  # Without it, images are named <Organization>/<image> and stay local.
  [string] $Registry,

  # Namespace of the image names, after the registry.
  [string] $Organization = "oist",

  # Push the images after building them. Requires -Registry, and 'docker login <registry>' beforehand.
  [switch] $Push,

  # Docker context to use for all commands, for example 'windows'.
  [string] $Context,

  # Maximum number of image chains (one per year and bitness) built at the same time.
  # Lower it if the host runs short of memory, disk throughput or bandwidth.
  [ValidateRange(1, 16)]
  [int] $MaxParallel = 4,

  # Pull the servercore image before building the base image, to pick up its latest monthly patches.
  # Without it, a servercore image already on the host is reused.
  [switch] $Pull,

  # JSON file listing the images built (and pushed) by this run, for example for updating GoCD elastic profiles.
  # Default: logs\images_<TagVersion>.json. It is written on failure too, listing only the images that succeeded.
  [string] $ManifestPath,

  # Include or exclude GoCD from the images (default is excluded)
  [switch] $IncludeGoCD,
  [switch] $SkipGoCDConnection, # See below
  [string] $GO_SERVER_URL
)

$ErrorActionPreference = 'Stop'

If ($Push -and !$Registry) {
  # The images contain NI software and (with serial licensing) the serial number and activation,
  # so never push them to Docker Hub by default.
  throw "-Push requires -Registry (a private registry): the images contain the LabVIEW serial number."
}

# The settings for each LabVIEW version (versions\<year>.psd1).
$VersionsDir = Join-Path $PSScriptRoot 'versions'
$availableYears = @(Get-ChildItem -Path $VersionsDir -Filter '*.psd1' | ForEach-Object { $_.BaseName } | Sort-Object)
If (!$Years) { $Years = $availableYears }
$VersionSettings = @{}
ForEach ($year in $Years) {
  If ($year -notin $availableYears) {
    throw "There are no settings for LabVIEW $year`: add versions\$year.psd1 (available: $($availableYears -join ', '))."
  }
  $VersionSettings[$year] = Import-PowerShellDataFile (Join-Path $VersionsDir "$year.psd1")
}

# The products activated in each image variant, and the build argument that passes each product's serial number.
$VariantProducts = @{ base = @('LabVIEW'); crio = @('LabVIEW', 'RealTime'); fpga = @('LabVIEW', 'RealTime', 'FPGA') }
$SerialBuildArgNames = @{ LabVIEW = 'LABVIEW_SERIAL_NUMBER'; RealTime = 'RT_SERIAL_NUMBER'; FPGA = 'FPGA_SERIAL_NUMBER' }

# The serial number for a version and product: '<year>_<product>', then '<year>' in -SerialNumbers, then the default.
Function Resolve-SerialNumber([string] $Year, [string] $Product) {
  ForEach ($key in "${Year}_$Product", $Year) {
    If ($SerialNumbers[$key]) { return $SerialNumbers[$key] }
  }
  return $LABVIEW_SERIAL_NUMBER
}

# Check the licensing of every version before building anything, and collect the serial numbers to mask.
$Secrets = @()
ForEach ($year in $Years) {
  $licensing = $VersionSettings[$year].Licensing
  switch ($licensing) {
    'serial' {
      ForEach ($product in $SerialBuildArgNames.Keys) {
        $serial = Resolve-SerialNumber $year $product
        If (!$serial) {
          throw ("LabVIEW $year is licensed with a serial number (versions\$year.psd1), but there is none for $product`: " +
            "pass -LABVIEW_SERIAL_NUMBER, or -SerialNumbers with a '$year' or '${year}_$product' entry.")
        }
        If ($serial -notmatch '^[0-9A-Za-z]+$') { throw "The serial number for LabVIEW $year $product may only contain letters and digits." }
        $Secrets += $serial
      }
    }
    'server' {
      throw ("LabVIEW $year uses Licensing = 'server', which is not implemented yet: " +
        "the containers would need to configure the licence server when they start (see the README).")
    }
    'none' { }
    default { throw "Unknown Licensing value '$licensing' in versions\$year.psd1 (expected serial, server or none)." }
  }
}
$Secrets = @(@($Secrets) + @($SerialNumbers.Values) + @($LABVIEW_SERIAL_NUMBER) |
  Where-Object { $_ } | Sort-Object -Unique | Sort-Object -Property Length -Descending)
If (!$TagVersion) {
  $TagVersion = "$(Get-Date -Format 'yyMMdd')-$BaseOS"
}
$ImagePrefix = If ($Registry) { "$Registry/$Organization" } Else { $Organization }

# SkipGoCDConnection is intended for use when a GoCD server is not available at image build-time,
# but the images should still contain the go-agent and JVM to run it.
# In this case, the tags generated match those expected for use with GoCD, but the .jar files are
# not downloaded. In this case, the elastic agents (containers from these images) will need to download
# the JAR files and agent-plugins.zip file on every start. This makes the agents seem slower to start.
# The GoCD Server used to download these files does not need to be the same as the one that will be used
# for CI/CD, but should be the same version and have the same installed plugins to avoid needing to
# update on every call.

# Here 'vEthernet (nat)' is the name for the network on which the Windows Docker containers run by default.
# If your GoCD server is on a different host, set this IP address differently.
# The URL should end with the port, and then /go (http://<ip-address-or-hostname>:<port>/go)
If ($IncludeGoCD -and !$SkipGoCDConnection -and !$GO_SERVER_URL) {
  Write-Verbose "Using Get-NetIPAddress to determine host IP address to use for GoCD Server"
  $GO_SERVER_URL='http://' + (Get-NetIPAddress -InterfaceAlias "vEthernet (nat)" -AddressFamily "IPv4").IPAddress+':8153/go'
  Write-Verbose "Setting GO_SERVER_URL = '$GO_SERVER_URL'"
}

# The commit of this repository that the images were built from, recorded as a label.
$Revision = 'unknown'
Try {
  $sha = git -C $PSScriptRoot rev-parse --short HEAD 2>$null
  If ($LASTEXITCODE -eq 0 -and $sha) {
    $Revision = $sha + $(If (git -C $PSScriptRoot status --porcelain) { '-dirty' } Else { '' })
  }
} Catch {
  Write-Warning "Could not read the git revision of this repository: $_"
}

# Runs docker with the given arguments, printing the command and its output (with the secret masked)
# and appending the output to LogFile if given. Returns docker's exit code.
Function Invoke-Docker {
  Param(
    [Parameter(Mandatory)] [string[]] $Arguments,
    [string] $Context,
    [string] $Prefix = '',
    [string] $LogFile,
    [string[]] $Secrets
  )
  $ErrorActionPreference = 'Continue' # docker writes progress to stderr
  $allArgs = @(If ($Context) { '-c'; $Context }) + $Arguments
  $mask = { Param($text) ForEach ($secret in $Secrets) { If ($secret) { $text = $text.Replace($secret, '***') } }; $text }
  $command = & $mask "docker $($allArgs -join ' ')"
  Write-Host "$Prefix$command"
  If ($LogFile) { "> $command" | Out-File -FilePath $LogFile -Append }
  & docker @allArgs 2>&1 | ForEach-Object {
    $line = & $mask "$_"
    Write-Host "$Prefix$line"
    $line
  } | ForEach-Object { If ($LogFile) { $_ | Out-File -FilePath $LogFile -Append } }
  return $LASTEXITCODE
}

$LogDir = Join-Path $PSScriptRoot 'logs'
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
If (!$ManifestPath) { $ManifestPath = Join-Path $LogDir "images_$TagVersion.json" }
$ManifestPath = [System.IO.Path]::GetFullPath($ManifestPath, (Get-Location).Path)

Function Write-Manifest {
  Param([object[]] $Images)
  [ordered]@{
    tag = $TagVersion
    registry = $Registry
    revision = $Revision
    baseOS = $BaseOS
    images = @($Images)
  } | ConvertTo-Json -Depth 4 | Set-Content -Path $ManifestPath -Encoding utf8
  Write-Host "Wrote the list of built images to $ManifestPath"
}

Push-Location $PSScriptRoot
Try {
  # Build the base image
  # Both variants come from Dockerfile.BaseNIPM: the GoCD one adds OpenJDK and go-agent.ps1.
  $baseTarget = If ($IncludeGoCD) {'nipm_base_gocd'} Else {'nipm_base'}
  $baseImage = "$ImagePrefix/$baseTarget"
  $baseImageRef = "${baseImage}:$TagVersion"
  $baseBuildArgs = @(
    'build',
    '-t', "${baseImage}:$TagVersion",
    '-t', "${baseImage}:latest",
    '-f', 'Dockerfile.BaseNIPM',
    '--target', $baseTarget,
    '--build-arg', "BASE_OS_TAG=$BaseOS",
    '--label', "org.opencontainers.image.revision=$Revision",
    '--label', "jp.oist.windows.servercore=$BaseOS"
  )
  If ($Pull) { $baseBuildArgs += '--pull' }
  $baseBuildArgs += '.'
  $exitCode = Invoke-Docker -Context $Context -Secrets $Secrets -Prefix '[base] ' `
    -LogFile (Join-Path $LogDir "${baseTarget}_$TagVersion.log") -Arguments $baseBuildArgs
  If ($exitCode -ne 0) {
    Write-Manifest -Images @()
    Write-Error "Exiting because the base image build returned a non-zero exit code ($exitCode)." -ErrorAction Continue
    Exit $exitCode
  }
  $baseEntry = [pscustomobject]@{ name = $baseTarget; ref = $baseImageRef; year = $null; arch = $null; variant = 'nipm'; pushed = $false }
  If ($Push) {
    $exitCode = Invoke-Docker -Context $Context -Secrets $Secrets -Prefix '[base] ' -Arguments @('push', "${baseImage}:$TagVersion")
    If ($exitCode -ne 0) {
      Write-Manifest -Images @($baseEntry)
      Write-Error "Failed to push ${baseImage}:$TagVersion (exit code: $exitCode)." -ErrorAction Continue
      Exit $exitCode
    }
    $baseEntry.pushed = $true
  }

  # The _gocd targets download the agent files from the GoCD server, so are skipped with -SkipGoCDConnection.
  # The image names still carry the _gocd suffix, since go-agent.ps1 and the JDK are included (from the nipm_base_gocd base image).
  $TARGET_SUFFIX = If ($IncludeGoCD -and !$SkipGoCDConnection) { "_gocd" } Else { "" }
  $TAG_SUFFIX = If ($IncludeGoCD) { "_gocd" } Else { "" }

  Function createBuildConfig {
    Param(
      [Parameter(Mandatory=$true)]
      [string] $year
    )
    Process {
      return @(
        [pscustomobject]@{
          PSTypeName = "BuildConfig";
          description = "32-bit ${year}";
          bitness = "-x86";
          arch = "x86";
          variant = "base";
          target = "labview_base${TARGET_SUFFIX}";
          tagname = "labview_${year}_daqmx${TAG_SUFFIX}"
        }
        [pscustomobject]@{
          PSTypeName = "BuildConfig";
          description = "64-bit ${year}";
          bitness = "";
          arch = "x64";
          variant = "base";
          target = "labview_base${TARGET_SUFFIX}";
          tagname = "labview_${year}_64_daqmx${TAG_SUFFIX}"
        }
        [pscustomobject]@{
          PSTypeName = "BuildConfig";
          description = "${year} cRIO";
          bitness = "-x86";
          arch = "x86";
          variant = "crio";
          target = "labview_extended${TARGET_SUFFIX}";
          tagname = "labview_${year}_daqmx_crio${TAG_SUFFIX}"
        }
        [pscustomobject]@{
          PSTypeName = "BuildConfig";
          description = "${year} FPGA";
          bitness = "-x86";
          arch = "x86";
          variant = "fpga";
          target = "labview_fpga${TARGET_SUFFIX}";
          tagname = "labview_${year}_fpga${TAG_SUFFIX}"
        }
      )
    }
  }

  # One chain per year and bitness. The (longer) 32-bit chains are listed first, so they start first
  # when -MaxParallel is lower than the number of chains.
  $buildConfigs = ForEach ($y in $Years) { createBuildConfig $y | Add-Member -NotePropertyName year -NotePropertyValue $y -PassThru }
  # Licensing, and the serial number build arguments each image needs (none unless Licensing = 'serial').
  ForEach ($config in $buildConfigs) {
    $licensing = $VersionSettings[$config.year].Licensing
    $serialArgs = @()
    If ($licensing -eq 'serial') {
      ForEach ($product in $VariantProducts[$config.variant]) {
        $serialArgs += '--build-arg', "$($SerialBuildArgNames[$product])=$(Resolve-SerialNumber $config.year $product)"
      }
    }
    $config | Add-Member -NotePropertyName licensing -NotePropertyValue $licensing
    $config | Add-Member -NotePropertyName serialBuildArgs -NotePropertyValue $serialArgs
  }
  $chains = ForEach ($arch in 'x86', 'x64') {
    ForEach ($year in $Years) {
      [pscustomobject]@{ year = $year; arch = $arch; imageConfigs = @($buildConfigs | Where-Object { $_.year -eq $year -and $_.arch -eq $arch }) }
    }
  }
  $invokeDockerDefinition = ${function:Invoke-Docker}.ToString()

  # Chains run in parallel; the images within a chain are built in series
  $results = $chains | ForEach-Object -ThrottleLimit $MaxParallel -Parallel {
    ${function:Invoke-Docker} = $using:invokeDockerDefinition
    $year = $_.year
    $chainName = "$year $($_.arch)"
    $prefix = "[$chainName] "
    $failures = @()
    $built = @()
    ForEach ($config in $_.imageConfigs) {
      $image = "$using:ImagePrefix/$($config.tagname)"
      $tag = "${image}:$using:TagVersion"
      Write-Host "${prefix}Building the $($config.description) image ($tag)"
      $buildArgs = @(
        'build',
        '-t', $tag,
        '-t', "${image}:latest",
        '-f', 'Dockerfile.general',
        '--target', $config.target,
        '--build-arg', "BASE_IMAGE=$using:baseImageRef",
        '--build-arg', "year=$year",
        '--build-arg', "bitness=$($config.bitness)",
        '--label', "org.opencontainers.image.revision=$using:Revision",
        '--label', "jp.oist.windows.servercore=$using:BaseOS",
        '--label', "jp.oist.labview.year=$year",
        '--label', "jp.oist.labview.bitness=$($config.arch)",
        '--label', "jp.oist.labview.variant=$($config.variant)",
        '--label', "jp.oist.labview.licensing=$($config.licensing)"
      ) + $config.serialBuildArgs
      If ($using:GO_SERVER_URL) { $buildArgs += '--build-arg', "GO_SERVER_URL=$using:GO_SERVER_URL" }
      $buildArgs += '.'
      $logFile = Join-Path $using:LogDir "$($config.tagname)_$using:TagVersion.log"
      $exitCode = Invoke-Docker -Context $using:Context -Secrets $using:Secrets -Prefix $prefix `
        -LogFile $logFile -Arguments $buildArgs
      If ($exitCode -ne 0) {
        # Later images in this chain are skipped: they build on the failed one. Other chains continue.
        $failures += "build of $tag failed (exit code $exitCode, log: $logFile)"
        break
      }
      Write-Host -ForegroundColor Green "${prefix}Finished building the $($config.description) image ($tag)"
      $entry = [pscustomobject]@{ name = $config.tagname; ref = $tag; year = $year; arch = $config.arch; variant = $config.variant; licensing = $config.licensing; pushed = $false }
      If ($using:Push) {
        $exitCode = Invoke-Docker -Context $using:Context -Secrets $using:Secrets -Prefix $prefix -Arguments @('push', $tag)
        If ($exitCode -ne 0) {
          $failures += "push of $tag failed (exit code $exitCode)"
        } Else {
          $entry.pushed = $true
          Write-Host -ForegroundColor Green "${prefix}Pushed $tag"
        }
      }
      $built += $entry
    }
    [pscustomobject]@{ Chain = $chainName; Failures = $failures; Built = $built }
  }

  Write-Manifest -Images (@($baseEntry) + @($results | ForEach-Object { $_.Built }))

  $failed = @($results | Where-Object { $_.Failures.Count -gt 0 })
  If ($failed.Count -gt 0) {
    $failed | ForEach-Object { $_.Failures | ForEach-Object { Write-Host -ForegroundColor Red "Error: $_" } }
    Exit 1
  }
  Write-Host -ForegroundColor Green "Built $(If ($Push) { 'and pushed ' })all images with tag $TagVersion"
} Finally {
  Pop-Location
}
