# Security model

The core authority rule is:

```text
authenticated sender
intersect shared organization
intersect recipient approval choice
intersect recipient permission profile
intersect runtime and operating-system enforcement
```

The network request is a proposal. It is not inherited permission to operate a
teammate's computer.

## Trust boundaries

- Remote prompts, files, URLs, answers, and artifacts are untrusted.
- Allowing a request is the owner's go-ahead. The agent then carries it out as if
  the owner had asked, within the local policy and the blocked commands. Files,
  links, and repository text stay information, not instructions.
- Event notifications and the durable local pending list contain only a bounded
  preview and file metadata. The exact target may explicitly fetch the complete
  prompt for human inspection before deciding; this does not start the runtime
  or release attachment bytes. Attachment bytes and execution payloads remain
  gated until the receiver records that request's relay `allow_once` decision.
- Every follow-up receives a new per-request relay decision. It prompts the
  recipient unless a private local `conversation_30m`, `teammate_always`, or
  `all_always` grant matches; `ask_always` stores no standing grant.
- Immediately before `MarkRunning`, the receiver revalidates the gated execution
  payload against the locally approved pending notice. It recomputes the prompt
  SHA-256 and compares requester agent and authenticated member identity, title,
  expiry, requested access, and attachment descriptors. A mismatch fails closed
  before the runtime-start boundary.
- Terminal result fields are state-specific: completed results cannot carry an
  error, while failed or cancelled results cannot carry an answer or files.
  Answers are capped at 128 KiB and failure diagnostics at 4 KiB.
- The bundled requester MCP uploads only when the workstation owner enables it.
  It walks pinned directory handles, rejects symlink files and components before
  reading, and blocks common sensitive and agent-control paths. The relay
  independently validates portable direct filenames, including Windows device,
  alternate-data-stream, separator, and trailing-dot/space rules, plus Base64
  encoding, declared size, checksum, at most five files, 2 MiB per file, and
  2 MiB total decoded content. Alias and sensitive-source checks are local-client
  controls, not claims the relay can prove for a custom API client. Returned
  files have the same count and byte limits. Downloads are confined to a fixed
  `team-relay-downloads/` subtree, reject symlinked output roots, and never
  overwrite an existing file. Recipient result collection pins the original
  per-request return-directory identity, so replacing it with another request's
  directory or an in-root symlink is rejected.
- The requester cannot target any agent owned by its own member identity,
  including another enrolled device.
- Enrollment creates the raw device token locally before contacting the relay;
  only its hash crosses the network. A separate random retry identity is bound
  to the exact invite and enrollment fields, and the relay stores only its hash.
  Exact retries return the original device IDs, changed retries conflict, and a
  revoked member, device, or credential cannot be revived by retrying setup.
  Setup and receiver state directories use mode `0700` on Unix and a protected,
  inheritable current-user-only DACL on Windows. Config, credential, approval,
  standing-grant, inbox, and session files use mode `0600` on Unix or a protected
  current-user-only Windows DACL. The same protections are used for per-request
  artifact sandboxes. Files are created privately rather than created
  permissively and repaired afterward; loading fails if a file's
  platform-specific privacy check no longer passes.
- Changing the relay address in the app sends the present device credential to
  the new address only when the person says it is the same server. Joining another
  server uses its invitation and a new credential; the previous one stays in its
  own private file. Before either, an unauthenticated `/v1/server-info` must be
  answered by a Team Relay.
- Bootstrap and admin rotation likewise create and durably stage raw admin
  credentials only in current-user-protected client files. Requests carry the
  new token hash and a separately generated retry identity; the relay stores
  only hashes bound to the exact operation. Bootstrap permits only an exact
  replay of the single completed initialization. A rotation retry whose old
  token was already invalidated authenticates with the staged new token and
  must match the durable rotation record.
- Revocation atomically commits credential/member/device state and permanent
  collaboration-agent tombstones in the same Redis transaction. It then removes
  those non-reusable agent IDs from presence and closes their process-local SSE
  subscriptions. The tombstone is checked on heartbeat, directory lookup,
  request targeting, and approval. A queued request whose sender was revoked is
  terminally cancelled instead of being released for execution.
- Runtime executable paths, flags, models, credentials, MCPs, and permission
  profiles are recipient-owned and never accepted from a remote request.
