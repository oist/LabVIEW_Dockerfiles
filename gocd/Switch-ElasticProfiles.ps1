#Requires -Version 7.0
# Points GoCD elastic agent profiles at newly built images, using the GoCD API.
#
# A profile is updated when its Image property names one of the images in the manifest written by
# buildAllImages.ps1. Images are matched by name only (labview_2019_daqmx_gocd), ignoring any registry,
# organization and tag, so profiles using local images (oist/labview_2019_daqmx_gocd) are switched to the registry
# reference too. Other profiles are left unchanged.
# The Image values from before the change are saved to -BackupPath, which -RestorePath accepts to switch back.
#
# Examples:
#   .\Switch-ElasticProfiles.ps1 -ManifestPath images.json -WhatIf      # show the changes only
#   .\Switch-ElasticProfiles.ps1 -ManifestPath images.json
#   .\Switch-ElasticProfiles.ps1 -RestorePath profiles_before.json      # undo
[CmdletBinding(SupportsShouldProcess, DefaultParameterSetName = 'Manifest')]
Param(
  # Image list written by buildAllImages.ps1. With a registry, only images that were pushed are used.
  [Parameter(Mandatory, ParameterSetName = 'Manifest')]
  [string] $ManifestPath,

  # A file written to -BackupPath by an earlier run: set each listed profile back to its saved image.
  [Parameter(Mandatory, ParameterSetName = 'Restore')]
  [string] $RestorePath,

  [string] $BackupPath = 'profiles_before.json',

  # GoCD sets GO_SERVER_URL for jobs, for example https://127.0.0.1:8154/go
  [string] $ServerUrl = $env:GO_SERVER_URL,

  # Access token of a GoCD user allowed to edit elastic agent profiles.
  [string] $Token = $env:GOCD_API_TOKEN,

  # For an https server URL with a self-signed certificate (such as the agent's https://127.0.0.1:8154/go).
  [switch] $SkipCertificateCheck
)
$ErrorActionPreference = 'Stop'

If (!$ServerUrl) { throw 'No GoCD server URL: pass -ServerUrl, or set GO_SERVER_URL.' }
If (!$Token) { throw 'No GoCD API token: pass -Token, or set GOCD_API_TOKEN.' }
$api = $ServerUrl.TrimEnd('/') + '/api/elastic/profiles'

Function Invoke-GoCD {
  Param([string] $Uri, [string] $Method = 'Get', [string] $ETag, [object] $Body)
  $headers = @{ Authorization = "Bearer $Token"; Accept = 'application/vnd.go.cd+json' }
  $request = @{ Uri = $Uri; Method = $Method; Headers = $headers; SkipCertificateCheck = $SkipCertificateCheck }
  If ($ETag) { $headers['If-Match'] = $ETag }
  If ($Body) {
    $request.ContentType = 'application/json'
    $request.Body = $Body | ConvertTo-Json -Depth 6
  }
  Invoke-WebRequest @request
}

# The response body as an object. GoCD's media types (application/vnd.go.cd.v2+json) may be returned as bytes.
Function ConvertFrom-GoCDResponse($Response) {
  $content = $Response.Content
  If ($content -is [byte[]]) { $content = [System.Text.Encoding]::UTF8.GetString($content) }
  $content | ConvertFrom-Json
}

# registry.example.org/oist/labview_2019_daqmx_gocd:261220-ltsc2019-3 -> labview_2019_daqmx_gocd
Function Get-ImageName([string] $Reference) {
  (($Reference -split '@')[0] -split '/')[-1].Split(':')[0]
}

$profiles = @((ConvertFrom-GoCDResponse (Invoke-GoCD -Uri $api))._embedded.profiles)
$current = @($profiles | ForEach-Object {
  $image = ($_.properties | Where-Object { $_.key -eq 'Image' }).value
  If ($image) { [pscustomobject]@{ id = $_.id; image = $image } }
})

If ($PSCmdlet.ParameterSetName -eq 'Manifest') {
  $manifest = Get-Content $ManifestPath -Raw | ConvertFrom-Json
  $images = @($manifest.images | Where-Object { $_.pushed -or !$manifest.registry })
  If ($images.Count -eq 0) { throw "$ManifestPath lists no usable images (with a registry, only pushed images are used)." }
  $byName = @{}
  $images | ForEach-Object { $byName[$_.name] = $_.ref }
  $plan = @($current | ForEach-Object {
    $new = $byName[(Get-ImageName $_.image)]
    If ($new -and $new -ne $_.image) { [pscustomobject]@{ id = $_.id; from = $_.image; to = $new } }
  })
  $used = @($current | ForEach-Object { Get-ImageName $_.image })
  $unused = @($images | Where-Object { $_.name -notin $used -and $_.variant -ne 'nipm' } | ForEach-Object { $_.name })
  If ($unused) { Write-Host "Not used by any elastic profile: $($unused -join ', ')" }
} Else {
  $saved = Get-Content $RestorePath -Raw | ConvertFrom-Json
  $plan = @($current | ForEach-Object {
    $id = $_.id
    $new = ($saved | Where-Object { $_.id -eq $id }).image
    If ($new -and $new -ne $_.image) { [pscustomobject]@{ id = $id; from = $_.image; to = $new } }
  })
}

If ($plan.Count -eq 0) {
  Write-Host 'All matching elastic profiles already use these images; nothing to change.'
  Exit 0
}
$plan | Format-Table id, from, to -AutoSize | Out-Host

If (!$WhatIfPreference) {
  $current | ConvertTo-Json -AsArray | Set-Content -Path $BackupPath -Encoding utf8
  Write-Host "Saved the previous images of all elastic profiles to $BackupPath"
}

ForEach ($change in $plan) {
  If (!$PSCmdlet.ShouldProcess("elastic profile '$($change.id)'", "set Image to $($change.to)")) { continue }
  $uri = "$api/$([uri]::EscapeDataString($change.id))"
  $response = Invoke-GoCD -Uri $uri
  $etag = @($response.Headers['ETag'])[0]
  $elasticProfile = ConvertFrom-GoCDResponse $response
  # Send the profile back unchanged apart from Image (secure properties keep their encrypted value).
  $properties = @($elasticProfile.properties | ForEach-Object {
    If ($_.key -eq 'Image') { [ordered]@{ key = 'Image'; value = $change.to } }
    ElseIf ($null -ne $_.encrypted_value) { [ordered]@{ key = $_.key; encrypted_value = $_.encrypted_value } }
    Else { [ordered]@{ key = $_.key; value = $_.value } }
  })
  $body = [ordered]@{ id = $elasticProfile.id; cluster_profile_id = $elasticProfile.cluster_profile_id; properties = $properties }
  Invoke-GoCD -Uri $uri -Method Put -ETag $etag -Body $body | Out-Null
  Write-Host -ForegroundColor Green "Updated elastic profile '$($change.id)': $($change.to)"
}
