# Phone Awake

A small Windows/PowerShell helper that keeps an Android phone awake during a work session by tapping the top-left status bar over **adb** every **9 minutes 30 seconds** — just under a typical 10-minute screen timeout. It works with phones connected over **USB** or **Wireless debugging (Wi-Fi)**, and has an optional **screen-off timer**. It runs entirely on the PC and never changes any phone setting: no keep-awake flags, no charging tweaks, and nothing is installed on the phone.

## How it works

- Start a session with `-Action On`. A small status window opens and shows how the phone is connected (USB or Wi-Fi); unlock the phone normally once.
- While the window is open, the helper taps the top-left status bar (`input tap 1 1`) every 9:30, with an initial tap when the session starts.
- Stop by closing the window, clicking **Stop coding session**, or running `-Action Off`.
- **Screen-off timer:** pick a time in the window's **Turn screen off** list (15 minutes to 4 hours), or start with `-ScreenOffAfter <minutes>` / `-ScreenOffAt HH:mm`. When it runs out, the phone screen is turned off (`input keyevent KEYCODE_SLEEP`) and the session stops. You can change or cancel the timer from the window at any time.
- If a **USB** phone disconnects, the session stops within about five seconds — unless the same phone is still reachable over Wi-Fi, in which case it carries on over Wi-Fi.
- If the **Wi-Fi** link drops, the helper keeps trying to reconnect (Wireless debugging often comes back on a new port) for up to a minute before stopping.
- Reconnecting or charging does not restart a stopped session; start a new one explicitly.

## Wireless debugging (Wi-Fi)

1. Pair the phone with this PC once: on the phone, **Settings → Developer options → Wireless debugging → Pair device with pairing code**, then on the PC run `adb pair <ip>:<pairing-port>` and type the code.
2. From then on, just turn **Wireless debugging** on. Phones already paired with this PC are found automatically over the local network (mDNS) — no code needed.
3. If the phone is not found automatically (some networks block mDNS), pass the address shown at the top of the phone's **Wireless debugging** screen: `-Connect <phone-ip>:<port>` (for example `-Connect 192.168.0.42:41234`).

The same phone connected over both USB and Wi-Fi counts as one phone; USB is used when both are available.

## Requirements

- Windows with PowerShell 5.1+ (the session window uses WPF)
- `adb` — either on `PATH` or at `%LOCALAPPDATA%\Android\Sdk\platform-tools\adb.exe`
- A phone with USB debugging authorized over USB, or Wireless debugging on and paired with this PC

## Usage

```powershell
# Start (auto-detects the single connected phone, over USB or Wi-Fi)
powershell -NoProfile -STA -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action On

# Start over Wi-Fi at a specific Wireless debugging address
powershell -NoProfile -STA -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action On -Connect <phone-ip>:<port>

# Start with a screen-off timer: in 90 minutes, or at 01:30 (24-hour clock)
powershell -NoProfile -STA -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action On -ScreenOffAfter 90
powershell -NoProfile -STA -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action On -ScreenOffAt 01:30

# Stop (also works after the phone is unplugged)
powershell -NoProfile -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action Off

# Check whether a session is running (shows the phone and any screen-off time)
powershell -NoProfile -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action Status

# Pick a specific phone when several are reachable
powershell -NoProfile -STA -ExecutionPolicy Bypass -File .\Phone-Awake.ps1 -Action On -Serial <device-serial>
```

Optional: add `-Notify` for a popup when a session starts or stops. Desktop shortcuts to the On/Off commands are a convenient way to launch sessions; the session window itself is the visible indicator.

## Runtime files (not committed)

- `session.json` — session state: interval, phone serial, connection in use (USB serial or Wi-Fi address), last/next tap time, screen-off time
- `last-result.txt` — the most recent status line (including why a session stopped)

Both are generated at runtime and ignored by git. `adb devices` lists the serials of attached phones if you need `-Serial`.

## Notes

- Only one session can run at a time (enforced with a local mutex).
- The helper never modifies phone power, charging, or screen-timeout settings; the normal screen timeout stays in force. The only commands it sends are the status-bar tap and, when the screen-off timer ends, a screen-off key event.
- No scheduled task runs at Windows login, and no phone app or service is installed.