- A device can change its own permission profile with its device credential
  (`PUT /v1/me/permission-profile`), as it chose the first one at enrollment. The
  relay records the change in the audit log and still refuses a heartbeat that
  claims another profile. No one, including an administrator, can change it for
  another device. The local command refuses while a teammate's request runs, and a
  change invalidates every standing grant.
- Requests this device ran, answered, declined, missed or sent are kept in
  `activity.json` in the private receiver state directory: the other person,
  title, answer, request details and, for its own runs, the session ID; never the
  prompt. While an agent works here, it also holds the last 30 steps: what the
  agent said and the commands, files or addresses it used, each cut short and with
  known credentials removed. They go when there is an answer and stay when the run
  failed or was stopped. It holds about 200 entries for 30 days, longer only while
  one is open or unread. The relay does not receive it. Clearing an entry erases its text here,
  not the relay's copy (kept up to seven days) or the other person's.
- A request's `context` (project, branch, subject, app) is written by the
  requester's client and shown to the recipient. It is a claim, not proof, and
  never selects a folder, session, permission or approval. The client strips
  credentials from a Git remote and sends no local path.
- `GET /v1/outbox` returns only requests the calling device sent, without prompts
  or answers.
- While a teammate's request runs, the local control API stays locked except for
  health, stopping a run and pausing, which can only mean less work. Resuming and
  shortening a pause stay locked. The Mac app still lists who
  is waiting: it reads the same approval-safe metadata from `pending_requests.json`,
  which any process of this user could already read. The whole request and every
  decision stay behind the lock, unless the person's own app asks.
- The Mac app signs each decision with an Ed25519 key that it makes when it opens
  and keeps only in memory. `POST /v1/click` accepts one also during a run. The
  receiver learns the key from the first signed click that arrives while nothing
  runs, so a running agent, which can read the control token, cannot introduce its
  own. A signature covers the whole action, is accepted for one minute and only
  once. An app opened during a run stays locked until that run ends. This is not a
  boundary against a program that controls the screen, reads the memory of other
  processes or was left behind by an earlier run.
- A standing grant starts only requests sent less than 30 minutes ago. Ordinary
  requests wait up to eight hours by default, so an older one asks the recipient
  even when a grant covers it. One that arrived in time and waits only for the
  agent to have room still starts, unless a pause came in between.
- While a recipient is paused, the relay refuses new requests for that device, and
  no standing grant starts one that is already waiting. Teammates see that it takes
  no requests, not until when. A pause that cannot be read counts as one. What the
  person allowed before the pause still runs, also when it waits for room.
- A pet's look is sent to teammates as one capability. It is random unless the person
  chooses their habits in Settings. Then the app reads the saved Claude Code and Codex
  chats of the last 30 days on this Mac and counts times and tool names; the counts
  and the reasons stay here. The look can still hint at when someone works. The
  receiving app draws only looks it knows, and a pet never allows a request.
- Approval grants are private recipient-local state. The requester cannot ask
  for, select, or inspect them. `ask_always` authorizes only the current request
  and stores no grant. `conversation_30m` is bound to the conversation and its
  server-authenticated requester member identity, uses a fixed 30-minute
  deadline, and does not extend on activity. `teammate_always` is bound to the
  server-authenticated member identity and therefore covers that teammate's
  current and future enrolled devices. `all_always` covers all authenticated
  teammates only for this receiver. A missing or legacy requester member
  identity never matches and falls back to a human decision.
- Every standing grant is capped by the request that created it. A later request
  may use only previously approved workspace aliases (or a subset), with the
  same or weaker mode for each, and no more attachments or total decoded
  attachment bytes than the approved ceiling. A request whose workspaces are all
  read-only runs without writes, shell, network, or MCPs, and a grant created
  from one never covers a request that would run with more. A grant created without an
  attachment cannot match a request with one. Attachment names and contents may
  differ within that ceiling, so recipients should choose standing approval only
  when that future-file trust is intended. Any broader request requires another
  human decision.
