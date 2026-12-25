#Requires -Version 5.1
param(
    [switch]$UsePester,
    [switch]$All
)

$ErrorActionPreference = 'Stop'
$repoRoot = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..'))

if ($UsePester) {
    Import-Module BuildHelpers -MinimumVersion '2.0.1'
    Import-Module Pester -MinimumVersion '5.2.0'
    $pesterConfig = New-PesterConfiguration -Hashtable @{
        Run    = @{
            Path     = $repoRoot
            PassThru = $true
        }
        Output = @{
            Verbosity = 'Detailed'
        }
    }
    $result = Invoke-Pester -Configuration $pesterConfig
    if ($result.Result -ne 'Passed') { throw 'Scoop bucket tests failed.' }
    return
}

$sw = [Diagnostics.Stopwatch]::StartNew()
$passed = 0
$failed = 0
$failures = New-Object 'System.Collections.Generic.List[string]'

function Record-Result {
    param([string]$Name, [scriptblock]$Body)
    try {
        & $Body
        $script:passed++
    } catch {
        $script:failed++
        $script:failures.Add("[-] $Name : $($_.Exception.Message) [$($_.InvocationInfo.ScriptName):$($_.InvocationInfo.ScriptLineNumber)]")
    }
}

# Launch background Python policy suite immediately when -All is requested
$pyProc = $null
$pyOutTask = $null
$pyErrTask = $null
if ($All) {
    $pyExe = $env:ZEPHYR_PYTHON
    if (-not $pyExe) {
        foreach ($cand in @('python3', 'python')) {
            $cmd = Get-Command $cand -ErrorAction SilentlyContinue
            if ($cmd -and $cmd.Source -notlike '*WindowsApps*') {
                $pyExe = $cmd.Source
                break
            }
        }
    }
    $pyCode = "import pathlib, sys, unittest; sys.path.insert(0, 'tools'); import product_policy as pp, test_product_policy as tp; r = unittest.TextTestRunner(verbosity=0).run(unittest.defaultTestLoader.loadTestsFromModule(tp)); assert r.wasSuccessful(), 'test_product_policy failed'; pp.documents(pathlib.Path('.'), False, False)"
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    if ($pyExe) {
        $psi.FileName = $pyExe
        $psi.Arguments = "-B -c `"$pyCode`""
    } else {
        $psi.FileName = 'uv'
        $psi.Arguments = "run --offline --no-cache --isolated --no-project python -B -c `"$pyCode`""
    }
    $psi.WorkingDirectory = $repoRoot
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $pyProc = [System.Diagnostics.Process]::Start($psi)
    $pyOutTask = $pyProc.StandardOutput.ReadToEndAsync()
    $pyErrTask = $pyProc.StandardError.ReadToEndAsync()
}

# Resolve Scoop home and manifest list, then launch fast CreateDefault2() RunspacePool
$scoopHome = if ($env:SCOOP_HOME) { $env:SCOOP_HOME } else { (Resolve-Path (scoop prefix scoop)).Path }
$bucketDir = Join-Path $repoRoot 'bucket'
if ($env:CI -eq 'true') {
    $changed = @(& git -C $repoRoot diff --name-only HEAD~1 HEAD -- 'bucket/*.json' 2>$null)
    $manifestFiles = @($changed | ForEach-Object { Join-Path $repoRoot $_ } | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf })
} else {
    $manifestFiles = @([IO.Directory]::EnumerateFiles($bucketDir, '*.json', [IO.SearchOption]::AllDirectories))
}

$maxWorkers = if ($All) { 2 } else { 1 }
$iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault2()
$pool = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspacePool(1, $maxWorkers, $iss, $Host)
$pool.Open()

