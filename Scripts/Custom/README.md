# Custom / Imported One-Off Scripts

Drop shelved `.ps1` or `.sh` scripts here — or click **+ Import One-Off .ps1/.sh** in the console sidebar — to promote them into first-class reusable actions:

- PowerShell scripts with a `param(...)` block have their parameter names, defaults, and `[Parameter(Mandatory=$true)]` flags automatically discovered using the native **PowerShell 5.1 AST parser** (without executing the script).
- Imported scripts are registered in `../catalog.json` with their assigned **Azure Well-Architected Framework Pillar**, OS type, and risk level.
- Any unregistered `.ps1`/`.sh` placed directly in this folder is still auto-discovered on reload.
