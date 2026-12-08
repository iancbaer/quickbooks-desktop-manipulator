# Approval and unattended operation

This procedure has not yet been run with this application. It is built on what made a read-only extractor work unattended on QuickBooks Enterprise 24.

## What QuickBooks requires

QuickBooks Desktop decides per company file which applications may connect. Only the QuickBooks **Admin** user can grant access, in a dialog inside QuickBooks. An application cannot grant itself access, and the bridge does not try to: it requests the grant, a person approves it once, and from then on the bridge logs in by itself.

QuickBooks ties the grant to all of these. Change any one and the grant no longer applies:

| Bound to | Set by |
| --- | --- |
| Application name | `applicationName` in the config |
| Company file path, exactly as typed | `path` for the company |
| Windows user and computer | whoever runs `qbd authorize` |
| Read-only or read/write, and personal-data access | `access` and `personalData` for the company |

Use the server UNC path (`\\server\share\file.qbw`) for network files. The config refuses mapped drive letters, because approving through `Y:` and connecting through the UNC path does not reliably reuse the grant.

## Approve a company

Run this at the computer, logged on as the Windows user the bridge will run as, with the QuickBooks Admin present:

```powershell
.\qbd.cmd authorize -Company <key>
```

The wizard has three steps.

1. **Open the company.** In QuickBooks, open the exact configured path, log in as Admin, single-user mode, and wait for the Home screen.
2. **Approve.** The bridge connects and QuickBooks shows an *Application Certificate* window. Choose **"Yes, always; allow access even if QuickBooks is not running"**, pick the QuickBooks user the bridge should log in as, then Continue and Done. The bridge checks that the open file is the configured one and reads the company record.
3. **Prove it with QuickBooks closed.** Close QuickBooks yourself. The bridge then opens the company by path with unattended login, reads the company record, closes its session and waits for QuickBooks to exit. Only this step shows that persistent access works; a query against an already-open company does not.

The result is saved in `enrollment\<key>.json` in the data folder and shows in `qbd companies` and `qbd doctor`.

Repeat the proof at any time:

```powershell
.\qbd.cmd verify -Company <key>
```

### Which QuickBooks user to pick

The bridge acts with the permissions of the user chosen in the certificate window. For read/write access, consider creating a dedicated QuickBooks user with only the areas the integration needs, and pick that user instead of Admin. QuickBooks then records the bridge's changes under that name in its audit trail.

### If approval fails

- **No certificate window appears.** It may be behind other windows; check the taskbar. A dialog already open in QuickBooks also blocks it.
- **"Different file open".** Open the file through the same path as the config, character for character.
- **Unattended proof fails after approval succeeded.** In QuickBooks, as Admin: Edit > Preferences > Integrated Applications > Company Preferences, select the application, Properties, and confirm "Allow this application to login automatically" is ticked with a user selected. Turning it off, saving both dialogs, then turning it on and saving both again has fixed a stale grant before.
- **Changed `access` from read to readwrite.** Run `authorize` again. If QuickBooks does not offer the new rights, remove the application in Integrated Applications first.
- **The company blocks all integrated applications.** Untick "Don't allow any applications to access this company file" in the same preferences page.

## Keep it running unattended

Two ways to run, both under the Windows user who approved:

- **MCP.** The agent's client starts `qbd.cmd mcp` when it needs it. Nothing to keep running.
- **HTTP service.** Register the scheduled task so the service starts at logon and restarts if it stops:

  ```powershell
  .\install\Register-QbdBridgeTask.ps1
  ```

QuickBooks needs a Windows desktop session for that user. For a computer nobody sits at, set Windows to log that user on automatically at boot and lock the screen. Running QuickBooks from a service account with no desktop session is not supported by Intuit and is not set up here.

Things that interrupt unattended access, and what the bridge does:

| Interruption | Behaviour |
| --- | --- |
| A QuickBooks dialog is open (update, reminder, backup prompt) | The call times out. The bridge restarts its own worker and reports `timeout`. A person dismisses the dialog. |
| Someone has a different company open | QuickBooks refuses; the bridge returns its error with a hint. |
| Someone has the same company open in another mode | Same. Set `fileMode` to match how people use the file. |
| QuickBooks was updated and wants to update the company file | Unattended login fails until a person opens the file once and accepts the update. Back the file up first. |
| QuickBooks does not exit after the session closes | The bridge reports a warning and leaves QuickBooks alone. |

The bridge never terminates a QuickBooks process and never changes Integrated Applications settings.

## Session settings

| Setting | Default | Meaning |
| --- | --- | --- |
| `sessionIdleSeconds` | 0 | 0 opens and closes QuickBooks around each call. A higher value keeps the session warm for that long, which is faster and allows iterators, but holds the company file. |
| `requestTimeoutSeconds` | 900 | How long the front end waits for one call. Large reports can take minutes. |
| `shutdownTimeoutSeconds` | 90 | How long to wait for QuickBooks to exit after a cold start. |
| `refuseIfQuickBooksRunning` | false | When true, the bridge only works from a closed QuickBooks. |
| `fileMode` (per company) | `SingleUser` | `MultiUser` lets people keep working in the file, if the file is hosted for multi-user access. |
