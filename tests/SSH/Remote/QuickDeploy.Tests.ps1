$root = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $PSScriptRoot))
. (Join-Path $root 'devops.ps1')

Describe 'Selectable deployment rollback' {
    It 'keeps stable IDs when navigating pages with duplicate labels and unavailable releases' {
        $history = @{ Releases = @(1..11 | ForEach-Object {
            [pscustomobject]@{ ReleaseId = ('{0:x32}' -f $_); Label = 'web=fixture/demo:release'
                DeployedAt = '2026-12-10T03:01:00Z'; Available = ($_ -ne 10); Reason = 'PreviousImageUnavailable' }
        }) }
        $script:rollbackChoices = [Collections.Generic.Queue[int]]::new()
        foreach ($choice in 10, 11) { $script:rollbackChoices.Enqueue($choice) }
        Mock Show-Menu { $script:rollbackChoices.Dequeue() }
        Mock Read-Host { '' }
        Select-DeploymentRollbackRelease $history | Should Be $history.Releases[10].ReleaseId
        Assert-MockCalled Show-Menu -Scope It -Times 1 -Exactly -ParameterFilter {
            $Title -eq 'SELECT ROLLBACK RELEASE' -and $Items.Count -eq 11 -and $InitialChoice -eq 1
        }
        Assert-MockCalled Show-Menu -Scope It -Times 1 -Exactly -ParameterFilter {
            $Title -eq 'SELECT ROLLBACK RELEASE' -and $Items.Count -eq 11 -and $InitialChoice -eq 10 -and
                $Items[9] -like '*Unavailable (PreviousImageUnavailable)*'
        }
    }

    It 'reviews the exact page-two release for each project and releases sudo before local key input' {
        $script:historyTerminalActive = $false
        $script:reviewedReleaseIds = [Collections.Generic.List[string]]::new()
        $script:historyActions = [Collections.Generic.List[string]]::new()
        $script:detailsRequested = $false
        $script:menuKeys = [Collections.Generic.Queue[string]]::new()
        foreach ($keys in @(
            'RightArrow,D7', 'D5', 'D1', 'D1', 'RightArrow,D2',
            'D5', 'D1', 'D2', 'RightArrow,DownArrow,Enter',
            'D5', 'D1', 'D1', 'RightArrow,Escape',
            'D0', 'D0'
        )) { $script:menuKeys.Enqueue($keys) }

        Mock Clear-Host {}
        Mock Wait-DevOpsInput {}
        Mock Write-Host {}
        Mock Show-DeploymentRollbackDetails {}
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'fixture' } }
        Mock Initialize-SSHAuthentication {}
        Mock Read-DeploymentChoice { $true } -ParameterFilter { $Prompt -like 'Retry Docker access*' }
        Mock Show-Menu {
            if ($script:historyTerminalActive) { throw 'The SSH terminal still owns keyboard input.' }
            $index = if ($InitialChoice) { $InitialChoice - 1 } else { 0 }
            foreach ($keyName in ($script:menuKeys.Dequeue() -split ',')) {
                $character = if ($keyName -match '^D[0-9]$') { [char]$keyName[1] } else { [char]0 }
                $key = [ConsoleKeyInfo]::new($character, [ConsoleKey]$keyName, $false, $false, $false)
                $state = Resolve-MenuKey -Key $key -Count $Items.Count -Index $index
                if ($state.Choice -ge 0) { return $state.Choice }
                $index = $state.Index
            }
            throw "No choice was made in $Title"
        }
        Mock Start-QuickDeploySudoSession {
            if ($script:historyTerminalActive) { throw 'An SSH terminal is already attached.' }
            $script:historyTerminalActive = $true
            [pscustomobject]@{ Id = 'fixture' }
        }
        Mock Stop-QuickDeploySudoSession { $script:historyTerminalActive = $false }
        Mock Invoke-QuickDeployWorker {
            $script:historyActions.Add($Request.Action)
            if (-not $SudoSession) {
                return [pscustomobject]@{ Status = 'PermissionDenied'; SudoSocket = 'a' * 64; Uid = 1000 }
            }
            if (-not $script:historyTerminalActive) { throw 'The sudo SSH terminal was not reopened.' }
            switch ($Request.Action) {
                history_projects {
                    [pscustomobject]@{ Status = 'OK'; Projects = @(
                        [pscustomobject]@{ Project = 'demo'; Directory = '/srv/demo' }
                        [pscustomobject]@{ Project = 'demo-two'; Directory = '/srv/demo-two' }
                    ) }
                }
                history_inspect {
                    if ($Request.ReleaseId) {
                        $script:reviewedReleaseIds.Add("$($Request.Project)|$($Request.Directory)|$($Request.ReleaseId)")
                        return [pscustomobject]@{ Status = 'OK'; ReleaseId = $Request.ReleaseId; Review = 'b' * 64
                            Project = $Request.Project; Directory = $Request.Directory
                            SelectedBackupId = 'c' * 32
                            PreviousCompletionUnconfirmed = $true }
                    }
                    $offset = if ($Request.Project -eq 'demo') { 32 } else { 64 }
                    [pscustomobject]@{ Status = 'OK'; Pending = $true; PreviousCompletionUnconfirmed = $true
                        Releases = @(1..11 | ForEach-Object {
                            [pscustomobject]@{ ReleaseId = ('{0:x8}{0:x24}' -f ($offset + $_)); BackupId = 'c' * 32; Label = 'Repeated label'; Available = $true }
                        }) }
                }
                confirm {
                    if ($Request.ConfirmPrompt -cne "Apply rollback to $($Request.ReleaseId.Substring(0, 8))?" -or
                        -not $Request.ConfirmDetails) {
                        throw 'The sudo terminal received the wrong rollback prompt.'
                    }
                    if (-not $script:detailsRequested) {
                        $script:detailsRequested = $true
                        return [pscustomobject]@{ Status = 'OK'; Approved = $false; Details = $true }
                    }
                    [pscustomobject]@{ Status = 'OK'; Approved = $false }
                }
                default { throw "Unexpected history action: $($Request.Action)" }
            }
        }

        Start-DevOpsCLI

        ($script:reviewedReleaseIds -join ',') | Should Be ('demo|/srv/demo|{0:x8}{0:x24},demo-two|/srv/demo-two|{1:x8}{1:x24}' -f 43, 75)
        $script:menuKeys.Count | Should Be 0
        $script:historyTerminalActive | Should Be $false
        @($script:historyActions | Where-Object { $_ -ceq 'confirm' }).Count | Should Be 3
        Assert-MockCalled Show-DeploymentRollbackDetails -Scope It -Times 1 -Exactly
        $script:historyActions -contains 'history_apply' | Should Be $false
    }

    It 'performs no rollback when the operator backs out or declines the reviewed plan' {
        $project = [pscustomobject]@{ Project = 'demo'; Directory = '/srv/demo' }
        $script:selectedRollback = 'a' * 32
        Mock Initialize-SSHAuthentication {}
        Mock Invoke-QuickDeployWorker {
            if ($Request.Action -ceq 'history_apply') { throw 'Unexpected rollback' }
            if ($Request.ReleaseId) {
                if ($Request.ReleaseId -cne $script:selectedRollback) { throw 'Wrong release ID' }
                return [pscustomobject]@{ Status = 'OK'; Project = $Request.Project; Directory = $Request.Directory
                    ReleaseId = $Request.ReleaseId; SelectedBackupId = 'c' * 32; Review = 'b' * 64 }
            }
            [pscustomobject]@{ Status = 'OK'; Releases = @([pscustomobject]@{
                ReleaseId = $script:selectedRollback; BackupId = 'c' * 32; Label = 'Repeated label'; Available = $true
            }) }
        }
        (Invoke-QuickDeployHistory selected $project -SelectRelease {} -ConfirmRollback {
            throw 'Back opened confirmation'
        }).Status | Should Be OperatorCancelled
        (Invoke-QuickDeployHistory selected $project -SelectRelease { $script:selectedRollback } -ConfirmRollback {
            param($plan)
            if ($plan.ReleaseId -cne $script:selectedRollback) { throw 'Wrong plan ID' }
            $false
        }).Status | Should Be OperatorCancelled
        Assert-MockCalled Invoke-QuickDeployWorker -Scope It -Times 0 -Exactly -ParameterFilter {
            $Request.Action -ceq 'history_apply'
        }
    }

    It 'stops when the reviewed project, directory, or restore point differs from the selection' {
        $project = [pscustomobject]@{ Project = 'demo'; Directory = '/srv/demo' }
        $script:reviewId = 'a' * 32
        $script:restoreId = 'b' * 32
        Mock Initialize-SSHAuthentication {}
        Mock Invoke-QuickDeployWorker {
            if ($Request.Action -ne 'history_inspect') { throw "Unexpected action $($Request.Action)" }
            if ($Request.ReleaseId) { return $script:reviewFrame }
            [pscustomobject]@{ Status = 'OK'; Releases = @([pscustomobject]@{
                ReleaseId = $script:reviewId; BackupId = $script:restoreId; Available = $true
            }) }
        }
        $script:reviewFrame = [pscustomobject]@{ Status = 'OK'; Project = 'demo'; Directory = '/srv/demo'
            ReleaseId = $script:reviewId; SelectedBackupId = $script:restoreId; Review = 'c' * 64 }
        foreach ($mismatch in @{ Project = 'demoA'; Directory = '/srv/other'; ReleaseId = 'e' * 32; SelectedBackupId = 'd' * 32 }.GetEnumerator()) {
            $original = $script:reviewFrame.($mismatch.Key)
            $script:reviewFrame.($mismatch.Key) = $mismatch.Value
            (Invoke-QuickDeployHistory selected $project -SelectRelease { $script:reviewId } -ConfirmRollback {
                throw 'A different target reached confirmation'
            }).Status | Should Be RollbackTargetChanged
            $script:reviewFrame.($mismatch.Key) = $original
        }
        (Invoke-QuickDeployHistory selected $project -SelectRelease { $script:reviewId } -ConfirmRollback {
            param($plan, $terminal, $target)
            $target.Server = 'other'
            $true
        }).Status | Should Be RollbackTargetChanged
    }

    It 'offers verification from rollback history without requesting or applying a restore plan' {
        $project = [pscustomobject]@{ Project = 'demo'; Directory = '/srv/demo' }
        Mock Initialize-SSHAuthentication {}
        Mock Invoke-QuickDeployWorker { [pscustomobject]@{ Status = 'OK'; Pending = $true; CanVerify = $true; Releases = @() } }
        Mock Show-Menu { 1 } -ParameterFilter { $ActionLabel -ceq 'Verify Current Deployment' -and $Items.Count -eq 0 }
        (Invoke-QuickDeployHistory selected $project -SelectRelease {
            param($history)
            Select-DeploymentRollbackRelease $history
        } -ConfirmRollback { throw 'Verification requested a rollback confirmation' }).Status | Should Be VerifyPending
        Assert-MockCalled Invoke-QuickDeployWorker -Scope It -Times 1 -Exactly
    }

    It 'selects a rollback even when the previous operation has no completion receipt' {
        $release = [pscustomobject]@{ ReleaseId = 'a' * 32; Label = 'v1'; Active = $true; Available = $true }
        $history = [pscustomobject]@{ Pending = $true; PreviousCompletionUnconfirmed = $true; Releases = @($release) }
        Mock Show-Menu { 1 }
        Select-DeploymentRollbackRelease $history | Should Be $release.ReleaseId
        Assert-MockCalled Show-Menu -Scope It -Times 1 -Exactly -ParameterFilter {
            $Items.Count -eq 1 -and $Items[0] -like '*Active / Available*'
        }
    }
}

