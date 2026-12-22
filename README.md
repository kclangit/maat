# MAAT

**Microsoft Azure Avoidance Tool.** One file you double-click to do the everyday Azure admin jobs that the portal makes slow.

The first component is **AVD** (Azure Virtual Desktop): find a user, shadow their session, message them, sign them out, drain a host. No portal tabs, no copying session IDs into a command prompt.

![The Users tab](docs/users.png)

## Why

Shadowing one user in Azure Virtual Desktop the normal way takes eight steps:

1. Open the Azure portal and wait for it.
2. Find the host pool.
3. Open its sessions and find the user.
4. Note the session host name and the session ID.
5. Open a command prompt as administrator.
6. Type `mstsc.exe /v:<host> /shadow:<id> /control /noConsentPrompt` from memory.
7. Get one of the two values wrong.
8. Go back to step 3.

Session host names also change every time you re-deploy from a golden image, so nothing you wrote down last month still works.

MAAT reads every host pool your account can see, shows the people in one searchable list, and does the rest when you double-click a name.

## What the AVD component does

### Users

- **One list for every host pool.** All user sessions across every subscription and host pool your sign-in can reach. Nothing to configure, so re-deployed hosts just show up.
- **Search by name.** The list shows display names, not only sign-in names. Type part of a name to filter.
- **Shadow a session.** Double-click a user or press Enter. Two switches choose between taking control and view only, and between asking the user first and no consent prompt.
- **Send a message.** To one user, several, or everyone. Save your regular messages as templates and preview a message before it goes out.
- **Disconnect, sign out, force sign out.** For the users you tick.
- **Sign out disconnected.** Clear every disconnected session in one go.
- **Sign out idle.** Pick a limit (30 minutes to 8 hours), see who it catches, then sign them out. Each session is checked again right before it happens, and anyone who has come back is left alone.
- **Idle time.** A column shows how long each session has gone untouched. Azure does not report this, so MAAT asks each session host directly.
- **Host pool filter.** A drop-down narrows both tabs to the pools you pick.
- **Stays current.** The lists re-read Azure every 30 seconds in the background. F5 refreshes on demand.

Your own session is in the list, marked "(you)". You can message it, which is the quickest way to see what a message looks like. MAAT will not shadow it, disconnect it or sign it out.

### Session hosts

![The Session hosts tab](docs/session-hosts.png)

- **Status and health** for every session host, including which health check failed.
- **Capacity.** Sessions against the pool's session limit, with a bar that turns amber at 80% and red when the host is full.
- **Drain mode.** One switch per host. On means no new sign-ins; people already on the host stay.
- **Last heartbeat**, so a host that has gone quiet stands out.

### Guard rails

A tool that can sign out a whole host pool needs to be hard to misuse.

![The final question before a sign-out](docs/confirm.png)

- **A final yes or no.** Every action on other people's sessions ends with a window that lists exactly who it will touch.
- **No is the default.** Enter and Esc both mean No.
- **Type the number for big sign-outs.** Signing out 10 or more people, or everyone at once, keeps Yes switched off until you type the number of people.
- **Same-person check.** Session numbers are reused. Right before each sign-out or disconnect, MAAT asks Azure who holds that session now, and skips it if it is no longer the person you confirmed.
- **One failure does not stop the rest.** If Azure rejects one session in a bulk action, the others still go through and you get a list of what failed.

## Getting started

1. Download `MAAT.cmd`.
2. Double-click it.
3. Approve the administrator prompt. A different admin account is fine.
4. Sign in to Azure when the sign-in window opens.

The first run installs three PowerShell modules for the current account (`Az.Accounts`, `Az.DesktopVirtualization`, `Az.Resources`) from the PowerShell Gallery. That takes a few minutes and happens once per account per machine.

If Windows blocks the file because it came from the internet, right-click it, choose Properties, and tick Unblock.

## Requirements

| What | Why |
|---|---|
| Windows 10, Windows 11 or Windows Server, with Windows PowerShell 5.1 | The window is built with what ships in Windows. Nothing else to install. |
| An administrator account on the machine you run it from | `mstsc /shadow` needs an elevated start. |
| Network reach to the session hosts, with RDP shadowing already allowed | MAAT starts the shadow session; it does not change your group policy or firewall. Idle time uses the same reach. |
| An Azure account with access to the host pools | See the table below. |
| Access to the PowerShell Gallery on first run | To install the three modules. |

Azure access, by feature:

| Feature | Access needed |
|---|---|
| See sessions and session hosts | Read access to the host pools |
| Message, disconnect, sign out | Desktop Virtualization User Session Operator, or higher |
| Drain mode | A role that can update session hosts, for example Desktop Virtualization Contributor |
| Display names | Permission to read users in the directory. Without it the list falls back to sign-in names. |

A Microsoft Entra role such as Global Administrator does not grant any of this by itself. The account needs an Azure role on the subscription, resource group or host pool.

## Settings

Everything works with no configuration. The top of `MAAT.cmd` has a short settings block if you want to change the defaults:

| Setting | Default | What it does |
|---|---|---|
| `$TenantId` | empty | Sign in to this tenant, if your account has several |
| `$SubscriptionId` | empty | Only look in this subscription (faster) |
| `$DefaultControl` | `$true` | Start with "take control" on; `$false` starts in view only |
| `$DefaultConsent` | `$true` | Start with "ask the user first" on |
| `$DefaultMessageTitle` | `Message from your IT team` | The title a new message starts with |
| `$AutoRefreshSeconds` | `30` | How often the lists refresh; `0` turns it off |
| `$ShowIdleTime` | `$true` | Read idle time from the session hosts |
| `$DefaultIdleMinutes` | `120` | The limit "Sign out idle" opens on |
| `$ConfirmByTypingFrom` | `10` | Sign-outs of this many people need the number typed; `0` turns typing off |

## What it touches

MAAT is a plain-text script, not a compiled program. Read it before you run it; that is the point of shipping it this way.

- **The file itself.** A batch header that asks for elevation, followed by PowerShell that builds the window. To elevate under a different account it copies itself to your temp folder first.
- **Azure.** It calls Azure Resource Manager for host pools, sessions and session hosts, and Microsoft Graph for display names, using the standard Az PowerShell modules and your own sign-in.
- **Your session hosts.** It starts `mstsc.exe` for shadowing and asks each host for session idle times.
- **Your profile.** Message templates are saved to `%APPDATA%\MAAT\AVD\templates.json` in the profile of the person at the desktop. The Az modules and the Azure sign-in live in the profile of the account that approved the administrator prompt.
- **Nothing else.** No telemetry, no services, no scheduled tasks, no changes outside your profile.

## Keyboard

| Key | Does |
|---|---|
| Type in the search box | Filter by name |
| Enter or double-click | Shadow the selected user |
| Ctrl-click, or the tick boxes | Select several users |
| F5 | Refresh now |
| Esc | Clear the search |

## Limits

- **Windows only.** It depends on `mstsc.exe` and Windows PowerShell.
- **Idle time needs the hosts to answer.** If a host cannot be reached or refuses the question, the Idle column stays blank for its sessions and "Sign out idle" skips them.
- **The message preview is a likeness.** On a session host, the preview sends the real message to your own session. Anywhere else it draws a stand-in.
- **Sign-outs cannot be undone.** Try MAAT on a test host pool before you use it on production.

## Disclaimer

MAAT is an independent tool. It is not affiliated with, endorsed by or supported by Microsoft. Microsoft, Azure and Azure Virtual Desktop are trademarks of the Microsoft group of companies.

It is shared as is, with no warranty. You are responsible for what you do with it in your own environment.

---

Made by Casey Lang.
