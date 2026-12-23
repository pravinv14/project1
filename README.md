# Azure Infrastructure Operations Console

A native **Windows PowerShell 5.1 + WPF XAML + inline C# 5.0** operations console for managing Azure VMs asynchronously via Azure CLI (`az`), designed around the **5 Pillars of Azure Architecture (Well-Architected Framework)** and a **Gemini-style Omni-Search front page**.

> **Zero External Dependencies:** No .NET Core, no PowerShell 7+ operators, no C# 6+ syntax, and no third-party compiled DLLs.

---

## UI Preview

![Azure Infrastructure Operations Console — Gemini-Style Home & Omni-Search UI](docs/ui-preview.png)

> *Note: Rendered HTML/CSS mirror of `UI/MainWindow.xaml` (exact color palette, layout, typography, gradients, and controls) since this preview was generated in a Linux build environment without the Windows WPF desktop runtime.*

---

## Key Features

### 1. Gemini-Style Home & Omni-Search Front Page (`Ctrl+K`)
- Centered dark pill search bar with a subtle blue-violet gradient border and live categorized dropdown (**Auth**, **Quick Action**, **VM Target**, **Workspace**, **Onboarding**, **Power**, **Smart Filter**).
- Full keyboard navigation (`↑` / `↓` / `Enter` / `Escape`) plus global **`Ctrl+K`** shortcut from any view.
- Understands natural queries and routes them locally with zero cloud/AI APIs:
  - **Auth**: `"sign in"`, `"device code"`, `"refresh"`
  - **VM filtering**: `"running linux prod"`, `"deallocated vms"`, `"tag:env=prod"`, exact VM name or IP
  - **5-Pillar Quick Actions**: `"restart service"`, `"check disk space"`, `"reset local admin"`, `"event log errors"`, `"test port 443"`
  - **Script onboarding & workspace**: `"import script"`, `"custom script"`, `"parameters"`, `"bulk queue"`, `"export csv"`, `"logs"`
- **One-click Sign-in actions**:
  - **Sign in to Azure** (`az login`) — runs asynchronously inside the RunspacePool.
  - **Device Code Sign-in** (`az login --use-device-code`) — streams live browser URL & code into the Console Output drawer for remote/jump-box Windows servers.
  - **Open Ops Console →** — jumps straight into the 3-Zone Master-Detail workspace.

### 2. 3-Zone Operations Console Layout
- **Zone 1 — Top Context & Auth Bar**: Active Azure Tenant & signed-in principal (`az account show --output json`), Subscription selector (`az account list --output json`), `az --version` health badge, Refresh, and Cancel Active controls.
- **Zone 2 — Split-Pane Master-Detail View**:
  - **Top Pane (Target Selection)**: Filterable multi-select VM `DataGrid` with checkboxes, search by Name / Resource Group / Tag (`tag:key=val`) / IP, Resource Group dropdown, OS Filter, PowerState Filter, and color-coded **OS badges** (`Windows` / `Linux`).
  - **Bottom Pane (Action & Payload Tabs)**:
    - **Quick Actions**: Filterable by all **5 WAF Pillars** and OS type.
    - **Custom Script**: Dark monospace editor with line/char counter and **Detect Params** (native PS 5.1 AST discovery).
    - **Parameters (`N`)**: Editable key-value `DataGrid` mapped to `--parameters` in `az vm run-command invoke` (with automatic secret masking for `password`/`secret`/`token`/`apikey`).
- **Zone 3 — Bottom Console Drawer**: Collapsible streaming `RichTextBox` showing exact `az` CLI commands executed, exit codes, HTTP 429 backoff retries, and parsed `value[0].message` output.

### 3. 5-Pillar WAF Catalog & One-Off Script Onboarding
Built-in starter actions span all five Azure Well-Architected Framework pillars in `Scripts/catalog.json`:
- **Operational Excellence**: `Get-SystemHealth.ps1`, `Get-EventLogErrors.ps1`, `system_health.sh`
- **Reliability**: `Restart-Service.ps1`, `restart_service.sh`
- **Security**: `Reset-LocalAdminPassword.ps1` *(High-risk confirmation + masked password logs)*
- **Cost Optimization**: `Get-DiskSpaceUsage.ps1`
- **Performance Efficiency**: `Test-PortConnectivity.ps1`, `check_services.sh`

Click **`+ Import One-Off .ps1/.sh`** to promote shelved PowerShell/Bash scripts into `Scripts/Custom/`. The tool uses the native PowerShell 5.1 AST parser (`[System.Management.Automation.Language.Parser]::ParseInput`) to discover `param(...)` parameters, defaults, and mandatory flags **without executing the script**.

### 4. Production Concurrency & Safety
- **STA Thread Enforcement**: `Main.ps1` checks `GetApartmentState() -ne 'STA'` and auto-relaunches with `powershell.exe -STA`.
- **Inline C# 5.0 `AzureOps.ProcessExecutor`**: Invokes `az.cmd` via `ProcessStartInfo` (`cmd.exe /d /s /c`) with `BeginOutputReadLine()` and `BeginErrorReadLine()`, streaming lines directly into a lock-free `ConcurrentQueue` `LogBuffer` (zero PS scriptblock callbacks on raw ThreadPool threads) and killing full `az.cmd` → `python.exe` process trees on cancel/timeout.
- **ARM Throttling Protection**: Both the main `RunspacePool` and bulk coordinator cap concurrency via `SetMaxRunspaces(5)` (UI dropdown `1–5`) and `Invoke-AzCli` implements **exponential backoff with jitter** and `Retry-After` parsing for HTTP `429` / `TooManyRequests`.
- **Payload Transport**: Writes scripts to UTF-8 (no BOM) temp files (`--scripts @tempfile`) with LF normalization for Linux and CRLF for Windows, avoiding `cmd.exe` 8,191-char command-line limits.

---

## Repository Structure

```text
├── Main.ps1                     # Entry point, STA relaunch, RunspacePool (max 5), XAML loader & UI wiring
├── UI/
│   └── MainWindow.xaml          # Dark-mode WPF XAML (Home Omni-Search, 3-Zone Console, Console Drawer)
├── Core/
│   ├── CSharpHelpers.ps1        # Inline C# 5.0: ProcessExecutor, LogBuffer, bindable WPF models
│   ├── AzureCliWrapper.ps1      # az CLI wrappers, HTTP 429 exponential backoff, secret masking, JSON parser
│   ├── ScriptCatalog.ps1        # 5-Pillar catalog loader/writer & PS 5.1 AST param() discovery
│   └── OmniSearchEngine.ps1     # Local search ranking & natural-language VM filter intent parser
├── Scripts/
│   ├── catalog.json             # Metadata registry across all 5 Azure WAF pillars
│   ├── Windows/                 # Reusable Windows RunPowerShellScript payloads
│   ├── Linux/                   # Reusable Linux RunShellScript payloads
│   └── Custom/                  # Imported one-off scripts promoted into the catalog
└── docs/
    └── ui-preview.png           # UI preview screenshot
```

---

## Requirements & Launch (Windows)

- **Windows 10 / 11 or Windows Server 2016+**
- **Windows PowerShell 5.1** (.NET Framework 4.x)
- **Azure CLI v2** (`az.cmd` in `PATH` or standard Program Files install path)

```powershell
# Launch directly (auto-relaunches in -STA if needed)
powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File .\Main.ps1
```

You can also sign in right from the app's **Home & Search** page using **Sign in to Azure** or **Device Code Sign-in**, or run `az login` beforehand.