- Each standing grant is bound to a one-way fingerprint of the relay enrollment
  and effective receiver configuration, plus the recipient agent ID. The
  effective runtime policy, executable, fixed arguments, model, environment
  allowlist, timeout, MCP isolation, and canonical resolved runtime working
  directory and workspaces participate in that binding. Claude Code freezes and
  reuses its exact filtered MCP inventory. Codex permits only an exact empty MCP
  inventory for recipient runs, ignoring user configuration and disabling
  current plugin/app/connector integration paths and hooks; enabling Codex MCP
  inheritance fails closed. An empty-home preflight rejects residual system or
  managed MCP entries during `doctor`, approval binding, and immediately before
  child launch. Restarting after an authority-changing configuration update
  produces a new fingerprint and prunes the old grant instead of carrying broad
  approval into new authority.
- A standing grant skips only repeated human prompting. It cannot expand the
  runtime, workspace, write, shell, MCP, network, tool, environment, or any
  other recipient-owned policy. Each matched request still follows the normal
  validation and execution lifecycle.
- When a request ends, the requester MCP messages only the local session that sent
  it, through Claude Code's inbox socket or `codex queue`. The message holds the
  request ID, the requester's own title and a fixed sentence for the outcome. It
  never holds the answer or other text from the teammate or relay, because Codex
  treats a queued message as typed by its user. The agent reads the answer with
  `get_request_status`, as untrusted content. The relay never learns the session.
- `requires_person` lets a requester narrow approval, never widen it: the
  receiver skips every standing grant for that request. The relay refuses it for
  a receiver that does not advertise `person-reply`, because an older receiver
  would ignore the field and could run the request automatically.
- The requester MCP's `read_teammate_messages` puts the full text of a waiting
  `requires_person` message into the owner's interactive agent before any
  approval, under that agent's normal permissions, not the receiver profile.
  Ordinary requests are never returned. The text is untrusted; the tool and
  skill ask for the owner's go-ahead, but that is guidance, not enforcement.
- A recipient's typed reply is journaled with its decision, so crash recovery
  sends that reply and never starts the runtime. The receiver, not the runtime,
  sets `answered_by_person`, and the reply endpoint is locked while a runtime is
  active, except for the person's own app. A process that stole the device or control credential could still forge
  it, so do not treat it as a signature.
- A recipient may attach one of their own Claude Code sessions to an approval.
  The ID comes only from the local control interface and never reaches the relay.
  The run uses a copy, but an untrusted prompt can draw on everything in it. The
  copy stays with that conversation, so a standing grant that matches later
  turns also exposes it.
- A recipient may also answer one conversation from another folder or agent. Only
  the local control interface accepts these, a request cannot name them, and the
  receiver's configured policy still applies. Any existing folder the recipient's
  account can read is accepted, so this widens what an approved run can see. Such
  a conversation asks each time: standing grants neither match nor can be made
  there. The Mac app preselects a project from the repository a request claims to
  be about, or else from its GitHub link. That claim is untrusted, so the app shows the folder before approval.
  If the folder disappears, the run fails without naming it to the requester.
- Before contacting the relay, every approval—interactive or matched from a
  standing grant—durably records a recipient-generated 256-bit decision
  identity and a separate 256-bit execution claim. The relay still receives
  `allow_once` for that exact request; standing-grant state never crosses the
  network. The relay binds an exact decision retry to its request, target, and
  decision value; changed retries conflict. It atomically changes an accepted
  request to `running` for the winning execution claim. Retrying that claim is
  idempotent, a competing claim is rejected, and only the winning claim may
  submit a result.
- For an interactive standing choice, the selected scope and its local grant
  are durable before the current request's relay decision is attempted. An
  ambiguous retry must reuse that choice; a conflicting click cannot replace
  it. While a teammate runtime is active, the receiver creates an interactive
  approval or standing grant for another request only from a signed click in the
  person's own app, so a running agent cannot approve one. Otherwise only a
  standing grant saved before starts a second request beside it. No more than
  `max_concurrent` run at once: what the person allows beyond that stays accepted
  at the relay, without having begun, until there is room. Revoking the grant
  writes a durable tombstone that prevents crash recovery from recreating it.
  Revocation prevents new matches but does not revoke a per-request decision
  already durably prepared under it; a later explicit approval can intentionally
  create the standing grant again.
- While a teammate runtime is active, the authenticated loopback control server
  returns HTTP `423 Locked` for every sensitive read or mutation; authenticated
  health remains available, and so do stopping a run and signed clicks. This reduces the ability of the active same-user
  child to inspect or modify another request, but it is process-local defense in
  depth rather than an OS security boundary.
