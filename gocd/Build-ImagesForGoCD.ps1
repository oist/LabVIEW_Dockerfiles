#Requires -Version 7.0
# Builds the GoCD images with buildAllImages.ps1 and pushes them to a private registry, from a GoCD job
# (see LabVIEW_Docker_Images.gocd.yaml in the GoCD_Configs repository).
#
# The registry login only lasts for the job: 'docker login' uses a temporary configuration directory
# (DOCKER_CONFIG, in the job's working directory), and the login and directory are removed again at the end.
#
# Environment variables, set by the pipeline:
#   REGISTRY_USER, REGISTRY_PASSWORD   (from GoCD secrets)
#   LABVIEW_SERIAL_NUMBER              Default serial number (from GoCD secrets), passed to -LABVIEW_SERIAL_NUMBER
#   LABVIEW_SERIAL_<year>, LABVIEW_SERIAL_<year>_<product>   Optional serial numbers for one version, or one product
#                   (LABVIEW, REALTIME or FPGA) of one version, passed in -SerialNumbers. For example
#                   LABVIEW_SERIAL_2021 or LABVIEW_SERIAL_2021_FPGA. Only versions with serial licensing need a serial.
#   REGISTRY        Registry host (and port), for example registry.example.org
#   BASE_OS         servercore tag of the base image (default ltsc2019)
#   MAX_PARALLEL    Optional, passed to -MaxParallel
#   CONTAINER_GO_SERVER_URL  Optional: the GoCD server URL as seen from the containers, passed to -GO_SERVER_URL.
#                   By default buildAllImages.ps1 uses the host's 'vEthernet (nat)' address. (GoCD's own GO_SERVER_URL
#                   variable is the agent's URL for the server, which containers usually cannot use.)
#   DOCKER_HOST     The Windows engine, for example npipe:////./pipe/dockerDesktopWindowsEngine
#   GO_PIPELINE_COUNTER  Set by GoCD, and added to the tag: <yyMMdd>-<BASE_OS>-<counter>
[CmdletBinding()]
Param(
  # Where buildAllImages.ps1 writes the list of built images (relative to the working directory).
  [string] $ManifestPath = 'images.json',

  # Only log out and remove the temporary Docker configuration (for the job's on_cancel task).
  [switch] $LogoutOnly
)
$ErrorActionPreference = 'Stop'

# Kept outside the repository checkout, so the image revision label is not marked '-dirty'.
$env:DOCKER_CONFIG = Join-Path (Get-Location) '.docker-config'

Function Remove-RegistryLogin {
  If (Test-Path $env:DOCKER_CONFIG) {
    If ($env:REGISTRY) { docker logout $env:REGISTRY | Out-Host }
    Remove-Item -Recurse -Force $env:DOCKER_CONFIG
  }
}

If ($LogoutOnly) {
  Remove-RegistryLogin
  Exit 0
}

ForEach ($name in 'REGISTRY', 'REGISTRY_USER', 'REGISTRY_PASSWORD') {
  If (![Environment]::GetEnvironmentVariable($name)) { throw "The environment variable $name is not set." }
}
$baseOS = If ($env:BASE_OS) { $env:BASE_OS } Else { 'ltsc2019' }
$counter = If ($env:GO_PIPELINE_COUNTER) { "-$env:GO_PIPELINE_COUNTER" } Else { '' }
$tag = "$(Get-Date -Format 'yyMMdd')-$baseOS$counter"

New-Item -ItemType Directory -Force -Path $env:DOCKER_CONFIG | Out-Null
Try {
  # Fail early if the Windows engine cannot be reached from this agent's account.
  docker version | Out-Host
  If ($LASTEXITCODE -ne 0) { throw "The Docker engine could not be reached (DOCKER_HOST=$env:DOCKER_HOST)." }

  $env:REGISTRY_PASSWORD | docker login $env:REGISTRY --username $env:REGISTRY_USER --password-stdin | Out-Host
  If ($LASTEXITCODE -ne 0) { throw "docker login to $env:REGISTRY failed." }

  # LABVIEW_SERIAL_2021 -> '2021', LABVIEW_SERIAL_2021_FPGA -> '2021_FPGA' (keys are matched case-insensitively).
  $serialNumbers = @{}
  ForEach ($variable in Get-ChildItem env:) {
    If ($variable.Name -match '^LABVIEW_SERIAL_(\d{4}(_[A-Za-z]+)?)$') { $serialNumbers[$Matches[1]] = $variable.Value }
  }
  If ($serialNumbers.Count) { Write-Host "Serial numbers given for: $(($serialNumbers.Keys | Sort-Object) -join ', ')" }

  $buildArgs = @{
    LABVIEW_SERIAL_NUMBER = $env:LABVIEW_SERIAL_NUMBER
    SerialNumbers = $serialNumbers
    IncludeGoCD = $true
    Registry = $env:REGISTRY
    Push = $true
    Pull = $true
    BaseOS = $baseOS
    TagVersion = $tag
    ManifestPath = $ManifestPath
  }
  If ($env:MAX_PARALLEL) { $buildArgs.MaxParallel = [int]$env:MAX_PARALLEL }
  If ($env:CONTAINER_GO_SERVER_URL) { $buildArgs.GO_SERVER_URL = $env:CONTAINER_GO_SERVER_URL }
  $global:LASTEXITCODE = 0
  & (Join-Path $PSScriptRoot '..\buildAllImages.ps1') @buildArgs
  $buildExitCode = $LASTEXITCODE
} Finally {
  Remove-RegistryLogin
}
Exit $buildExitCode
