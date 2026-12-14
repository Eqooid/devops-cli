. (Join-Path $PSScriptRoot '../../../devops.ps1')

function New-TestTransferStream {
    param([object[]]$Parts)
    $stream = [IO.MemoryStream]::new()
    foreach ($part in $Parts) {
        $bytes = if ($part -is [byte[]]) { $part } else { [Text.Encoding]::ASCII.GetBytes($part + "`n") }
        $stream.Write($bytes, 0, $bytes.Length)
    }
    $stream.Position = 0
    return $stream
}

Describe 'Programmatic remote file transfer' {
    BeforeEach {
        $script:fileBytes = [byte[]](0, 13, 10, 128, 255, 26)
        $script:localFile = Join-Path $TestDrive ("a [literal] {0}.bin" -f [Guid]::NewGuid().ToString('N'))
        $script:remoteFile = "/tmp/a [*] ' ; name.bin"
        $script:workerParts = @('DEVOPS_TRANSFER {"status":"Started"}')
        $script:childExit = 0
        $script:beforeWorker = { }
        $script:recordedInput = $null
        $script:requestData = $null
        Mock Invoke-SSHCommand {
            $encoded = ($Command -split ' ')[-1]
            $script:requestData = ConvertFrom-Json ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encoded)))
            & $script:beforeWorker
            $inputPipe = [IO.MemoryStream]::new()
            $outputPipe = New-TestTransferStream $script:workerParts
            $streamFailed = $false
            try { & $StreamAction $inputPipe $outputPipe }
            catch { $streamFailed = $true }
            $script:recordedInput = $inputPipe.ToArray()
            $inputPipe.Dispose()
            $outputPipe.Dispose()
            [pscustomobject]@{ ExitCode = $script:childExit; StreamFailed = $streamFailed }
        }
        Mock Show-Menu { throw 'Programmatic transfer opened a menu' }
    }

    It 'streams literal upload bytes and sends publication only after the staging response' {
        [IO.File]::WriteAllBytes($script:localFile, $script:fileBytes)
        $script:workerParts += 'DEVOPS_TRANSFER {"status":"Opening"}', 'DEVOPS_TRANSFER {"status":"Ready"}',
            'DEVOPS_TRANSFER {"status":"Staged"}', 'DEVOPS_TRANSFER {"status":"Success","cleanup":"Removed"}'
        $result = Invoke-RemoteFileTransfer -HostAlias selected -Direction Upload -Source $script:localFile -Destination $script:remoteFile
        $result.Success | Should Be $true
        $result.HostAlias | Should Be selected
        $result.CleanupStatus | Should Be Removed
        $result.ExitCode | Should Be 0
        $script:requestData.path | Should Be $script:remoteFile
        $script:requestData.overwrite | Should Be $false
        ($script:recordedInput -join ',') | Should Be ((@(83) + $script:fileBytes + 80) -join ',')
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 1 -Exactly -ParameterFilter {
            $BatchMode -and -not $PrepareAuthentication -and $HostAlias -eq 'selected' -and $Command -notmatch '[*;] name'
        }
        Assert-MockCalled Show-Menu -Scope It -Times 0 -Exactly
    }

    It 'downloads binary data to a literal drive-letter path and honors explicit batch mode' {
        $script:workerParts += 'DEVOPS_TRANSFER {"status":"Ready","length":6}', $script:fileBytes, 'DEVOPS_TRANSFER {"status":"Staged"}'
        $result = Invoke-RemoteFileTransfer selected Download $script:remoteFile $script:localFile -BatchMode -PrepareAuthentication
        $result.Success | Should Be $true
        ([IO.File]::ReadAllBytes($script:localFile) -join ',') | Should Be ($script:fileBytes -join ',')
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 1 -Exactly -ParameterFilter { $BatchMode }
    }

    It 'refuses an existing download destination before contacting SSH' {
        [IO.File]::WriteAllText($script:localFile, 'original')
        $result = Invoke-RemoteFileTransfer selected Download $script:remoteFile $script:localFile
        $result.Code | Should Be DestinationExists
        $result.Status | Should Be DestinationConflict
        [IO.File]::ReadAllText($script:localFile) | Should Be original
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 0 -Exactly
    }

    It 'preserves a file that appears after the initial check and discards its staging file' {
        $script:beforeWorker = { [IO.File]::WriteAllText($script:localFile, 'concurrent') }
        $script:workerParts += 'DEVOPS_TRANSFER {"status":"Ready","length":6}', $script:fileBytes, 'DEVOPS_TRANSFER {"status":"Staged"}'
        $result = Invoke-RemoteFileTransfer selected Download $script:remoteFile $script:localFile
        $result.Status | Should Be DestinationConflict
        $result.Code | Should Be DestinationAppeared
        $result.CleanupStatus | Should Be Removed
        [IO.File]::ReadAllText($script:localFile) | Should Be concurrent
        @(Get-ChildItem -LiteralPath $TestDrive -Filter '.devops-transfer-*').Count | Should Be 0
    }

    It 'cleans up a short download and keeps the old file even with overwrite approval' {
        [IO.File]::WriteAllText($script:localFile, 'original')
        $script:workerParts += 'DEVOPS_TRANSFER {"status":"Ready","length":100}', $script:fileBytes
        $script:childExit = 255
        $result = Invoke-RemoteFileTransfer selected Download $script:remoteFile $script:localFile -OverwritePolicy Replace
        $result.Status | Should Be TransportFailure
        $result.ExitCode | Should Be 255
        $result.CleanupStatus | Should Be Removed
        [IO.File]::ReadAllText($script:localFile) | Should Be original
    }

    It 'publishes a complete approved replacement after a successful native exit' {
        [IO.File]::WriteAllText($script:localFile, 'original')
        $script:workerParts += 'DEVOPS_TRANSFER {"status":"Ready","length":6}', $script:fileBytes, 'DEVOPS_TRANSFER {"status":"Staged"}'
        $result = Invoke-RemoteFileTransfer selected Download $script:remoteFile $script:localFile -OverwritePolicy Replace
        $result.Success | Should Be $true
        ([IO.File]::ReadAllBytes($script:localFile) -join ',') | Should Be ($script:fileBytes -join ',')
    }

    It 'keeps a locked old file if Windows rejects publication' {
        [IO.File]::WriteAllText($script:localFile, 'original')
        $script:workerParts += 'DEVOPS_TRANSFER {"status":"Ready","length":6}', $script:fileBytes, 'DEVOPS_TRANSFER {"status":"Staged"}'
        $held = [IO.File]::Open($script:localFile, 'Open', 'Read', 'Read')
        try {
            $result = Invoke-RemoteFileTransfer selected Download $script:remoteFile $script:localFile -OverwritePolicy Replace
            $result.Status | Should Be PublicationFailure
            $result.CleanupStatus | Should Be Removed
            [IO.File]::ReadAllText($script:localFile) | Should Be original
        }
        finally { $held.Dispose() }
    }

    It 'reports an unconfirmed upload stage after a lost stream without sending a commit byte' {
        [IO.File]::WriteAllBytes($script:localFile, $script:fileBytes)
        $script:workerParts += 'DEVOPS_TRANSFER {"status":"Opening"}', 'DEVOPS_TRANSFER {"status":"Ready"}'
        $script:childExit = 255
        $result = Invoke-RemoteFileTransfer selected Upload $script:localFile $script:remoteFile
        $result.Status | Should Be TransportFailure
        $result.CleanupStatus | Should Be Unconfirmed
        $result.TemporaryPath | Should Match '^/tmp/\.devops-transfer-[a-f0-9]{32}$'
        $result.PublicationUnconfirmed | Should Be $false
        ($script:recordedInput -join ',') | Should Be ((@(83) + $script:fileBytes) -join ',')
    }

    It 'reports uncertain publication when SSH drops after the commit request' {
        [IO.File]::WriteAllBytes($script:localFile, $script:fileBytes)
        $script:workerParts += 'DEVOPS_TRANSFER {"status":"Opening"}', 'DEVOPS_TRANSFER {"status":"Ready"}',
            'DEVOPS_TRANSFER {"status":"Staged"}'
        $script:childExit = 255
        $result = Invoke-RemoteFileTransfer selected Upload $script:localFile $script:remoteFile
        $result.Status | Should Be TransportFailure
        $result.PublicationUnconfirmed | Should Be $true
    }

    It 'distinguishes invalid paths, missing sources, directories, and missing parents' {
        (Invoke-RemoteFileTransfer selected Upload $script:localFile '-remote').Code | Should Be InvalidRemotePath
        (Invoke-RemoteFileTransfer selected Upload $script:localFile $script:remoteFile).Code | Should Be SourceMissing
        (Invoke-RemoteFileTransfer selected Upload $TestDrive $script:remoteFile).Code | Should Be SourceDirectory
        $missingParent = Join-Path $TestDrive 'missing\dest'
        (Invoke-RemoteFileTransfer selected Download $script:remoteFile $missingParent).Code | Should Be ParentMissing
        (Invoke-RemoteFileTransfer selected Download $script:remoteFile ($script:localFile + ':stream')).Code | Should Be UnsupportedPath
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 0 -Exactly
    }
}

