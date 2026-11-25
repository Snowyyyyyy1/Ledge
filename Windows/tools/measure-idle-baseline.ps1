[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateRange(1, [int]::MaxValue)]
    [int]$ProcessId,

    [Parameter(Mandatory = $true)]
    [ValidateNotNullOrEmpty()]
    [string]$StateLabel,

    [ValidateRange(1, 86400)]
    [int]$DurationSeconds = 60,

    [ValidateRange(1, 100)]
    [int]$Runs = 3,

    [ValidateRange(0.1, 60)]
    [double]$SampleIntervalSeconds = 1,

    [string]$OutputPath = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-ProcessSnapshot {
    param(
        [int]$Id,
        [datetime]$ExpectedStartTimeUtc
    )

    $process = $null
    try {
        $process = Get-Process -Id $Id -ErrorAction Stop
        # Materialize every required value before disposing the Process object.
        $processName = [string]$process.ProcessName
        $startTimeUtc = $process.StartTime.ToUniversalTime()
        $processCpuSeconds = [math]::Round($process.TotalProcessorTime.TotalSeconds, 6)
        $privateBytes = [int64]$process.PrivateMemorySize64
        $handles = [int]$process.HandleCount
        $threads = [int]$process.Threads.Count
    }
    catch {
        throw [InvalidOperationException]::new(
            "Process $Id exited or cannot be inspected: $($_.Exception.Message)"
        )
    }
    finally {
        if ($null -ne $process) {
            $process.Dispose()
        }
    }

    # A recycled PID is not the same measurement target. StartTime is the
    # process identity used here; no process is started, stopped, or selected.
    if ($ExpectedStartTimeUtc -ne [datetime]::MinValue -and
        [math]::Abs(($startTimeUtc - $ExpectedStartTimeUtc).TotalMilliseconds) -gt 1) {
        throw [InvalidOperationException]::new(
            "Process ID $Id was reused: expected start $($ExpectedStartTimeUtc.ToString('o')), " +
            "observed start $($startTimeUtc.ToString('o'))"
        )
    }

    [pscustomobject]@{
        processId = $Id
        processName = $processName
        processStartTimeUtc = $startTimeUtc.ToString('o')
        processCpuSeconds = $processCpuSeconds
        privateBytes = $privateBytes
        handles = $handles
        threads = $threads
    }
}

function New-RunMeasurement {
    param(
        [int]$RunNumber,
        [int]$Id,
        [datetime]$ExpectedStartTimeUtc
    )

    $initial = Get-ProcessSnapshot -Id $Id -ExpectedStartTimeUtc $ExpectedStartTimeUtc
    $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
    $samples = [System.Collections.Generic.List[object]]::new()

    $samples.Add([pscustomobject]@{
        elapsedSeconds = 0.0
        processCpuSeconds = $initial.processCpuSeconds
        cpuSecondsSinceRunStart = 0.0
        processCpuPercentPerCore = $null
        processCpuPercentMachine = $null
        privateBytes = $initial.privateBytes
        handles = $initial.handles
        threads = $initial.threads
    })

    while ($stopwatch.Elapsed.TotalSeconds -lt $DurationSeconds) {
        $remainingSeconds = $DurationSeconds - $stopwatch.Elapsed.TotalSeconds
        $sleepMilliseconds = [int][math]::Ceiling(
            [math]::Min($SampleIntervalSeconds * 1000, $remainingSeconds * 1000)
        )
        Start-Sleep -Milliseconds ([int][math]::Max(1, $sleepMilliseconds))
        $snapshot = Get-ProcessSnapshot -Id $Id -ExpectedStartTimeUtc $ExpectedStartTimeUtc
        $elapsedSeconds = $stopwatch.Elapsed.TotalSeconds
        $cpuSecondsSinceRunStart = $snapshot.processCpuSeconds - $initial.processCpuSeconds

        # CPU percentages use process CPU time, not wall-clock sleep time as
        # CPU time. Per-core can reach 100% per active core; machine percent
        # divides by the logical processor count.
        $perCorePercent = ($cpuSecondsSinceRunStart / $elapsedSeconds) * 100.0
        $machinePercent = $perCorePercent / [Environment]::ProcessorCount

        $samples.Add([pscustomobject]@{
            elapsedSeconds = [math]::Round($elapsedSeconds, 6)
            processCpuSeconds = $snapshot.processCpuSeconds
            cpuSecondsSinceRunStart = [math]::Round($cpuSecondsSinceRunStart, 6)
            processCpuPercentPerCore = [math]::Round($perCorePercent, 6)
            processCpuPercentMachine = [math]::Round($machinePercent, 6)
            privateBytes = $snapshot.privateBytes
            handles = $snapshot.handles
            threads = $snapshot.threads
        })
    }

    $stopwatch.Stop()
    [pscustomobject]@{
        run = $RunNumber
        processId = $Id
        processStartTimeUtc = $ExpectedStartTimeUtc.ToString('o')
        elapsedSeconds = [math]::Round($stopwatch.Elapsed.TotalSeconds, 6)
        sampleIntervalSeconds = $SampleIntervalSeconds
        samples = $samples.ToArray()
    }
}