Describe 'Deployment screen output' {
    BeforeEach {
        $script:screen = [Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:screen.Add([string]$Object) }
        $script:displayPlan = @{ Project = 'demo'; TargetDirectory = '/srv/releases/demo' }
    }

    It 'keeps the three-service rollback review short and exposes full details on request' {
        $oldId = '160e19ca' + ('a' * 24)
        $selectedId = '160e19ca' + ('b' * 24)
        $backupId = '26ebeb78' + ('e' * 24)
        $target = [pscustomobject]@{
            Server = 'ubuntu-dev'; Project = 'demo'; Directory = '/srv/demo'; ReleaseId = $selectedId; BackupId = $backupId
            ShortCurrentRelease = Get-DeploymentIdPrefix $oldId @($oldId,$selectedId)
            ShortRelease = Get-DeploymentIdPrefix $selectedId @($oldId,$selectedId)
            ShortBackup = Get-DeploymentIdPrefix $backupId @($backupId)
        }
        $plan = [pscustomobject]@{
            Services = @('api','web','worker'); CurrentReleaseId = $oldId; DeployedAt = '2026-12-10T03:01:00Z'
            CurrentImageReferences = @{ api = 'fixture/api:v3'; web = 'fixture/web:v3'; worker = 'fixture/worker:stable' }
            SelectedImageReferences = @{ api = 'fixture/api:v1'; web = 'fixture/web:v1'; worker = 'fixture/worker:stable' }
            CurrentImages = @{ worker = 'sha256:11111111' + ('c' * 56) }
            Images = @{ worker = 'sha256:11111111' + ('d' * 56) }
        }
        $arrow = [char]0x2192
        Show-DeploymentRollbackReview $plan $target
        ($script:screen -join "`n") | Should Be (@(
            'Rollback review', 'Server: ubuntu-dev', 'Project: demo', "Release: 160e19caa $arrow 160e19cab",
            'Backup to restore: 26ebeb78', '', 'Services', "  api: v3 $arrow v1", "  web: v3 $arrow v1",
            "  worker: 11111111c $arrow 11111111d", '', 'Enter d for full review details.'
        ) -join "`n")

        $script:screen.Clear()
        Show-DeploymentRollbackDetails $plan $target
        $details = $script:screen -join "`n"
        foreach ($value in $oldId,$selectedId,$backupId,'/srv/demo',$plan.Images.worker,$plan.DeployedAt,'fixture/api:v1') {
            $details | Should Match ([regex]::Escape($value))
        }
    }

    It 'keeps complete values inside the width at 80 and 120 columns' {
        $path = '/srv/' + ('customer notifications/' * 8) + 'compose.yaml'
        $image = 'registry.example.invalid/customer-notifications/backend@sha256:' + ('a' * 64)
        foreach ($width in 80,120) {
            foreach ($value in $path,$image) {
                $script:screen.Clear()
                Write-DeploymentField 'Long value' $value -Width $width
                $script:screen[0] | Should Be 'Long value:'
                @($script:screen | Where-Object { $_.Length -ge $width }).Count | Should Be 0
                @($script:screen | Where-Object { $_ -match '\s$' }).Count | Should Be 0
                (($script:screen | Select-Object -Skip 1 | ForEach-Object { $_.Substring(2) }) -join '') | Should Be $value
            }
        }
        $script:screen.Clear()
        Write-DeploymentField 'Optional value' $null
        $script:screen.Count | Should Be 0
    }

    It 'prints a preflight blocker once with its next step' {
        $check = New-DeploymentFinding 'Destination' $true FAIL 'Target is missing.' $null 'Choose the deployment directory.'
        $report = Get-DeploymentReadiness fixture $null @($check) ([DateTimeOffset]::UtcNow)
        Show-DeploymentPreflight $report demo /srv/demo
        @($script:screen | Where-Object { $_ -match 'Target is missing' }).Count | Should Be 1
        ($script:screen -join "`n") | Should Match 'Next step: Choose the deployment directory'
    }

    It 'uses compact labels, wraps prose between words, and adds one line between sections' {
        Show-DevOpsHeader 'Quick Deploy'
        Write-DeploymentField 'Server' 'ubuntu-dev'
        $reason = ("The image was checked.`r`n    " + ('A usable backup remains for this project. ' * 3))
        Write-DeploymentField 'Warning' $reason -Width 80
        Show-DeploymentServices @(
            [pscustomobject]@{ Service = 'api'; DockerHealth = 'healthy' }
            [pscustomobject]@{ Service = 'web'; DockerHealth = 'healthy' }
        )
        $output = $script:screen -join "`n"
        $output | Should Match '^Quick Deploy\nServer: ubuntu-dev\nWarning: The image'
        $output | Should Match '\n\nServices\n  Service: api\n  Docker health: healthy\n  Service: web'
        $output | Should Not Match '\n\n\n|\n +\n| +\n|: {2,}'
        $warning = ($script:screen | Select-Object -Skip 2 -First 3) -join ' '
        ($warning -replace '\s+', ' ').Trim() | Should Be ("Warning: " + ($reason -replace '\s+', ' ').Trim())
    }

    It 'wraps a long rollback approval while preserving the complete target and the default No' {
        $targetProject = 'customer-notifications-platform-production-release-candidate'
        $prompt = Get-QuickDeployApprovalPrompt Rollback 'ubuntu-dev' $targetProject ('a' * 32)
        Mock Read-Host { '' } -ParameterFilter { $Prompt -ceq 'Approve [y/N]' }
        (Read-DeploymentChoice $prompt -DefaultNo -Width 80) | Should BeNullOrEmpty
        (($script:screen -join ' ') -replace '\s+', ' ').Trim() | Should Be $prompt
        Assert-MockCalled Read-Host -Scope It -Times 1 -Exactly
    }

    It 'shows each release image and verified ID with Docker health' {
        $webId = 'sha256:' + ('a' * 64)
        $apiId = 'sha256:' + ('b' * 64)
        $services = @(
            [pscustomobject]@{ Service = 'web'; Image = 'fixture/web:v2'; ImageId = $webId; DockerHealth = 'healthy' }
            [pscustomobject]@{ Service = 'api'; Image = 'fixture/api:v3'; ImageId = $apiId; DockerHealth = 'healthy' }
        )
        Show-QuickDeployResult ([pscustomobject]@{
            Success = $true; DeploymentOutcome = 'VERIFIED'; ComposePublished = $true; ComposeOutcome = 'COMPLETED'
            RequestedVersion = 'fixture/web:v2'; Services = $services
        }) fixture $script:displayPlan
        $output = $script:screen -join "`n"
        foreach ($value in @('fixture/web:v2', 'fixture/api:v3', $webId, $apiId)) {
            $output | Should Match ([regex]::Escape($value))
        }
        @($script:screen | Where-Object { $_ -match 'Docker health: healthy' }).Count | Should Be 2
        $output | Should Not Match 'RequestedVersion'
    }

    It 'distinguishes a lost apply reply, a Compose error, and a failed health check' {
        foreach ($case in @(
            @{ Stage = 'Apply'; Code = 'TransportUnverified'; Published = $null; Compose = 'UNVERIFIED'; Status = 'UNVERIFIED'
                Reason = 'no verified reply to the apply request'; Publication = 'Unknown'; Workload = 'Unknown' }
            @{ Stage = 'Apply'; Code = 'ComposeUpFailed'; Published = $true; Compose = 'FAILED'; Status = 'FAILED'
                Reason = 'Docker Compose returned an error'; Publication = 'Confirmed'; Workload = 'Not completed' }
            @{ Stage = 'Health'; Code = 'HttpHealthFailed'; Published = $true; Compose = 'COMPLETED'; Status = 'FAILED'
                Reason = 'HTTP health check failed for web'; Publication = 'Confirmed'; Workload = 'Failed' }
        )) {
            $script:screen.Clear()
            $report = [pscustomobject]@{
                Stage = $case.Stage; OutcomeCode = $case.Code; ComposePublished = $case.Published
                ComposeOutcome = $case.Compose; Status = $case.Status; Service = 'web'
            }
            Show-QuickDeployResult $report fixture $script:displayPlan
            $output = $script:screen -join "`n"
            $output | Should Match $case.Reason
            $output | Should Match "Compose publication: $($case.Publication)"
            $output | Should Match "Workload verification: $($case.Workload)"
            $output | Should Not Match 'Recheck'
        }
    }

    It 'reports verification-only success and mentions a cleared marker only when confirmed' {
        $report = [pscustomobject]@{
            Success = $true; Status = 'SUCCESS'; DeploymentOutcome = 'NOT STARTED'; PendingMarkerCleared = $false
        }
        Show-QuickDeployResult $report fixture $script:displayPlan -VerifyPendingRelease
        $output = $script:screen -join "`n"
        $output | Should Match 'recorded as the rollback baseline'
        $output | Should Not Match 'Pending marker cleared|NOT STARTED|Compose completion'

        $script:screen.Clear()
        $report.PendingMarkerCleared = $true
        Show-QuickDeployResult $report fixture $script:displayPlan -VerifyPendingRelease
        ($script:screen -join "`n") | Should Match 'Running release verified\. Pending marker cleared\.'
    }

    It 'keeps the rollback target and release after a lost reply and shows health on success' {
        $script:releaseId = 'a' * 32
        $script:rollbackReviewDropped = $false
        $script:rollbackApplyCalls = 0
        Mock Select-SSHProfile { [pscustomobject]@{ Alias = 'fixture' } }
        Mock Show-Menu { 1 }
        Mock Read-Host { 'y' }
        Mock Initialize-SSHAuthentication {}
        Mock Invoke-QuickDeployWorker {
            switch ($Request.Action) {
                history_projects {
                    [pscustomobject]@{ Status = 'OK'; Projects = @([pscustomobject]@{ Project = 'demo'; Directory = '/srv/releases/demo' }) }
                }
                history_inspect {
                    if ($Request.ReleaseId) {
                        if ($script:rollbackReviewDropped) {
                            return [pscustomobject]@{ Status = 'TransportUnverified'; Published = $null }
                        }
                        [pscustomobject]@{ Status = 'OK'; Project = $Request.Project; Directory = $Request.Directory
                            ReleaseId = $script:releaseId; SelectedBackupId = 'c' * 32; Review = 'b' * 64 }
                    } else {
                        $release = [pscustomobject]@{ ReleaseId = $script:releaseId; BackupId = 'c' * 32; Label = 'fixture/web:v1'; Available = $true }
                        [pscustomobject]@{ Status = 'OK'; Releases = @($release) }
                    }
                }
                history_apply {
                    $script:rollbackApplyCalls++
                    $script:rollbackResult
                }
                default { throw "Unexpected action $($Request.Action)" }
            }
        }

        $script:rollbackResult = [pscustomobject]@{ Status = 'TransportUnverified'; Published = $null }
        Show-DeploymentRollback
        $result = ($script:screen -join "`n") -split 'Rollback Result' | Select-Object -Last 1
        $result | Should Match 'Server: fixture'
        $result | Should Match 'Project: demo'
        $result | Should Match 'Deployment directory: /srv/releases/demo'
        $result | Should Match "Release: $script:releaseId"
        $result | Should Match 'Rollback outcome unknown'
        Assert-MockCalled Read-Host -Scope It -Times 1 -Exactly -ParameterFilter {
            $Prompt -ceq 'Apply rollback to aaaaaaaa? [y/N]'
        }

        $script:screen.Clear()
        $script:rollbackResult = [pscustomobject]@{
            Status = 'OK'; StageCleanup = 'UNVERIFIED'; StagingPath = '/srv/releases/demo/.staging'
            Runtime = @([pscustomobject]@{ Service = 'web'; ImageId = 'sha256:' + ('a' * 64); DockerHealth = 'healthy' })
        }
        Show-DeploymentRollback
        $output = $script:screen -join "`n"
        $output | Should Match 'Rollback verified'
        $output | Should Match 'Docker health: healthy'
        $output | Should Match '/srv/releases/demo/\.staging'

        $script:screen.Clear()
        $script:rollbackReviewDropped = $true
        Show-DeploymentRollback
        $output = $script:screen -join "`n"
        $output | Should Match "Release: $script:releaseId"
        $output | Should Match 'Rollback stopped before restoring the release'
        $script:rollbackApplyCalls | Should Be 2
    }

    It 'rechecks the exact uncertain deployment through inspection only' {
        $script:backupId = 'c' * 32
        Mock Invoke-QuickDeploy {
            [pscustomobject]@{
                Status = 'UNVERIFIED'; Stage = 'Apply'; BackupId = $script:backupId
                ComposeOutcome = 'UNVERIFIED'; OutcomeCode = 'TransportUnverified'
            }
        }
        Mock Read-Host { 'y' } -ParameterFilter { $Prompt -ceq 'Recheck this target (inspection only)? [y/N]' }
        Mock Initialize-SSHAuthentication {}
        Mock Invoke-QuickDeployWorker {
            if ($Request.Action -ne 'pending_inspect') { throw "Unexpected action $($Request.Action)" }
            [pscustomobject]@{ Status = 'OK'; Disposition = 'UNLOCK'; Review = 'b' * 64 }
        }

        Show-QuickDeployAction fixture $script:displayPlan
        Assert-MockCalled Invoke-QuickDeployWorker -Scope It -Times 1 -Exactly -ParameterFilter {
            $HostAlias -ceq 'fixture' -and $Request.Project -ceq 'demo' -and $Request.Directory -ceq '/srv/releases/demo' -and
                $Request.BackupId -ceq $script:backupId -and $Request.Action -ceq 'pending_inspect'
        }
        Assert-MockCalled Invoke-QuickDeployWorker -Scope It -Times 1 -Exactly
        $output = $script:screen -join "`n"
        $output | Should Match 'Pending deployment inspected'
        $output | Should Not Match 'Pending marker cleared'
    }
}

