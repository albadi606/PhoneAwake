param(
    [ValidateSet('On', 'Off', 'Status')]
    [string]$Action = 'On',
    [switch]$Notify,
    # Bounded UI/lifecycle verification; ordinary shortcuts leave this at zero.
    [ValidateRange(0, 60)]
    [int]$AutoCloseSeconds = 0,
    # The phone to use: its serial (as `adb devices` or `getprop ro.serialno` shows it) or a wireless address.
    # Defaults to the single authorized phone reachable over USB or Wireless debugging.
    [string]$Serial = '',
    # Wireless debugging address (ip:port) to connect to first. Only needed when the phone is not found on its
    # own: phones already paired with this PC are discovered over Wi-Fi automatically.
    [ValidatePattern('^$|^[^\s:]+:\d+$')]
    [string]$Connect = '',
    # Screen-off timer in minutes: when it runs out the phone screen is turned off and the session ends. 0 = none.
    [ValidateRange(0, 1440)]
    [int]$ScreenOffAfter = 0,
    # Screen-off timer as a 24-hour clock time (HH:mm, e.g. 01:30): the next time that clock time comes round.
    [string]$ScreenOffAt = ''
)

$ErrorActionPreference = 'Stop'
$intervalSeconds = 570
$checkSeconds = 5
# How long a dropped Wi-Fi link may take to come back before the session stops. A USB unplug stops the
# session at the next check unless the same phone is still reachable over Wi-Fi.
$wirelessGraceSeconds = 60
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
$script:endReason = 'OFF: Coding session stopped. Normal charging and screen timeout are unchanged.'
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
                if ($existing) {
                    $detail = ''
                    try {
                        $saved = Get-Content -LiteralPath $sessionPath -Raw | ConvertFrom-Json
                        if ($saved.Transport) { $detail += " Phone: $($saved.Transport)." }
                        if ($saved.ScreenOffAt) { $detail += ' Screen turns off at {0:HH:mm}.' -f [DateTime]$saved.ScreenOffAt }
                    } catch { }
                    Show-Result "ON: A coding-session tap timer is running.$detail Close its window or use Phone Awake Off to stop."
                }
                else { Show-Result 'OFF: No coding-session tap timer is running. Charging does not enable it.' }
            }
        } finally { if ($existing) { $existing.Dispose() } }
        exit 0
    }

    if ($ScreenOffAfter -gt 0 -and $ScreenOffAt) { throw 'Use either -ScreenOffAfter or -ScreenOffAt, not both.' }
    $script:initialDue = $null
    if ($ScreenOffAt) {
        $clockTime = [DateTime]::MinValue
        if (-not [DateTime]::TryParseExact($ScreenOffAt, 'H:mm', [Globalization.CultureInfo]::InvariantCulture,
                [Globalization.DateTimeStyles]::None, [ref]$clockTime)) {
            throw "-ScreenOffAt must be a 24-hour time such as 01:30 or 23:15 (got '$ScreenOffAt')."
        }
        $script:initialDue = (Get-Date).Date.Add($clockTime.TimeOfDay)
        if ($script:initialDue -le (Get-Date)) { $script:initialDue = $script:initialDue.AddDays(1) }
    } elseif ($ScreenOffAfter -gt 0) {
        $script:initialDue = (Get-Date).AddMinutes($ScreenOffAfter)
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

    function Invoke-Adb([string[]]$AdbArguments) {
        # adb reports failures on stderr; collect them as text instead of letting them throw.
        $ErrorActionPreference = 'Continue'
        $output = & $adbPath @AdbArguments 2>&1
        [pscustomobject]@{
            Ok   = ($LASTEXITCODE -eq 0)
            Text = (($output | ForEach-Object { "$_" }) -join [Environment]::NewLine).Trim()
        }
    }
    function Invoke-Phone([string[]]$PhoneArguments) {
        $result = Invoke-Adb (@('-s', $script:target) + $PhoneArguments)
        if (-not $result.Ok) { throw $result.Text }
        return $result.Text
    }
    function Test-WirelessTarget([string]$Address) {
        return ($Address -match ':\d+$' -or $Address -like '*._adb-tls-connect._tcp*')
    }
    function Test-TcpPort([string]$Endpoint) {
        # Quick reachability probe, so a stale address never stalls the window on adb's long connect timeout.
        if ($Endpoint -notmatch '^(.+):(\d+)$') { return $false }
        $client = New-Object System.Net.Sockets.TcpClient
        try { return ($client.ConnectAsync($Matches[1], [int]$Matches[2]).Wait(700) -and $client.Connected) }
        catch { return $false }
        finally { $client.Close() }
    }
    function Connect-WirelessPhone([string]$PhoneId = '') {
        # Phones already paired with this PC advertise Wireless debugging over mDNS; connecting needs no code.
        $endpoints = @()
        if ($Connect) { $endpoints += $Connect }
        foreach ($line in ((Invoke-Adb @('mdns', 'services')).Text -split "`r?`n")) {
            if ($line -match '^(\S+)\s+_adb-tls-connect\._tcp\.?\s+(\S+:\d+)\s*$') {
                if (-not $PhoneId -or $Matches[1] -like "adb-$PhoneId-*") { $endpoints += $Matches[2] }
            }
        }
        if ($script:lastWireless) { $endpoints += $script:lastWireless }
        foreach ($endpoint in ($endpoints | Select-Object -Unique)) {
            if (-not (Test-TcpPort $endpoint)) { continue }
            $result = Invoke-Adb @('connect', $endpoint)
            if ($result.Text -notmatch 'connected to') { [void](Invoke-Adb @('disconnect', $endpoint)) }
        }
    }
    function Find-Phone([string]$Want) {
        # Authorized phones keyed by hardware serial, so one phone on both USB and Wi-Fi counts once;
        # USB is preferred when both are available.
        $phones = [ordered]@{}
        foreach ($line in ((Invoke-Adb @('devices')).Text -split "`r?`n")) {
            if ($line -notmatch '^(\S+)\s+device\s*$') { continue }
            $address = $Matches[1]
            $idResult = Invoke-Adb @('-s', $address, 'shell', 'getprop', 'ro.serialno')
            $id = if ($idResult.Ok -and $idResult.Text) { $idResult.Text } else { $address }
            if ($Want -and $Want -ne $id -and $Want -ne $address) { continue }
            if (-not $phones.Contains($id) -or
                    ((Test-WirelessTarget $phones[$id]) -and -not (Test-WirelessTarget $address))) {
                $phones[$id] = $address
            }
        }
        return $phones
    }
    function Get-ConnectionLabel {
        $how = if (Test-WirelessTarget $script:target) { 'Wi-Fi' } else { 'USB' }
        return "Phone $($script:phoneId) connected over $how"
    }

    $wanted = $Serial
    if ($Connect) {
        $result = Invoke-Adb @('connect', $Connect)
        if ($result.Text -notmatch 'connected to') { [void](Invoke-Adb @('disconnect', $Connect)) }
        if (-not $wanted) { $wanted = $Connect }
    }
    $phones = Find-Phone $wanted
    if ($phones.Count -eq 0) {
        Connect-WirelessPhone $(if (Test-WirelessTarget $wanted) { '' } else { $wanted })
        $phones = Find-Phone $wanted
    }
    if ($phones.Count -gt 1) {
        throw ('More than one authorized phone is reachable ({0}). Re-run with -Serial <serial>.' -f (@($phones.Keys) -join ', '))
    }
    if ($phones.Count -eq 0) {
        throw ('No authorized phone was found. Connect it over USB and accept the debugging prompt, or turn on ' +
            'Wireless debugging on a phone already paired with this PC (or pass -Connect <ip:port>).')
    }
    $script:phoneId = [string]@($phones.Keys)[0]
    $script:target = $phones[$script:phoneId]
    $script:lastWireless = if ($script:target -match ':\d+$') { $script:target } else { $null }
    $script:lostAt = $null
    $script:lostWireless = $false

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
    <TextBlock Name="Connection" Margin="0,6,0,0" Foreground="#A7F3D0"/>
    <TextBlock Margin="0,12,0,0" TextWrapping="Wrap"
      Text="Your phone gets a small status-bar tap every 9 minutes 30 seconds. Unlock it normally once."/>
    <TextBlock Name="Countdown" Margin="0,15,0,0" FontSize="19" Foreground="#7DD3FC"/>
    <DockPanel Margin="0,18,0,0" LastChildFill="False">
      <TextBlock Text="Turn screen off" VerticalAlignment="Center" Margin="0,0,12,0"/>
      <ComboBox Name="TimerChoice" Width="190"/>
    </DockPanel>
    <TextBlock Name="TimerText" Margin="0,8,0,0" TextWrapping="Wrap" Foreground="#FCD34D"/>
    <TextBlock Margin="0,14,0,16" TextWrapping="Wrap"
      Text="Closing this window stops the session. A disconnected phone stops it too, unless it comes back over Wi-Fi within a minute. Charging alone does nothing."/>
    <Button Name="StopButton" Content="Stop coding session" Height="34"/>
  </StackPanel>
</Window>
'@
    $reader = New-Object System.Xml.XmlNodeReader $xaml
    $window = [Windows.Markup.XamlReader]::Load($reader)
    $countdown = $window.FindName('Countdown')
    $connection = $window.FindName('Connection')
    $timerChoice = $window.FindName('TimerChoice')
    $timerText = $window.FindName('TimerText')
    $window.FindName('StopButton').Add_Click({ $window.Close() })
    $connection.Text = Get-ConnectionLabel

    $clock = [Diagnostics.Stopwatch]::StartNew()
    $script:nextTapSeconds = 0.0
    $script:nextConnectionCheck = 0.0
    $script:screenOffDue = $script:initialDue
    $script:session = [ordered]@{
        Active = $true
        Pid = $PID
        Serial = $script:phoneId
        Transport = $script:target
        IntervalSeconds = $intervalSeconds
        LastTapAt = $null
        NextTapAt = $null
        ScreenOffAt = $null
    }
    function Save-Session {
        $script:session.Transport = $script:target
        $script:session.ScreenOffAt = if ($script:screenOffDue) { $script:screenOffDue.ToString('o') } else { $null }
        $script:session | ConvertTo-Json | Set-Content -LiteralPath $sessionPath -Encoding UTF8
    }
    function Update-TimerText {
        if ($script:screenOffDue) {
            $left = $script:screenOffDue - (Get-Date)
            if ($left -lt [TimeSpan]::Zero) { $left = [TimeSpan]::Zero }
            $timerText.Text = 'Screen turns off at {0:HH:mm} (in {1}:{2:mm\:ss}), then the session stops.' -f
                $script:screenOffDue, [int][Math]::Floor($left.TotalHours), $left
        } else {
            $timerText.Text = 'No screen-off timer: the phone stays awake until you stop the session.'
        }
    }

    # Screen-off timer choices; an -ScreenOffAfter/-ScreenOffAt time from the command line is listed first.
    function Add-TimerOption([string]$Label, [int]$Minutes) {
        $item = New-Object System.Windows.Controls.ComboBoxItem
        $item.Content = $Label
        $item.Tag = $Minutes
        [void]$timerChoice.Items.Add($item)
    }
    if ($script:initialDue) { Add-TimerOption ('At {0:HH:mm}' -f $script:initialDue) -1 }
    $timerOptions = [ordered]@{
        'Never' = 0; 'In 15 minutes' = 15; 'In 30 minutes' = 30; 'In 45 minutes' = 45; 'In 1 hour' = 60
        'In 1 hour 30 minutes' = 90; 'In 2 hours' = 120; 'In 3 hours' = 180; 'In 4 hours' = 240
    }
    foreach ($option in $timerOptions.GetEnumerator()) { Add-TimerOption $option.Key $option.Value }
    $timerChoice.SelectedIndex = 0
    $timerChoice.Add_SelectionChanged({
        $minutes = [int]$timerChoice.SelectedItem.Tag
        $script:screenOffDue = if ($minutes -lt 0) { $script:initialDue }
            elseif ($minutes -eq 0) { $null }
            else { (Get-Date).AddMinutes($minutes) }
        Save-Session
        Update-TimerText
    })
    Update-TimerText

    $startedSession = $true
    Save-Session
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
                $script:nextConnectionCheck = $elapsed + $checkSeconds
                $state = Invoke-Adb @('-s', $script:target, 'get-state')
                if ($state.Ok -and $state.Text -eq 'device') {
                    $script:lostAt = $null
                } else {
                    if ($null -eq $script:lostAt) {
                        $script:lostAt = $elapsed
                        $script:lostWireless = Test-WirelessTarget $script:target
                        if ($script:target -match ':\d+$') { $script:lastWireless = $script:target }
                    }
                    # Same phone on another transport (USB <-> Wi-Fi), or the Wi-Fi link back on a new port.
                    $found = Find-Phone $script:phoneId
                    if ($found.Count -eq 0) {
                        Connect-WirelessPhone $script:phoneId
                        $found = Find-Phone $script:phoneId
                    }
                    if ($found.Count -gt 0) {
                        $previous = $script:target
                        $script:target = $found[$script:phoneId]
                        if ($previous -ne $script:target -and $previous -match ':\d+$') {
                            [void](Invoke-Adb @('disconnect', $previous))
                        }
                        $script:lostAt = $null
                        $connection.Text = Get-ConnectionLabel
                        Save-Session
                    } elseif (-not $script:lostWireless -or ($elapsed - $script:lostAt) -ge $wirelessGraceSeconds) {
                        throw 'Phone disconnected; coding session stopped.'
                    } else {
                        $connection.Text = 'Wi-Fi link lost - reconnecting ({0:0}s left)...' -f
                            ($wirelessGraceSeconds - ($elapsed - $script:lostAt))
                        return
                    }
                }
            }
            if ($script:screenOffDue -and (Get-Date) -ge $script:screenOffDue) {
                # Input event only (like the tap): turns the screen off, changes no phone setting.
                [void](Invoke-Phone @('shell', 'input', 'keyevent', 'KEYCODE_SLEEP'))
                $script:endReason = 'OFF: Screen-off timer finished. The phone screen was turned off and the coding session stopped.'
                $window.Close()
                return
            }
            if ($elapsed -ge $script:nextTapSeconds) {
                # Top-left status bar; no wake/unlock command and no persistent device setting.
                [void](Invoke-Phone @('shell', 'input', 'tap', '1', '1'))
                $script:nextTapSeconds = $clock.Elapsed.TotalSeconds + $intervalSeconds
                $script:session.LastTapAt = [DateTime]::UtcNow.ToString('o')
                $script:session.NextTapAt = [DateTime]::UtcNow.AddSeconds($intervalSeconds).ToString('o')
                Save-Session
            }
            $left = [TimeSpan]::FromSeconds([Math]::Max(0, $script:nextTapSeconds - $clock.Elapsed.TotalSeconds))
            $countdown.Text = 'Next tap in {0:mm\:ss}' -f $left
            Update-TimerText
        } catch {
            $script:endReason = 'OFF: ' + $_.Exception.Message
            $window.Close()
        }
    })
    $window.Add_Closed({ $timer.Stop() })
    $timer.Start()
    Show-Result ('Coding session started ({0}). Close the session window to stop; phone charging settings are untouched.' -f
        (Get-ConnectionLabel))
    [void]$window.ShowDialog()
} catch {
    Show-Result ("Phone Awake failed: " + $_.Exception.Message) $true
    exit 1
} finally {
    if ($timer) { $timer.Stop() }
    if ($startedSession) {
        $script:session.Active = $false
        $script:session.NextTapAt = $null
        $script:session.ScreenOffAt = $null
        $script:session | ConvertTo-Json | Set-Content -LiteralPath $sessionPath -Encoding UTF8
        Show-Result $script:endReason
    }
    if ($stopEvent) { $stopEvent.Dispose() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