$startedAtUtc = [datetime]::UtcNow
$resolvedOutputPath = if ([string]::IsNullOrWhiteSpace($OutputPath)) {
    Join-Path (Get-Location) ("ledge-idle-baseline-{0}.json" -f $startedAtUtc.ToString('yyyyMMdd-HHmmssZ'))
}
else {
    [IO.Path]::GetFullPath($OutputPath)
}

$result = [ordered]@{
    schema = 'ledge.windows.idle-baseline.v1'
    status = 'completed'
    generatedAtUtc = $startedAtUtc.ToString('o')
    outputPath = $resolvedOutputPath
    process = $null
    measurement = [ordered]@{
        stateLabel = $StateLabel
        durationSeconds = $DurationSeconds
        requestedRuns = $Runs
        sampleIntervalSeconds = $SampleIntervalSeconds
        logicalProcessorCount = [Environment]::ProcessorCount
        cpuPercentDefinitions = [ordered]@{
            processCpuPercentPerCore = 'process CPU seconds / elapsed seconds * 100'
            processCpuPercentMachine = 'processCpuPercentPerCore / logical processor count'
            sleepAccounting = 'Start-Sleep wall time is not charged as process CPU time'
        }
        runs = [System.Collections.Generic.List[object]]::new()
    }
    error = $null
}
$exitCode = 0

try {
    $firstProcess = Get-ProcessSnapshot -Id $ProcessId -ExpectedStartTimeUtc ([datetime]::MinValue)
    $expectedStartTimeUtc = [datetime]::Parse($firstProcess.processStartTimeUtc).ToUniversalTime()
    # Re-check using the captured identity before beginning the timed runs.
    $firstProcess = Get-ProcessSnapshot -Id $ProcessId -ExpectedStartTimeUtc $expectedStartTimeUtc
    $result.process = [ordered]@{
        processId = $ProcessId
        processName = $firstProcess.processName
        processStartTimeUtc = $expectedStartTimeUtc.ToString('o')
    }

    for ($runNumber = 1; $runNumber -le $Runs; $runNumber++) {
        $result.measurement.runs.Add(
            (New-RunMeasurement -RunNumber $runNumber -Id $ProcessId -ExpectedStartTimeUtc $expectedStartTimeUtc)
        )
    }
}
catch {
    $exitCode = 1
    $result.status = 'failed'
    $result.error = [ordered]@{
        type = $_.Exception.GetType().Name
        message = $_.Exception.Message
    }
}

$parent = Split-Path -Parent $resolvedOutputPath
if (-not [string]::IsNullOrEmpty($parent)) {
    New-Item -ItemType Directory -Path $parent -Force | Out-Null
}
$json = $result | ConvertTo-Json -Depth 10
Set-Content -LiteralPath $resolvedOutputPath -Value $json -Encoding utf8
[Console]::Out.WriteLine($json)
exit $exitCode