Describe 'Quick Deploy pending recovery' {
    It 'verifies known-good inputs and confirms the unlock without invoking deployment apply' {
        $candidate = Join-Path $TestDrive 'known-good.yaml'
        [IO.File]::WriteAllText($candidate, "services:`n  web:`n    image: fixture/demo:v1`n    ports: ['127.0.0.1:8080:80']")
        $plan = @{ ComposeFile = $candidate; TargetDirectory = '/srv/fixture'; Project = 'fixture'; Service = 'web'
            Image = 'fixture/demo:v1'; HealthPath = '/health'; VersionPath = '/version'; ExpectedVersion = 'v1' }
        $script:knownGoodSteps = [Collections.Generic.List[string]]::new()
        Mock Invoke-QuickDeployWorker {
            $script:knownGoodSteps.Add($Request.Action)
            [pscustomobject]@{ Status = 'OK'; Published = ($Request.PendingReview -ceq ('a' * 64)); PendingReview = 'a' * 64; HadPendingMarker = $true }
        } -ParameterFilter { $Request.VerifyPendingRelease }
        $result = Invoke-QuickDeploy selected $plan -VerifyPendingRelease -ConfirmDeployment {
            param($preview)
            $script:knownGoodSteps.Add('confirm')
            $preview.Action -like '*clear the pending marker*'
        }
        $result.Success | Should Be $true
        ($script:knownGoodSteps -join ',') | Should Be 'inspect,confirm,inspect'
    }

    It 'offers known-good verification for a pending marker without recovery records' {
        Mock Read-Host { '' }
        Mock Invoke-QuickDeployPendingRecovery {
            [pscustomobject]@{ Status = 'OK'; Disposition = 'MANUAL REQUIRED'; Reason = 'RecoveryEvidenceUnavailable' }
        } -ParameterFilter { $Project -eq 'legacy-project' }
        Mock Show-Menu { 1 } -ParameterFilter { $Title -eq 'RECOVERY EVIDENCE UNAVAILABLE' }
        Mock Read-QuickDeployPlan {
            @{ Project = $Defaults.Project; TargetDirectory = $Defaults.TargetDirectory }
        } -ParameterFilter { $FixedTarget }
        Mock Show-QuickDeployAction { } -ParameterFilter { $VerifyPendingRelease }
        Show-QuickDeployPendingRecovery -Alias selected -Project legacy-project -Directory /srv/legacy -VerifyOnly
        Assert-MockCalled Read-QuickDeployPlan -Scope It -Times 0 -Exactly
        Show-QuickDeployPendingRecovery -Alias selected -Project legacy-project -Directory /srv/legacy
        Assert-MockCalled Show-QuickDeployAction -Scope It -Times 1 -Exactly -ParameterFilter {
            $VerifyPendingRelease -and $HostAlias -eq 'selected' -and $Plan.Project -eq 'legacy-project' -and
                $Plan.TargetDirectory -eq '/srv/legacy'
        }
    }

    It 'automatically uses the one saved release for a pending project without recovery records' {
        $script:savedReference = Join-Path $TestDrive 'saved-v1.yaml'
        [IO.File]::WriteAllText($script:savedReference, 'saved reference')
        Mock Read-DeploymentProfileStore {
            @{ Profiles = @(@{ Name = 'Known good'; HostAlias = 'selected'; Plan = @{
                Project = 'auto-project'; TargetDirectory = '/srv/auto'; ComposeFile = $script:savedReference
                HealthPath = '/health'; VersionPath = '/version'; ExpectedVersion = 'v1'
            } }) }
        }
        Mock Read-Host { '' }
        Mock Invoke-QuickDeployPendingRecovery {
            [pscustomobject]@{ Status = 'OK'; Disposition = 'MANUAL REQUIRED'; Reason = 'RecoveryEvidenceUnavailable' }
        } -ParameterFilter { $Project -eq 'auto-project' }
        Mock Show-QuickDeployAction { } -ParameterFilter { $VerifyPendingRelease }
        Mock Read-QuickDeployPlan { throw 'Saved input should bypass the manual prompt' }
        Show-QuickDeployPendingRecovery -Alias selected -Project auto-project -Directory /srv/auto
        Assert-MockCalled Show-QuickDeployAction -Scope It -Times 1 -Exactly -ParameterFilter {
            $VerifyPendingRelease -and $HostAlias -eq 'selected' -and $Plan.ComposeFile -eq $script:savedReference -and
                $Plan.HealthPath -eq '/health' -and $Plan.ExpectedVersion -eq 'v1'
        }
        Assert-MockCalled Read-QuickDeployPlan -Scope It -Times 0 -Exactly
    }

    It 'offers recovery directly from the blocked deployment with the same target' {
        Mock Invoke-QuickDeploy { [pscustomobject]@{ Status = 'BLOCKED'; InspectionCode = 'StorageRecoveryRequired' } }
        Mock Out-Host { }
        Mock Show-Menu { 1 } -ParameterFilter { $Title -eq 'DEPLOYMENT BLOCKED' }
        Mock Read-Host { '' }
        Mock Invoke-QuickDeployPendingRecovery { [pscustomobject]@{ Status = 'OK'; Disposition = 'NONE' } } -ParameterFilter { $Project -eq 'blocked-project' }

        Show-QuickDeployAction selected @{ Project = 'blocked-project'; TargetDirectory = '/srv/blocked' }

        Assert-MockCalled Show-Menu -Scope It -Times 1 -Exactly -ParameterFilter { $Title -eq 'DEPLOYMENT BLOCKED' }
        Assert-MockCalled Invoke-QuickDeployPendingRecovery -Scope It -Times 1 -Exactly -ParameterFilter {
            $HostAlias -ceq 'selected' -and $Project -ceq 'blocked-project' -and $Directory -ceq '/srv/blocked'
        }
    }

    It 'lists saved projects directly and uses the selected target without prompting again' {
        Mock Read-DeploymentProfileStore {
            @{ Profiles = @(
                @{ Name = 'First profile'; HostAlias = 'other'; Plan = @{ Project = 'alpha-project'; TargetDirectory = '/srv/other' } }
                @{ Name = 'Second profile'; HostAlias = 'selected'; Plan = @{ Project = 'saved-project'; TargetDirectory = '/srv/saved' } }
                @{ Name = 'Another release'; HostAlias = 'selected'; Plan = @{ Project = 'saved-project'; TargetDirectory = '/srv/saved' } }
            ) }
        }
        Mock Show-Menu { 2 }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'selected' } }
        Mock Select-SSHProfile { throw 'Saved alias should be used' }
        Mock Read-Host { if ($Prompt -notlike 'Previous Quick Deploy backup ID*') { throw "Unexpected prompt $Prompt" }; '' }
        Mock Invoke-QuickDeployPendingRecovery { [pscustomobject]@{ Status = 'OK'; Disposition = 'NONE' } } -ParameterFilter { $Project -eq 'saved-project' }
        Show-QuickDeployPendingRecovery
        Assert-MockCalled Show-Menu -Scope It -Times 1 -Exactly -ParameterFilter {
            $Title -ceq 'SELECT RECOVERY PROJECT' -and $Items.Count -eq 3 -and
                $Items[1] -ceq 'saved-project (selected / /srv/saved)' -and $Items[2] -ceq 'Enter Deployment Details'
        }
        Assert-MockCalled Show-Menu -Scope It -Times 1 -Exactly
        Assert-MockCalled Invoke-QuickDeployPendingRecovery -Scope It -Times 1 -Exactly -ParameterFilter {
            $HostAlias -ceq 'selected' -and $Project -ceq 'saved-project' -and $Directory -ceq '/srv/saved' -and -not $BackupId
        }
        Assert-MockCalled Select-SSHProfile -Scope It -Times 0 -Exactly
    }

    It 'allows manual recovery when the saved profile store is unreadable' {
        Mock Read-DeploymentProfileStore { throw 'Unreadable fixture store' }
        Mock Select-SSHProfile { [pscustomobject]@{ Alias = 'manual-host' } }
        Mock Read-Host {
            if ($Prompt -like 'Stable Compose*') { 'manual-project' }
            elseif ($Prompt -like 'Canonical absolute*') { '/srv/manual' }
            else { '' }
        }
        Mock Invoke-QuickDeployPendingRecovery { [pscustomobject]@{ Status = 'OK'; Disposition = 'NONE' } } -ParameterFilter { $Project -eq 'manual-project' }
        Show-QuickDeployPendingRecovery
        Assert-MockCalled Invoke-QuickDeployPendingRecovery -Scope It -Times 1 -Exactly -ParameterFilter {
            $HostAlias -ceq 'manual-host' -and $Project -ceq 'manual-project' -and $Directory -ceq '/srv/manual'
        }
    }

    It 'rechecks an explicitly approved review and skips writes when the operator declines' {
        $script:pendingSteps = [Collections.Generic.List[string]]::new()
        Mock Initialize-SSHAuthentication { }
        Mock Invoke-QuickDeployWorker {
            $script:pendingSteps.Add($Request.Action)
            if ($Request.Action -eq 'pending_inspect') {
                return [pscustomobject]@{ Status = 'OK'; Disposition = 'UNLOCK'; Review = 'a' * 64 }
            }
            if ($Request.Review -cne ('a' * 64)) { throw 'Recovery review token was not preserved' }
            [pscustomobject]@{ Status = 'OK'; Disposition = 'VERIFIED' }
        }
        $result = Invoke-QuickDeployPendingRecovery selected fixture /srv/fixture -ConfirmRecovery { $false }
        $result.Status | Should Be OperatorCancelled
        ($script:pendingSteps -join ',') | Should Be pending_inspect
        $script:pendingSteps.Clear()
        $result = Invoke-QuickDeployPendingRecovery selected fixture /srv/fixture -ConfirmRecovery { $true }
        $result.Disposition | Should Be VERIFIED
        ($script:pendingSteps -join ',') | Should Be 'pending_inspect,pending_apply'
    }

    It 'uses the same sudo session for inspection, approval, and recovery' {
        $script:pendingSteps = [Collections.Generic.List[string]]::new()
        Mock Initialize-SSHAuthentication { }
        Mock Start-QuickDeploySudoSession { [pscustomobject]@{ Id = 'fixture-session' } }
        Mock Stop-QuickDeploySudoSession { }
        Mock Invoke-QuickDeployWorker {
            $script:pendingSteps.Add("$($Request.Action):$($SudoSession.Id)")
            if (-not $SudoSession) { return @{ Status = 'PermissionDenied'; SudoSocket = 'a' * 64; Uid = 1000 } }
            switch ($Request.Action) {
                pending_inspect { @{ Status = 'OK'; Disposition = 'RESTORE'; Review = 'b' * 64 } }
                confirm { @{ Status = 'OK'; Approved = $true } }
                pending_apply { @{ Status = 'OK'; Disposition = 'VERIFIED' } }
            }
        }
        $result = Invoke-QuickDeployPendingRecovery selected fixture /srv/fixture -ApproveDockerSudo { $true } -ConfirmRecovery {
            param($review, $terminal)
            $terminal
        }
        $result.Disposition | Should Be VERIFIED
        ($script:pendingSteps -join ',') | Should Be 'pending_inspect:,pending_inspect:fixture-session,confirm:fixture-session,pending_apply:fixture-session'
        Assert-MockCalled Stop-QuickDeploySudoSession -Scope It -Times 1 -Exactly
    }
}

