# Approval and unattended operation

The certificate/request stage and closed-company authorization proof both passed on QuickBooks Enterprise 24 (QBXML 18.0) with a dedicated test company on December 8, 2026. The proof confirmed the company identity, error-free session cleanup, and normal QuickBooks exit. The subsequent 11-step live smoke test also passed; see the README for its limited customer read/write coverage.

## What QuickBooks requires

QuickBooks Desktop decides per company file which applications may connect. Only the QuickBooks **Admin** user can grant access, in a dialog inside QuickBooks. The bridge requests that normal grant; it cannot grant itself access. A person, or a desktop-capable agent acting with the user's explicit authorization, completes the QuickBooks approval. After a successful closed-company proof, the bridge logs in unattended.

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
2. **Approve.** The bridge connects and QuickBooks shows an *Application Certificate* window. Choose **"Yes, always; allow access even if QuickBooks is not running"** and pick the QuickBooks user the bridge should log in as. If the subsequent *Application permission* dialog has a disabled `yes` field, follow the step below before Continue and the final **Confirm** button (older versions may say **Done**). The bridge checks that the open file is the configured one and reads the company record.
3. **Prove it with QuickBooks closed.** Close QuickBooks yourself. The bridge then opens the company by path with unattended login, reads the company record, closes its session and waits for QuickBooks to exit. Only this step shows that persistent access works; a query against an already-open company does not.

The result is saved in `enrollment\<key>.json` in the data folder and shows in `qbd companies` and `qbd doctor`.

### Disabled `yes` field in QuickBooks 2024

In the Enterprise 24 approval flow observed during testing, the acknowledgment field was disabled until the **Learn more about permissions of applications that integrates with QuickBooks** link was opened. Click that link, read the Intuit page it opens, return to the QuickBooks permission dialog, type `yes`, choose **Continue**, and finish with **Confirm**. This is the normal approval UI; a disabled field is not a failed keystroke or a reason to force-enable the control. Intuit's support team also recommends opening the risk-information link first when this field is greyed out. [Intuit Community troubleshooting](https://quickbooks.intuit.com/community/do-more-with-quickbooks-6/i-can-t-approve-3rd-party-application-283701).

The exact labels vary by version. Inspect the current dialog and confirm the application and requested rights before accepting it. The separate read-only [dialog inspector](../tools/Inspect-QbdAuthorizationDialog.ps1) accepts the QuickBooks process ID and exact observed dialog title, searches that process's top-level and descendant windows, and reports control names and enabled state. An optional `-RootWindowHandle` restricts it to one observed QuickBooks window. It does not click, type, enable controls, or grant access, and is not required for ordinary desktop interaction.

For a QuickBooks process with no visible window, run the read-only [native window inventory](../tools/Get-QbdProcessWindows.ps1) in Windows PowerShell 5.1 with `-ProcessId` set to its observed process ID. Its bounded enumeration reports top-level and child handles, classes, window/form captions, visibility, enabled state, and parent/owner handles, including hidden windows. It rejects non-QuickBooks processes, omits edit values and child-control text, and makes no application changes. Keep its output private because captions may identify a company.

Repeat the proof at any time:

```powershell
.\qbd.cmd verify -Company <key>
```

Verification refuses to run while QuickBooks is open. A successful query against an already-open company is never recorded as unattended authorization.
Verification also requires session cleanup without errors and QuickBooks to exit normally. It marks the enrollment `VerificationPending` before the SDK call, so a worker timeout cannot leave an earlier success advertised as current. A failed fresh verification marks it `VerificationFailed`, retaining the earlier proof and new failure for diagnosis without continuing to advertise `authorized: true`. If the worker times out or exits before replying, the supervisor records that failure for the matching attempt. Attempt identifiers and an enrollment lock prevent a late result from replacing a newer verification or completed proof.

## Agent-driven approval

Agents do not need to answer console prompts. Use `qbd_authorization` through MCP, HTTP, or `qbd call`, one configured company at a time:

1. Call `{"company":"sandbox","action":"status"}`. This returns the exact file path, application name, requested permissions, recorded proof, and next step without contacting QuickBooks. An old record whose identity no longer matches the configuration is not treated as authorized.
2. If the file is already approved, close QuickBooks normally and go directly to `verify`. Otherwise open the returned path in QuickBooks as **Admin**. Obtain any required Admin login from the authorized operator; the bridge never handles or stores the password.
3. Start `{"company":"sandbox","action":"request"}`. This uses the explicit configured path and requests the normal Application Certificate. Complete the certificate in QuickBooks for the named application, granting **always/unattended access** and selecting the intended QuickBooks user. The call waits for that dialog, subject to `requestTimeoutSeconds`; run it as a background process or asynchronous tool call when the same agent must operate the desktop. No `Read-Host` input is required.
4. The request returns `PendingVerification`, with `authorized: false`. Close QuickBooks normally, then call `{"company":"sandbox","action":"verify"}`. Only a successful explicit-path read started with QuickBooks closed produces `Authorized` and `authorized: true`.

CLI equivalents for the last two phases:

```powershell
.\qbd.cmd authorize -Company sandbox -RequestOnly
# Close QuickBooks normally after approval completes.
.\qbd.cmd verify -Company sandbox
```

Both commands use the timeout worker. If `request` times out after the certificate was approved, first inspect the QuickBooks window, close it normally, and run `verify`; approval may already have persisted. A timeout never means the file was authorized. The bridge does not automatically click certificate dialogs, enter passwords, alter existing application permissions, or terminate QuickBooks. Repeat the same flow separately for every company; an approval for one file is not reused for another.

`request` permits the required open Admin company even when `refuseIfQuickBooksRunning` is enabled. That preference remains unchanged for ordinary data calls.

A separately authorized desktop agent may operate the normal Admin certificate and Integrated Applications settings for the requested company, just as an authorized operator would. It must confirm the exact company and application identity, apply only the requested access, and complete the closed-company verification afterward. This UI permission is supplied by the user, not inferred from an SDK error or from access to another company. Passwords remain outside the bridge.

### Which QuickBooks user to pick

The bridge acts with the permissions of the user chosen in the certificate window. For read/write access, consider creating a dedicated QuickBooks user with only the areas the integration needs, and pick that user instead of Admin. QuickBooks then records the bridge's changes under that name in its audit trail.

### If approval fails

- **No certificate window appears.** It may be behind other windows; check the taskbar. A dialog already open in QuickBooks also blocks it.
- **The acknowledgment field is disabled.** Open the permission dialog's risk-information link, return to QuickBooks, then enter `yes` and finish with Continue and Confirm. See the QuickBooks 2024 note above.
- **"Different file open".** Open the file through the same path as the config, character for character.
- **Unattended proof fails after approval succeeded.** In QuickBooks, as Admin: Edit > Preferences > Integrated Applications > Company Preferences, select the application, Properties, and confirm "Allow this application to login automatically" is ticked with a user selected. Turning it off, saving both dialogs, then turning it on and saving both again has fixed a stale grant before.
- **`0x80040440`: complex password required.** The application grant can succeed while closed-company verification fails because the company file's Admin password does not satisfy QuickBooks' sensitive-data protection requirements. This occurred during Enterprise 24 test-company setup even with `personalData: "NotNeeded"`. Open the exact company interactively as Admin and have its authorized user complete QuickBooks' normal **Sensitive Data Protection Setup** with a complex password. Keep that password outside the bridge, commands, configuration, and logs. Close QuickBooks normally and run `qbd verify` again. Do not broaden personal-data access or remove the protection to make verification pass.
- **Verification times out without a visible dialog.** Inspect the returned error and enrollment status before another attempt. QuickBooks can remain as a hidden process while its SDK call waits. The native window inventory above can identify that process's windows without changing them. Recover QuickBooks through its normal UI, wait for it to exit, then verify again; do not launch overlapping SDK attempts or assume a timeout revoked an already-saved grant. The bridge leaves QuickBooks untouched.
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