Describe 'Binary SSH process boundary' {
    It 'preserves raw pipe bytes with a BOM-emitting console and reports the child exit code' {
        $recorder = @'
$sourcePipe = [Console]::OpenStandardInput()
$destinationPipe = [Console]::OpenStandardOutput()
$sourcePipe.CopyTo($destinationPipe)
$destinationPipe.Flush()
[Console]::Error.WriteLine('fixture diagnostic')
exit 29
'@
        $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($recorder))
        $received = [IO.MemoryStream]::new()
        $bytes = [byte[]](0, 13, 10, 128, 255, 26)
        $originalConsoleEncoding = [Console]::InputEncoding
        try {
            [Console]::InputEncoding = [Text.UTF8Encoding]::new($true)
            $native = Invoke-SSHStream -Executable (Join-Path $PSHOME 'powershell.exe') -Arguments @('-NoProfile', '-EncodedCommand', $encoded) -Action {
                param($stdin, $stdout)
                $stdin.Write($bytes, 0, $bytes.Length)
                $stdin.Dispose()
                $stdout.CopyTo($received)
            }
            $native.ExitCode | Should Be 29
            $native.StreamFailed | Should Be $false
            ($received.ToArray() -join ',') | Should Be ($bytes -join ',')
            ([Console]::InputEncoding.GetPreamble() -join ',') | Should Be '239,187,191'
        }
        finally {
            [Console]::InputEncoding = $originalConsoleEncoding
            $received.Dispose()
        }
    }
}