Describe 'Quick Deploy orchestration' {
    BeforeEach {
        $path = Join-Path $TestDrive 'candidate.yaml'
        $script:v1Compose = "services:`n  web:`n    image: fixture/demo:v1`n    ports: ['127.0.0.1:8080:80']"
        [IO.File]::WriteAllText($path, $script:v1Compose)
        $script:quickPlan = @{
            ComposeFile = $path; TargetDirectory = '/srv/fixture'; Project = 'app'; Service = 'web'
            Image = 'fixture/demo:v2'; HealthPath = '/health'; VersionPath = '/version'; ExpectedVersion = 'fixture-private-response'
        }
        $script:steps = [Collections.Generic.List[string]]::new()
        $script:type = 'First'
        $script:previousPort = 8080
        $script:inspectStatus = 'OK'
        $script:ordinaryFailure = $null
        $script:privilegedFailure = $null
        $script:socketId = '1' * 64
        $script:workerModes = [Collections.Generic.List[string]]::new()
        $script:workerSessions = [Collections.Generic.List[string]]::new()
        $script:recheckFailure = $null
        $script:preflightFailure = $null
        $script:cacheFailure = $null
        $script:terminal = [pscustomobject]@{ HasExited = $false }
        $script:terminalResult = $null
        $script:terminalApproved = $null
        $script:imageStatus = 'OK'
        $script:cachedId = 'sha256:' + ('a' * 64)
        $script:builtId = 'sha256:' + ('b' * 64)
        $script:buildStatus = 'OK'
        $script:pullStatus = 'OK'
        $script:imageVerificationStatus = 'OK'
        $script:buildCleanupStatus = 'OK'
        $script:context = Join-Path $TestDrive 'context'
        $null = [IO.Directory]::CreateDirectory($script:context)
        [IO.File]::WriteAllText((Join-Path $script:context 'Dockerfile'), "FROM scratch`nCOPY default.conf /")
        [IO.File]::WriteAllText((Join-Path $script:context 'default.conf'), 'fixture v2')
        $script:buildSettings = @{ BuildContext = $script:context; Dockerfile = 'Dockerfile'; BuildArgs = 'APP_VERSION=v2' }
        $script:ready = 'READY WITH WARNINGS'
        $script:backupFailure = ''
        $script:bindBackupFailure = $false
        $script:bindPlan = $null
        $script:transferSuccess = $true
        $script:applyStatus = 'OK'
        $script:rollbackPlan = $null
        $script:transactionResult = $null
        $script:verifyStatus = 'OK'
        $script:health = 'PASS'
        $script:version = 'PASS'
        $script:changed = $false
        $script:preview = $null
        $script:approve = {
            param($preview)
            $script:steps.Add('confirm')
            $script:preview = $preview
            $true
        }
        Mock Initialize-SSHAuthentication { }
        Mock Start-QuickDeploySudoSession {
            [pscustomobject]@{ Id = 'one-session'; Terminal = $script:terminal }
        }
        Mock Stop-QuickDeploySudoSession { $Session.Terminal.HasExited = $true }
        Mock Invoke-QuickDeployWorker {
            if ($HostAlias -cne 'selected') { throw 'Wrong SSH target' }
            $script:steps.Add($(if ($Request.Action -eq 'preflight') { 'sudo checks' } else { $Request.Action }))
            $script:workerModes.Add("$($Request.Action):$($Request.SudoSocket)")
            $script:workerSessions.Add("$($Request.Action):$($SudoSession.Id)")
            switch ($Request.Action) {
                preflight {
                    if ($Request.ExpectedDaemon -cne 'fixture') { throw 'Daemon was not pinned' }
                    if ($script:preflightFailure) { return @{ Status = $script:preflightFailure } }
                    if ($script:cacheFailure) {
                        return @{ Status = 'OK'; Checks = @([pscustomobject]@{ Check = 'ImageCache'; Reason = $script:cacheFailure }) }
                    }
                    return @{ Status = 'OK' }
                }
                confirm {
                    if ($script:terminalResult) { return $script:terminalResult }
                    @{ Status = 'OK'; Approved = $script:terminalApproved }
                }
                inspect {
                    $script:lastCompose = [Text.Encoding]::UTF8.GetString($Source)
                    if (-not $Request.SudoSocket -and $script:ordinaryFailure) { return $script:ordinaryFailure }
                    if ($Request.SudoSocket -and $script:privilegedFailure) { return $script:privilegedFailure }
                    if ($Request.ProjectServices) {
                        $rows = @(foreach ($s in $Request.ProjectServices) {
                            [pscustomobject]@{ Service = $s.Service; Image = $s.Image; ImageStatus = $script:imageStatus
                                ImageId = $(if ($script:imageStatus -ceq 'OK') { $script:cachedId })
                                Bindings = @(); ServiceHash = $s.Service; ConfigDigest = $s.Image
                                Mounts = $(if ($script:bindPlan) { @([pscustomobject]@{Type='bind'; Source='server.js'; Target='/app/server.js'; ReadOnly=$true}) }) }
                        })
                        $previous = @{ Type=$script:type }
                        if ($script:type -eq 'Update') {
                            $previous.Model = @{Services=@(foreach ($row in $rows) {
                                [pscustomobject]@{ Service=$row.Service; Image=$row.Image.Replace(':v2',':v1')
                                    ConfigDigest=$row.Image.Replace(':v2',':v1') }
                            }); Bindings=@(); FileHash='f'*64}
                            $previous.Runtime = @{}
                            foreach ($row in $rows) { $previous.Runtime[$row.Service] = @{ImageId=$row.ImageId;Container=$row.Service} }
                        }
                        return [pscustomobject]@{ Status='OK'; ImageStatus=$script:imageStatus; Identity=@{Uid=1000;Daemon='fixture'}
                            Previous=$previous; Model=[pscustomobject]@{Services=$rows;ImageId=$rows[0].ImageId;Bindings=@();BindPlan=$script:bindPlan} }
                    }
                    if ($script:recheckFailure -and $script:steps.Contains('confirm')) { return @{ Status = $script:recheckFailure } }
                    $port = if ($script:changed -and $script:steps.Contains('confirm')) { 8081 } else { 8080 }
                    $previous = @{ Type = $script:type }
                    if ($script:type -eq 'Update') {
                        $previous.Model = @{ Image = 'fixture/demo:v1'; Port = $script:previousPort }
                        $previous.Runtime = @{ ImageId = 'sha256:previous' }
                    }
                    [pscustomobject]@{
                        Status = $script:inspectStatus; ImageStatus = $script:imageStatus
                        Identity = @{ Uid = 1000; Daemon = 'fixture' }; Previous = $previous; Rollback = $script:rollbackPlan
                        Model = [pscustomobject]@{ ImageId = $(if ($script:imageStatus -eq 'OK') { $script:cachedId }); Image = $Request.Image; Port = $port; HostIP = '127.0.0.1'; ContainerPort = 80 }
                    }
                }
                build_inputs { @{ Status = 'OK'; BuildContext = $script:context; Dockerfile = 'Dockerfile'; BuildArgs = 'APP_VERSION=v2' } }
                build_image {
                    if ((-not $Request.ProjectServices -and $Request.BuildArgs[0] -cne 'APP_VERSION=v2') -or $Request.Dockerfile -cne 'Dockerfile' -or
                        $Request.ArchiveHash -cnotmatch '^[a-f0-9]{64}$') { throw 'Wrong build inputs' }
                    @{ Status = $script:buildStatus; BuildDigests = @($script:cachedId, $script:builtId); Published = $false }
                }
                verify_image {
                    if ($Request.BuildDigests.Count -ne 2 -or $script:builtId -cnotin $Request.BuildDigests) { throw 'Build IDs were not pinned' }
                    @{ Status = $script:imageVerificationStatus; ImageId = $script:builtId; Published = $false }
                }
                cleanup_build { @{ Status = $script:buildCleanupStatus; Published = $false } }
                pull_image { @{ Status = $script:pullStatus; ImageId = $script:builtId; Published = $false } }
                backup_binds { @{ Status = $(if ($script:bindBackupFailure) { 'BackupContentMismatch' } else { 'OK' }); Published = $false } }
                apply { if ($script:transactionResult) { return $script:transactionResult }
                    [pscustomobject]@{ Status = $script:applyStatus; Published = ($script:applyStatus -eq 'OK' -or
                            ($Request.ProjectServices -and $script:applyStatus -ceq 'ComposeUpFailed')) } }
                observe {
                    if ($Request.ProjectServices) {
                        return @{ Status='OK'; ActiveFile='Approved'; Services=@(foreach ($spec in $Request.ProjectServices) {
                            [pscustomobject]@{Service=$spec.Service; State=$(if ($spec.Service -eq 'api') { 'RunningImageMismatch' } else { 'Running' })}
                        }) }
                    }
                    [pscustomobject]@{ Status = 'OK'; ActiveFile = 'Approved'; Container = 'Running' }
                }
                verify {
                    $script:lastVerification = $Request.Clone()
                    if ($Request.ProjectServices) {
                        return @{Status='OK';Storage=@($Request.Approved.Model.Services.Mounts | Where-Object { $_ });Services=@(foreach ($row in $Request.Approved.Model.Services) {
                            [pscustomobject]@{ Service=$row.Service; Image=$row.Image; Container='c'*64; ImageId=$row.ImageId; Status='PASS'
                                Version=@{Status='PASS';ResponseMatched=$true}
                                Health=@{Status=$(if ($row.Service -ceq 'api') { $script:health } else { 'PASS' })} }
                        })}
                    }
                    [pscustomobject]@{
                        Status = $script:verifyStatus; Runtime = @{ ImageId = $Request.Approved.Model.ImageId }
                        Health = @{ Status = $script:health; Attempts = 1; HttpStatus = 200 }
                        Version = @{ Status = $script:version; ResponseMatched = $script:version -eq 'PASS' }
                    }
                }
                default { [pscustomobject]@{ Status = 'OK' } }
            }
        }
        Mock Invoke-DeploymentPreflight {
            if ($HostAlias -cne 'selected') { throw 'Wrong SSH target' }
            $script:steps.Add('preflight')
            $script:readinessPlan = $Plan
            $script:preflightSocket = $DockerSudoSocket
            if ($QuickDeployDockerCheck) { $null = & $QuickDeployDockerCheck }
            [pscustomobject]@{ Status = $script:ready; Checks = @([pscustomobject]@{ Check = 'SSH'; Evidence = @{ EffectiveUid = 1000 } }) }
        }
        Mock Invoke-RemoteBackup {
            if ($HostAlias -cne 'selected' -or $BackupId -notmatch '^[a-f0-9]{32}$') { throw 'Wrong backup target or ID' }
            if ($Operation -eq 'Create' -and (@($SourcePath).Count -ne 1 -or $SourcePath[0] -cne '/srv/fixture/compose.yaml')) { throw 'Expected the active remote Compose file' }
            $script:steps.Add($Operation)
            $success = $Operation -ne $script:backupFailure
            [pscustomobject]@{ Success = $success; IntegrityVerified = $success; Location = '/fixture-backup'; Status = $(if ($success) { 'Success' } else { 'IntegrityFailure' }) }
        }
        Mock Invoke-RemoteFileTransfer {
            if ($HostAlias -cne 'selected' -or $Direction -ne 'Upload' -or $OverwritePolicy -ne 'FailIfExists' -or
                $Destination -cnotmatch '^(?:/srv/fixture/\.devops-quick-[a-f0-9]{32}/(?:compose\.yaml|binds\.tar)|/tmp/\.devops-quick-build-[a-f0-9]{32}/context\.tar\.gz)$') { throw 'Unsafe upload' }
            if ($Destination.EndsWith('/context.tar.gz')) {
                if ((Get-Item -LiteralPath $Source).Length -le 0) { throw 'Empty context archive' }
                $script:steps.Add('upload context')
            } elseif ($Destination.EndsWith('/binds.tar')) {
                $script:steps.Add('upload binds')
            } else {
                $script:uploadedCompose = [IO.File]::ReadAllText($Source)
                $script:steps.Add('upload')
            }
            [pscustomobject]@{ Success = $script:transferSuccess; Status = 'TransferFailure'; Code = 'StreamFailed' }
        }
    }

    It 'blocks a single-service bind update before staging when the active bind backup fails' {
        [IO.File]::WriteAllText($script:quickPlan.ComposeFile,
            "services:`n  web:`n    image: fixture/demo:v2`n    volumes: ['./server.js:/app/server.js:ro']`n    ports: ['127.0.0.1:8080:80']")
        [IO.File]::WriteAllText((Join-Path $TestDrive 'server.js'), 'reviewed')
        $script:bindPlan = [pscustomobject]@{'server.js' = [pscustomobject]@{Action='Replace'}}
        $script:bindBackupFailure = $true
        $script:type = 'Update'
        $result = Invoke-QuickDeploy -HostAlias selected -Plan $script:quickPlan -ConfirmDeployment $script:approve
        $result.Stage | Should Be 'Backup'
        $result.Status | Should Be 'FAILED'
        $result.BackupVerified | Should Be $false
        $script:preview.Storage[0].Target | Should Be '/app/server.js'
        $script:preview.Storage[0].Action | Should Be 'Replace'
        ($script:steps -join ',') | Should Match 'confirm,inspect,Create,Verify,backup_binds$'
    }

    It 'stops before remote changes when the project dotenv changes during approval' {
        [IO.File]::WriteAllText($script:quickPlan.ComposeFile, $script:v1Compose.Replace(':v1', ':v2'))
        $script:dotenv = Join-Path $TestDrive '.env'
        [IO.File]::WriteAllText($script:dotenv, 'FEATURE=before')
        try {
            $result = Invoke-QuickDeploy selected $script:quickPlan {
                param($preview)
                $script:preview = $preview
                [IO.File]::WriteAllText($script:dotenv, 'FEATURE=after')
                $true
            }
            $result.Stage | Should Be 'Recheck'
            $result.Reason | Should Match '\.env changed'
            $script:preview.EnvironmentFile | Should Be $script:dotenv
            ($script:steps -join ',') | Should Be 'inspect,preflight'
        } finally { [IO.File]::Delete($script:dotenv) }
    }

    Context 'Multi-service deployment' {
        BeforeEach {
            $fixture = Join-Path $root 'tests/fixtures/t25c'
            Copy-Item "$fixture/*" -Destination $script:context
            $script:projectFixturePath = Join-Path $script:context 'compose-v1.yaml'
            Mock Read-Host {
                if ($Prompt -like 'Local Compose*') { return $script:projectFixturePath }
                if ($Prompt -like 'HTTP health path*') { return '/health' }
                ''
            }
            $script:projectDefaults = @{Project='app';TargetDirectory='/srv/fixture'}
            $script:projectModel = $null
            $script:projectPlan = Read-QuickDeployPlan $script:projectDefaults -ResolvedCompose ([ref]$script:projectModel)
        }

        It 'reviews both images under one confirmation' {
            $result = Invoke-QuickDeploy selected $script:projectPlan $script:approve -ResolvedCompose $script:projectModel
            $result.Status | Should Be SUCCESS
            ($script:preview.Services.Image -join ',') | Should Be 'fixture/web:v1,fixture/api:v1'
            @($script:steps | Where-Object { $_ -eq 'confirm' }).Count | Should Be 1
            (New-DeploymentProfileRecord ('e'*32) 'Project' selected $script:projectPlan).Plan.ServiceProbes | Should Be $script:projectPlan.ServiceProbes
        }

        It 'blocks cancellation and required backup failure before staging' {
            $script:steps.Clear()
            $cancelled = Invoke-QuickDeploy selected $script:projectPlan { $false } -ResolvedCompose $script:projectModel
            $cancelled.Status | Should Be CANCELLED
            ($script:steps -join ',') | Should Be 'inspect,preflight'
            $script:type = 'Update'
            foreach ($failure in 'Create','Verify') {
                $script:steps.Clear()
                $script:backupFailure = $failure
                $blocked = Invoke-QuickDeploy selected $script:projectPlan $script:approve -ResolvedCompose $script:projectModel
                $blocked.Stage | Should Be Backup
                $blocked.Success | Should Be $false
                $script:steps.Contains('apply') | Should Be $false
                $script:steps.Contains('upload') | Should Be $false
            }
        }

        It 'plans an API-only update and reports a failed project apply' {
            $script:type = 'Update'
            $script:projectFixturePath = Join-Path $script:context 'compose-v2.yaml'
            $update = Read-QuickDeployPlan $script:projectPlan -ResolvedCompose ([ref]$script:projectModel)
            $script:steps.Clear()
            $result = Invoke-QuickDeploy selected $update $script:approve -ResolvedCompose $script:projectModel
            $result.DeploymentOutcome | Should Be VERIFIED
            $result.BackupVerified | Should Be $true
            ($script:preview.Services | Where-Object Service -eq 'web').Change | Should Be Unchanged
            ($script:preview.Services | Where-Object Service -eq 'api').Change | Should Be Update
            ($script:steps -join ',') | Should Match 'Create,Verify,prepare,upload,apply,verify'
            $script:applyStatus = 'ComposeUpFailed'
            $result = Invoke-QuickDeploy selected $update $script:approve -ResolvedCompose $script:projectModel
            $result.Stage | Should Be Apply
            $result.Reason | Should Match 'web.*api'
            ($result.Services | Where-Object Service -eq 'api').State | Should Be RunningImageMismatch
            $result.BackupVerified | Should Be $true
            $result.DeploymentOutcome | Should Be UNVERIFIED
            $result.Success | Should Be $false
        }

        It 'builds a shared image once and reports a failed API probe' {
            [IO.File]::WriteAllText($script:projectFixturePath, [IO.File]::ReadAllText($script:projectFixturePath).Replace('fixture/api:v1','fixture/web:v1').Replace('SERVICE: api','SERVICE: web'))
            $script:projectPlan = Read-QuickDeployPlan $script:projectDefaults -ResolvedCompose ([ref]$script:projectModel)
            $script:imageStatus = 'ImageUnavailable'
            $script:health = 'FAIL'
            $result = Invoke-QuickDeploy selected $script:projectPlan $script:approve -ResolvedCompose $script:projectModel
            $result.Reason | Should Match 'api.*HTTP health check failed'
            $result.Success | Should Be $false
            @($script:steps | Where-Object { $_ -eq 'build_image' }).Count | Should Be 1
            $result.Services.Count | Should Be 2
        }

        It 'blocks conflicting builds for the same image before inspection' {
            $other = Join-Path $script:context 'compose-v2.yaml'
            [IO.File]::WriteAllText($script:projectFixturePath, [IO.File]::ReadAllText($other).Replace('fixture/api:v2','fixture/web:v1'))
            $script:projectPlan = Read-QuickDeployPlan $script:projectDefaults -ResolvedCompose ([ref]$script:projectModel)
            $blocked = Invoke-QuickDeploy selected $script:projectPlan $script:approve -ResolvedCompose $script:projectModel
            $blocked.Reason | Should Match 'web and api have conflicting builds'
            $script:steps.Count | Should Be 0
        }
    }

    It 'verifies a first deployment after confirmation and uses the approved project, binding and paths' {
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Status | Should Be SUCCESS
        $result.BackupStatus | Should Be 'NOT APPLICABLE'
        $result.ObservedImageId | Should Be $script:cachedId
        $script:preview.ImageAction | Should Be 'Reuse verified cached image'
        $result.Version.ResponseMatched | Should Be $true
        $script:preview.ProbeOrigin | Should Match '127.0.0.1:8080'
        $result.OrdinaryDockerAccess | Should Be VERIFIED
        $result.SudoDockerAccess | Should Be 'NOT REQUESTED'
        $script:readinessPlan.RequiredPorts[0] | Should Be 8080
        ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,prepare,upload,apply,verify,cleanup'
        ($result | ConvertTo-Json -Depth 10) | Should Not Match 'fixture-private-response'
        Assert-MockCalled Start-QuickDeploySudoSession -Scope It -Times 0 -Exactly
    }

    It 'builds a confirmed cache miss only after confirmation and verifies the result before the required backup' {
        $script:type = 'Update'
        $script:imageStatus = 'ImageUnavailable'
        $plan = $script:quickPlan + $script:buildSettings
        $result = Invoke-QuickDeploy selected $plan { $false }
        $result.Status | Should Be CANCELLED
        ($script:steps -join ',') | Should Be 'inspect,preflight'

        $script:steps.Clear()
        $result = Invoke-QuickDeploy selected $plan $script:approve
        if (-not $result.Success) { throw "Stopped at $($result.Stage). $($result.Reason)" }
        $script:preview.IntendedImageId | Should Be 'PENDING BUILD'
        $script:preview.BuildContext | Should Be $script:context
        $script:preview.BuildArgs | Should Be 'APP_VERSION=v2'
        $result.ObservedImageId | Should Be $script:builtId
        $result.BackupVerified | Should Be $true
        $result.BuildCleanupStatus | Should Be VERIFIED
        ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,prepare_build,upload context,build_image,verify_image,cleanup_build,Create,Verify,prepare,upload,apply,verify,cleanup'
    }

    It 'uses the Dockerfile beside the selected Compose file without asking for the folder again' {
        $plan = $script:quickPlan.Clone()
        $plan.ComposeFile = Join-Path $script:context 'release.yaml'
        [IO.File]::Copy($script:quickPlan.ComposeFile, $plan.ComposeFile, $true)
        $script:imageStatus = 'ImageUnavailable'
        $result = Invoke-QuickDeploy selected $plan { param($preview) $script:preview = $preview; $false } -ReadBuildSettings { throw 'Unexpected build prompt' }
        $result.Status | Should Be CANCELLED
        $script:preview.BuildContext | Should Be $script:context
        $script:preview.Dockerfile | Should Be Dockerfile
        ($script:steps -join ',') | Should Be 'inspect,preflight'
    }

    It 'reports a missing image as needing build settings when the operator cancels setup' {
        $script:imageStatus = 'ImageUnavailable'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -ReadBuildSettings { }
        $result.Status | Should Be CANCELLED
        $result.ImageAction | Should Be 'Build settings required'
        ($script:steps -join ',') | Should Be 'inspect,preflight'
    }

    It 'pulls a missing image after approval and stops before backup when the pull fails' {
        $script:type = 'Update'
        $script:imageStatus = 'ImageUnavailable'
        $cancelled = Invoke-QuickDeploy selected $script:quickPlan { $false }
        $cancelled.Status | Should Be CANCELLED
        ($script:steps -join ',') | Should Be 'inspect,preflight'

        $script:steps.Clear()
        $script:pullStatus = 'ImagePullFailed'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Stage | Should Be ImagePull
        $result.Status | Should Be FAILED
        $script:preview.IntendedImageId | Should Be 'PENDING PULL'
        ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,pull_image'
    }

    It 'keeps the authenticated sudo worker for build setup, preparation and image verification' {
        $script:imageStatus = 'ImageUnavailable'
        $script:cacheFailure = 'ImageUnavailable'
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true } -ReadBuildSettings {
            param($image, $readTerminal)
            $inputs = & $readTerminal
            @{ BuildContext = $inputs.BuildContext; Dockerfile = $inputs.Dockerfile; BuildArgs = $inputs.BuildArgs }
        }
        if (-not $result.Success) { throw "Stopped at $($result.Stage). $($result.Reason)" }
        foreach ($stage in 'build_inputs','prepare_build','build_image','verify_image') {
            $script:workerSessions.Contains("${stage}:one-session") | Should Be $true
        }
        $script:workerSessions.Contains('cleanup_build:') | Should Be $true
    }

    It 'blocks all preparation when lookup results or SSH access are unverified' {
        $plan = $script:quickPlan + $script:buildSettings
        foreach ($code in 'ImageLookupFailed','ImageAccessDenied','SshFailed','SudoFailed') {
            $script:steps.Clear()
            if ($code -like 'Image*') { $script:imageStatus = $code }
            else { $script:ordinaryFailure = @{ Status = $code } }
            $result = Invoke-QuickDeploy selected $plan $script:approve
            $result.InspectionCode | Should Be $code
            $result.Reason | Should Be (Get-QuickDeployReason $code)
            ($script:steps -join ',') | Should Not Match 'confirm|build|upload'
        }
    }

    It 'keeps the active deployment untouched on upload, build, image verification or backup failure' {
        $script:type = 'Update'
        $script:imageStatus = 'ImageUnavailable'
        $plan = $script:quickPlan + $script:buildSettings
        foreach ($stage in 'ImageUpload','ImageBuild','ImageVerification','Backup') {
            $script:steps.Clear()
            $script:transferSuccess = $stage -ne 'ImageUpload'
            $script:buildStatus = if ($stage -eq 'ImageBuild') { 'ImageBuildFailed' } else { 'OK' }
            $script:imageVerificationStatus = if ($stage -eq 'ImageVerification') { 'BuiltImageMismatch' } else { 'OK' }
            $script:backupFailure = 'Verify'
            $result = Invoke-QuickDeploy selected $plan $script:approve
            $result.Stage | Should Be $stage
            $result.Status | Should Be FAILED
            $result.DeploymentOutcome | Should Be 'NOT STARTED'
            ($script:steps -join ',') | Should Match 'cleanup_build'
            ($script:steps -join ',') | Should Not Match ',prepare,|apply'
        }
    }

    It 'reports unconfirmed build staging cleanup even when a later backup fails' {
        $script:type = 'Update'
        $script:imageStatus = 'ImageUnavailable'
        $script:buildCleanupStatus = 'BuildCleanupUnverified'
        $script:backupFailure = 'Create'
        $result = Invoke-QuickDeploy selected ($script:quickPlan + $script:buildSettings) $script:approve
        $result.Stage | Should Be Backup
        $result.BuildCleanupStatus | Should Be UNCONFIRMED
        $result.BuildStagingPath | Should Match '^/tmp/\.devops-quick-build-'
        ($script:steps -join ',') | Should Not Match ',apply'
    }

    It 'requires fresh review when the image tag, Compose file or selected context changes during confirmation' {
        $script:imageStatus = 'ImageUnavailable'
        foreach ($change in 'tag','compose','context') {
            $plan = $script:quickPlan + $script:buildSettings
            $script:steps.Clear()
            $result = Invoke-QuickDeploy selected $plan {
                switch ($change) {
                    tag { $plan.Image = 'fixture/demo:v3' }
                    compose { [IO.File]::WriteAllText($plan.ComposeFile, 'changed compose') }
                    context { [IO.File]::WriteAllText((Join-Path $script:context 'default.conf'), 'changed context') }
                }
                $true
            }
            $result.Stage | Should Be Recheck
            $result.Reason | Should Match 'fresh plan'
            ($script:steps -join ',') | Should Be 'inspect,preflight'
        }
    }

    It 'prompts only after proven denial and pins the accepted socket for inspection, preflight, apply and verification' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; ExitCode = 0; Uid = 1000 }
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo {
            param($target)
            $script:steps.Add("sudo $target")
            $true
        }
        $result.Success | Should Be $true
        $result.OrdinaryDockerAccess | Should Be RESTRICTED
        $result.SudoDockerAccess | Should Be VERIFIED
        $script:preview.DockerMode | Should Be Sudo
        $script:preflightSocket | Should Be $script:socketId
        ($script:steps -join ',') | Should Be 'inspect,sudo selected,inspect,preflight,sudo checks,confirm,inspect,prepare,upload,apply,verify,cleanup'
        foreach ($stage in 'inspect','preflight','prepare','apply','verify') {
            $script:workerSessions.Contains("${stage}:one-session") | Should Be $true
            $script:workerModes.Contains("${stage}:$script:socketId") | Should Be $true
        }
        ($result | ConvertTo-Json -Depth 10) | Should Not Match $script:socketId
        $script:workerSessions.Contains('cleanup:') | Should Be $true
        $script:terminal.HasExited | Should Be $true
        Assert-MockCalled Start-QuickDeploySudoSession -Scope It -Times 1 -Exactly
        Assert-MockCalled Stop-QuickDeploySudoSession -Scope It -Times 1 -Exactly
    }

    It 'blocks after decline or cancellation and keeps deployment confirmation separate from sudo consent' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $false }).SudoDockerAccess | Should Be DECLINED
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { }).SudoDockerAccess | Should Be CANCELLED
        ($script:steps -join ',') | Should Be 'inspect,inspect'
        $script:steps.Clear()
        $result = Invoke-QuickDeploy selected $script:quickPlan { $false } -InteractiveAuthentication -ApproveDockerSudo { $true }
        $result.Status | Should Be CANCELLED
        ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks'
    }

    It 'stops before preflight or writes when sudo fails or the socket no longer matches' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        foreach ($status in 'SudoFailed','DaemonIdentityUnverified','OperatorCancelled') {
            $script:steps.Clear()
            $script:privilegedFailure = @{ Status = $status }
            $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true }
            $result.InspectionCode | Should Be $status
            $result.Status | Should Be $(if ($status -eq 'OperatorCancelled') { 'CANCELLED' } else { 'BLOCKED' })
            $result.SudoDockerAccess | Should Be UNVERIFIED
            ($script:steps -join ',') | Should Be 'inspect,inspect'
        }
    }

    It 'stops before confirmation when preflight requires fresh sudo authentication' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $script:preflightFailure = 'SudoAuthenticationRequired'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true }
        $result.Stage | Should Be Preflight
        $result.Reason | Should Match 'requires fresh authentication'
        ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks'
        $script:terminal.HasExited | Should Be $true
    }

    It 'reports verified sudo separately from the stopped-service update gate' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $script:privilegedFailure = @{ Status = 'ServiceNotRunning'; SudoAccess = 'VERIFIED'; ExitCode = 0 }
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true }
        $result.Status | Should Be BLOCKED
        $result.Stage | Should Be Inspect
        $result.InspectionCode | Should Be ServiceNotRunning
        $result.InspectionExitCode | Should Be 0
        $result.SudoDockerAccess | Should Be VERIFIED
        ($script:steps -join ',') | Should Be 'inspect,inspect'
    }

    It 'stops before backup and staging if the session is lost during confirmation' {
        $script:type = 'Update'
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $script:recheckFailure = 'SudoSessionLost'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true }
        $result.Stage | Should Be Recheck
        $result.Reason | Should Match 'terminal exited'
        $result.LastVerified | Should Match 'T24 readiness'
        ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks,confirm,inspect'
    }

    It 'reports why the v2 image-cache gate failed before confirmation' {
        $script:type = 'Update'
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        foreach ($reason in 'ImageUnavailable', 'ImageLookupFailed') {
            $script:steps.Clear()
            $script:cacheFailure = $reason
            $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { $true }
            $result.Stage | Should Be Image
            if ($reason -eq 'ImageUnavailable') {
                $result.Reason | Should Match ([regex]::Escape($script:quickPlan.Image))
            } else {
                $result.Reason | Should Be (Get-QuickDeployReason $reason)
            }
            ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks'
        }
    }

    It 'backs up the old Compose file after approval in the active sudo terminal' {
        $script:type = 'Update'
        $script:terminalApproved = $true
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        Mock Write-DevOpsMessage {}
        $result = Invoke-QuickDeploy selected $script:quickPlan -InteractiveAuthentication -ApproveDockerSudo { $true } -ConfirmDeployment {
            param($preview, $readTerminalConfirmation)
            if ($preview.PreviousVersion -cne 'fixture/demo:v1') { throw 'The preview did not identify v1.' }
            $null = & $readTerminalConfirmation
            & $readTerminalConfirmation
        }
        if (-not $result.Success) { throw "Stopped at $($result.Stage). $($result.Reason)" }
        $result.Success | Should Be $true
        $result.BackupVerified | Should Be $true
        ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks,confirm,inspect,Create,Verify,prepare,upload,apply,verify,cleanup'
        $script:workerSessions.Contains('confirm:one-session') | Should Be $true
        Assert-MockCalled Write-DevOpsMessage -Scope It -Times 1 -Exactly -ParameterFilter { $Message -eq 'Validating the approved plan' }
        Assert-MockCalled Write-DevOpsMessage -Scope It -Times 1 -Exactly -ParameterFilter { $Message -eq 'Creating and verifying the backup' }
    }

    It 'prints backup and staging progress at the corresponding workflow boundaries' {
        $script:type = 'Update'
        Mock Write-DevOpsMessage {
            if ($Progress) { $script:steps.Add($Message) }
        }
        Mock Show-DevOpsHeader {}

        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -ShowProgress
        $result.Success | Should Be $true
        ($script:steps -join ',') | Should Match 'Create,Verify,Backup verified,prepare,Uploading the reviewed Compose file,upload,Checking the staged deployment,apply,verify'
    }

    It 'stops on No, cancellation, or timeout and reports a lost approval reply as uncertain' {
        $script:type = 'Update'
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        foreach ($case in @(
            @{ Frame = @{ Status = 'OK'; Approved = $false }; Status = 'CANCELLED'; Outcome = 'NOT STARTED' },
            @{ Frame = @{ Status = 'OperatorCancelled' }; Status = 'CANCELLED'; Outcome = 'NOT STARTED' },
            @{ Frame = @{ Status = 'ConfirmationTimedOut' }; Status = 'BLOCKED'; Outcome = 'NOT STARTED' },
            @{ Frame = @{ Status = 'SshFailed' }; Status = 'UNVERIFIED'; Outcome = 'UNVERIFIED' },
            @{ Frame = @{ Status = 'OK'; Approved = 'true' }; Status = 'UNVERIFIED'; Outcome = 'UNVERIFIED' }
        )) {
            $script:steps.Clear()
            $script:terminalResult = $case.Frame
            $result = Invoke-QuickDeploy selected $script:quickPlan -InteractiveAuthentication -ApproveDockerSudo { $true } -ConfirmDeployment {
                param($preview, $readTerminalConfirmation)
                & $readTerminalConfirmation
            }
            $result.Stage | Should Be Confirmation
            $result.Status | Should Be $case.Status
            $result.DeploymentOutcome | Should Be $case.Outcome
            $result.BackupStatus | Should Be 'NOT RUN'
            $result.ComposeOutcome | Should Be 'NOT RUN'
            if ($case.Outcome -eq 'UNVERIFIED') { $result.Uncertainty | Should Match 'Check the target state before retrying' }
            ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks,confirm'
        }
    }

    It 'reports a failed or unacknowledged backup after terminal approval and skips Compose' {
        $script:type = 'Update'
        $script:terminalApproved = $true
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        Mock Invoke-RemoteBackup { @{ Status = $script:failedBackupStatus } }
        foreach ($backupStatus in 'IntegrityFailure','Unverified') {
            $script:steps.Clear()
            $script:terminal.HasExited = $false
            $script:failedBackupStatus = $backupStatus
            $result = Invoke-QuickDeploy selected $script:quickPlan -InteractiveAuthentication -ApproveDockerSudo { $true } -ConfirmDeployment {
                param($preview, $readTerminalConfirmation)
                & $readTerminalConfirmation
            }
            $result.Stage | Should Be Backup
            $result.BackupStatus | Should Be $backupStatus
            $result.Reason | Should Match 'required backup'
            $result.DeploymentOutcome | Should Be $(if ($backupStatus -eq 'Unverified') { 'UNVERIFIED' } else { 'NOT STARTED' })
            $result.ComposeOutcome | Should Be 'NOT RUN'
            ($script:steps -join ',') | Should Be 'inspect,inspect,preflight,sudo checks,confirm,inspect'
        }
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 2 -Exactly -ParameterFilter { $Operation -eq 'Create' }
        Assert-MockCalled Invoke-RemoteBackup -Scope It -Times 0 -Exactly -ParameterFilter { $Operation -eq 'Verify' }
    }

    It 'does not prompt for unverified denial, unrelated failures or a batch call' {
        foreach ($status in 'PermissionDenied','DockerMissing','ComposeMissing','DaemonConnectionFailed','InvalidRemoteOutput','SshFailed') {
            $script:ordinaryFailure = @{ Status = $status }
            $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve -InteractiveAuthentication -ApproveDockerSudo { throw 'Unexpected sudo prompt' }
            $result.InspectionCode | Should Be $status
            $result.SudoDockerAccess | Should Be 'NOT REQUESTED'
        }
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.SudoDockerAccess | Should Be 'AVAILABLE WITH CONSENT'
        $script:steps.Contains('confirm') | Should Be $false
    }

    It 'blocks an unprotected update before writes unless manual recovery was explicitly selected' {
        $script:type = 'Update'
        $script:rollbackPlan = [pscustomobject]@{ Status = 'MANUAL REQUIRED'; Blocker = 'PreviousChecksUnavailable'; Services = @('web') }
        $result = Invoke-QuickDeploy selected $script:quickPlan -ConfirmDeployment $script:approve
        $result.InspectionCode | Should Be RollbackNotReady
        $result.DeploymentOutcome | Should Be 'NOT STARTED'
        $script:preview.ApprovalBlocked | Should Match 'automatic rollback is unavailable'
        ($script:steps -join ',') | Should Be 'inspect,preflight,confirm'
        $script:steps.Clear()
        $script:quickPlan.ManualRecovery = $true
        $script:rollbackPlan.Blocker = 'OperatorSelectedManualRecovery'
        $script:transactionResult = [pscustomobject]@{
            Status = 'OK'; Published = $true; Rollback = @{ Status = 'SKIPPED'; Services = @('web') }
            Verification = [pscustomobject]@{
                Runtime = @{ ImageId = $script:cachedId }; Health = @{ Status = 'PASS' }
                Version = @{ Status = 'PASS'; ResponseMatched = $true }
            }
        }
        $result = Invoke-QuickDeploy selected $script:quickPlan -ConfirmDeployment $script:approve
        $result.Success | Should Be $true
        ($script:steps -join ',') | Should Match 'Create,Verify,prepare,upload,apply,cleanup$'
    }

    It 'backs up and applies a reviewed fix through normal preflight after an unhealthy deployment' {
        $script:type = 'Update'
        $script:rollbackPlan = [pscustomobject]@{ Status = 'FIX ONLY'; Blocker = 'PreviousReleaseUnhealthy'; Services = @('web') }
        $script:transactionResult = [pscustomobject]@{
            Status = 'OK'; Published = $true; Rollback = @{ Status = 'SKIPPED'; Services = @('web') }
            Verification = [pscustomobject]@{ Runtime = @{ ImageId = $script:cachedId }; Health = @{ Status = 'PASS' }
                Version = @{ Status = 'PASS'; ResponseMatched = $true } }
        }
        $result = Invoke-QuickDeploy selected $script:quickPlan -ConfirmDeployment $script:approve
        $result.Success | Should Be $true
        $script:preview.RollbackReadiness | Should Be 'FIX ONLY'
        ($script:steps -join ',') | Should Match '^inspect,preflight,confirm,inspect,Create,Verify,prepare,upload,apply,cleanup$'
    }

    It 'still blocks an unhealthy project when a mandatory readiness check fails' {
        $script:type = 'Update'
        $script:rollbackPlan = [pscustomobject]@{ Status = 'FIX ONLY'; Blocker = 'PreviousReleaseUnhealthy'; Services = @('web') }
        Mock Invoke-DeploymentPreflight {
            $script:steps.Add('preflight')
            [pscustomobject]@{ Status = 'BLOCKED'; Blockers = @('Storage'); Checks = @() }
        }
        $result = Invoke-QuickDeploy selected $script:quickPlan -ConfirmDeployment { throw 'Preflight did not block approval' }
        $result.Stage | Should Be Preflight
        $result.PreflightStatus | Should Be BLOCKED
        ($script:steps -join ',') | Should Be 'inspect,preflight'
    }

    It 'reports verified rollback separately from the failed update' {
        $script:type = 'Update'
        $script:rollbackPlan = [pscustomobject]@{ Status = 'READY'; Services = @('web') }
        $script:transactionResult = [pscustomobject]@{
            Status = 'OK'; Published = $true; Failure = 'HttpHealthFailed'; FailureStage = 'Health'; FailureServices = @('web')
            Rollback = [pscustomobject]@{ Status = 'VERIFIED'; Services = @('web'); Runtime = @([pscustomobject]@{ Service = 'web'; ImageId = 'sha256:previous' }) }
        }
        $result = Invoke-QuickDeploy selected $script:quickPlan -ConfirmDeployment $script:approve
        $script:preview.RollbackReadiness | Should Be READY
        $script:preview.RollbackPolicy | Should Match 'permits one attempt'
        $result.Success | Should Be $false
        $result.DeploymentOutcome | Should Be FAILED
        $result.Stage | Should Be Health
        $result.FailedServices | Should Be web
        $result.RollbackStatus | Should Be VERIFIED
        $result.RollbackRuntime[0].ImageId | Should Be 'sha256:previous'
        $result.BackupVerified | Should Be $true
        ($script:steps -join ',') | Should Match 'apply,cleanup$'
    }

    It 'only observes an update with a lost apply response' {
        $script:type = 'Update'
        $script:rollbackPlan = [pscustomobject]@{ Status = 'READY'; Services = @('web') }
        $script:transactionResult = [pscustomobject]@{ Status = 'SshFailed'; Published = $null }
        $result = Invoke-QuickDeploy selected $script:quickPlan -ConfirmDeployment $script:approve
        $result.Status | Should Be UNVERIFIED
        $result.RollbackStatus | Should Be 'MANUAL REQUIRED'
        $result.Observation.ActiveFile | Should Be Approved
        $result.RecoveryAction | Should Match $result.BackupId
        ($script:steps -join ',') | Should Match 'apply,observe$'
    }

    It 'backs up and verifies before staging an update' {
        $script:type = 'Update'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Success | Should Be $true
        $result.PreviousImageId | Should Be 'sha256:previous'
        $result.BackupVerified | Should Be $true
        $script:readinessPlan.BackupFiles[0] | Should Be '/srv/fixture/compose.yaml'
        $script:readinessPlan.RequiredPorts.Count | Should Be 0
        $script:preview.Backup | Should Match $result.BackupId
        ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,Create,Verify,prepare,upload,apply,verify,cleanup'
    }

    It 'requires the new port to be free when an update changes its published port' {
        $script:type = 'Update'
        $script:previousPort = 8081
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Success | Should Be $true
        $script:readinessPlan.RequiredPorts[0] | Should Be 8080
    }

    It 'blocks a failed gate and honours a declined confirmation without writes' {
        $script:ready = 'BLOCKED'
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Status | Should Be BLOCKED
        ($script:steps -join ',') | Should Be 'inspect,preflight'
        $script:steps.Clear()
        $script:ready = 'READY'
        (Invoke-QuickDeploy selected $script:quickPlan { 'yes' }).Status | Should Be CANCELLED
        ($script:steps -join ',') | Should Be 'inspect,preflight'
    }

    It 'reports invalid Compose and project conflicts before planning a missing image pull' {
        $script:inspectStatus = 'InvalidCompose'
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Reason | Should Match 'Compose did not validate'
        $script:inspectStatus = 'ProjectConflict'
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Reason | Should Match 'could not be attributed'
        $script:inspectStatus = 'OK'
        $script:imageStatus = 'ImageUnavailable'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Status | Should Be SUCCESS
        $script:preview.ImageAction | Should Be 'Pull on Ubuntu'
        ($script:steps -join ',') | Should Match 'confirm,inspect,pull_image,prepare,upload,apply,verify,cleanup$'
    }

    It 'stops after an approved effective binding changes' {
        $script:changed = $true
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Stage | Should Be Recheck
        $result.Reason | Should Match 'Port'
        ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect'
    }

    It 'stops on backup creation or integrity verification failure' {
        $script:type = 'Update'
        foreach ($failure in 'Create','Verify') {
            $script:steps.Clear()
            $script:backupFailure = $failure
            $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
            $result.Stage | Should Be Backup
            $result.BackupStatus | Should Be IntegrityFailure
            $result.BackupVerified | Should Be $false
            $result.BackupId | Should Match '^[a-f0-9]{32}$'
            $script:steps.Contains('prepare') | Should Be $false
        }
    }

    It 'cleans staging on confirmed transfer or content failure and skips dependent steps' {
        $script:transferSuccess = $false
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Stage | Should Be Transfer
        ($script:steps -join ',') | Should Match 'upload,cleanup$'
        $script:steps.Clear()
        $script:transferSuccess = $true
        $script:applyStatus = 'StagedContentMismatch'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Reason | Should Match 'Staged bytes differ'
        $result.DeploymentOutcome | Should Be 'NOT STARTED'
        ($script:steps -join ',') | Should Match 'upload,apply,cleanup$'
    }

    It 'observes after an ambiguous apply and retains staging and the verified backup' {
        $script:type = 'Update'
        $script:applyStatus = 'TransportUnverified'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Status | Should Be UNVERIFIED
        $result.Success | Should Be $false
        $result.Observation.ActiveFile | Should Be Approved
        $result.BackupVerified | Should Be $true
        $result.StagingPath | Should Match '/compose.yaml$'
        ($script:steps -join ',') | Should Match 'apply,observe$'
    }

    It 'reports image, health and version failures after Compose returns successfully' {
        $script:verifyStatus = 'RunningImageMismatch'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Stage | Should Be Verify
        $result.Success | Should Be $false
        $script:verifyStatus = 'OK'
        $script:health = 'FAIL'
        (Invoke-QuickDeploy selected $script:quickPlan $script:approve).Stage | Should Be Health
        $script:health = 'PASS'
        $script:version = 'FAIL'
        $result = Invoke-QuickDeploy selected $script:quickPlan $script:approve
        $result.Stage | Should Be Version
        $result.Reason | Should Match 'did not match'
        $result.DeploymentOutcome | Should Be UNVERIFIED
    }

    It 'uses the menu sudo prompt and then separately asks for deployment confirmation' {
        $script:ordinaryFailure = @{ Status = 'PermissionDenied'; SudoSocket = $script:socketId; Uid = 1000 }
        $script:terminalApproved = $false
        $script:menuQueue = New-Object 'Collections.Generic.Queue[int]'
        @(16,3,2,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
        Mock Show-Menu { $script:menuQueue.Dequeue() }
        Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'selected' } }
        Mock Show-DeploymentPreflight {}
        Mock Clear-Host {}
        Mock Write-Host {}
        Mock Out-Host {}
        Mock Wait-DevOpsInput {}
        Mock Write-DevOpsMessage { if ($Level -eq 'ERROR') { $script:steps.Add($Message) } }
        Mock Read-Host {
            switch -Wildcard ($Prompt) {
                'Local Compose*' { $script:quickPlan.ComposeFile }
                'Canonical absolute*' { $script:quickPlan.TargetDirectory }
                'Stable Compose*' { $script:quickPlan.Project }
                'Expected Compose*' { $script:quickPlan.Service }
                'Docker image*' { $script:quickPlan.Image }
                'HTTP health*' { $script:quickPlan.HealthPath }
                'HTTP version*' { '' }
                'Retry Docker operations*' { $script:steps.Add('sudo menu'); 'yes' }
                'Apply Quick Deploy to *' { throw 'PowerShell must leave console input to OpenSSH.' }
            }
        }
        Start-DevOpsCLI
        ($script:steps -join ',') | Should Be 'inspect,sudo menu,inspect,preflight,sudo checks,confirm'
        $script:workerSessions.Contains('confirm:one-session') | Should Be $true
        Assert-MockCalled Read-Host -Scope It -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Retry Docker operations with sudo? [y/N]' }
        Assert-MockCalled Get-SSHConfig -Scope It -Times 1 -Exactly
        Assert-MockCalled Show-DeploymentPreflight -Scope It -Times 1 -Exactly
    }

    Context 'Deployment profiles through the main menu' {
        BeforeEach {
            $script:profilePath = Join-Path $TestDrive "$([guid]::NewGuid().ToString('N')).json"
            $script:v2Path = Join-Path $TestDrive 'compose-v2.yaml'
            [IO.File]::WriteAllText($script:v2Path, $script:v1Compose.Replace(':v1', ':v2'))
            $script:usingSaved = $false
            $script:releaseFile = $null
            $script:expectations = $null
            $script:confirmRun = 'y'
            $script:saveChoice = 'y'
            $script:profileName = 'quick-deploy-demo'
            $script:messages = [Collections.Generic.List[string]]::new()
            Mock Get-DeploymentProfileStorePath { $script:profilePath }
            Mock Show-Menu { $script:menuQueue.Dequeue() }
            Mock Get-SSHConfig { [pscustomobject]@{ Alias = 'selected' } }
            Mock Show-DeploymentPreflight {}
            Mock Clear-Host {}
            Mock Write-Host {}
            Mock Out-Host {}
            Mock Wait-DevOpsInput {}
            Mock Write-DevOpsMessage { $script:messages.Add($Message) }
            Mock Read-Host {
                switch -Wildcard ($Prompt) {
                    'Local Compose*' { if ($script:releaseFile) { $script:releaseFile } elseif ($script:usingSaved) { '' } else { './candidate.yaml' } }
                    'Enter a replacement local Compose*' { $script:v2Path }
                    'Canonical absolute*' { if ($script:usingSaved) { '' } else { $script:quickPlan.TargetDirectory } }
                    'Stable Compose*' { if ($script:usingSaved) { '' } else { $script:quickPlan.Project } }
                    'Expected Compose*' { if ($script:usingSaved) { '' } else { $script:quickPlan.Service } }
                    'Docker image*' { if ($script:usingSaved) { 'fixture/demo:v2' } else { 'fixture/demo:v1' } }
                    'HTTP health*' { if ($script:usingSaved) { '' } else { '/health' } }
                    'HTTP version*' { if ($script:usingSaved) { '' } else { '/version' } }
                    'Expected version*' { if ($script:expectations) { $script:expectations.Dequeue() } elseif ($script:usingSaved) { 'v2' } else { 'v1' } }
                    'Retry Docker operations with sudo*' { 'y' }
                    'Local Windows build context*' { $script:context }
                    'Non-secret NAME=value build arguments*' { 'APP_VERSION=v2' }
                    'Apply Quick Deploy to *' { $script:steps.Add('confirm'); $script:confirmRun }
                    'Save deployment inputs*' { $script:saveChoice }
                    'New deployment profile name*' { $script:profileName }
                    default { '' }
                }
            }
        }

        It 'runs both multi-service releases through the manual and saved-profile menu entries' {
            $script:releaseFile = Join-Path $root 'tests/fixtures/t25c/compose-v1.yaml'
            $script:expectations = [Collections.Generic.Queue[string]]::new()
            foreach ($body in 'web-v1','api-v1','web-v1','api-v2') { $script:expectations.Enqueue($body) }
            $script:menuQueue = [Collections.Generic.Queue[int]]::new()
            @(16,3,2,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            $store = Read-DeploymentProfileStore
            $store.Profiles.Count | Should Be 1
            $script:type = 'Update'
            $script:usingSaved = $true
            $script:saveChoice = ''
            $script:releaseFile = Join-Path $root 'tests/fixtures/t25c/compose-v2.yaml'
            $script:steps.Clear()
            @(16,3,1,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,Create,Verify,prepare,upload,apply,verify,cleanup'
            $script:lastVerification.Directory | Should Be $store.Profiles[0].Plan.TargetDirectory
            $script:lastVerification.Project | Should Be $store.Profiles[0].Plan.Project
            ($script:lastVerification.ProjectServices.Image -join ',') | Should Be 'fixture/web:v1,fixture/api:v2'
            $script:expectations.Count | Should Be 0
            (Read-DeploymentProfileStore).Raw | Should Be $store.Raw
        }

        It 'saves a verified single-service storage deployment after the sudo worker closes' {
            $script:releaseFile = $script:quickPlan.ComposeFile
            [IO.File]::WriteAllText($script:releaseFile, $script:v1Compose + "`n    volumes: ['./server.js:/app/server.js:ro']")
            [IO.File]::WriteAllText((Join-Path $TestDrive 'server.js'), 'reviewed')
            $script:bindPlan = [pscustomobject]@{'server.js' = [pscustomobject]@{Action='Create'}}
            $script:ordinaryFailure = @{ Status='PermissionDenied'; SudoSocket=$script:socketId; Uid=1000 }
            $script:terminalApproved = $true
            $script:menuQueue = [Collections.Generic.Queue[int]]::new()
            @(16,3,2,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            $profile = (Read-DeploymentProfileStore).Profiles[0]
            $profile.Name | Should Be $script:profileName
            $profile.Plan.ComposeFile | Should Be $script:releaseFile
            ($script:steps -join ',') | Should Match 'confirm,inspect,prepare,upload,upload binds,apply,verify,cleanup$'
            $script:terminal.HasExited | Should Be $true
        }

        It 'saves verified v1, reloads in fresh PowerShell, and gates a v2 update with unsaved overrides' {
            $script:menuQueue = [Collections.Generic.Queue[int]]::new()
            @(16,3,2,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Push-Location -LiteralPath $TestDrive
            try { Start-DevOpsCLI }
            finally { Pop-Location }
            ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,prepare,upload,apply,verify,cleanup'
            $original = Read-DeploymentProfileStore
            $profile = $original.Profiles[0]
            $profile.Name | Should Be 'quick-deploy-demo'
            $profile.Plan.ComposeFile | Should Be $script:quickPlan.ComposeFile
            $profile.Plan.Image | Should Be 'fixture/demo:v1'
            $profile.Plan.ExpectedVersion | Should Be 'v1'

            $entry = (Join-Path $root 'devops.ps1').Replace("'", "''")
            $storePath = $script:profilePath.Replace("'", "''")
            $command = "`$ProgressPreference = 'SilentlyContinue'; . '$entry'; function Get-DeploymentProfileStorePath { '$storePath' }; (Read-DeploymentProfileStore).Profiles[0].Plan.Image"
            $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
            $reloaded = & (Join-Path $PSHOME 'powershell.exe') -NoProfile -ExecutionPolicy Bypass -EncodedCommand $encoded
            $LASTEXITCODE | Should Be 0
            $reloaded | Should Be 'fixture/demo:v1'

            [IO.File]::Delete($profile.Plan.ComposeFile)
            $script:usingSaved = $true
            $script:saveChoice = ''
            $script:type = 'Update'
            $script:steps.Clear()
            @(16,3,1,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            ($script:messages -join ' ') | Should Match 'Local Compose file.*candidate.yaml'
            ($script:steps -join ',') | Should Be 'inspect,preflight,confirm,inspect,Create,Verify,prepare,upload,apply,verify,cleanup'
            ($script:lastCompose | ConvertFrom-Json).services.web.image | Should Be 'fixture/demo:v2'
            $script:uploadedCompose | Should Be $script:lastCompose
            $script:lastVerification.Image | Should Be 'fixture/demo:v2'
            $script:lastVerification.Directory | Should Be $profile.Plan.TargetDirectory
            $script:lastVerification.Project | Should Be $profile.Plan.Project
            $script:lastVerification.Service | Should Be $profile.Plan.Service
            $script:lastVerification.HealthPath | Should Be '/health'
            $script:lastVerification.VersionPath | Should Be '/version'
            $script:lastVerification.VersionHash | Should Be 'fb04dcb6970e4c3d1873de51fd5a50d7bb46b3383113602665c350ec40b5f990'
            (Read-DeploymentProfileStore).Raw | Should Be $original.Raw

            $script:saveChoice = 'n'
            $script:profileName = 'release-v2'
            $script:steps.Clear()
            @(16,3,1,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            $profiles = (Read-DeploymentProfileStore).Profiles
            ($profiles | Where-Object Name -eq 'release-v2').Plan.Image | Should Be 'fixture/demo:v2'
            ($profiles | Where-Object Id -eq $profile.Id).Plan.Image | Should Be 'fixture/demo:v1'

            $script:saveChoice = 'u'
            $script:steps.Clear()
            @(16,3,1,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            $updated = (Read-DeploymentProfileStore).Profiles | Where-Object Name -eq $profile.Name
            $updated.Id | Should Be $profile.Id
            $updated.Plan.ComposeFile | Should Be $script:v2Path
            $updated.Plan.ExpectedVersion | Should Be 'v2'
        }

        It 'offers no save for cancelled or failed deployments and reports a separate save failure after success' {
            Push-Location -LiteralPath $TestDrive
            try {
                foreach ($outcome in 'cancel', 'fail', 'save failure') {
                    $script:steps.Clear()
                    $script:menuQueue = [Collections.Generic.Queue[int]]::new()
                    @(16,3,2,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
                    $script:confirmRun = if ($outcome -eq 'cancel') { 'n' } else { 'y' }
                    $script:health = if ($outcome -eq 'fail') { 'FAIL' } else { 'PASS' }
                    if ($outcome -eq 'save failure') { [IO.File]::WriteAllText($script:profilePath, 'invalid store') }
                    Start-DevOpsCLI
                    if ($outcome -ne 'save failure') { [IO.File]::Exists($script:profilePath) | Should Be $false }
                }
            }
            finally { Pop-Location }
            ($script:steps -join ',') | Should Match 'apply,verify,cleanup$'
            ($script:messages -join ' ') | Should Match 'Profile save failed'
            [IO.File]::ReadAllText($script:profilePath) | Should Be 'invalid store'
            Assert-MockCalled Read-Host -Scope It -Times 1 -Exactly -ParameterFilter { $Prompt -like 'Save deployment inputs*' }
        }

        It 'pulls a missing image for a legacy profile without asking for a build context' {
            $script:usingSaved = $true
            $script:imageStatus = 'ImageUnavailable'
            $script:type = 'Update'
            $record = New-DeploymentProfileRecord ('1' * 32) 'demo' 'selected' $script:quickPlan
            Write-DeploymentProfileStore (Read-DeploymentProfileStore) $record
            $original = Read-DeploymentProfileStore
            foreach ($answer in '', 'u') {
                $script:saveChoice = $answer
                $script:steps.Clear()
                $script:menuQueue = [Collections.Generic.Queue[int]]::new()
                @(16,3,1,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
                Start-DevOpsCLI
                ($script:steps -join ',') | Should Match 'confirm,inspect,pull_image,Create,Verify,prepare,upload,apply,verify,cleanup$'
                $saved = Read-DeploymentProfileStore
                if (-not $answer) { $saved.Raw | Should Be $original.Raw }
                else {
                    $saved.Profiles[0].Plan.BuildContext | Should BeNullOrEmpty
                }
            }
            Assert-MockCalled Read-Host -Scope It -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Local Windows build context*' }
        }

        It 'requires a replacement for a stale SSH alias and preserves the saved profile when the run is cancelled' {
            $record = New-DeploymentProfileRecord ('1' * 32) 'old target' 'old-alias' $script:quickPlan
            Write-DeploymentProfileStore (Read-DeploymentProfileStore) $record
            $original = Read-DeploymentProfileStore
            $script:usingSaved = $true
            $script:confirmRun = 'n'
            $script:menuQueue = [Collections.Generic.Queue[int]]::new()
            @(16,3,1,1,1,0,0,0) | ForEach-Object { $script:menuQueue.Enqueue($_) }
            Start-DevOpsCLI
            ($script:messages -join ' ') | Should Match 'old-alias.*unavailable'
            ($script:steps -join ',') | Should Be 'inspect,preflight,confirm'
            (Read-DeploymentProfileStore).Raw | Should Be $original.Raw
            Assert-MockCalled Read-Host -Scope It -Times 0 -Exactly -ParameterFilter { $Prompt -like 'Save deployment inputs*' }
        }
    }
}

Describe 'Local Compose project discovery' {
    BeforeEach {
        $script:folder = Join-Path $TestDrive ("sample application " + [guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($script:folder)
        $script:text = "services:`n  gateway:`n    image: fixture/app:v2`n    ports: ['127.0.0.1:8234:80']"
    }

    It 'requires a choice between release files and excludes unrelated YAML and implicit overrides' {
        foreach ($name in 'compose-v1.yaml','compose-v2.yaml','compose.override.yml','custom.yml') {
            [IO.File]::WriteAllText((Join-Path $script:folder $name), $script:text)
        }
        [IO.File]::WriteAllText((Join-Path $script:folder 'ci.yaml'), 'jobs: {}')
        $script:entries = [Collections.Generic.List[string]]::new()
        Mock Write-Host { $script:entries.Add([string]$Object) }
        Mock Read-Host {
            switch -Wildcard ($Prompt) {
                'Local Compose project folder or file*' { '"' + $script:folder + '"' }
                'Select the Compose file number*' { '2' }
                default { throw "Unexpected Compose discovery prompt: $Prompt" }
            }
        }
        Select-QuickDeploySource | Should Be (Join-Path $script:folder 'compose-v2.yaml')
        $script:entries.Count | Should Be 3
        $script:entries[2] | Should Be ("[3] " + (Join-Path $script:folder 'custom.yml'))
        Assert-MockCalled Read-Host -Times 1 -Exactly -Scope It -ParameterFilter { $Prompt -like 'Select the Compose file number*' }
    }

    It 'accepts custom files in subdirectories and a replacement for an empty folder' {
        $sub = Join-Path $script:folder 'inside'
        $null = [IO.Directory]::CreateDirectory($sub)
        $script:file = Join-Path $sub 'release candidate.yaml'
        [IO.File]::WriteAllText($script:file, $script:text)
        Mock Read-Host {
            if ($Prompt -like 'Enter a replacement*') { '"' + $script:file + '"' } else { $script:folder }
        }
        Select-QuickDeploySource | Should Be $script:file
        $model = Get-QuickDeployLocalModel @($script:file, 'stable')
        $model.Service | Should Be gateway
        $model.Image | Should Be 'fixture/app:v2'
        $model.Ports[0].published | Should Be '8234'
    }

    It 'changes release folders while preserving the saved target identity and configured probes' {
        $file = Join-Path $script:folder 'compose-v2.yaml'
        [IO.File]::WriteAllText($file, $script:text)
        $saved = @{ ComposeFile = (Join-Path $TestDrive 'v1.yaml'); Project = 'stable-identity'; TargetDirectory = '/srv/live'
            Service = 'gateway'; Image = 'fixture/app:v1'; HealthPath = '/ready'; VersionPath = '/release'; ExpectedVersion = 'one' }
        Mock Read-Host { if ($Prompt -like 'Local Compose*') { $script:folder } else { '' } }
        $plan = Read-QuickDeployPlan $saved
        $plan.ComposeFile | Should Be $file
        $plan.Project | Should Be $saved.Project
        $plan.TargetDirectory | Should Be $saved.TargetDirectory
        $plan.HealthPath | Should Be '/ready'
        $plan.ExpectedVersion | Should Be 'one'
        $plan.Image | Should Be 'fixture/app:v2'
        $saved.Image | Should Be 'fixture/app:v1'
    }

    It 'infers a build-only service, a relative custom Dockerfile, a selected port and a health suggestion' {
        $sub = Join-Path $script:folder 'backend'
        $null = [IO.Directory]::CreateDirectory($sub)
        [IO.File]::WriteAllText((Join-Path $sub 'Dockerfile.custom'), 'FROM scratch')
        $script:file = Join-Path $script:folder 'docker-compose.yml'
        $source = @"
services:
  api:
    build: {context: backend, dockerfile: Dockerfile.custom, args: {RELEASE: v2}}
    ports: ["19876:80", "19877:8080"]
    healthcheck: {test: ["CMD", "curl", "-f", "http://localhost:8080/status"]}
"@
        [IO.File]::WriteAllText($script:file, $source)
        Mock Show-Menu { 2 }
        Mock Read-Host {
            switch -Wildcard ($Prompt) {
                'Local Compose*' { $script:folder }
                'Docker image tag*' { 'example/api:release2' }
                'Canonical absolute*' { '/srv/unchanged' }
                default { '' }
            }
        }
        $resolved = $null
        $plan = Read-QuickDeployPlan @{ Project = 'stable'; VersionPath = '/revision'; ExpectedVersion = 'separate' } -ResolvedCompose ([ref]$resolved)
        $plan.ComposeFile | Should Be $script:file
        $plan.Project | Should Be 'stable'
        $plan.BuildContext | Should Be $sub
        $plan.Dockerfile | Should Be 'Dockerfile.custom'
        $plan.BuildArgs | Should Be 'RELEASE=v2'
        $plan.ProbePort | Should Be '19877'
        $plan.HealthPath | Should Be '/status'
        $plan.ExpectedVersion | Should Be 'separate'
        $runtime = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($resolved.Runtime)) | ConvertFrom-Json
        $runtime.services.api.image | Should Be 'example/api:release2'
        $runtime.services.api.PSObject.Properties.Name -contains 'build' | Should Be $false
    }

    It 'identifies malformed, incomplete and unmappable projects before SSH' {
        $file = Join-Path $script:folder 'arbitrary.yaml'
        foreach ($fixture in @(
            @{ Text = 'services: ['; Error = 'Invalid Compose YAML' },
            @{ Text = 'jobs: {}'; Error = 'services mapping' },
            @{ Text = 'services: {one: {}, two: {}}'; Error = 'Compose config rejected' },
            @{ Text = $script:text.Replace('fixture/app:v2', 'example:${RELEASE:?set release}'); Error = 'RELEASE' },
            @{ Text = $script:text + "`n" + '    environment: {FEATURE: "${MISSING_OPTION}"}'; Error = 'MISSING_OPTION' },
            @{ Text = $script:text + "`n    env_file: ../private.env"; Error = 'gateway.env_file' },
            @{ Text = $script:text + "`n    build: ../another"; Error = 'gateway.build.context' }
        )) {
            [IO.File]::WriteAllText($file, $fixture.Text)
            $message = try { Get-QuickDeployLocalModel @($file, 'stable'); '' } catch { $_.Exception.Message }
            $message | Should Match $fixture.Error
        }
    }

    It 'resolves dotenv, fixed names and shared memory without displaying runtime credentials' {
        $dotenv = Join-Path $script:folder '.env'
        [IO.File]::WriteAllText($dotenv, "RELEASE=v2`nDB_PASSWORD=fixture-private-value`n")
        try {
            $file = Join-Path $script:folder 'production.yaml'
            $text = @'
services:
  gateway:
    image: fixture/app:${RELEASE}
    container_name: fixture-gateway
    shm_size: 128m
    ports: ["127.0.0.1:8080:80"]
    environment:
      POSTGRES_PASSWORD: ${DB_PASSWORD}
    healthcheck:
      test: ["CMD", "true"]
'@
            [IO.File]::WriteAllText($file, $text)
            $model = Get-QuickDeployLocalModel @($file, 'stable')
            $model.Image | Should Be 'fixture/app:v2'
            $model.Summary.container_name | Should Be 'fixture-gateway'
            $model.Summary.shm_size | Should Be 134217728
            $model.DockerHealth | Should Be $true
            ($model.Summary | ConvertTo-Json) | Should Not Match 'fixture-private-value'
            $runtime = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($model.Runtime)) | ConvertFrom-Json
            $runtime.services.gateway.environment.POSTGRES_PASSWORD | Should Be 'fixture-private-value'
            [IO.File]::WriteAllText($dotenv, 'COMPOSE_PROFILES=other')
            { Get-QuickDeployLocalModel @($file, 'stable') } | Should Throw 'cannot change Compose or Docker controls'
        } finally { [IO.File]::Delete($dotenv) }
    }

    It 'discovers read-only file and directory mounts and disables implicit host-directory creation' {
        $file = Join-Path $script:folder 'compose.yaml'
        $text = @'
services:
  web:
    image: node:24-alpine
    ports: ['127.0.0.1:3000:3000']
    volumes:
      - './server demo.js:/app/server.js:ro'
      - type: bind
        source: './demo assets'
        target: '/app/assets'
        read_only: true
'@
        [IO.File]::WriteAllText($file, $text)
        [IO.File]::WriteAllText((Join-Path $script:folder 'server demo.js'), 'node fixture')
        $assets = [IO.Directory]::CreateDirectory((Join-Path $script:folder 'demo assets'))
        [IO.File]::WriteAllText((Join-Path $assets.FullName 'nested file.txt'), 'assets fixture')
        Mock Read-Host {
            if ($Prompt -notlike 'Local Compose project folder or file*') {
                throw "Unexpected Compose discovery prompt: $Prompt"
            }
            $script:folder
        }
        Select-QuickDeploySource | Should Be $file
        $model = Get-QuickDeployLocalModel @($file, 'node-example')
        $model.Storage | Should Be $true
        $model.BindInputs.'server demo.js'.Kind | Should Be 'File'
        $model.BindInputs.'demo assets'.Kind | Should Be 'Directory'
        $runtime = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($model.Runtime)) | ConvertFrom-Json
        foreach ($mount in $runtime.services.web.volumes) {
            $mount.read_only | Should Be $true
            $mount.bind.create_host_path | Should Be $false
        }
        $archive = Join-Path $script:folder 'reviewed.tar'
        Assert-QuickDeployBindInputs $file $model.BindInputs $archive
        [IO.File]::WriteAllText((Join-Path $assets.FullName 'nested file.txt'), 'changed')
        { Assert-QuickDeployBindInputs $file $model.BindInputs } | Should Throw 'changed after review'
        [IO.File]::Delete((Join-Path $script:folder 'server demo.js'))
        { Get-QuickDeployLocalModel @($file, 'node-example') } | Should Throw 'web server demo.js -> /app/server.js'
        [IO.File]::WriteAllText($file, $text.Replace('./server demo.js', '../server.js'))
        { Get-QuickDeployLocalModel @($file, 'node-example') } | Should Throw 'web, /app/server.js'
        [IO.File]::WriteAllText($file, $text.Replace(':/app/server.js:ro', ':/app/server.js:rw'))
        { Get-QuickDeployLocalModel @($file, 'node-example') } | Should Throw 'read-only bind'
    }
}

Describe 'Quick Deploy SSH worker envelope' {
    It 'distinguishes a worker state result, invalid stdout and an SSH failure' {
        Mock Invoke-SSHCommand {
            if ($script:workerExit -eq 0) {
                $inputPipe = [IO.MemoryStream]::new()
                $outputPipe = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes($script:workerOutput))
                & $StreamAction $inputPipe $outputPipe
            }
            [pscustomobject]@{ ExitCode = $script:workerExit; StreamFailed = $script:workerExit -ne 0; Error = 'Connection closed.' }
        }
        $source = [byte[]]@(1)
        $request = @{ Action = 'inspect'; Length = $source.Length }
        $script:workerExit = 0
        $script:workerOutput = '{"Published":false,"Status":"ServiceNotRunning"}'
        (Invoke-QuickDeployWorker selected $request $source).Status | Should Be ServiceNotRunning
        $script:workerOutput = ''
        (Invoke-QuickDeployWorker selected $request $source).Status | Should Be InvalidRemoteOutput
        $script:workerExit = 255
        $result = Invoke-QuickDeployWorker selected $request $source
        $result.Status | Should Be SshFailed
        $result.ExitCode | Should Be 255
    }

    It 'uses the shared non-PTY transport and sends source bytes outside the command line' {
        $script:received = $null
        Mock Invoke-SSHCommand {
            $script:envelope = $Command
            $inputPipe = [IO.MemoryStream]::new()
            $outputPipe = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes('{"Published":false,"Status":"OK"}'))
            & $StreamAction $inputPipe $outputPipe
            $script:received = [Text.Encoding]::UTF8.GetString($inputPipe.ToArray())
            [pscustomobject]@{ ExitCode = 0; StreamFailed = $false }
        }
        $source = [Text.Encoding]::UTF8.GetBytes('private fixture value')
        (Invoke-QuickDeployWorker -HostAlias selected -Request @{ Action = 'inspect'; Length = $source.Length } -Source $source).Status | Should Be OK
        ($script:received -cmatch '(?:\A|\n)private fixture value\z') | Should Be $true
        $script:envelope | Should Not Match 'private fixture value|["\r\n]'
        $script:envelope.Length | Should BeLessThan 28000
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 1 -Exactly -ParameterFilter { $BatchMode -and $NoRemoteTerminal -and $HostAlias -eq 'selected' }
    }

    It 'frames an oversized worker envelope for the binary SSH stream' {
        $header = $null
        $worker = 'x' + ('W' * 29000)
        $command = New-QuickDeployCommand $worker @{ Action = 'inspect'; Length = 10 } -StreamHeader ([ref]$header)
        $frame = [Text.Encoding]::ASCII.GetString($header)
        ($frame -cmatch '\AxW{29000} [A-Za-z0-9+/=]+\n\z') | Should Be $true
        $command | Should Not Match 'W{10}|["\r\n]'
        $command.Length | Should BeLessThan 28000
    }

    It 'keeps live worker diagnostics on stderr and the result on the non-PTY stream' {
        Mock Invoke-SSHCommand {
            $inputPipe = [IO.MemoryStream]::new()
            $outputPipe = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes('{"Published":true,"Status":"OK"}'))
            & $StreamAction $inputPipe $outputPipe
            [pscustomobject]@{ ExitCode = 0; StreamFailed = $false }
        }
        $result = Invoke-QuickDeployWorker selected @{ Action = 'apply'; ShowProgress = $true }
        $result.Status | Should Be OK
        $result.Published | Should Be $true
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 1 -Exactly -ParameterFilter {
            $NoRemoteTerminal -and $BatchMode -and $StreamAction
        }
    }

    It 'opens one terminal while relaying inspection and verification over non-terminal SSH' {
        $script:relayed = $null
        $script:terminalCommand = $null
        Mock Get-QuickDeployConsoleState { }
        Mock Invoke-SSHCommand {
            if ($QuickDeployTerminal) {
                $script:terminalCommand = $Command
                return [pscustomobject]@{ HasExited = $false }
            }
            $output = '{"Published":false,"Status":"OK"}'
            if ($StreamAction) {
                $inputPipe = [IO.MemoryStream]::new()
                $outputPipe = [IO.MemoryStream]::new([Text.Encoding]::ASCII.GetBytes($output))
                & $StreamAction $inputPipe $outputPipe
                if ($null -eq $script:relayed) { $script:relayed = [Text.Encoding]::UTF8.GetString($inputPipe.ToArray()) }
            }
            [pscustomobject]@{ ExitCode = 0; Success = $true; Output = $output; StreamFailed = $false }
        }
        $source = [Text.Encoding]::UTF8.GetBytes('private fixture value')
        $request = @{ Action = 'inspect'; SudoSocket = 'a' * 64; Length = $source.Length }
        $session = Start-QuickDeploySudoSession selected $request
        (Invoke-QuickDeployWorker selected $request $source -InteractiveAuthentication -SudoSession $session).Status | Should Be OK
        $request.Action = 'verify'
        (Invoke-QuickDeployWorker selected $request -InteractiveAuthentication -SudoSession $session).Status | Should Be OK
        $session.Terminal.HasExited = $true
        $request.Action = 'observe'
        (Invoke-QuickDeployWorker selected $request -InteractiveAuthentication -SudoSession $session).Status | Should Be SudoSessionLost
        ($script:relayed -cmatch '(?:\A|\n)private fixture value\z') | Should Be $true
        $script:terminalCommand | Should Match '^timeout --foreground --kill-after=3s 900s bash'
        $script:terminalCommand | Should Not Match 'private fixture value'
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 1 -Exactly -ParameterFilter { $QuickDeployTerminal }
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 3 -Exactly -ParameterFilter { $NoRemoteTerminal -and $BatchMode }
    }

}

Describe 'Quick Deploy OpenSSH terminal' {
    It 'closes stdin on command-only batch relays and preserves the byte stream for Inspect' {
        function Invoke-QuickDeployTestSsh {
            $script:relayArguments = $args
            $global:LASTEXITCODE = 0
        }
        Mock Get-Command { [pscustomobject]@{ Source = 'Invoke-QuickDeployTestSsh' } } -ParameterFilter { $Name -eq 'ssh.exe' }
        Mock Invoke-SSHStream { $script:streamArguments = $Arguments }
        $null = Invoke-SSHCommand -HostAlias selected -Command 'true' -NoRemoteTerminal -BatchMode
        ($script:relayArguments -join ' ') | Should Match '-T -n -- selected true$'
        $null = Invoke-SSHCommand -HostAlias selected -Command 'true' -NoRemoteTerminal -BatchMode -StreamAction {}
        ($script:streamArguments -join ' ') | Should Match '-T -- selected true$'
    }

    It 'uses the attached SSH launcher with strict OpenSSH options and a forced remote PTY' {
        $script:nativeArguments = $null
        Mock Get-Command { [pscustomobject]@{ Source = 'ssh-fixture.exe' } } -ParameterFilter { $Name -eq 'ssh.exe' }
        Mock Start-SSHInteractiveProcess {
            if ($CaptureOutput) { throw 'Quick Deploy must inherit the terminal output.' }
            $script:nativeArguments = $Arguments
            [pscustomobject]@{ HasExited = $false }
        }
        $command = New-QuickDeployCommand 'fixture' @{ Action = 'session' } -Terminal
        $null = Invoke-SSHCommand -HostAlias selected -Command $command -QuickDeployTerminal
        ($script:nativeArguments -join ' ') | Should Match 'StrictHostKeyChecking=yes.*BatchMode=no.*ClearAllForwardings=yes.*ForwardAgent=no.*ControlPath=none.*-tt -- selected'
        $script:nativeArguments[-1] | Should Be $command
        { Invoke-SSHCommand -HostAlias selected -Command $command -QuickDeployTerminal -BatchMode } | Should Throw
    }

    It 'refuses to start SSH when console input or output is unavailable' {
        Mock Get-QuickDeployConsoleState { throw 'Quick Deploy sudo needs an interactive Windows console.' }
        Mock Invoke-SSHCommand { throw 'SSH should not be launched' }
        { Start-QuickDeploySudoSession selected @{ Action = 'inspect' } } | Should Throw 'interactive Windows console'
        Assert-MockCalled Invoke-SSHCommand -Scope It -Times 0 -Exactly
    }
}
