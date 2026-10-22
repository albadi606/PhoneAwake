param(
    [ValidateSet('On', 'Off', 'Status')]
    [string]$Action = 'On',
    [switch]$Notify,
    # Bounded UI/lifecycle verification; ordinary shortcuts leave this at zero.
    [ValidateRange(0, 60)]
    [int]$AutoCloseSeconds = 0,
    # Defaults to the single authorized device adb reports; pass it explicitly when several are attached.
    [string]$Serial = ''
)

$ErrorActionPreference = 'Stop'
$intervalSeconds = 570
$sessionPath = Join-Path $PSScriptRoot 'session.json'
$logPath = Join-Path $PSScriptRoot 'last-result.txt'
$eventName = 'Local\VibeCodingPhoneAwake_Stop'
$mutexName = 'Local\VibeCodingPhoneAwake_Running'

function Show-Result([string]$Message, [bool]$IsError = $false) {
    $Message | Set-Content -LiteralPath $logPath -Encoding UTF8
    Write-Host $Message
    if ($Notify) {
        $popup = New-Object -ComObject WScript.Shell
        $icon = if ($IsError) { 16 } else { 64 }
        [void]$popup.Popup($Message, 3, 'Vibe Coding - Phone Awake', $icon)
    }
}

function Open-StopEvent {
    try { return [System.Threading.EventWaitHandle]::OpenExisting($eventName) }
    catch [System.Threading.WaitHandleCannotBeOpenedException] { return $null }
}