Describe 'File Transfer menu' {
    BeforeEach {
        $script:transferChoices = [Collections.Generic.Queue[int]]::new()
        $script:transferAnswers = [Collections.Generic.Queue[string]]::new()
        Mock Show-Menu { $script:transferChoices.Dequeue() }
        Mock Read-Host { $script:transferAnswers.Dequeue() }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'other' }; [pscustomobject]@{ Alias = 'selected' } }
        Mock Invoke-DevOpsAction { & $Action }
        Mock Invoke-RemoteFileTransfer { [pscustomobject]@{ Success = $true; Status = 'Success' } }
        Mock Write-Host { }
        Mock Write-DevOpsMessage { }
    }

    It 'routes Quick, Upload and Download from the root, using one profile selection per action' {
        foreach ($choice in @(13, 1, 2, 2, 2, 2, 3, 2, 0, 0)) { $script:transferChoices.Enqueue($choice) }
        foreach ($answer in @('/tmp/a', 'C:\a', 'yes', 'C:\b', '/tmp/b', 'yes', '/tmp/c', 'C:\c', 'yes')) {
            $script:transferAnswers.Enqueue($answer)
        }
        Start-DevOpsCLI
        Assert-MockCalled Show-Menu -Scope It -Times 3 -Exactly -ParameterFilter { $Title -eq 'SELECT SSH PROFILE' }
        Assert-MockCalled Invoke-RemoteFileTransfer -Scope It -Times 2 -Exactly -ParameterFilter {
            $HostAlias -eq 'selected' -and $Direction -eq 'Download' -and $PrepareAuthentication
        }
        Assert-MockCalled Invoke-RemoteFileTransfer -Scope It -Times 1 -Exactly -ParameterFilter {
            $HostAlias -eq 'selected' -and $Direction -eq 'Upload' -and $PrepareAuthentication
        }
    }

    It 'sends no transfer after cancellation, an empty profile list, or a declined review' {
        foreach ($choice in @(1, 0, 2, 2, 0)) { $script:transferChoices.Enqueue($choice) }
        foreach ($answer in @('C:\a', '/tmp/a', '')) { $script:transferAnswers.Enqueue($answer) }
        Show-RemoteFileTransferMenu
        Mock Get-SSHConfig { }
        foreach ($choice in @(3, 0)) { $script:transferChoices.Enqueue($choice) }
        Show-RemoteFileTransferMenu
        Assert-MockCalled Invoke-RemoteFileTransfer -Scope It -Times 0 -Exactly
    }

    It 'requires a second explicit approval to replace an existing destination' {
        Mock Invoke-RemoteFileTransfer {
            if ($OverwritePolicy -eq 'Replace') { [pscustomobject]@{ Status = 'Success'; Success = $true } }
            else { [pscustomobject]@{ Status = 'DestinationConflict'; Code = 'DestinationExists' } }
        }
        foreach ($choice in @(2, 2, 2, 2, 0)) { $script:transferChoices.Enqueue($choice) }
        foreach ($answer in @('C:\a', '/tmp/a', 'y', '', 'C:\a', '/tmp/a', 'y', 'yes')) {
            $script:transferAnswers.Enqueue($answer)
        }
        Show-RemoteFileTransferMenu
        Assert-MockCalled Invoke-RemoteFileTransfer -Scope It -Times 2 -Exactly -ParameterFilter { $OverwritePolicy -eq 'FailIfExists' }
        Assert-MockCalled Invoke-RemoteFileTransfer -Scope It -Times 1 -Exactly -ParameterFilter { $OverwritePolicy -eq 'Replace' }
    }
}