$valPs = $null
$valAsync = $null
$valPs = [powershell]::Create()
$valPs.RunspacePool = $pool
$null = $valPs.AddScript({
    param($RepoRoot, $ScoopHome, $Files, $RunExcavator)
    $ErrorActionPreference = 'Stop'
    $ok = 0
    $errs = New-Object 'System.Collections.Generic.List[string]'

    # 1. Code syntax and style checks (single-pass equivalent of Scoop-00File.Tests.ps1)
    $exclusions = '[\\/]\.git[\\/]|[\\/]\.local-state[\\/]|\.sublime-workspace$|\.DS_Store$|supporting(\\|/)validator(\\|/)packages(\\|/)*'
    $psSyntaxBad = New-Object 'System.Collections.Generic.List[string]'
    $bomBad = New-Object 'System.Collections.Generic.List[string]'
    $eofBad = New-Object 'System.Collections.Generic.List[string]'
    $crlfBad = New-Object 'System.Collections.Generic.List[string]'
    $trailingBad = New-Object 'System.Collections.Generic.List[string]'
    $tabBad = New-Object 'System.Collections.Generic.List[string]'
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $rxBadCrlf = New-Object System.Text.RegularExpressions.Regex('(?<!\r)\n|\r(?!\n)', [System.Text.RegularExpressions.RegexOptions]::Compiled)
    $rxTrailWs = New-Object System.Text.RegularExpressions.Regex('(?m)[^\S\n]+$', [System.Text.RegularExpressions.RegexOptions]::Compiled)
    $rxLeadNonSpace = New-Object System.Text.RegularExpressions.Regex('(?m)^[ ]*[^\S \n]', [System.Text.RegularExpressions.RegexOptions]::Compiled)

    foreach ($file in [IO.Directory]::EnumerateFiles($RepoRoot, '*', [IO.SearchOption]::AllDirectories)) {
        if ($file -imatch $exclusions) { continue }
        $isPs = $file -imatch '\.(ps1|psm1)$'
        $isStyleTarget = ($file -inotmatch '\.(exe|zip|dll)$') -and ($file -inotmatch 'unformatted')
        if (-not $isPs -and -not $isStyleTarget) { continue }

        $bytes = [IO.File]::ReadAllBytes($file)
        $len = $bytes.Length
        $text = if ($len -gt 0) { $utf8.GetString($bytes) } else { '' }

        if ($isPs -and $len -gt 0) {
            $parseErrs = $null
            $null = [System.Management.Automation.PSParser]::Tokenize($text, [ref]$parseErrs)
            if ($parseErrs.Count -gt 0) { $psSyntaxBad.Add($file) }
        }
        if (-not $isStyleTarget) { continue }

        if ($len -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) { $bomBad.Add($file) }
        $isTestResults = $file -match 'TestResults\.xml'
        if (-not $isTestResults -and $len -gt 0 -and $bytes[$len - 1] -ne 0x0A) { $eofBad.Add($file) }

        if ($file -inotmatch '\.ya?ml$') {
            if ($len -eq 0) { $crlfBad.Add("File contents are null: $file") }
            elseif ($rxBadCrlf.IsMatch($text)) { $crlfBad.Add($file) }
        }

        $checkTabs = $file -inotmatch '(^|.)makefile$'
        if ($len -gt 0 -and (-not $isTestResults -or $checkTabs)) {
            $lfText = $text.Replace("`r`n", "`n").Replace("`r", "`n")
            $hasTrail = (-not $isTestResults) -and $rxTrailWs.IsMatch($lfText)
            $hasTab = $checkTabs -and $rxLeadNonSpace.IsMatch($lfText)
            if ($hasTrail -or $hasTab) {
                $lines = $lfText.Split("`n")
                $lineCount = $lines.Length
                if ($lineCount -gt 0 -and $lines[$lineCount - 1] -eq '' -and ($bytes[$len - 1] -eq 0x0A -or $bytes[$len - 1] -eq 0x0D)) { $lineCount-- }
                for ($i = 0; $i -lt $lineCount; $i++) {
                    $ln = $lines[$i]
                    if ($hasTrail -and $ln -match '\s+$') { $trailingBad.Add("File: $file, Line: $($i + 1)") }
                    if ($hasTab -and $ln -notmatch '^[ ]*(\S|$)') { $tabBad.Add("File: $file, Line: $($i + 1)") }
                }
            }
        }
    }

    if ($psSyntaxBad.Count -gt 0) { $errs.Add("[-] PowerShell syntax : $($psSyntaxBad -join '; ')") } else { $ok++ }
    if ($bomBad.Count -gt 0) { $errs.Add("[-] UTF-8 BOM : $($bomBad -join '; ')") } else { $ok++ }
    if ($eofBad.Count -gt 0) { $errs.Add("[-] Missing trailing newline : $($eofBad -join '; ')") } else { $ok++ }
    if ($crlfBad.Count -gt 0) { $errs.Add("[-] Non-CRLF line endings : $($crlfBad -join '; ')") } else { $ok++ }
    if ($trailingBad.Count -gt 0) { $errs.Add("[-] Trailing whitespace ($($trailingBad.Count)) : $($trailingBad -join '; ')") } else { $ok++ }
    if ($tabBad.Count -gt 0) { $errs.Add("[-] Leading tabs ($($tabBad.Count)) : $($tabBad -join '; ')") } else { $ok++ }

    # 2. Manifest schema validation (exact Scoop.Validator.dll)
    if ($Files.Count -gt 0) {
        Add-Type -Path (Join-Path $ScoopHome 'supporting\validator\bin\Scoop.Validator.dll')
        $validator = New-Object Scoop.Validator("$ScoopHome/schema.json", $true)
        $quotaExceeded = $false
        foreach ($mf in $Files) {
            if ($quotaExceeded) { continue }
            try {
                $null = $validator.Validate($mf)
                if ($validator.Errors.Count -gt 0) {
                    $errs.Add("[-] $mf : $($validator.ErrorsAsString)")
                } else {
                    $ok++
                }
            } catch {
                if ($_.Exception.Message -like '*The free-quota limit of 1000 schema validations per hour has been reached.*') {
                    $quotaExceeded = $true
                } else {
                    $errs.Add("[-] $mf : $($_.Exception.Message)")
                }
            }
        }
    }
    if ($RunExcavator) {
        try {
            & (Join-Path $RepoRoot '.github\scripts\test-excavator.ps1') | Out-Null
            $ok++
        } catch {
            $errs.Add("[-] test-excavator.ps1 : $($_.Exception.Message)")
        }
    }
    [pscustomobject]@{ Passed = $ok; Errors = $errs }
}).AddArgument($repoRoot).AddArgument($scoopHome).AddArgument($manifestFiles).AddArgument([bool]($All -and $PSVersionTable.PSVersion.Major -ge 7))
$valAsync = $valPs.BeginInvoke()

