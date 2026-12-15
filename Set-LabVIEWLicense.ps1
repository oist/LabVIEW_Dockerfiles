# Licenses a LabVIEW product during the image build, according to the Licensing setting in the version settings
# (versions\<year>.psd1)
#   serial  activate with NI License Manager, using a serial number from a build argument (environment variable):
#           LABVIEW_SERIAL_NUMBER for LabVIEW, RT_SERIAL_NUMBER for the Real-Time module and FPGA_SERIAL_NUMBER for
#           the FPGA module. The module serials fall back to LABVIEW_SERIAL_NUMBER (for example a suite serial number).
#   server  nothing to do here: the network licence server is configured when the container starts
#   none    nothing to do (for example LabVIEW 2026+, started with --headless for CI)
[CmdletBinding(PositionalBinding=$false)]
Param(
  [Parameter(Mandatory)]
  [ValidateSet('LabVIEW', 'RealTime', 'FPGA')]
  [string] $Product,

  [string] $SettingsPath = 'C:\labview-version.psd1',

  [string] $NilmUtilPath = 'C:\Program Files (x86)\National Instruments\Shared\License Manager\Bin\nilmUtil.exe',

  [string] $LicenseDirectory = 'C:\ProgramData\National Instruments\License Manager\Licenses'
)
$ErrorActionPreference = 'Stop'

$settings = Import-PowerShellDataFile $SettingsPath
switch ($settings.Licensing) {
  'serial' { }
  'server' { Write-Host "$Product will use the network licence server, configured when the container starts."; return }
  'none'   { Write-Host "$Product is not licensed in this image (Licensing = 'none')."; return }
  default  { throw "Unknown Licensing value '$($settings.Licensing)' in $SettingsPath (expected serial, server or none)." }
}

$packageName = @{ LabVIEW = 'LabVIEW_PDS_PKG'; RealTime = 'LabVIEW_RealTime_PKG'; FPGA = 'LabVIEW_FPGA_PKG' }[$Product]
$version = $settings.Activation[$Product]
If (!$version) { throw "Activation.$Product is missing from $SettingsPath." }

$serialVariable = @{ LabVIEW = 'LABVIEW_SERIAL_NUMBER'; RealTime = 'RT_SERIAL_NUMBER'; FPGA = 'FPGA_SERIAL_NUMBER' }[$Product]
$serialNumber = [Environment]::GetEnvironmentVariable($serialVariable)
If (!$serialNumber) { $serialNumber = $env:LABVIEW_SERIAL_NUMBER }
If (!$serialNumber) {
  $arguments = If ($serialVariable -eq 'LABVIEW_SERIAL_NUMBER') { $serialVariable } Else { "$serialVariable or LABVIEW_SERIAL_NUMBER" }
  throw "No serial number for $Product`: pass the build argument $arguments."
}

# The serial number is deliberately not printed.
Write-Host "Activating $packageName version $version"
$process = Start-Process $NilmUtilPath -Wait -PassThru `
  -ArgumentList "-s", "-activate", $packageName, "-version", $version, "-serialnumber", $serialNumber

# Fail the build rather than produce an image that is silently unlicensed.
$licenseFiles = @(Get-ChildItem -Path $LicenseDirectory -Filter "$packageName*" -ErrorAction SilentlyContinue)
If ($licenseFiles.Count -eq 0) {
  throw "Activation of $packageName $version failed: no licence file in $LicenseDirectory (nilmUtil exit code $($process.ExitCode))."
}
Write-Host "Licence files: $(($licenseFiles | ForEach-Object Name) -join ', ') (nilmUtil exit code $($process.ExitCode))"
