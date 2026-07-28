# Windows Raw Diagnostic Data Collector

A portable, raw-data-only support utility for Windows 10/11 (64-bit) and Windows PowerShell 5.1. It collects existing diagnostic artifacts into a temporary workspace, creates and verifies one ZIP, removes only its temporary copies, and selects the archive in File Explorer. It performs **no diagnosis, repair, upload, installation, or system configuration change**.

## Use

1. Keep `CollectDiagnostics.bat` and `CollectDiagnostics.ps1` together.
2. Double-click `CollectDiagnostics.bat` and approve UAC.
3. Choose one of the six historical evidence windows.
4. Choose a destination using the graphical folder picker.
5. Wait for Explorer to select the completed ZIP.

The package may expose system identifiers, paths, network configuration, installed software/driver details, and memory contained in copied dump files. Share it only with a trusted technician.

## What is collected

- Time-filtered native EVTX exports for System, Application, Setup, and available relevant operational channels.
- Recent minidumps (with a documented newest-file fallback), live-kernel reports, and WER reports.
- Metadata only for `MEMORY.DMP`; its contents are excluded by policy.
- Startup/boot and Windows servicing logs.
- `systeminfo`, MSInfo32, and DxDiag output, each with a timeout.
- Structured CIM snapshots of hardware, drivers, devices, disks, volumes, and adapters.
- DriverQuery, PnPUtil, hotfix, Windows Update history, and network command output.
- The narrowly scoped CrashControl registry configuration as CLIXML.

The selected time range applies to historical evidence. Current-state snapshots are always collected. Optional or inaccessible sources fail independently and are recorded in `manifest.txt` and `collection-errors.txt`.

## Size and safety policy

Copied dumps, reports, and logs share a 1.5 GiB limit. A file that would exceed it is skipped and recorded in the manifest. `MEMORY.DMP` is never copied. Source files are only read and are never moved, altered, or deleted. The Security event log, credentials, Wi-Fi keys, browser data, user documents, packet captures, and process memory are not collected.

The archive is made with the built-in .NET ZIP API. It is opened and checked for the package root and `manifest.txt`; the workspace is deleted only after the final archive passes verification. On failure, the workspace is retained and its path is displayed.

## Exit codes

| Code | Meaning |
|---:|---|
| 0 | Verified package created |
| 2 | User cancelled |
| 5 | Administrator privileges required |
| 10 | Destination, collection framework, archive, or verification failure |

## Windows validation checklist

Automated static checks on non-Windows hosts cannot validate UAC, Windows Forms, event-log export, CIM/WMI providers, Windows commands, Explorer, or localized Windows behavior. Test from a path containing spaces and another working directory, both elevated and unelevated; exercise all menu choices and picker cancellation; test missing/inaccessible sources; and inspect the ZIP with Windows Explorer or a ZIP reader before release.

## Compatibility note

Event filtering uses a UTC ISO-8601 XPath query passed to `wevtutil epl`; outputs remain native EVTX. Command output itself may be localized, but the collector does not parse it. Structured collection uses CIM/COM objects and registry values rather than translated display text.