$mutex = $null
$ownsMutex = $false
$stopEvent = $null
$timer = $null
$startedSession = $false
try {
    if ($Action -ne 'On') {
        $existing = Open-StopEvent
        try {
            if ($Action -eq 'Off') {
                if ($existing) {
                    [void]$existing.Set()
                    Show-Result 'Stopping the coding session. Normal charging and screen timeout are unchanged.'
                } else { Show-Result 'OFF: No coding-session tap timer is running.' }
            } else {
                if ($existing) { Show-Result 'ON: A coding-session tap timer is running. Close its window or use Phone Awake Off to stop.' }
                else { Show-Result 'OFF: No coding-session tap timer is running. Charging does not enable it.' }
            }
        } finally { if ($existing) { $existing.Dispose() } }
        exit 0
    }

    $createdNew = $false
    $mutex = New-Object System.Threading.Mutex($true, $mutexName, [ref]$createdNew)
    $ownsMutex = $createdNew
    if (-not $ownsMutex) {
        Show-Result 'A coding-session window is already running.'
        [void](New-Object -ComObject WScript.Shell).AppActivate('Vibe Coding - Phone Awake')
        exit 0
    }

    $adbCommand = Get-Command adb.exe -ErrorAction SilentlyContinue
    $adbPath = if ($adbCommand) { $adbCommand.Source } else {
        Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe'
    }
    if (-not (Test-Path -LiteralPath $adbPath)) { throw 'The existing Android adb executable was not found.' }
    function Invoke-Phone([string[]]$PhoneArguments) {
        $output = & $adbPath -s $Serial @PhoneArguments 2>&1
        if ($LASTEXITCODE -ne 0) { throw ($output -join [Environment]::NewLine) }
        return ($output -join [Environment]::NewLine).Trim()
    }
    if (-not $Serial) {
        $attached = @()
        foreach ($line in (& $adbPath devices)) {
            if ($line -match '^(\S+)\s+device\s*$') { $attached += $Matches[1] }
        }
        if ($attached.Count -eq 1) { $Serial = $attached[0] }
        elseif ($attached.Count -gt 1) { throw 'More than one authorized phone is connected. Re-run with -Serial <device-serial>.' }
        else { throw 'No authorized phone was found. Connect it over USB and accept the debugging prompt.' }
    }
    if ((Invoke-Phone @('get-state')) -ne 'device') {
        throw 'Connect and authorize the phone over USB before starting a coding session.'
    }

    # Only PC-side handles/timers: never change any phone keep-awake or charging setting.
    $stopEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::ManualReset, $eventName)
    [void]$stopEvent.Reset()
    Add-Type -AssemblyName PresentationFramework
    [xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        Title="Vibe Coding - Phone Awake" Width="460" SizeToContent="Height"
        ResizeMode="NoResize" WindowStartupLocation="CenterScreen"
        Background="#101827" Foreground="White">
  <StackPanel Margin="24">
    <TextBlock Text="Coding session active" FontSize="23" FontWeight="Bold"/>
    <TextBlock Margin="0,12,0,0" TextWrapping="Wrap"
      Text="Your phone gets a small status-bar tap every 9 minutes 30 seconds. Unlock it normally once."/>
    <TextBlock Name="Countdown" Margin="0,15,0,0" FontSize="19" Foreground="#7DD3FC"/>
    <TextBlock Margin="0,10,0,16" TextWrapping="Wrap"
      Text="Closing this window or disconnecting the phone stops the session. Charging alone does nothing."/>
    <Button Name="StopButton" Content="Stop coding session" Height="34"/>
  </StackPanel>
</Window>
'@
    $reader = New-Object System.Xml.XmlNodeReader $xaml
    $window = [Windows.Markup.XamlReader]::Load($reader)
    $countdown = $window.FindName('Countdown')
    $window.FindName('StopButton').Add_Click({ $window.Close() })

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $script:nextTapSeconds = 0.0
    $script:nextConnectionCheck = 0.0
    $script:session = [ordered]@{
        Active = $true
        Pid = $PID
        Serial = $Serial
        IntervalSeconds = $intervalSeconds
        LastTapAt = $null
        NextTapAt = $null
    }
    $startedSession = $true
    $timer = New-Object Windows.Threading.DispatcherTimer
    $timer.Interval = [TimeSpan]::FromSeconds(1)
    $timer.Add_Tick({
        try {
            $elapsed = $clock.Elapsed.TotalSeconds
            if ($stopEvent.WaitOne(0) -or ($AutoCloseSeconds -gt 0 -and $elapsed -ge $AutoCloseSeconds)) {
                $window.Close()
                return
            }
            if ($elapsed -ge $script:nextConnectionCheck) {
                if ((Invoke-Phone @('get-state')) -ne 'device') { throw 'Phone disconnected; coding session stopped.' }
                $script:nextConnectionCheck = $elapsed + 5
            }
            if ($elapsed -ge $script:nextTapSeconds) {
                # Top-left status bar; no wake/unlock command and no persistent device setting.
                [void](Invoke-Phone @('shell', 'input', 'tap', '1', '1'))
                $script:nextTapSeconds = $clock.Elapsed.TotalSeconds + $intervalSeconds
                $script:session.LastTapAt = [DateTime]::UtcNow.ToString('o')
                $script:session.NextTapAt = [DateTime]::UtcNow.AddSeconds($intervalSeconds).ToString('o')
                $script:session | ConvertTo-Json | Set-Content -LiteralPath $sessionPath -Encoding UTF8
            }
            $left = [TimeSpan]::FromSeconds([Math]::Max(0, $script:nextTapSeconds - $clock.Elapsed.TotalSeconds))
            $countdown.Text = 'Next tap in {0:mm\:ss}' -f $left
        } catch {
            $_.Exception.Message | Set-Content -LiteralPath $logPath -Encoding UTF8
            $window.Close()
        }
    })
    $window.Add_Closed({ $timer.Stop() })
    $timer.Start()
    Show-Result 'Coding session started. Close the session window to stop; phone charging settings are untouched.'
    [void]$window.ShowDialog()
} catch {
    Show-Result ("Phone Awake failed: " + $_.Exception.Message) $true
    exit 1
} finally {
    if ($timer) { $timer.Stop() }
    if ($startedSession) {
        $script:session.Active = $false
        $script:session.NextTapAt = $null
        $script:session | ConvertTo-Json | Set-Content -LiteralPath $sessionPath -Encoding UTF8
        'OFF: Coding session stopped. Normal charging and screen timeout are unchanged.' | Set-Content -LiteralPath $logPath -Encoding UTF8
    }
    if ($stopEvent) { $stopEvent.Dispose() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
