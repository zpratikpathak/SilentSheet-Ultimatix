$ErrorActionPreference = 'Stop'
$projectRoot = Split-Path -Parent $PSScriptRoot
$tokens = $null
$parseErrors = $null
$setupAst = [System.Management.Automation.Language.Parser]::ParseFile(
    (Join-Path $projectRoot 'setup.ps1'), [ref]$tokens, [ref]$parseErrors
)
if ($parseErrors.Count) { throw ($parseErrors | Out-String) }
$browserFunction = $setupAst.Find({
    param($node)
    $node -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $node.Name -eq 'Set-SetupBrowserPreference'
}, $true)
. ([scriptblock]::Create($browserFunction.Extent.Text))
. (Join-Path $projectRoot 'src\task_workflow.ps1')

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) { throw $Message }
}

$testRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("silentsheet_setup_test_" + [guid]::NewGuid().ToString('N'))
$originalLocation = $PWD.Path
$originalEnvironment = @{}
foreach ($name in @('ProgramFiles', 'ProgramFiles(x86)', 'LOCALAPPDATA', 'PATH')) {
    $originalEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}

try {
    $env:ProgramFiles = Join-Path $testRoot 'programs'
    ${env:ProgramFiles(x86)} = Join-Path $testRoot 'programs-x86'
    $env:LOCALAPPDATA = Join-Path $testRoot 'local'
    $env:PATH += ';C:\Windows\System32\WindowsPowerShell\v1.0'
    New-Item -ItemType Directory -Path $testRoot | Out-Null
    Set-Location -LiteralPath $testRoot
    $chromePath = Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'
    $preferencePath = Join-Path $testRoot 'runtime\.prefer_edge'

    Assert-True ($null -eq (Set-SetupBrowserPreference $testRoot)) 'Missing browsers must not produce a browser selection.'
    foreach ($base in @($env:ProgramFiles, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
        $edgePath = Join-Path $base 'Microsoft\Edge\Application\msedge.exe'
        New-Item -ItemType Directory -Path (Split-Path -Parent $edgePath) -Force | Out-Null
        New-Item -ItemType File -Path $edgePath | Out-Null
        Assert-True ((Set-SetupBrowserPreference $testRoot) -eq 'Edge') 'Edge must be found in each standard install location.'
        Assert-True (Test-Path -LiteralPath $preferencePath -PathType Leaf) 'Edge fallback must persist the runtime marker.'
        Remove-Item -LiteralPath $edgePath
        Remove-Item -LiteralPath $preferencePath
    }

    New-Item -ItemType Directory -Path (Split-Path -Parent $chromePath) -Force | Out-Null
    New-Item -ItemType File -Path $chromePath | Out-Null
    New-Item -ItemType File -Path $edgePath | Out-Null
    Assert-True ((Set-SetupBrowserPreference $testRoot) -eq 'Chrome') 'Chrome must remain the default when both browsers are installed.'
    Assert-True (-not (Test-Path -LiteralPath $preferencePath)) 'Chrome must not create an Edge marker.'
    New-Item -ItemType File -Path $preferencePath | Out-Null
    Assert-True ((Set-SetupBrowserPreference $testRoot) -eq 'Edge') 'An existing Edge preference must win even after Chrome is installed.'
    Remove-Item -LiteralPath $edgePath
    Assert-True ((Set-SetupBrowserPreference $testRoot) -eq 'Chrome') 'A missing saved Edge browser must allow Chrome.'
    Assert-True (-not (Test-Path -LiteralPath $preferencePath)) 'An unavailable Edge preference must not block Chrome.'
    Remove-Item -LiteralPath $chromePath

    # Execute only the prerequisite section; all installers and restarts are mocked.
    $prerequisites = @()
    $collect = $false
    foreach ($statement in $setupAst.EndBlock.Statements) {
        if ($statement.Extent.Text -eq '$missing = @()') { $collect = $true }
        if ($statement.Extent.Text -eq 'Write-Header "Environment & Dependencies"') { break }
        if ($collect) { $prerequisites += $statement.Extent.Text }
    }
    Assert-True ($prerequisites.Count -gt 0) 'Could not extract setup prerequisites.'
    $prerequisiteScript = [scriptblock]::Create($prerequisites -join "`n")
    function Invoke-LoadingAnimation {}
    function python { $global:LASTEXITCODE = 0 }
    function Start-Process { throw 'Browser installation should not restart setup.' }
    function Write-ErrorReport { throw "Unexpected setup error: $args" }
    $script:wingetCalls = @()
    function winget {
        $script:wingetCalls += ,$args
        New-Item -ItemType File -Path $chromePath | Out-Null
        $global:LASTEXITCODE = 0
    }
    $Silent = $true
    . $prerequisiteScript
    Assert-True ($script:wingetCalls.Count -eq 1) 'Missing Chrome and Edge must trigger one winget install.'
    Assert-True ($script:wingetCalls[0][2] -eq 'Google.Chrome') 'winget must install Google.Chrome.'
    Assert-True ($browser -eq 'Chrome') 'Setup must detect newly installed Chrome without restarting.'
    Assert-True (-not (Test-Path -LiteralPath $preferencePath)) 'Installing Chrome must not leave an Edge preference.'

    Remove-Item -LiteralPath $chromePath
    New-Item -ItemType File -Path $edgePath | Out-Null
    $env:PATH += ';C:\Windows\System32\WindowsPowerShell\v1.0'
    . $prerequisiteScript
    Assert-True ($script:wingetCalls.Count -eq 1) 'An installed Edge browser must avoid installing Chrome.'
    Assert-True ($browser -eq 'Edge') 'Setup prerequisites must accept Edge.'
    Assert-True (Test-Path -LiteralPath $preferencePath -PathType Leaf) 'Setup prerequisites must save the Edge preference.'

    # CI may have no console handle; substitute only cursor state in the tested function.
    Add-Type 'public static class SetupTestConsole { public static bool CursorVisible = true; }'
    $scrapeFunction = (Get-Command Invoke-TimesheetTaskScrape).ScriptBlock.Ast.Parent.Extent.Text
    . ([scriptblock]::Create($scrapeFunction.Replace('[System.Console]', '[SetupTestConsole]')))
    $script:hostWrites = @()
    $script:jobRemoved = $false
    $script:sleepCount = 0
    $script:fakeJob = [pscustomobject]@{ State = 'Running' }
    function Start-Job { return $script:fakeJob }
    function Receive-Job { return 'SCRAPE_RESULT:[{"task_name":"Development","charge_type":"Billable"}]' }
    function Remove-Job { $script:jobRemoved = $true }
    function Start-Sleep {
        $script:sleepCount++
        if ($script:sleepCount -ge 2) { $script:fakeJob.State = 'Completed' }
    }
    function Write-Host {
        param([string]$Object, [switch]$NoNewline, [ConsoleColor]$ForegroundColor)
        $script:hostWrites += [pscustomobject]@{ Text = $Object; Color = $ForegroundColor }
    }
    $configuration = $setupAst.Find({
        param($node)
        $node -is [System.Management.Automation.Language.IfStatementAst] -and
            $node.Extent.Text.StartsWith('if (-not $skipConfig)')
    }, $true)
    $configurationStatements = $configuration.Clauses[0].Item2.Statements
    . ([scriptblock]::Create($configurationStatements[0].Extent.Text))
    . ([scriptblock]::Create($configurationStatements[1].Body.Statements[0].Extent.Text))
    Assert-True ($script:hostWrites[0].Text.Trim() -eq '[i] First-time setup can take a few minutes.') 'The first-time notice must be plain text without a spinner.'
    Assert-True ($script:hostWrites[0].Color -eq 'Yellow') 'The static first-time notice must stay yellow.'
    Assert-True ($script:hostWrites[1].Text -like '*Employee ID / Username:*') 'The notice must appear immediately above the Employee ID prompt.'
    $script:hostWrites = @()
    $cursorVisible = [SetupTestConsole]::CursorVisible
    $tasks = @(Invoke-TimesheetTaskScrape -PythonExe 'mock-python' -ProjectRoot $testRoot -EmployeeId 'test')
    Assert-True ($tasks.Count -eq 1 -and $tasks[0].task_name -eq 'Development') 'Spinner output must not pollute the task result.'
    $fetchWrites = @($script:hostWrites | Where-Object { $_.Text -like '*Fetching tasks*' })
    $hintWrites = @($script:hostWrites | Where-Object { $_.Text -like '*First-time setup*' })
    Assert-True ($fetchWrites.Count -eq 2 -and $fetchWrites[0].Color -eq 'Cyan') 'Fetching tasks must keep its cyan spinner.'
    Assert-True ($fetchWrites[0].Text -ne $fetchWrites[1].Text) 'The task-fetch spinner must animate.'
    Assert-True ($hintWrites.Count -eq 0) 'Task fetching must not repeat the static first-time notice.'
    Assert-True $script:jobRemoved 'Scraping must clean up its job.'
    Assert-True ([SetupTestConsole]::CursorVisible -eq $cursorVisible) 'Scraping must restore cursor visibility.'

    $script:fakeJob.State = 'Running'
    $script:jobRemoved = $false
    function Start-Sleep { throw 'Simulated scrape interruption' }
    $interrupted = $false
    try {
        Invoke-TimesheetTaskScrape -PythonExe 'mock-python' -ProjectRoot $testRoot -EmployeeId 'test'
    } catch {
        $interrupted = $_.Exception.Message -eq 'Simulated scrape interruption'
    }
    Assert-True $interrupted 'Scraping must propagate interruptions.'
    Assert-True $script:jobRemoved 'Interrupted scraping must clean up its job.'
    Assert-True ([SetupTestConsole]::CursorVisible -eq $cursorVisible) 'Interrupted scraping must restore the cursor.'
} finally {
    Set-Location -LiteralPath $originalLocation
    foreach ($name in $originalEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $originalEnvironment[$name], 'Process')
    }
    Remove-Item -LiteralPath $testRoot -Recurse -Force
}

Write-Output 'Setup browser selection, winget fallback, and task spinner tests passed.'
