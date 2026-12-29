#Requires -Version 5.1
Describe 'Manifest update policy' {
    BeforeAll {
        $manifests = @(Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'bucket') -Filter '*.json' -File | Sort-Object Name)
        $preferenceDoc = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'docs/features/app-update-preferences.md')
        $controlPattern = 'autoCheck|update_check_enabled|DisableUpdates|update --mode off'
    }

    It 'finds bucket manifests' {
        if ($manifests.Count -eq 0) { throw 'No bucket manifests found.' }
    }

    It 'documents Scoop update handling in every manifest notes' {
        foreach ($file in $manifests) {
            $manifest = Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json
            $notes = if ($manifest.notes -is [array]) { $manifest.notes -join "`n" } else { [string]$manifest.notes }
            if (-not $notes -or $notes -notmatch '(?i)\bscoop\b' -or $notes -notmatch '(?i)\bupdates?\b') {
                throw "$($file.Name) notes must document that Scoop handles updates."
            }
        }
    }

    It 'documents every manifest with an update preference in app-update-preferences.md' {
        foreach ($file in $manifests) {
            $manifest = Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json
            $hooks = @()
            if ($manifest.pre_install) { $hooks += (@($manifest.pre_install) -join "`n") }
            if ($manifest.post_install) { $hooks += (@($manifest.post_install) -join "`n") }
            if (($hooks -join "`n") -notmatch $controlPattern) { continue }
            $slug = [IO.Path]::GetFileNameWithoutExtension($file.Name)
            $namePattern = '(?i)\b' + (($slug -split '-') -join '[- ]') + '\b'
            if ($preferenceDoc -notmatch $namePattern) {
                throw "docs/features/app-update-preferences.md must document the update preference for $slug."
            }
        }
    }

    It 'documents automatic update disabling for every preference hook' {
        foreach ($file in $manifests) {
            $manifest = Get-Content -Raw -LiteralPath $file.FullName | ConvertFrom-Json
            $hooks = @()
            if ($manifest.pre_install) { $hooks += (@($manifest.pre_install) -join "`n") }
            if ($manifest.post_install) { $hooks += (@($manifest.post_install) -join "`n") }
            if (($hooks -join "`n") -notmatch $controlPattern) { continue }
            $notes = if ($manifest.notes -is [array]) { $manifest.notes -join "`n" } else { [string]$manifest.notes }
            if ($notes -notmatch '(?i)(automatic\s+updates?.*(?:disabled|off)|disables?.*in-app updates|update checks?.*disabled)') {
                throw "$($file.Name) notes must document its disabled automatic updates."
            }
        }
    }
}
