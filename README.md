# Phone Awake

A small Windows/PowerShell helper that keeps an Android phone awake during a work session by tapping the top-left status bar over **adb** every **9 minutes 30 seconds** — just under a typical 10-minute screen timeout. It runs entirely on the PC and never changes any phone setting: no keep-awake flags, no charging tweaks, and nothing is installed on the phone.

## How it works

- Start a session with `-Action On`. A small status window opens; unlock the phone normally once.
- While the window is open, the helper taps the top-left status bar (`input tap 1 1`) every 9:30, with an initial tap when the session starts.
- Stop by closing the window, clicking **Stop coding session**, or running `-Action Off`.
- If the phone disconnects, the session stops within about five seconds. Reconnecting or charging does not restart it; start a new session explicitly.

## Requirements

- Windows with PowerShell 5.1+ (the session window uses WPF)
- `adb` — either on `PATH` or at `%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe`
- A phone connected over USB with USB debugging authorized

## Usage

```powershell
# Start (auto-detects the single connected phone)
powershell -NoProfile -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action On

# Stop (also works after the phone is unplugged)
powershell -NoProfile -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action Off

# Check whether a session is running
powershell -NoProfile -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action Status

# Pick a specific device when several are attached
powershell -NoProfile -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action On -Serial <device-serial>
```

Optional: add `-Notify` for a popup when a session starts or stops. Desktop shortcuts to the On/Off commands are a convenient way to launch sessions; the session window itself is the visible indicator.

## Runtime files (not committed)

- `session.json` — session state: interval, device serial, last/next tap time
- `last-result.txt` — the most recent status line

Both are generated at runtime and ignored by git. `adb devices` lists the serials of attached phones if you need `-Serial`.

## Notes

- Only one session can run at a time (enforced with a local mutex).
- The helper never modifies phone power, charging, or screen-timeout settings; the normal screen timeout stays in force.
- No scheduled task runs at Windows login, and no phone app or service is installed.