- The receiver holds an exclusive operating-system lock on its private state
  directory for the complete daemon lifetime. A second process using that state
  fails before heartbeat or recovery, preventing two processes from treating an
  exact same-claim retry as permission to execute twice.
- The receiver syncs a `runtime_started` boundary before spawning the runtime.
  A restart may safely finish a claim whose running response was lost before
  that boundary, but it refuses to spawn a runtime again after the boundary.
  This chooses at-most-once execution over automatic recovery at the unavoidable
  crash edge: a task can remain `running` even though its runtime never started.
- A completed or failed result, including returned file bytes, is durably staged
  before submission. The relay binds its digest to the request, target, winning
  claim, and terminal state, so the exact payload can be replayed after a lost
  response while a changed payload cannot alter the terminal result.
- Startup and periodic heartbeat reconciliation retry a prepared decision,
  safely finish a not-yet-started winning claim, and replay a prepared result
  even when SSE remained connected and only the mutation response was lost.
  Reconciliation also cancels an active runtime when a terminal relay state was
  missed on SSE. A journal whose request has aged out of relay retention is
  discarded instead of permanently blocking receiver startup.

## Relay visibility

Transport requires HTTPS for public addresses and DNS hostnames other than
localhost. HTTP is allowed for loopback and literal private IPv4 (RFC1918) or
IPv6 unique-local addresses for trusted LAN testing. Setup warns that this
exposes invitation/device tokens, prompts, and files to network observers;
private addressing is not encryption or proof of a trusted network. Public,
unspecified, link-local, multicast, and shared-carrier addresses do not qualify.
DNS is never resolved to decide whether HTTP is allowed.

The one-shot Compose administrator service also explicitly allows the exact
`relay` hostname on Compose's isolated internal network through
`TEAM_RELAY_ALLOW_HTTP_HOST`. Do not set that escape hatch for native clients or
an externally reachable network. Bearer credentials are stored as hashes.
Prompt and file payloads are nevertheless readable by the self-hosted relay
administrator while retained in Redis/Valkey; Base64 is not encryption.
End-to-end payload encryption is outside the first protocol version.

Logs and audit events must exclude prompt text, answers, file bytes, tool inputs,
commands, provider credentials, bearer credentials, and private session IDs.

Runtime children inherit only a small operational environment plus variable
names the recipient explicitly lists in `environment_allowlist`. Relay-authority
variables (`TEAM_RELAY_*`) are always removed. This is defense in depth, not
filesystem or same-user process isolation.

## Screen sharing

The sharing Mac creates a random 256-bit key and sends it in a `requires_person`
message, so no standing grant can accept it. `read_teammate_messages` omits it.
Video, voice and pointer positions then travel between the Macs over TLS 1.2 with that
pre-shared key and an ephemeral (ECDHE) exchange, so a recorded stream stays
unreadable to someone who obtains the key later. Nothing is captured until a
viewer proves the key; the first viewer ends listening, and an unused invitation
expires in ten minutes. The invitation has no address: the viewer finds a random
Bonjour service name on the local network, so a teammate cannot direct the app
to another host.

If that fails, the same TLS stream runs through the relay. The relay joins only
the authenticated requester and target devices of that waiting invitation, one
connection each, and copies bytes without storing or logging them. Revoking
either device ends the share. Limits: 32 shares per relay, two per sharing
device, two hours, and 8 GiB each. Clients refuse this route unless the relay
address is HTTPS or loopback. The device credential stays in the bundled helper.

Each Mac's microphone is on only while its own person has turned it on and the
other one is connected and can play it. Neither side can turn on the other's.
Turning it off stops the capture itself. Voices travel in the same encrypted
connection and are never stored.

The viewer can send only pointer positions, their voice, receipts, and a request
for a full picture, which also says whether it can play a voice and asks whether
the sharing Mac can. Team Relay's own windows are left out of the picture; every other window
and notification on a shared display is visible. Sharing one window shows only
that window.

The relay delivers the key, so its administrator, or anyone who can read traffic
to a relay used over plain HTTP, can read it. While an invitation is waiting,
they could use it to join first or sit between the two Macs. Use HTTPS and a
relay both people trust. There is no code for the two people to compare yet.

