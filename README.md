# App Uninstaller for Intune-managed Macs

Self-service app removal for standard users on Intune-managed Macs, deployed as **one Intune shell script**. No pkg, no signing, no admin rights for the user. All windows are drawn by [SwiftDialog](https://github.com/swiftDialog/swiftDialog).

<img src="assets/AppUninstaller.png" width="128" alt="App Uninstaller icon">

## What the user sees

1. An **App Uninstaller** shortcut on the Desktop.
2. Clicking it opens a SwiftDialog window with a switch for every app in `/Applications` and `~/Applications` that is not protected, plus a system information box.
3. A confirmation window lists exactly what will be removed ("This cannot be undone").
4. A result window shows what was removed and what failed, with a **Run again** button.

## How it works

- Intune runs `Install-AppUninstaller.sh` as root. It writes everything to `/Library/Application Support/AppUninstaller`.
- The uninstall logic is a zsh script (`AppDelete.sh`, embedded in the installer). It scans for apps, validates the selection (exact names, path boundary and symlink checks, protected apps re-checked before deletion) and deletes as root.
- Standard users cannot run that as root, so the installer adds a `sudoers.d` rule that allows **exactly one root helper, without arguments**. The Desktop app only calls that helper, which starts the script from the user's GUI session so SwiftDialog can show windows.
- The "app" is a small launcher bundle created by the script (icon included, ad hoc signed). Because it is created locally it has no quarantine flag, so there is no Gatekeeper prompt.
- A LaunchAgent checks every 15 minutes that the Desktop shortcut exists and recreates it if the user deleted it. If macOS blocks writing to the Desktop (TCC), the shortcut goes to the Dock instead.
- The installer only reinstalls itself when `VERSION` changes, so it is safe to run on a schedule.

## Requirements

- macOS 15 or later (SwiftDialog 3.x)
- [SwiftDialog](https://github.com/swiftDialog/swiftDialog) 3.1.0 or later at `/usr/local/bin/dialog`
- `jq` (included in macOS 15+)

Deploy SwiftDialog separately, for example as its own pkg in Intune. There is an optional `INSTALL_SWIFTDIALOG="true"` setting that downloads it from GitHub and verifies the Developer ID signature, but it is off by default.

## Deployment with Intune

1. Intune admin center → Devices → macOS → Scripts → Add.
2. Upload `Install-AppUninstaller.sh`.
3. Set **Run script as signed-in user** to **No** (it must run as root).
4. Assign it to a device group. The script is about 160 KB, under Intune's 200 KB limit, because the icon and banner are embedded as base64.

To force a check-in on a test Mac: `sudo killall IntuneMdmAgent`.

## Configuration

Edit the top of `Install-AppUninstaller.sh` before uploading it:

| Setting | Default | Meaning |
|---|---|---|
| `VERSION` | `1.0` | Increase it to make Macs reinstall after you change the script |
| `COPY_LOGS_TO_DESKTOP` | `false` | `true` puts a log copy on the user's Desktop |
| `INSTALL_SWIFTDIALOG` | `false` | `true` lets the script download and install SwiftDialog |
| `SWIFTDIALOG_MIN_VERSION` | `3.1.0` | Minimum SwiftDialog version |

Inside the embedded `AppDelete.sh`:

- `NOT_ALLOWED_APPS` is the list of protected apps that never appear in the list (Company Portal, Falcon, Jamf Connect, Self Service, ZScaler, and the tool itself). Add app names without `.app`, and keep `App Uninstaller` in the list so the tool cannot remove itself.
- `ALLOWED_FOLDERS` lists folder names (not paths) under the search locations that the user may also remove.
- `APPLICATION_SEARCH_PATHS` sets where apps are searched for.

## Logs

- Installer: `/Library/Application Support/AppUninstaller/logs/install.log`
- Uninstall script: `/Library/Application Support/AppUninstaller/logs/AppDelete.log`
- Shortcut and launcher logs: `~/Library/Logs/AppUninstaller-*.log`

## Security notes

The sudoers rule lets any local user start the helper as root. The helper takes no arguments and only runs the root-owned script, and the user can only choose from the generated list. Review this against your own security model before using it.

## Status

Tested in one Intune environment. Test on a non-production Mac first.

## Credits

- [SwiftDialog](https://github.com/swiftDialog/swiftDialog) by Bart Reardon draws all windows.
- The uninstall logic (`AppDelete.sh`) is adapted from [AppDelete](https://github.com/ScottEKendall/JAMF-Pro-Scripts/tree/main/AppDelete) by Scott E. Kendall (GPL-3.0). The uninstall script was modified for Intune use (UI texts, protected-app list, self-protection). The surrounding installer, sudoers helper, launcher app and shortcut agents are new.

## License

GNU General Public License v3.0, see [LICENSE](LICENSE). This is a modified version of GPL-3.0 licensed software.
