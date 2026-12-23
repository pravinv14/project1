# Guest OS Script Library

Reusable payloads automatically discovered by the **Script Library** view in the Azure Infrastructure Operations Console.

- `Windows/*.ps1` — Executed via `RunPowerShellScript` (`az vm run-command invoke --command-id RunPowerShellScript --scripts @file`).
- `Linux/*.sh` — Executed via `RunShellScript` (`az vm run-command invoke --command-id RunShellScript --scripts @file`). Line endings are automatically normalized to LF before upload.

## Parameter Passing
In the **Parameters** panel, specify one `key=value` pair per line. They are forwarded to Azure CLI via `--parameters`.