$pubPs = $null
$pubAsync = $null
if ($All -and $PSVersionTable.PSVersion.Major -ge 7) {
    $pubPs = [powershell]::Create()
    $pubPs.RunspacePool = $pool
    $null = $pubPs.AddScript({
        param($RepoRoot)
        $ErrorActionPreference = 'Stop'
        & (Join-Path $RepoRoot '.github\scripts\test-excavator-publish.ps1') | Out-Null
        'ok'
    }).AddArgument($repoRoot)
    $pubAsync = $pubPs.BeginInvoke()
}

# 2. Lightweight Pester-compatible runner for repo *.Tests.ps1 files
$script:__mockCalls = @{}
$script:__mockImpls = @{}
$script:__activeMocks = New-Object 'System.Collections.Generic.List[string]'
$script:__suite = $null

function Mock {
    param(
        [Parameter(Mandatory = $true, Position = 0)][string]$CommandName,
        [Parameter(Position = 1)][scriptblock]$MockWith = {}
    )
    if (-not $script:__mockCalls.ContainsKey($CommandName)) {
        $script:__mockCalls[$CommandName] = New-Object 'System.Collections.Generic.List[hashtable]'
    }
    if (-not $script:__activeMocks.Contains($CommandName)) {
        $script:__activeMocks.Add($CommandName)
    }
    $script:__mockImpls[$CommandName] = $MockWith
    $fnBody = @"
`$bound = @{}
`$i = 0
while (`$i -lt `$args.Count) {
    `$tok = `$args[`$i]
    if (`$tok -is [string] -and `$tok.StartsWith('-') -and `$tok.Length -gt 1) {
        `$k = `$tok.Substring(1).TrimEnd(':')
        if ((`$i + 1) -lt `$args.Count -and -not (`$args[`$i + 1] -is [string] -and `$args[`$i + 1].StartsWith('-'))) {
            `$bound[`$k] = `$args[`$i + 1]
            `$i += 2
        } else {
            `$bound[`$k] = `$true
            `$i += 1
        }
    } else {
        `$i += 1
    }
}
`$script:__mockCalls['$CommandName'].Add(`$bound)
& `$script:__mockImpls['$CommandName'] @args
"@
    Set-Item -Path "Function:script:$CommandName" -Value ([scriptblock]::Create($fnBody))
}

function Clear-Mocks {
    foreach ($name in $script:__activeMocks) {
        Remove-Item -Path "Function:$name" -ErrorAction SilentlyContinue
    }
    $script:__activeMocks.Clear()
    $script:__mockCalls.Clear()
    $script:__mockImpls.Clear()
}

function Should {
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipeline = $true)]$ActualValue,
        [switch]$Not,
        [Parameter()][object]$Be,
        [switch]$BeTrue,
        [switch]$BeFalse,
        [object]$BeOfType,
        [string]$Match,
        [switch]$Throw,
        [Parameter(Position = 0)][string]$ExpectedMessage,
        [string]$Invoke,
        [int]$Times = -1,
        [scriptblock]$ParameterFilter
    )
    begin {
        $collected = New-Object System.Collections.ArrayList
        $hasInput = $false
    }
    process {
        $hasInput = $true
        $null = $collected.Add($ActualValue)
    }
    end {
        $actual = if (-not $hasInput) { $null } elseif ($collected.Count -eq 1) { $collected[0] } else { ,$collected.ToArray() }
        if ($PSBoundParameters.ContainsKey('Invoke')) {
            $calls = if ($script:__mockCalls.ContainsKey($Invoke)) { $script:__mockCalls[$Invoke] } else { @() }
            $matched = 0
            foreach ($c in $calls) {
                if ($ParameterFilter) {
                    $ok = & {
                        foreach ($kv in $c.GetEnumerator()) { Set-Variable -Name $kv.Key -Value $kv.Value }
                        & $ParameterFilter
                    }
                    if ($ok) { $matched++ }
                } else {
                    $matched++
                }
            }
            if ($Times -ge 0) {
                $pass = ($matched -eq $Times)
                if ($Not) { $pass = -not $pass }
                if (-not $pass) { throw "Expected $Invoke to be called $Times time(s), got $matched." }
            } else {
                $pass = ($matched -gt 0)
                if ($Not) { $pass = -not $pass }
                if (-not $pass) { throw "Expected $Invoke to be called, got $matched." }
            }
            return
        }
        if ($Throw) {
            $threw = $false
            $msg = ''
            try { & $actual } catch { $threw = $true; $msg = $_.Exception.Message }
            $pass = $threw -and (-not $ExpectedMessage -or $msg -like $ExpectedMessage)
            if ($Not) { $pass = -not $threw }
            if (-not $pass) {
                if ($Not) { throw "Expected scriptblock not to throw, but threw: $msg" }
                throw "Expected scriptblock to throw$(if ($ExpectedMessage) { " matching '$ExpectedMessage'" }), got threw=$threw msg='$msg'."
            }
            return
        }
        if ($PSBoundParameters.ContainsKey('BeTrue')) {
            $pass = ($actual -eq $true)
            if ($Not) { $pass = -not $pass }
            if (-not $pass) { throw "Expected true, got '$actual'." }
            return
        }
        if ($PSBoundParameters.ContainsKey('BeFalse')) {
            $pass = ($actual -eq $false)
            if ($Not) { $pass = -not $pass }
            if (-not $pass) { throw "Expected false, got '$actual'." }
            return
        }
        if ($PSBoundParameters.ContainsKey('BeOfType')) {
            if ($BeOfType -is [type]) {
                $expectedType = $BeOfType
            } else {
                $tName = ([string]$BeOfType).Trim('[', ']')
                $acc = [psobject].Assembly.GetType('System.Management.Automation.TypeAccelerators')::Get
                $expectedType = if ($acc.ContainsKey($tName)) { $acc[$tName] } else { [type]$tName }
            }
            $pass = ($null -ne $actual) -and ($actual -is $expectedType)
            if ($Not) { $pass = -not $pass }
            if (-not $pass) { throw "Expected type $($expectedType.FullName), got $(if ($null -eq $actual) { 'null' } else { $actual.GetType().FullName })." }
            return
        }
        if ($PSBoundParameters.ContainsKey('Match')) {
            $pass = ([string]$actual -match $Match)
            if ($Not) { $pass = -not $pass }
            if (-not $pass) { throw "Expected '$actual' to match '$Match'." }
            return
        }
        if ($PSBoundParameters.ContainsKey('Be')) {
            if ($Be -is [array] -and $actual -is [array]) {
                $pass = ($Be.Length -eq $actual.Length)
                if ($pass) {
                    for ($idx = 0; $idx -lt $Be.Length; $idx++) {
                        if ($actual[$idx] -ne $Be[$idx]) { $pass = $false; break }
                    }
                }
            } else {
                $pass = ($actual -eq $Be)
            }
            if ($Not) { $pass = -not $pass }
            if (-not $pass) { throw "Expected '$Be', got '$actual'." }
            return
        }
        throw 'Unsupported Should assertion.'
    }
}

function BeforeAll { param([scriptblock]$Scriptblock) $script:__suite.BeforeAll.Add($Scriptblock) }
function BeforeEach { param([scriptblock]$Scriptblock) $script:__suite.BeforeEach.Add($Scriptblock) }
function AfterEach { param([scriptblock]$Scriptblock) $script:__suite.AfterEach.Add($Scriptblock) }
function AfterAll { param([scriptblock]$Scriptblock) $script:__suite.AfterAll.Add($Scriptblock) }
function It { param([string]$Name, [scriptblock]$Test) $script:__suite.Tests.Add(@{ Name = $Name; Body = $Test }) }

function Describe {
    param([string]$Name, [scriptblock]$Fixture)
    $prevSuite = $script:__suite
    $script:__suite = @{
        Name       = $Name
        BeforeAll  = New-Object 'System.Collections.Generic.List[scriptblock]'
        BeforeEach = New-Object 'System.Collections.Generic.List[scriptblock]'
        AfterEach  = New-Object 'System.Collections.Generic.List[scriptblock]'
        AfterAll   = New-Object 'System.Collections.Generic.List[scriptblock]'
        Tests      = New-Object 'System.Collections.Generic.List[hashtable]'
    }
    $tdRoot = Join-Path ([IO.Path]::GetTempPath()) ('zephyr-td-' + [guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $tdRoot -Force
    $TestDrive = $tdRoot
    try {
        & $Fixture
        foreach ($ba in $script:__suite.BeforeAll) { . $ba }
        foreach ($t in $script:__suite.Tests) {
            Record-Result "$Name :: $($t.Name)" {
                try {
                    foreach ($be in $script:__suite.BeforeEach) { . $be }
                    . $t.Body
                } finally {
                    foreach ($ae in $script:__suite.AfterEach) { . $ae }
                    Clear-Mocks
                }
            }
        }
    } finally {
        try {
            foreach ($aa in $script:__suite.AfterAll) { . $aa }
        } finally {
            $script:__suite = $prevSuite
            if ([IO.Directory]::Exists($tdRoot)) {
                [IO.Directory]::Delete($tdRoot, $true)
            }
        }
    }
}

$testFiles = @([IO.Directory]::EnumerateFiles($repoRoot, '*.Tests.ps1', [IO.SearchOption]::TopDirectoryOnly) |
    Where-Object { [IO.Path]::GetFileName($_) -ne 'Scoop-Bucket.Tests.ps1' } |
    Sort-Object)

foreach ($tf in $testFiles) {
    . $tf
}

# Run tray portable migration on main thread (mutates $env:APPDATA, serialized with AgentSpeed.Tests.ps1)
if ($All -and $PSVersionTable.PSVersion.Major -ge 7) {
    Record-Result 'test-tray-portable.ps1' {
        & (Join-Path $repoRoot '.github\scripts\test-tray-portable.ps1') | Out-Null
    }
}

# 3. Await parallel background RunspacePool tasks
try {
    if ($valPs) {
        try {
            $valOut = $valPs.EndInvoke($valAsync)
            if ($valPs.HadErrors) {
                foreach ($e in $valPs.Streams.Error) {
                    $failed++
                    $failures.Add("[-] Manifest validator : $($e.Exception.Message)")
                }
            } elseif ($valOut.Count -gt 0) {
                $passed += $valOut[0].Passed
                foreach ($err in $valOut[0].Errors) {
                    $failed++
                    $failures.Add($err)
                }
            }
        } catch {
            $failed++
            $failures.Add("[-] Manifest validator : $($_.Exception.Message)")
        } finally {
            $valPs.Dispose()
        }
    }

    if ($pubPs) {
        try {
            $null = $pubPs.EndInvoke($pubAsync)
            if ($pubPs.HadErrors) {
                foreach ($e in $pubPs.Streams.Error) {
                    $failed++
                    $failures.Add("[-] test-excavator-publish.ps1 : $($e.Exception.Message)")
                }
            } else {
                $passed++
            }
        } catch {
            $failed++
            $failures.Add("[-] test-excavator-publish.ps1 : $($_.Exception.Message)")
        } finally {
            $pubPs.Dispose()
        }
    }

} finally {
    $pool.Dispose()
}

# Await background Python policy tests
if ($pyProc) {
    try {
        $pyProc.WaitForExit()
        $pyOut = $pyOutTask.GetAwaiter().GetResult()
        $pyErr = $pyErrTask.GetAwaiter().GetResult()
        if ($pyProc.ExitCode -ne 0) {
            $failed++
            $failures.Add("[-] python policy suite (exit $($pyProc.ExitCode)) : $pyOut $pyErr")
        } else {
            $passed += 2
        }
    } finally {
        $pyProc.Dispose()
    }
}

$sw.Stop()
Write-Host ("Tests completed in {0:N2}s`nTests Passed: {1}, Failed: {2}" -f $sw.Elapsed.TotalSeconds, $passed, $failed)
if ($failed -gt 0) {
    foreach ($f in $failures) { Write-Host $f -ForegroundColor Red }
    throw 'Scoop bucket tests failed.'
}