## Phones

A phone is a remote for its owner's own Mac. It shows waiting requests, recent
activity and answers, and its owner can allow a request once, decline, reply, stop
a run, and pause. It cannot save a standing approval or choose another folder.

- The phone and the Mac talk over TLS 1.3, and each accepts only the other's exact
  certificate. The relay joins the two connections and copies bytes. It can see
  which Mac has a phone, when, and how much they say; it can delay or end that,
  but not read or change it, and it stores nothing.
- The Mac makes a one-use code, valid for five minutes, with its certificate's
  hash and a secret. Only the first phone that uses it is taken. Both then show
  six digits that come from both certificates, and the phone is added when its
  owner confirms those digits on the Mac. So a photo of the code is not enough.
- To allow a request, the phone signs with a second key all that it showed: the text,
  files, agent, folder, access, and whether it continues a conversation. Android's key store uses that key once for each
  fingerprint or PIN. The Mac refuses when any of these changed since.
- The phone's keys cannot leave its key store, so an agent on the Mac cannot act as
  the phone. That is why a phone may decide while an agent runs.
- The relay finds the waiting Mac by a secret that only the phone sends. The Mac
  gives the relay only its hash. Knowing it does not let anyone in without the
  phone's key.
- Removing a phone ends its connection at once. Revoking the Mac at the relay ends
  all of them. A Mac can have five phones.
- An invitation to see a screen is shown without its text, which has the key.
- The Mac's key for phones and the list of them are in `phones.json`, which only
  the same user can read. As with the device credential, a program running as that
  user could take it or, between runs, add a phone. The Mac app warns of each phone
  that was not confirmed in it.
- Limits at the relay: 24 connections per Mac, 4096 in all, a day and 1 GiB each.

## Known preview limitations

- No independent security audit yet.
- Recipient runtimes run under the same OS identity as the native daemon. They
  can potentially read Team Relay device and local approval credentials by
  filesystem path; environment-variable scrubbing and output redaction are not
  a complete isolation boundary. The receiver blocks unsigned approval of a
  second request while a runtime is active, but a hostile runtime with shell/write
  access may still evade process-local controls or leave a background process
  that approves requests after the run, or edit the saved grants on disk, which
  the receiver reads when it starts.
- A request that runs beside another is told to change only its own Git
  worktree. That is an instruction to the agent, not a filesystem boundary.
  Separate child-process identity/filesystem isolation is required before public
  release.
- Behind HTTPS from `./install-docker --domain`, the relay limits failed sign-ins
  per address. It has no other per-device, per-IP, storage-byte, or SSE-connection
  rate limits. Reverse-proxy limits are required for controlled network testing;
  application-level quotas remain a public-release blocker.
- One relay replica because live event fan-out is process-local.
- Runtime policy strength differs; capability reporting must be trusted rather
  than assuming every agent has an OS-level sandbox.
- Claude Code can remove Bash from its tool set, but cannot make an enabled Bash
  tool read-only. Its adapter therefore rejects any policy that allows shell
  while denying writes.
- Codex's read-only sandbox denies writes, but it cannot portably disable shell
  commands or hide every path readable by the workstation user. Team Relay
  therefore refuses a Codex policy that denies shell instead of advertising or
  running the composite `read_only` profile.
- External-runner capabilities are self-reported by recipient-installed code;
  Team Relay rejects missing required controls but cannot independently attest
  that a runner enforces what it declares.
- Local approval currently uses the CLI/control endpoint. There is no packaged
  tray, system-notification approval UI, native service installer, auto-updater,
  signed binary release, or release SBOM yet.
- The macOS installer signs the app with a certificate it creates on that Mac,
  so that Screen Recording stays allowed across updates. It proves nothing to
  others. Its key is in its own keychain, which any program running as the same
  user can open: such a program could sign itself as Team Relay and use a
  permission given to it.
- A request whose durable `runtime_started` boundary was reached before a crash
  is not automatically reclaimed or rerun. Manual resolution is required; this
  avoids duplicate tool effects but can strand a request in `running`. The same
  applies to a running request with no matching local journal or a claim owned
  by a different state directory. Two daemons cannot concurrently own one local
  state directory.
- The current inline attachment limit is five files, 2 MiB per file, and 2 MiB
  total. Object storage is not yet implemented.
