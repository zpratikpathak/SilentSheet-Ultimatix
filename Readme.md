<p align="center">
  <img src="favicon.ico" alt="SilentSheet" width="120">
</p>

<h1 align="center">SilentSheet</h1>

<p align="center">Auto-fill your Ultimatix timesheet on Windows startup or login. Logs in via EasyAuth, fills 9 hours, verifies, and submits.</p>

---

## Requirements

- Windows 10/11
- Python 3.12+
- Google Chrome or Microsoft Edge (setup offers to install Chrome via `winget` if neither is installed)

## Quick Install

Open PowerShell, `cd` into an empty folder where you want SilentSheet to live, then paste:

```powershell
powershell -ExecutionPolicy Bypass -c "irm https://raw.githubusercontent.com/zpratikpathak/SilentSheet-Ultimatix/home/install.ps1 | iex"
```

**OR** if the command above didn't work (for example, if `raw.githubusercontent.com` is blocked on your network), use this one:

```powershell
powershell -ExecutionPolicy Bypass -c "irm https://gh-proxy.org/https://raw.githubusercontent.com/zpratikpathak/SilentSheet-Ultimatix/home/install.ps1 | iex"
```

That's it. The installer will:

1. Download the latest SilentSheet into the current folder via the GitHub Git Blobs API (falling back to `gh-proxy.org` on rate-limit)
2. Check prerequisites (Python and Chrome or Edge) and offer to install any missing via `winget`. If Chrome is absent, use Edge and save `runtime\.prefer_edge` so future runs keep using Edge
3. Create a virtual environment and install dependencies (`uv` is used automatically when available, otherwise `pip`). An existing uv environment is replaced without a confirmation prompt
4. Show a yellow notice above the Employee ID prompt explaining that first-time setup can take a few minutes, then auto-detect available tasks via EasyAuth
5. Pick an auto-run mode: **Windows Startup** (for daily restart users) or **Windows Login** (for sleep / lid-close users)
6. Open the GitHub page when finished

### Already cloned the repo?

If you already have the project on disk (e.g. via `git clone`), just run the setup wizard directly from inside the folder:

```powershell
powershell -ExecutionPolicy Bypass -File .\setup.ps1
```

## Manual Usage

```powershell
# Headless by default, with uv
uv run python fill_timesheet.py

# Headless by default, with pip/venv
.\.venv\Scripts\python.exe fill_timesheet.py

# Show the browser for troubleshooting
.\.venv\Scripts\python.exe fill_timesheet.py --visible
```

The task scraper is a non-interactive protocol command: `python src\scrape_tasks.py <employee-id>`. It emits one `SCRAPE_RESULT:<json>` line. Use the **Update Task** action in a SilentSheet notification for the interactive picker; it updates `config.toml` and retries SilentSheet in the background.

Notification images are bundled in `assets\`: the app icon is a PNG, and the EasyAuth image archive contains light and dark images for numbers `00` through `99`. Pillow is not required at runtime.

### Auto-Run Management

```powershell
uv run python src\setup_startup.py install-startup   # Run on boot (Startup folder)
uv run python src\setup_startup.py install-logon     # Run on login & unlock (Task Scheduler)
uv run python src\setup_startup.py uninstall-all     # Remove all auto-run entries
```

**Windows Startup** places a script in the Startup folder -- runs once when you start your laptop.
**Windows Login** creates a Task Scheduler task -- runs on every login and unlock, including after wake from sleep.

### Uninstall

```powershell
.\uninstall.ps1
```

Removes all auto-run entries (Startup folder and Task Scheduler), config, logs, and the virtual environment.

## Updating

SilentSheet checks GitHub for a newer version every time it runs. When one is available, you'll get a Windows toast titled **"SilentSheet Update Available"** with an **Update Now** button:

- Click the toast (or the **Update Now** button) and SilentSheet handles the rest: it stops any running background process, fetches changed files via the GitHub Git Blobs API (with `gh-proxy.org` fallback on rate-limit, and `.tar.gz` archive extraction via Windows' built-in `tar.exe` as a last resort) into a staging folder, updates the project files, re-runs setup to pick up any new dependencies, and opens the GitHub page when done.
- Updates preserve `config.toml`, `runtime\`, logs, and the existing `.venv\` while replacing application files. A silent setup run recreates `.venv\` to ensure installed dependencies match the current release; generated daily state and launchers remain under `runtime\`.

You can also trigger the same flow yourself at any time:

```powershell
powershell -ExecutionPolicy Bypass -File .\setup.ps1 -Update
```


## How It Works

1. Waits for internet connectivity
2. Checks if the timesheet was already filled today — exits early if so
3. Checks GitHub for a newer version and shows an **Update Now** toast if one exists
4. Opens the Ultimatix timesheet portal in Chrome (or Edge when the saved Edge preference is present)
5. Enters your Employee ID and initiates EasyAuth login
6. Shows a toast notification with the EasyAuth number to approve on your phone
7. Finds your configured task, fills 9 hours, and clicks Submit
8. Refreshes the page and verifies the hours were saved
9. Records successful completion in `runtime/.silentsheet_state.json` so later runs exit early that day
10. If anything goes wrong, the user-facing toast stays short and friendly while a per-incident diagnostic report (with screenshot, page URL, and traceback) is saved to `logs/<datetime>_error.md` for later inspection

During timesheet maintenance, SilentSheet schedules a retry at the recovery time
published by Ultimatix and stays quiet until then. If the computer is asleep or
off, Windows can run the missed retry when it next becomes available. The retry
requires an interactive Windows session and may require EasyAuth approval again.

## Configuration

Generated by `setup.ps1`, or edit `config.toml` manually:

```toml
[employee]
EMPLOYEE_ID = "12345678"

[timesheet]
task_name = "Development"
charge_type = "Billable"
```

See `example.config.toml` for reference.

## Project Structure

```
├── install.ps1            # One-line bootstrap installer (download + run setup)
├── setup.ps1              # Interactive setup wizard (also handles -Install / -Update)
├── uninstall.ps1          # Clean uninstall
├── fill_timesheet.py      # Main automation script (entry point)
├── src/                   # Python helper modules
│   ├── browser_session.py # Shared Chrome and EasyAuth session workflow
│   ├── config_manager.py  # Canonical TOML reader/writer and setup CLI
│   ├── scrape_tasks.py    # Detect available tasks from the timesheet
│   ├── choose_task.ps1    # Interactive task-update host
│   ├── task_workflow.ps1  # Shared PowerShell task picker and scraper runner
│   ├── setup_startup.py   # Auto-run install/uninstall (Startup folder & Task Scheduler)
│   ├── timesheet_common.py # Shared constants and daily-state helpers
│   └── error_logger.py    # Shared diagnostic-report writer used by both Python scripts
├── config.toml            # Your config (gitignored)
├── example.config.toml    # Config template
├── favicon.ico            # App icon for notifications
├── pyproject.toml         # Project metadata & dependencies
├── logs/                  # Per-incident diagnostic reports + screenshots (gitignored)
└── runtime/               # Generated state, log, and VBS launchers (gitignored)
```
