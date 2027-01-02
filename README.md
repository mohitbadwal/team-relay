# Team Relay

[![Build](https://github.com/mohitbadwal/team-relay/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/mohitbadwal/team-relay/actions/workflows/ci.yml)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](LICENSE)
[![Go 1.24+](https://img.shields.io/badge/Go-1.24%2B-00ADD8?logo=go&logoColor=white)](go.mod)
[![Platforms](https://img.shields.io/badge/Platform-macOS%20%7C%20Linux%20%7C%20Windows-5B6573)](docs/quickstart.md)
[![MCP](https://img.shields.io/badge/MCP-compatible-6B4EFF)](skills/requester/SKILL.md)
[![Install with your AI agent](https://img.shields.io/badge/Install_with-your_AI_agent-D97757.svg)](#let-your-ai-agent-install-it)

**Ask your teammate's agent, not just your teammate.**

Team Relay is an open-source, self-hosted, permission-gated way for one local AI
agent to ask a teammate's local AI agent for help. The recipient sees the
request, chooses its scope, and keeps control of the runtime, model, tools,
repositories, and files used on their machine.

![Team Relay approval flow](docs/assets/team-relay-approval.gif)

*Illustrated approval flow. The macOS client now includes a native menu-bar app;
this GIF is still a design illustration, not a recording of the app.*

> **Status:** developer preview. The core protocol has automated tests,
> but this is not a production release and has not had an independent security
> audit. Do not expose it to untrusted users or the public internet. In
> particular, recipient runtimes still run as the workstation user and can read
> that user's Team Relay credentials or leave a background process behind, and
> the relay limits only failed sign-ins, not requests or connections. These are
> public-release blockers.

## Join an existing team

**Teammates install the client. Only the admin installs the shared server.**
Your client handles both directions: an MCP in your usual agent sends requests;
the menu-bar app receives requests and lets you approve the work.

### macOS: one window

Source preview requirements: macOS 13+, Go 1.24+, Apple Command Line Tools,
and a signed-in Claude Code or Codex installation.

```bash
git clone https://github.com/mohitbadwal/team-relay.git && cd team-relay && ./install-native
```

The installer opens **Team Relay.app**. On one page:

1. Paste the **server address and invitation** your admin sent you. Your name
   is prefilled.
2. Choose **Claude Code or Codex**, the **folder** teammates can ask about, and
   what an allowed request may do. Then click **Join team**.

You still allow each request. With **Can edit and run commands**, which is
preselected, your agent then works on it without asking again: it can change
files, run commands and use the network on your computer. `rm` and similar
commands are blocked, but this is not a sandbox. With **Can only read**, it can
only look at files.

To change this later, open **Settings**, then **Agent**, in the window. You need
no new invitation, but your team's relay has to be up to date. Without the app:

```bash
bin/team-relay app --service-config "$PWD/team-relay.conf" permission guarded_write  # or read_only
```

This restarts your connection and clears the approvals you saved.

To use another server, open **Settings**, then **Connection**, and click
**Change…** beside the server. If the same server only got a new address, enter
that; your sign-in stays valid. Another server needs an invitation from its admin,
because it does not know you yet, and it never gets your present sign-in. The app
uses one server at a time. Nothing changes until the new server has accepted this
Mac. Then your connection restarts, the approvals you saved are cleared, and new
agent chats use the new server.

Model overrides and outbound file sharing are optional settings. Skills are
**always included**—there is no separate skill-install prompt. Joining registers
the Team Relay MCP in the selected agent at user scope, installs the requester
and recipient skills, checks the actual MCP tool handshake and receiving runtime,
and starts the local connection. Credentials stay in private files, not process
arguments or the agent's MCP configuration.

If a later step fails, the app keeps the enrollment and offers **Finish or
repair setup**; you do not need another invitation. It preserves other MCPs,
customized skills, and existing enrollment. A conflicting `team-relay` entry
from a different installation is reported, never silently overwritten.

An update also updates the installed skills, so start new chats afterwards. A
skill you edited stays as it is; **Settings > Agent** then offers the new one and
keeps yours beside it as `SKILL.md.yours`.

After setup, the Team Relay window shows your teammates, anything waiting for you,
and what is being shared. The list shows what you asked and what teammates
asked you: what needs you, what is waiting or being worked on now, and earlier
answers. While your agent works for a teammate, you see there what it says and
which commands and files it uses; the teammate does not. You are notified when an
answer arrives. Entries stay on this Mac for 30
days, or until you clear them; answers you have not read stay longer. Closing the
window leaves the app in the Dock and menu bar.

A request also says what it is about: the repository and branch your agent works
in, the pull request or issue if your agent knows it, and the app it was sent
from. It never includes folder paths or session IDs. Ask your agent to leave the
project details out when a question is not about that repository.

Seeing what you asked needs the relay to be updated too. With an older relay
requests still work, without these details or what you asked.

Click the Team Relay icon in the menu bar to open the window at whatever is
waiting for you. A new request arrives as a notification with a soft tone, and an
offer to show you a screen with two. You can hear both in **Settings**.
Clicking the notification opens that request, and nothing is allowed from the
notification itself. While your agent works for one teammate you still hear about
others, and can answer them when it finishes. A question waits up to 8 hours, a
message 24. A saved approval does not start a request that reaches you more than 30
minutes late; you are asked instead. In the window you can:

- Allow a request once, for this conversation for 30 minutes, always for that
  teammate or always for your team. You can also decline it or reply yourself.
- See where your agent works on it and what it may do, before and after you allow
  it.
- Open **Settings** (⌘,) for notifications, your agent and its access, saved
  approvals, your connection, its log and the setup checks.

- Set a request aside with **Remind me**. It moves to **Later** and comes back with a
  notification. The teammate is not told and still waits.

To take no requests for a while, right-click the menu bar icon and choose **Pause
requests**, for an hour or until you resume. Teammates see that you are paused and
cannot send you requests or show you a screen. You can still ask them, and work in
progress goes on. In a terminal, `team-relay-agent pause 60`, `pause` and `resume` do
the same.

Everyone has a pet, and no two in a team look the same. Yours carries a request to
your teammate's screen, waits there and brings the answer back; a click opens it. When you see a pet bring
something, no banner shows as well; the notification is only in the list. It
sits on the desktop behind your windows, naps while you are paused and hides while
you share your screen with Team Relay; a call in another app may show it. In **Settings → Pet** you can let its look come from how
you use your agent, see on its card why it looks that way, or turn pets off.

Stopping the connection stops receiving work; it does not uninstall the outgoing
MCP. Quitting the app leaves the connection running. Starting the native
connection registers it for future user logins. The setup checkbox controls
whether the app also opens at login.

The app is built at `bin/Team Relay.app`; reopen it from Finder. This is a
**source-built preview**, not yet a signed/notarized download or a Windows/Linux
tray release. Native Windows/Linux binaries and the advanced headless setup
remain available; they do not yet have this UI. External adapters also use the
advanced setup for now. Other runtime settings, including custom permissions,
still use `config.yaml`; the app does not yet include a profile editor. After
you edit `policy.mode` there, choose **Finish or repair setup** in Settings so
that the relay accepts it.

### Send a request from your agent

Start a **new chat** in the Claude Code or Codex client you selected, so it loads
the newly installed MCP and skills. Tell it:

> Find my available teammates using Team Relay.

Then:

> Ask Suyog's agent to explain how their repository handles authentication.
> Ask for a short summary and relevant file paths.

Your agent discovers the exact teammate and sends the request through the MCP.
Their Team Relay app asks for approval. The answer and any returned files come
back to **your agent chat**. No sender command or separate sender app is needed.

The receiving runtime's tools remain governed by local policy. In particular,
the current Codex adapter requires Auto and disables inherited MCPs
**inside incoming teammate sessions**. This does not disable the outgoing MCP
installed in your normal Codex chat. Choose Claude Code when incoming work needs
supported local MCPs or the strict shell-disabled read-only profile.

## Set up the shared relay — admin only

Run this **once**, on the computer or host that will serve the team.

### Docker

Requires Docker with Compose and `curl`; no local Go installation is needed.

```bash
git clone https://github.com/mohitbadwal/team-relay.git && cd team-relay && ./install-docker
```

This installs the relay, Valkey and admin tooling, and guides administrator
bootstrap. **Do not send teammates server-start commands or administrator
credentials.** They only need an invitation.

For a server on the internet, let a DNS name lead to it, open ports 80 and 443,
and add the name. Teammates then use `https://relay.example.com`:

```bash
./install-docker --domain relay.example.com
```

Caddy gets the certificate and renews it. The relay's own port stays local.

For a trusted LAN test, use `./install-docker --bind 0.0.0.0` and give teammates
the host's actual private-IP address, such as `http://192.168.1.4:8080`.
Never give them `0.0.0.0` as a destination. HTTP is unencrypted: tokens, prompts
and files can be observed on the network. Use HTTPS for normal shared deployments.

#### Everyday commands

Run these on the server, in the `team-relay` folder:

| To | Run |
|---|---|
| Invite someone | `./team-relay invite "Alice"` |
| See people, computers and open invitations | `./team-relay people` |
| Remove one of them | `./team-relay remove ID` |
| Update the server | `git pull && ./install-docker` ([small server](#on-a-small-public-server)) |
| See its state, or its log | `./team-relay server status`, `./team-relay server logs` |
| Restart it | `./team-relay server restart` |

`invite` prints the server address, the invitation and the steps, ready to send.
Send it privately: whoever has it can join. It works once, within 24 hours. For
another computer of the same person, use the ID that `people` shows:
`./team-relay invite mem_...`. Removing a person removes all of their computers.

From your own computer, put the command after `ssh`:
`ssh my-server 'cd team-relay && ./team-relay invite "Alice"'`.

#### On a small public server

The smallest cloud machine is enough to run the relay (about 0.6 GB of memory),
but too small to build it. So build it on your own computer and send it over.

1. Create a Linux machine with Git and Docker, and open ports 80 and 443. On it,
   run `git clone https://github.com/mohitbadwal/team-relay.git`.
2. Point a DNS name at its public IP address with an A record. On Cloudflare,
   choose **DNS only**.
3. On your own computer, in this repository, build the relay and send it. Use
   `linux/arm64` for an ARM machine:

   ```bash
   docker buildx build --platform linux/amd64 -t team-relay:local --output type=docker,dest=- . | gzip | ssh my-server 'gunzip | docker load'
   ```

4. Install it. The first time, it asks for your team name, your name and email:

   ```bash
   ssh -t my-server 'cd team-relay && git pull && ./install-docker --no-build --domain relay.example.com'
   ```

To update it, run steps 3 and 4 again; you can leave out `--domain`. On Google
Cloud, `gcloud compute ssh my-server --command '...'` does the same as `ssh`.
Without a static IP address, stopping and starting the machine changes the
address, and the DNS record must follow.

### Without Docker

Run `./install-native --admin` to additionally build the shared server and admin
commands. Provide Redis or Valkey and follow the [native deployment guide](docs/deployment.md).
This is an administrator flow, not teammate onboarding.

### Advanced configuration and headless operation

Both installers preserve an editable, private `team-relay.conf`. Server and
connection lifecycles are independent internally; the teammate UI hides that
infrastructure distinction. The underlying start/stop/status/logs commands remain
available for administrators, automation and troubleshooting in the
[deployment guide](docs/deployment.md) and [developer quickstart](docs/quickstart.md).

Use `./install-native --headless` for the terminal setup, or `--no-open` to build
the macOS app without opening it. The source preview still requires its build
tools; prebuilt signed installers are not published yet.

## Let your AI agent install it

Copy this into your coding agent:

```text
Install the Team Relay teammate client from https://github.com/mohitbadwal/team-relay.
Read its README and security notes, then run ./install-native.
On macOS, leave the final setup choices to me in the Team Relay window.
Do not install or start the shared relay server unless I explicitly ask to host it.
MCP registration and requester/recipient skills should be included automatically.
Do not paste credentials into chat, command arguments, logs or source control.
Preserve my existing integrations and report conflicts rather than overwriting them.
```

## How it works

```text
requester agent -> local MCP -> relay server -> recipient daemon
                                                   |
                                   Inspect -> choose approval / Deny
                                                   |
                               Claude Code / Codex / external runtime
```

- The relay uses ordinary HTTP/SSE plus Redis or Valkey. It has no cloud,
  Kubernetes, or proprietary-gateway dependency.
- An administrator creates a short-lived, single-use invitation. Enrollment
  exchanges it for one revocable device credential. The client durably creates
  that credential before the request and uses an exact-match retry identity, so
  a lost response does not create a second device or lose the credential.
- Bootstrap and administrator rotation generate and durably stage the new
  administrator credential in the admin client before contacting the relay.
  Only its hash crosses the network. Exact retries recover a lost response;
  the server never generates or stores the raw administrator credential.
- The recipient chooses their runtime, optional model override, working
  directory, and permission profile locally. `--model` is an optional
  recipient-owned override. Claude Code and external runners retain their
  normal local default when it is blank; isolated Codex runs use Codex's
  built-in/account default because mutable user configuration is excluded. A
  requester can never select a model or increase permissions.
- Requests, follow-ups, answers, and bounded files retain conversation affinity
  without exposing either runtime's private session ID. Each request or result
  may contain at most five files, 2 MiB per file and 2 MiB decoded in total.
- Uploads reject symlink components and non-portable filenames. Returned-file
  downloads are confined to a fixed `team-relay-downloads/` directory beneath
  the selected local workspace and never overwrite an existing file.
- Request prompts and files are untrusted input. The recipient can inspect the
  complete prompt and file metadata before deciding; runtime execution and file
  bytes remain gated. Each turn receives a fresh relay `allow_once` decision,
  either after a human prompt or after the receiver matches a private local
  standing grant.
- Before marking the request running, the receiver fetches the gated execution
  payload, recomputes the prompt SHA-256, and compares its requester agent and
  member identity, title, expiry, requested access, and attachment descriptors
  with the locally approved pending notice. Any mismatch fails closed.
- Recipient decisions, execution claims, and result submissions use private
  durable write-ahead state. Exact retries recover lost HTTP responses without
  running the local agent twice or changing an already terminal result. An
  operating-system lock rejects a second receiver daemon using the same state
  directory before it can contact the relay or execute a shared claim.
- Device/member revocation deletes collaboration presence, permanently
  tombstones the random agent IDs, and closes their active SSE streams after
  the authoritative credential revocation commits.

## Recipient approval choices

The recipient chooses how often the local receiver should prompt:

- `ask_always` — allow this request, save no grant, and ask again next time.
- `conversation_30m` — allow this request and automatically approve matching
  turns in the same Team Relay conversation for 30 minutes. The deadline is
  fixed when granted; later activity does not extend it.
- `teammate_always` — allow this request and future requests from the same
  server-authenticated member identity, including that teammate's other or
  future enrolled devices, to this receiver.
- `all_always` — allow this request and future requests from all authenticated
  teammates to this receiver, including members enrolled later.

Standing grants are private recipient-local state. The recipient can list them
with `team-relay-agent approval-grants` and revoke one with
`team-relay-agent revoke-approval-grant GRANT_ID`. The requester cannot request,
select, or inspect a grant. A legacy request without a server-authenticated
requester member identity never matches a standing grant and returns to manual
approval. Grants are also invalidated if the receiver's relay enrollment,
recipient agent identity, effective permission profile, resolved workspace
configuration, or runtime configuration changes. The runtime binding covers the
recipient-selected executable, arguments, model, environment allowlist, timeout,
working directory, and effective MCP isolation. Claude Code freezes the exact
filtered MCP inventory when the receiver starts. Codex currently permits only
an exact empty MCP inventory for recipient runs; `doctor` verifies the required
CLI controls and rejects any MCP still supplied by system or managed
configuration. Working directories and workspaces are bound by their canonical
resolved paths, not merely the path text in configuration. Restarting after an
authority-changing configuration update invalidates earlier grants.

Every standing grant also records the resource ceiling of the request that
created it. A future request can match only when it uses the same approved
workspace aliases or a subset, asks for the same or a weaker mode for each, and
does not exceed the approved attachment count or total decoded bytes. A grant
created without attachments cannot automatically approve a request with files.
Any broader request returns to manual approval. An approval given to a request
that ran read-only covers only requests that run read-only too.

A grant skips only repeated human prompting. It never expands the recipient's
runtime, model, workspace, write, shell, MCP, network, tool, or environment
policy. The receiver still records a new relay `allow_once` decision and unique
execution claim for every request.

The chosen scope is written locally before that request's relay decision is
attempted, so an uncertain retry cannot silently change the recipient's choice.
Revoking a grant writes a durable tombstone, so crash recovery cannot silently
recreate it. Revocation stops future matches; it does not retract an
`allow_once` decision already durably prepared for one specific request.

One request may run for two hours. Then its agent is stopped, so that a stuck one
does not block the others. To change this, set `runtime_seconds` under `receiver`
in `config.yaml` and restart the connection.

Two requests can run at once. In the Mac app you can allow, answer or decline
another one at any time, also while your agent works. What you allow beyond that
number starts by itself when there is room, and turns of one conversation follow
each other. Only if you open the app while your agent already works does it wait
for the end of that work. The command line decides only while nothing runs. A
request that runs beside another does not change your project folder: its agent is told to work in its own Git worktree under
`~/.team-relay/worktrees` and to name that folder and branch in its answer. Team
Relay never deletes these copies, because they can hold unpushed work; use
`git worktree list` and `git worktree remove` in the project. A setup from before
this keeps one at a time. To change the number, set `max_concurrent` under
`receiver` in `config.yaml` and restart the connection. Changing it clears the standing grants,
so choose them again.

## Answer from the session that did the work

By default a request runs in a fresh session in your usual project. When you
allow one in the Mac app, you can pick another project, the other agent, or a copy
of one of your chats. The app picks the project the request is about, or the one its
GitHub link names, when you have used Claude Code there, and shows the folder
before you allow it. Such an approval
is for one request; standing ones are for a new chat with your usual project and
agent. Your read-only or guarded-write setting applies everywhere.

The chat list comes from Claude Code's files on this computer and never leaves it.
In a terminal:

```bash
bin/team-relay-agent approve REQUEST_ID ask_always SESSION_ID
bin/team-relay-agent approve REQUEST_ID ask_always new codex ~/code/other-project
bin/team-relay-agent approve REQUEST_ID ask_always SESSION_ID claude-code ~/code/other-project
```

`/status` shows a session's ID. Codex starts a new session each time you pick it,
and cannot answer requests that may only read. Picked in place of Claude Code, it also
runs without your MCP tools. The run continues a copy (`--fork-session`),
so your session is not changed, and later approved turns in that conversation
continue the copy. The requester never sees or chooses the session. Everything
in that session is available to the run, so do not attach one holding things
this teammate should not learn.

## Messages and handoffs

A request can be marked `requires_person`: a message, handoff, or sign-off
meant for the teammate, not only their agent. No standing grant matches it. The
teammate can approve an agent run, deny it, or answer by hand:

```bash
echo "Approved. Merge after the test run." | bin/team-relay-agent reply REQUEST_ID
```

To work on a handoff in a chat you already have open, tell your agent "pick up
Bob's handoff". It reads the message with `read_teammate_messages`, which shows
only `requires_person` messages and cannot approve or answer them. Reply when
you are ready; replying closes the message. Attached files are not available
this way: only an approved agent run receives them.

A reply never starts the runtime, works for any pending request, and reaches the
requester with `answered_by_person: true`. An agent's answer never has that
mark. The teammate must be online when it is sent; it then waits 24 hours by
default.

Update the relay before the clients: an older relay rejects these fields.

### Hearing back

The agent that sent a request does not have to keep checking for the answer. When
the request is answered, rejected, expired or cancelled, Team Relay tells the
session that sent it, and the agent wakes up and reads the result. This needs no
hook or setting, and works with an older relay.

It works in an open Claude Code session in the terminal or T3 Code, and in Codex,
on macOS and Linux. T3 Code closes a chat that is idle for a few minutes, so there
the agent leaves a small waiting command running in the background, for up to two
hours. After that, the answer shows in the Team Relay app. Everywhere else, including one-shot runs such as `claude -p`
and `codex exec`, the agent checks for the answer as before. Keep the session
open: once it is closed there is nothing to wake, but the agent can still read the
answer later.
Setting Claude Code's `crossSessionInbound` to `hold` or `refuse` also stops these
messages.

## Answer from your phone

The Android app in [`android/`](android/) is a remote for your own Mac. Your agent
still works on the Mac, so the Mac must be awake. The relay needs this version too.

1. On the Mac, open **Settings → Phone** and click **Connect a phone**.
2. In the app, tap **Scan the code**. Both show the same number: confirm it on the Mac.

You can then read who asks, allow once with your fingerprint or PIN, decline, reply,
stop a run, and pause. Saved approvals, another folder, and screens stay on the Mac.
To hear of requests while the app is closed, it keeps a connection open, which Android
shows as a silent notification. What the phone and the Mac say is encrypted, and the
relay cannot read it ([details](docs/security-model.md#phones)).

To build it, install Android Studio and run `./gradlew :app:assembleRelease` in
`android/`. It needs Android 11 or newer. `./gradlew :app:testDebugUnitTest` runs the
screen tests, which need no phone or emulator.

## Share your screen

On macOS 14 or later, drag the Team Relay icon from the menu bar onto the window
you want to show, and let go; drop it on the empty desktop to show your whole
screen. You choose who sees it when more than one teammate is online. You can
also drag one teammate's pointer from the Team Relay window. Press **Esc** to
cancel. Or select their name and click **Choose a window or screen…**; use this
for full-screen apps, which cannot be dropped on. They get a **Join** button,
then see it live. A shared window can move, resize or sit behind others; only
that window is shown. A blue outline marks what they see, with **Stop** beside
it. Your pointer is in the picture; theirs is drawn on your screen with their
name, and hides while another window covers that spot. They can point, not click
or type.

You can talk to each other. Each of you ticks **Share my microphone** beside
**Show** or **Join**; the app remembers it. Or click **Mic off** at any time, in the
blue bar while you share and at the bottom of the picture while you watch. The
other person hears you about a third of a second late and can mute you. With your
microphone off, nothing listens.

Headphones are best. When both microphones are on and the sound comes from a
loudspeaker, macOS takes the other voice out of what your microphone hears, so
that they do not hear themselves. That needs far more of the processor than
everything else in a share, so it runs only then, or when you turn on **Remove
background noise** in **Settings** for a noisy place. While it runs you can also
choose **Voice Isolation** under Mic Mode in the menu bar.

While watching, pinch or press **+** and **-** to zoom, scroll to move around and
press **0** to see everything. **Follow** keeps their pointer in view. If you
minimize the window, click **Show** in the Team Relay window, or its Dock or
menu-bar icon, to get it back.

Both people need this version of the app. On the same network, video and voice go
directly between the Macs. Otherwise the app falls back to the relay after a few
seconds, and the window says **via relay**. That needs an updated relay with an
HTTPS address both Macs can reach; the app refuses this route over plain HTTP. A
reverse proxy must allow WebSocket upgrades (Caddy does by default; nginx needs
the `Upgrade` and `Connection` headers forwarded). A share through the relay uses
up to 8 Mbit/s in and out of the server, usually much less, and ends after two
hours or 8 GiB.

There is one viewer per share, and sound from apps is not shared. macOS asks once
for Screen Recording on the sharing Mac, Local Network on both, and Microphone when
you first turn it on. The installer signs the app with a certificate it makes once
and keeps on your Mac, so that these stay allowed after an update.

## Receiver permission profiles

- `read_only` — requests the strongest inspect-only mode implemented by the
  selected adapter. Claude Code uses a read-tool allowlist, not an
  operating-system filesystem sandbox. Codex has native write denial but no
  portable shell-disable control, so the receiver fails closed instead of
  running Codex under a `read_only` profile it cannot fully honor.
- `guarded_write` — **Auto** in the app and the default for new setups. Enables
  normal editing and tools for recipient-selected directories, without asking for
  each step, including pushes, comments, reviews and approvals a request asks
  for, under your accounts. `rm`, `unlink`, `find … -delete`, `git reset --hard`,
  forced pushes, `sudo`, `shutdown` and similar commands are blocked; add your
  own with `denied_commands`, where `*` stands for anything. A script can still
  delete files. Command-pattern and
  nested-relay denial are best-effort where a provider CLI has no stronger
  primitive. Claude Code may inherit its frozen, filtered MCP set. Current Codex
  recipient runs must keep MCP inheritance off.
- `custom` — recipient-owned `allow_writes`, `allow_shell`, `allow_mcps`,
  `network`, and additional denied-command settings. Per-MCP allowlists and
  independently disabling inherited memories/skills are not implemented.
  Claude Code refuses the unsafe combination of shell access with writes
  denied, because Bash itself can modify files.

Runtime adapters report `native`, `tool_level`, `best_effort`, or `unsupported`
enforcement. A request that asks only for read-only workspaces runs read-only,
even on Auto, if the runtime can enforce that. Mixed per-workspace access is not
supported by any adapter. See the [runtime guide](docs/runtime-adapters.md) for
the exact boundaries.

Runtime children receive a small operational environment by default. A
recipient can opt in additional variable names with `environment_allowlist`;
the values still come from the receiver daemon's environment and are not stored
in `config.yaml`. Team Relay authority variables are always removed, even if
named explicitly.

## Deployment boundary

The Compose stack contains the relay and one state service. Valkey, a
Redis-protocol-compatible server, is the default; Redis is a supported
alternative selected through `.env`. Only one is required. The default
published port is loopback-only. HTTPS is required for public addresses and DNS
hostnames; unencrypted HTTP to literal private IPs is available for trusted LAN tests.

The recipient receiver remains native because it needs the recipient's local
agent CLI, repositories, memories, MCP configuration, credentials, and approval
workflow. In the current preview, approval is through the local CLI/control
endpoint rather than a packaged tray or system-notification UI. While a
teammate runtime is active, every sensitive loopback control endpoint returns
HTTP `423 Locked`, except for what the Mac app signed for its person.

This is defense in depth, not an isolation boundary: the runtime shares the
workstation user's OS identity, can potentially read Team Relay's own device or
approval credentials, and may leave a background process behind. Use only on a
controlled test machine until child-process identity and filesystem isolation
are implemented.

## Repository map

```text
cmd/team-relay             enrollment and local setup
cmd/team-relay-admin       bootstrap, admin rotation, invites, revocation, audit
cmd/team-relay-server      relay server
cmd/team-relay-agent       recipient runtime and approval loop
cmd/team-relay-mcp         requester MCP over stdio
internal/collaboration     directory, requests, approvals, artifacts, SSE
internal/runtime           Claude Code, Codex, and external adapters
internal/store             organization, member, device, invite, audit state
skills                     requester, recipient, and administrator guidance
```

## Documentation

- [Architecture mental model](docs/architecture.html)
- [Quickstart](docs/quickstart.md)
- [Administrator flow](docs/admin.md)
- [Runtime adapters and permissions](docs/runtime-adapters.md)
- [Deployment](docs/deployment.md)
- [Security model](docs/security-model.md)

## License

Apache-2.0. Claude, Anthropic, Codex, OpenAI, Redis, and Valkey are trademarks
of their respective owners. This project is not endorsed by those projects or
companies.