if ($env:DEVOPS_T22_WSL -eq '1') {
    Describe 'Windows-to-Ubuntu transfer fixtures' {
        It 'publishes both directions through the CLI, matches hashes and refuses overwrite' {
            $script:remoteFixture = (wsl.exe -d Ubuntu --exec mktemp -d).Trim()
            if ($LASTEXITCODE -ne 0 -or $script:remoteFixture -cnotmatch '\A/tmp/tmp\.[a-zA-Z0-9]+\z') {
                throw 'Could not create a disposable Ubuntu directory.'
            }
            try {
                $originalConsoleEncoding = [Console]::InputEncoding
                [Console]::InputEncoding = [Text.UTF8Encoding]::new($true)
                $script:remoteFile = "$script:remoteFixture/a [literal] name.bin"
                $sourceFile = Join-Path $TestDrive 'before [literal].bin'
                $download = Join-Path $TestDrive 'after [literal].bin'
                $replacement = Join-Path $TestDrive 'replacement.bin'
                $original = [byte[]](0..255) * 400
                [IO.File]::WriteAllBytes($sourceFile, $original)
                [IO.File]::WriteAllText($replacement, 'distinct replacement data')
                $expectedHash = (Get-FileHash -LiteralPath $sourceFile -Algorithm SHA256).Hash
                $script:transferChoices = [Collections.Generic.Queue[int]]::new()
                $script:transferAnswers = [Collections.Generic.Queue[string]]::new()
                foreach ($choice in @(13, 1, 1, 1, 3, 1, 2, 1, 0, 0)) { $script:transferChoices.Enqueue($choice) }
                foreach ($answer in @($sourceFile, $script:remoteFile, 'yes', $script:remoteFile, $download, 'yes',
                        $replacement, $script:remoteFile, 'yes', 'no')) { $script:transferAnswers.Enqueue($answer) }
                Mock Show-Menu { $script:transferChoices.Dequeue() }
                Mock Read-Host { $script:transferAnswers.Dequeue() }
                Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'ubuntu-fixture' } }
                Mock Invoke-DevOpsAction { & $Action }
                Mock Write-Host { }
                $script:fixtureErrors = [Collections.Generic.List[string]]::new()
                Mock Write-DevOpsMessage {
                    if ($Level -eq 'ERROR') { $script:fixtureErrors.Add($Message) }
                }
                Mock Invoke-SSHCommand {
                    $launcher = Get-Command wsl.exe -CommandType Application | Select-Object -First 1
                    Invoke-SSHStream -Executable $launcher.Source -Arguments @('-d','Ubuntu','--exec','sh','-c',$Command) -Action $StreamAction
                }

                Start-DevOpsCLI
                if ($script:fixtureErrors.Count) { throw ($script:fixtureErrors -join ' | ') }
                $remoteHash = wsl.exe -d Ubuntu --exec sha256sum -- $script:remoteFile
                $LASTEXITCODE | Should Be 0
                ($remoteHash -split ' ')[0] | Should Be $expectedHash
                (Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash | Should Be $expectedHash
                Assert-MockCalled Write-DevOpsMessage -Scope It -Times 2 -Exactly -ParameterFilter { $Level -eq 'OK' }
                Assert-MockCalled Write-DevOpsMessage -Scope It -Times 1 -Exactly -ParameterFilter { $Message -match 'destination was preserved' }
            }
            finally {
                if ($originalConsoleEncoding) { [Console]::InputEncoding = $originalConsoleEncoding }
                wsl.exe -d Ubuntu --exec rm -f -- "$script:remoteFixture/a [literal] name.bin"
                wsl.exe -d Ubuntu --exec rmdir -- $script:remoteFixture
            }
        }
    }
}
