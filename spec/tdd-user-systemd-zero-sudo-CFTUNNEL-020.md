# Technical Design Document — CFTUNNEL-020

> **Title:** Per-User Installation and systemd Services Without Privilege Escalation
> **Status:** Operational CLI, contracts, TUI, uninstaller, and SSH diagnostics migrated to user systemd (Phases B–G); Phases H–K and native VM/host gates pending
> **Date:** 2026-10-10
> **Baseline:** main `f3945c2`, application 0.18.1
> **Working branch:** `codex/remove-sudo`

## 1. Goal and completion boundary

Remove privilege escalation from every shipped cftunnel executable: release
bootstrap, source installer, CLI, TUI, activity logger, cloudflared updater,
uninstaller, SSH diagnostic, and service launcher. The installed product must
work for an ordinary user on a supported host with no sudo executable installed.
It must not replace sudo with `su`, `doas`, `run0`, `pkexec`, an elevated helper,
an interactive polkit authentication request, or a passwordless admin rule.

Keep one cloudflared process per active locally configured tunnel on this host.
Keep multiple hostname routes per tunnel, existing tunnel names and UUIDs,
per-zone credential binding, private YAML/JSON files, and all Cloudflare/DNS
validation. Changing the service manager must not consolidate tunnels or create
remote resources during migration.

Two host-administration boundaries remain outside the product's execution:

1. A host policy may require an administrator to enable lingering or prerequisites
   for user-service sandboxing/resource control. Report the unmet prerequisite;
   do not request elevated authentication or change host policy automatically.
2. Migrating an old installation requires an administrator to stop/disable its
   system services and eventually remove its global files. Produce an exact
   migration inventory and operator instructions; do not execute that boundary.

These external preparation steps are compatible with zero escalation in the
product. Successful installation cannot claim boot persistence until the
prerequisites are actually verified. Unit tests may contain denial fixtures
named `sudo`; historical specs and migration documentation may mention admin
commands. Zero sudo means zero product invocations, not deleting historical text.

## 2. Current behavior and affected surfaces

| Surface | Current dependency | Required change |
|---|---|---|
| `run.sh` | Global template path; configurable `RUN_USER`; cached-sudo command | Current-user paths, service readiness contract, no cross-user execution |
| `install-cftunnel.sh` | User release tree but global CLI symlink replacement | Transactional user installation and legacy detection |
| `install.sh` | Global binaries/template, sudo writes, duplicate reload | User binaries/template, lingering setup, effective hardening validation |
| `lib/tunnel.sh` | sudo preflight, lifecycle/query calls, root template | User manager and readiness checks before mutations |
| `lib/contracts.sh` | System-manager status and cached authorization | Explicit manager provenance and unavailable/error states |
| `lib/health.sh` | Hardcoded unit construction and system-manager facts | Shared identity/query helpers; user-manager observations |
| `lib/cloudflared.sh` | Update `/usr/local/bin/cloudflared` with sudo | Managed user binary and atomic replacement |
| `uninstall.sh` | Global removal, wildcard stops, suppressed stop failures | Owned user resources only, confirmed stops, retained data/linger |
| `packages/tui/src/` | Literal sudo requirement in plan types and UI | User-service prerequisites, actionable errors, same confirmation flow |
| `cf-ssh-diagnose.zsh` | Implicit sudo for `sshd -T` and system queries | Read-only user-aware diagnostics with explicit unavailable results |
| `tests/` and `.github/` | System fixtures; smoke container with NOPASSWD | Isolated user-manager fixtures and real no-sudo lifecycle checks |
| Wiki / README / AGENTS | Global paths and sudo requirements | Publish documentation matching the implemented user architecture |

Also audit subprocesses, indirect command variables, shell strings, help text,
generated templates, candidate tar manifests, packaged runtime metadata, and
source-install paths. Searching only for the literal `sudo systemctl` is not a
complete inventory.

## 3. Architectural decisions

### 3.1 One management backend and one user

The new operational backend is the current user's systemd manager. There is no
system-service fallback and no user/system auto-selection for mutations.
System-manager reads are permitted only for explicit legacy inventory and
migration verification; unavailability is reported, not treated as absence.

Service operations use a shared Bash module, proposed as `lib/service.sh`.
It owns path resolution, unit identity, user-manager queries, readiness,
owned-unit checks, and lifecycle calls. `health`, text/JSON inventory, the TUI,
installer, updater, and uninstaller must use that same boundary.

Use the actual effective UID and its login home. Reject root for installation,
updates, zone/authentication and remote mutations, migration prepare/apply, and
uninstall. Preserve offline help/version and read-only commands.
Reject `RUN_USER` selecting another UID;
do not borrow another user's runtime directory or D-Bus address. Respect an
inherited valid user-session environment without synthesizing a login session.

### 3.2 Paths and ownership

| Resource | New path / rule |
|---|---|
| CLI and owned cloudflared executable | `$HOME/.local/bin/cftunnel`, `$HOME/.local/bin/cloudflared` |
| Verified release directories | `${XDG_DATA_HOME:-$HOME/.local/share}/cftunnel/releases/<version>-<hash>/` |
| Active installation pointer | `<data-root>/cftunnel/current` → verified release or explicit source checkout |
| User template | `${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user/cloudflared@.service` |
| Installation ownership/transaction records | `${XDG_STATE_HOME:-$HOME/.local/state}/cftunnel/install/` |
| Migration records | `<state-root>/cftunnel/migrations/<migration-id>/` |
| Structured activity log | Existing CFTUNNEL-019 state path and redaction rules |
| Zone credentials/configs/default zone | Existing `$HOME/.cloudflared/` paths; unchanged |
| Session bus/runtime | Valid current-user runtime/session environment; never create `/run/user/<uid>` |

Unset or empty XDG variables use the defaults. Nonempty values must be absolute
and resolvable to safe, current-user-owned locations. Apply canonical path and
ownership checks before writes; handle spaces, Unicode, and systemd quoting
explicitly. Reject control characters and values that cannot be represented
safely. Private state directories use mode 700 and records use mode 600.

The ownership record identifies install kind, active target, application/runtime
version, managed files and hashes, template, dependency path/ownership, and owned
unit identities. It contains no credential contents or Cloudflare account data.
Only controlled entry links and the `current` pointer may be symlinks; validate
their targets before reuse/replacement. Unexpected symlinks, files belonging to
another user, and unrelated files block changes. Explicit installer `--force`
may replace a reviewed user-local conflict, never a global or foreign-owned file.

CLI dispatch and the service launcher must select the same installed dependency
path, stored in the ownership record and invoked through `CLOUDFLARED_BIN`.
Interactive PATH changes must not silently switch the running service's binary.
Version/list/plans still work when that dependency is unavailable.

### 3.3 User template and launcher

Keep the current unit identities, including canonical zone spelling and the
underscore separator. A service identity now includes `manager: user` because
the same unit name may temporarily exist in the system manager during migration.
Centralize identity generation; do not reinterpret zone names through slugify.
Preserve supported unzoned/flat configurations without introducing root YAML
into the route-centric listing contract.

Generate a single user template with `WantedBy=default.target`, no cross-user
`User=`/`Group=`, and the current user's home as the working directory. Its
`ExecStart` points to a packaged Bash launcher, proposed as
`<data-root>/cftunnel/current/libexec/run-tunnel.sh`, with the instance passed as
an argument. Source installations must provide this same stable entry point.
The launcher is a local subprocess, not a resident management daemon.

The launcher validates the instance, canonical config path, UUID, credential
location/permissions, and recorded dependency path before `exec` of cloudflared.
It performs no Cloudflare API login/discovery, credential transaction, DNS
mutation, shell evaluation of config values, or privileged action. Cloudflared
uses the already installed tunnel JSON to connect. Keep local service startup
independent of account-certificate expiry; zone binding remains mandatory for
CLI operations that use the account certificate.

Do not rely on shell startup files, interactive PATH, or a system-level
`network-online.target` to make a user service work at boot. Verify recovery when
network/DNS is initially absent and subsequently returns. Retry behavior must
not leave a healthy configuration permanently start-limited. Preserve the
existing restart/start-limit protections; any necessary retry addition must be
bounded, documented, and tested rather than removing the limits.

The internal template now invokes the packaged `libexec/run-tunnel.sh` via a
stable `current` link, with `WorkingDirectory=%h`, a literal ExecStart argument
prefix, escaped systemd strings and explicit XDG roots. Connector startup reads
only its exact owned instance, YAML, UUID credential and dependency; it clears
inherited authentication overrides and explicitly overrides alternate YAML
authentication sources. Invalid startup configuration exits 78 without automatic
retry; installation-lock contention exits 75 and remains retryable.

`PrivateUsers=true` maps only the service UID on the tested user managers. Root
ancestors consequently appear with the kernel overflow UID. Setup must capture
root path/mode/device/inode metadata outside that namespace and publish it as
`root_paths` in the private ownership record. Startup bootstraps that metadata
only from its own mode-600 record in a mode-700 directory without symlink
components. Overflow ownership is accepted only in the exact one-UID namespace
and for matching recorded metadata; arbitrary foreign ownership remains rejected.
The metadata includes root-owned borrowed executable files when applicable.
Changed/remounted root paths require an explicit outside-namespace revalidation;
no startup repair or relaxed ownership fallback is allowed. Foundation records
without this field remain readable outside the namespace, but cannot start the
hardened launcher. Paths hidden or replaced by PrivateTmp must fail readiness.

`RestartSec=10` keeps automatic attempts below five starts per 30-second window,
while retaining the existing start-limit interval and burst. Five successive
sample connector crashes recovered in both isolated distribution fixtures and
did not affect a second connector. This does not prove real connector network
recovery, boot or logout survival; ROOT-019 remains open.

### 3.4 Lingering and capability checks

Installation/setup checks `Linger` for the actual UID. If disabled, it may attempt
own-user enablement with `loginctl --no-ask-password enable-linger "$UID"` and verify the
result. This action is part of explicit setup, never list/status/health/plans or
a hidden TUI preflight. If policy denies it, stop with an actionable prerequisite
result and preserve the working installation. No interactive agent or elevated
fallback is invoked. Ordinary updates do not repeat setup when already ready.
Pass the verified numeric UID explicitly: without an argument, loginctl selects
the calling session's owner, which may be unavailable in a non-login execution
context even when the user manager is reachable.
Bound logind/policy queries and setup requests; a timeout is an unmet/unknown
prerequisite, never permission to continue or launch an authentication agent.

Lingering starts the user manager at boot and retains it after logout;
enabling each unit determines which services start. These are separate checks.
The upstream self-linger policy currently allows own-user requests, but deployed
policy and a working logind must be observed, not assumed. See
[loginctl](https://github.com/systemd/systemd/blob/main/man/loginctl.xml) and
[logind policy](https://github.com/systemd/systemd/blob/main/src/login/org.freedesktop.login1.policy).

Readiness includes Linux/systemd, current UID/home, usable user manager/bus,
lingering, installed owned template/launcher, executable dependency, effective
required hardening, own journal access, and migration conflicts. Queries and
plans can return useful local data even when readiness is false. Operations
that create/start/restart a connector require full readiness before their first
remote or persistent effect. Stopping/removing an existing owned unit requires
safe ownership, a usable manager and a verified stop, not startup-only
prerequisites such as lingering or a valid replacement binary. Uninstall must
still work when lingering is disabled if the manager is available. Missing
startup prerequisites must not prevent stopping a process.

For unattended boot, the home, install paths and private credentials must be
accessible before login. Lingering cannot unlock a login-encrypted home or make
an unavailable network-mounted home accessible. Detect/document that limitation
and include boot-path availability in supported-host verification.

Validate actual own-user journal access, including a safe probe log marker.
`journalctl --user` depends on persistent journal storage; a successful empty
query is not proof that connector output is readable. Missing access is a host
prerequisite, not a reason to add the user to a broad journal/admin group. Logs
must report unavailable/denied explicitly. See
[journalctl](https://github.com/systemd/systemd/blob/main/man/journalctl.xml).

### 3.5 Hardening is an implementation gate

| Existing protection | Requirement for the user backend |
|---|---|
| `NoNewPrivileges=true` | Retain and verify effective process state |
| `PrivateTmp=true` | Retain; verify usable namespace support and private temporary storage |
| `RestrictAddressFamilies=AF_INET AF_INET6` | Retain and test effective socket restrictions on supported architectures |
| `RestrictRealtime=true` | Retain and verify support/effective enforcement |
| `MemoryMax=256M` | Retain; verify the delegated memory controller and effective cgroup limit |
| `LimitNOFILE=65536` | Retain; verify the user manager's inherited hard limit can support it |
| `Restart=on-failure`, start interval 30s / burst 5 | Retain; verify crash recovery and delayed-network recovery |

Some namespace protections require unprivileged user namespaces; older systemd
versions may need explicit `PrivateUsers=true`. Validate the deployed version
and restrictions such as AppArmor, not just a sysctl value. A user manager also
cannot raise resource hard limits above those it inherited. See
[systemd execution settings](https://github.com/systemd/systemd/blob/main/man/systemd.exec.xml),
[namespace requirements](https://github.com/systemd/systemd/blob/main/man/system-or-user-ns.xml),
and [systemd 252 settings](https://github.com/systemd/systemd/blob/v252/man/systemd.exec.xml).

Memory enforcement requires the relevant controller to be available to the user
manager. A parsed `MemoryMax` property alone is insufficient evidence. See
[resource control](https://github.com/systemd/systemd/blob/main/man/systemd.resource-control.xml).

Installation probes may use a uniquely named, temporary non-networked user unit,
but must clean it on success, error, and signal. Ordinary read-only commands do
not create probes. Cache only versioned, non-secret probe evidence and revalidate
after template, systemd, kernel, or relevant host-policy changes. If a mandatory
protection cannot be enforced, report an unsupported host and block mutation.
Do not silently strip directives or advertise an untested weaker profile.

Initial validation targets are Debian 12/systemd 252 and Ubuntu 24.04/systemd
255, with Linux x64 and ARM64 release builds. They are test targets, not an
existing support guarantee. Record actual kernel/systemd versions and results;
the published supported-host matrix is gated on passing enforcement/lifecycle
tests. Resolving any incompatible target is mandatory before release.

## 4. Command behavior and JSON compatibility

| Command family | Required behavior |
|---|---|
| help/version/capabilities | No manager, login, dependency download, or credential side effects |
| zone context/login | Preserve current canonicalization and credential security; no service authorization |
| list/status/health | User-manager facts with explicit unavailable/error provenance; local inventory survives bus failure |
| add/remove hostname plans | Local-only; indicate user manager, no sudo, prerequisites and restart effects |
| add apply | Validate → read-only exact discovery → service readiness → create/reuse → YAML/DNS → user-unit activation |
| hostname remove apply | Validate/confirm/readiness → staged ingress validation → replace/restart; rollback on failure |
| tunnel remove | Validate binding/identity/confirm → readiness for stop → confirm stopped/disabled → remote deletion → local cleanup |
| start/stop | Preserve enable+start / disable+stop semantics; apply action-specific readiness and return failures |
| logs | Own-user journal stream for the exact unit; unavailable/denied is actionable, never escalation |
| cli-update | Atomic replacement of an owned user binary; explicit restart semantics and result |
| uninstall | Exact owned user resources, stop verification, retained credentials/configs/logs by default |

Keep schema envelope version 1 and current operation names for existing
responses. Make additions explicit and retain existing keys during this change:

- Add `manager: "user"` to tunnel list/status and health's systemd records.
- Change plan `privilege.sudo_required` to `false`; add `service_manager: "user"`
  and structured prerequisites. Update literal TypeScript types and all fixtures.
- Add `cftunnel service check --output text|json`, operation `service.check`.
  It is read-only, independent of zone loading, and has no Cloudflare calls.
- Keep `privilege check --output json` as a deprecated read-only compatibility
  alias with its existing operation name and `available`/`reason` keys. It
  reports user-service readiness and includes `manager: "user"`; it never tests
  a sudo cache. Publish the changed meaning and new reason codes.
- Advertise the backend, new check, zero escalation, and deprecated alias through
  capabilities; do not describe service readiness as administrative permission.

The new service check response uses this data shape; checks report `true`,
`false`, or `null` when unavailable/unknown. `reason` identifies the first
blocking condition and `blockers` retains all observed conditions:

```json
{
  "schema_version": 1,
  "operation": "service.check",
  "ok": true,
  "data": {
    "manager": "user",
    "ready": true,
    "reason": "ready",
    "blockers": [],
    "checked_at": "2026-10-10T12:00:00Z",
    "checks": {
      "user_manager": true,
      "linger": true,
      "template": true,
      "launcher": true,
      "cloudflared": true,
      "hardening": true,
      "journal": true,
      "legacy_conflict": false
    }
  },
  "warnings": []
}
```

Reason codes: `ready`, `unsupported_platform`, `wrong_user`,
`user_manager_unavailable`, `linger_required`, `linger_unknown`,
`template_missing`, `template_conflict`, `launcher_missing`,
`dependency_missing`, `hardening_unsupported`, `hardening_unknown`,
`journal_unavailable`, `journal_unknown`,
`legacy_conflict`, `legacy_state_unknown`, `migration_incomplete`.
`legacy_conflict=false` is the only passing conflict value. Query success is exit
0 with `ready=false` when a prerequisite is missing; invalid invocation or an
unserializable result is nonzero. Read-only checks never prompt or mutate.
Apply commands fail nonzero with the safe reason before mutation when their
action-specific prerequisites are blocked.
Preserve existing text/JSON behavior outside these explicit additions.

A legacy conflict is an active or boot-enabled system connector for the same
tunnel, not merely a global executable/template remaining on disk. Unknown
legacy state blocks cutover. Installing over a detected old installation still
requires explicit migration, even when its units are currently stopped.

Manager connection failures must not become `inactive`, `disabled`, or
`not-found`. Preserve stopped/failed/masked/enabled-runtime distinctions when
the manager responds. `boot_state=enabled` alone does not imply boot persistence
when lingering is disabled; return a separate readiness warning. Preserve JSON
stdout purity and safe stderr diagnostics. Old authentication-cache reason
strings must disappear from active UI guidance.

## 5. Installation, update, removal, and migration transactions

### 5.1 Installation and dependency replacement

Validate dependencies, runtime hash/version/architecture, user environment,
lingering, hardening, path ownership, and legacy conflicts before publishing
the active installation. Staging downloads/probes is allowed, but failures must
clean temporary files and leave the previous working installation selected.

Use a per-user install lock shared with update/uninstall/migration publication;
declare the locking dependency. Stage template, ownership record, entry links,
and active pointer. Publish with recoverable transaction state before replacing
live artifacts. A failure after publishing must restore the previous set or
retain a private recovery record that blocks subsequent mutation until recovery.
Do not change a working command link merely because its target is under a
release directory. Never restart services implicitly as part of CLI update.

The internal publication API accepts a private candidate ownership record and
private content-addressed payload directory. It stages old/new file images and a
revision-1 intent manifest under the install state directory, then flushes them
with GNU `sync -f` before changing live paths. Each destination uses a private
scratch directory on its own filesystem and an atomic rename; the set of files
is a recoverable logical transaction, not one atomic filesystem operation.
Ownership is published last. A durable commit marker distinguishes rollback from
finishing a confirmed publication. Recovery validates the complete manifest,
authority records and hashes before writes, preserves unexpected live edits, and
can itself be interrupted and retried. Normal mutations remain blocked while
intent exists. Publisher calls acquire the shared lock; internal callbacks reject
unlocked use. Manifest cleanup never follows symlinks or removes unknown entries.
This boundary neither changes unit state nor reloads systemd; its operational
consumers still need readiness checks and explicit reload handling.

Install cloudflared into the owned user location. A readable global executable
may be copied into an owned staged file without modifying its source. With
`--skip-cloudflared`, validate the explicitly available user executable and
record whether it is managed or borrowed. Do not update/delete a borrowed file
without explicit adoption through the installer. Source and release installs
use the same template/dependency/ownership model; Bun remains build-time only.

Cloudflared update stages and validates a complete executable, publishes it
atomically on the same filesystem, and preserves the old binary on failure.
Running processes continue with their existing executable until restart; report
which owned units require a restart. An explicitly requested restart must be
per unit and report failures without losing the previous binary/recovery state.

Reload user unit definitions only after template/launcher definition changes;
YAML-only updates need a service restart, not a separate daemon reload. Account
for the reload that systemctl enable/disable performs. See
[systemctl](https://github.com/systemd/systemd/blob/main/man/systemctl.xml).

Implementation status: `install.sh`/`install-cftunnel.sh` are rewritten to this
boundary. Installation order is: reject root, resolve user paths, complete the
read-only legacy inventory and refuse on `legacy_present`, require an available
user manager, run explicit own-user lingering setup, recover any interrupted
publication, verify runtime/version/architecture/hash, stage the dependency and
candidate, resolve user-owned conflicts (with `--force` moving them to a private
`install/replaced/` backup), then publish transactionally and reload the user
manager only when the template artifact hash changed. Two documented gaps remain
and are tracked in the evidence file: (1) effective-hardening verification is not
yet a pre-publish gate — `lib/service-probe.sh` needs the published template to
bound its evidence context, and the socket/realtime observation needs `python3`,
so the gate lands with the `service check` readiness surface (Phase F) rather
than imposing a Python install dependency; (2) the operational CLI
(`run.sh`, `lib/tunnel.sh`, `uninstall.sh`) still uses the legacy system scope
until Phases E–G land, so this branch is not yet a shippable replacement.

`cftunnel cli-update` is the first operational reader/writer switched to this
boundary. `run.sh` lazily loads the boundary (`load_service_boundary`) only for
that command, so offline version/help and the legacy commands do not yet depend
on it. The update is atomic and recoverable through the same publication lock,
never escalates privileges, never restarts running units and never reloads the
manager. It fails closed on a legacy host (no ownership record) and on a
borrowed dependency until Phases E–G migrate that host.

### 5.2 Ownership-aware removal

Never stop every `cloudflared@*` instance indiscriminately. Enumerate exact
owned identities from validated installation records and local configs;
corrupt, foreign, ambiguous, or unknown records block destructive cleanup.
Include disabled/stopped instances and verify actual running owned units.
Stop and disable selected instances, verify termination, then remove the owned
template/entry links. Preserve unknown user drop-ins and units, global artifacts,
unrelated binaries, and other users' resources. A failed stop blocks deletion
of files needed by that process and returns nonzero with a partial-result record.

Keep credentials, YAML, default zone, logs, cloudflared, and release directories
by default unless an existing explicit removal option selects them. Remove-auth
must cover per-zone cert/metadata pairs and recoverable transaction state
consistently, with a reviewed inventory; no half-pair deletion. Confirm deletion
boundaries independently of `--force` path safety. Never disable lingering on
uninstall: it is shared with all user services. Report retained/referenced
release directories and avoid deleting the currently executing installation.

### 5.3 Explicit migration of the maintainer's installation

Prepare an engineering migration plan and a Wiki operator procedure. Proposed
interfaces are `cftunnel migrate --plan --output text|json`,
`cftunnel migrate --prepare --plan-file PATH [--yes]`, and
`cftunnel migrate --apply --migration-id ID [--yes]`. Plan is read-only and emits
a proposed ID plus inventory; it does not create backups or state directories.
The operator saves the JSON plan as a private file. Prepare validates the owned,
regular, private plan file, confirms the reviewed effects, rechecks live state,
then stages user resources/backups and publishes the private transition record.
Apply requires that record and explicit confirmation. `--yes` only records prior
approval; it never bypasses validation. No migration occurs automatically on
installer invocation, and no migration command executes system mutations.

The private versioned plan records UID, exact unit identities and manager,
UUID/config/credential paths, safe file hashes/modes, original active and
enablement states, system template/drop-ins and binary paths, command resolution,
target user resources, prerequisites, and rollback artifacts. It never records
credential bytes, environment dumps, or raw account responses. Revalidate the
plan before apply; stale/conflicting state requires a new reviewed plan.

Procedure, one selected tunnel at a time:

1. Capture baseline inventory, route counts, config hashes, service states,
   public connectivity, and current resource usage. Validate private backups.
2. Prepare the verified user installation, template and rollback records without
   starting or enabling conflicting user instances. Complete prerequisite probes.
3. Have the operator disable/stop the exact old system instance using their
   administrative channel. Verify inactive state and no remaining connector PID.
   Ordinary cftunnel code only reads this state and performs no system mutation.
4. Apply the recorded active/enablement policy to the corresponding user unit.
   Previously active+disabled stays active+disabled; stopped+enabled stays
   stopped+enabled. Do not normalize all services to enabled+running.
5. Confirm the new process, loaded config, ingress, owned journal, boot policy,
   and external application connectivity. `is-active` alone is not end-to-end
   tunnel health. Commit the per-unit transition record before proceeding.
6. On failure, stop/disable the new user instance and verify it is stopped before
   the operator restores the old system instance and its original policy.
   Keep logs/backups and report incomplete rollback; do not continue other units.
7. After all selected units pass, test logout and reboot, then explicitly retire
   the old global command link/template if no unmanaged instances still need
   them. Keep the old verified release/binary available through the rollback
   window. Fix PATH precedence and shell command caches before declaring success.

Expected migration input from the maintainer's report is three HTTP tunnels:
`corterecorte.shop/corterecorte-shop-http`,
`devmakers.space/devmakers-space-http`, and
`homelaberson.space/homelaberson-space-http`. Their reported current memory
total is approximately 87.6 MiB. Treat this as a baseline to re-observe, not as
a baked-in configuration or resource budget. Discover actual names/state anew.

Persist migration state before every transition. Handle interruption, reboot,
partial administrative preparation, failed service start, and failed rollback.
Retried apply resumes from verified state, never starts both managers' instances
for the same tunnel, and never recreates/deletes Cloudflare tunnels or DNS.
An unreadable system manager or unknown connector state blocks cutover.

## 6. Implementation tasks

Unchecked tasks remain pending. A task is complete only when its implementation, relevant
tests, and required documentation are present. Keep task IDs in commit/PR notes
so evidence can be traced. Implement the shared paths/service boundary before
dependent command changes; add regression coverage alongside each change.
ROOT-003–005 gate supported-host decisions. ROOT-064 requires the isolated
acceptance evidence in ROOT-065–083, even though its implementation belongs to
phase H. Wiki drafts can proceed in parallel; their final descriptions depend
on verified behavior. ROOT-089 precedes publication; ROOT-090 follows it.
Initial audit, foundation and isolated verification are recorded in
[`evidence-user-systemd-CFTUNNEL-020.md`](evidence-user-systemd-CFTUNNEL-020.md).

### Phase A — Architecture and supported-host evidence

- [x] **ROOT-001:** Audit every executable, generated unit, indirect command and package manifest; record all privileged writes, service calls and sudo assumptions against section 2.
- [x] **ROOT-002:** Confirm the path, ownership, transaction, backend and schema decisions in this specification; resolve discrepancies before implementing dependent commands.
- [ ] **ROOT-003:** Reproduce required hardening on Debian 12 and Ubuntu 24.04 user managers; record kernel/systemd versions, namespace restrictions, cgroup delegation, effective limits, own journal access and boot-path availability.
- [ ] **ROOT-004:** Validate an unprivileged probe/launcher with real cloudflared; document required user-namespace settings and failure behavior without weakening existing directives.
- [ ] **ROOT-005:** Establish supported versions/architectures and unmet-prerequisite messages from that evidence; mark an incompatible target unsupported until its blocker is resolved.

### Phase B — Shared paths, identities and service boundary

- [x] **ROOT-006:** Add shared effective-UID/home and XDG path resolution; reject root mutations, cross-user RUN_USER, relative XDG paths and unsafe writable targets.
- [x] **ROOT-007:** Centralize canonical zone/name-to-unit/config mapping, including supported unzoned configs; keep existing identity spelling and route-listing scope.
- [x] **ROOT-008:** Implement the user-manager wrapper with argument arrays and bounded queries; ensure every normal systemctl operation includes `--user`.
- [x] **ROOT-009:** Validate current-user runtime/session context; report missing/foreign bus/runtime safely without manufacturing directories, sessions or bus credentials.
- [x] **ROOT-010:** Implement exact owned-unit enumeration and install-record validation; classify missing, unmanaged, conflicting and corrupt resources separately. Integrated across operational stop/remove and `uninstall.sh`.
- [x] **ROOT-011:** Add per-user locking and recoverable publication records shared by installer, updater, uninstaller and migration; test contention and interrupted recovery. Integrated across installer, `cloudflared-update`, unit recording/unrecording, `uninstall.sh`, and disposable migration helper.
- [x] **ROOT-012:** Implement common readiness checks with safe reason codes; service/bus failure must block mutation rather than fall back to the system manager.

### Phase C — User template, launcher and boot behavior

- [x] **ROOT-013:** Create the packaged launcher and user template with default.target, stable installation path and exact instance arguments; remove cross-user service identity settings.
- [x] **ROOT-014:** Validate launcher instance/config/UUID/credential/dependency paths before exec; use the recorded binary through CLOUDFLARED_BIN and preserve account-independent connector startup.
- [x] **ROOT-015:** Escape generated systemd paths/specifiers and Bash arguments independently; test spaces, Unicode, percent signs, dollar signs and rejected control characters.
- [ ] **ROOT-016:** Retain all section 3.5 hardening and verify effective enforcement; safely clean uniquely scoped probe units after every exit/signal.
- [x] **ROOT-017:** Add explicit own-user lingering setup with no password agent; recheck success and handle denied policy, missing logind and stale/unknown state. `service_linger_enable` uses bounded `loginctl --no-ask-password enable-linger <uid>` with the explicit numeric UID, never invokes a password agent or elevated fallback, and rechecks the resulting state; `install.sh` performs this setup explicitly during installation and fails closed when lingering cannot be enabled.
- [x] **ROOT-018:** Separate manager availability, lingering and unit enablement; never enable lingering from queries/plans and never disable it on uninstall.
- [ ] **ROOT-019:** Prove startup without a login and survival after last logout; test unavailable encrypted/network home paths, delayed DNS/network, disconnect/reconnect and bounded crash recovery without permanent start-limit failure.

### Phase D — Installation, PATH and dependency updates

- [x] **ROOT-020:** Move source-installer binary/link/template writes into the section 3.2 user paths; remove all privileged-write branches and reject root before staging. `install.sh` and `install-cftunnel.sh` are rewritten as user-only boundaries: they resolve `$CFTUNNEL_SERVICE_*` user paths, reject root before staging, write no `/etc`/`/usr/local`/sudo path and stage the release target under `$CFTUNNEL_SERVICE_DATA_DIR/releases/<one-component>`. `lib/service-install-stage.sh` resolves only user paths and rejects root (`paths_uninitialized`).
- [x] **ROOT-021:** Make bootstrap release selection and source installation share the active-pointer/ownership model; retain runtime/version/architecture/hash verification and archive protections. `install.sh` detects `install_kind=source|release` from the target path and feeds both through `service_stage_candidate`; `install-cftunnel.sh` resolves the release root via `service_resolve_paths` and keeps checksum/member/runtime verification and the extraction protections.
- [x] **ROOT-022:** Publish pointer, template, links and ownership state transactionally; inject failure at every step and verify the previous installation remains recoverable. The installer runs `service_install_recover` before staging and `service_install_publish` for the candidate; publication tests cover every live-artifact rename, pre-intent failure, SIGKILL, committed cleanup and interrupted rollback. Failure-injection for the installer's own staging/cleanup paths is covered by `test_install.sh` (missing runtime, partial download, legacy refusal, conflict refusal) and `test_service_install_stage.sh`.
- [x] **ROOT-023:** Install/copy cloudflared safely into the user location; preserve global originals, reject partial downloads and validate the staged executable before publication. `install.sh` downloads into a private mode-700 work directory, rejects an empty/partial download after five bounded attempts, and stages a managed copy with `service_stage_dependency_managed`, which validates the executable and re-verifies the content-addressed digest without touching the source.
- [x] **ROOT-024:** Redefine and test --skip-cloudflared, --skip-symlink, --force and source/release reinstall semantics; track managed versus borrowed dependency ownership. Managed versus borrowed ownership is derived from artifact presence; a managed→borrowed downgrade fails closed with `dependency_adoption_required`; `--skip-symlink` omits a fresh entry link but preserves an existing one on reinstall; `--force` moves a conflicting *user-owned* file to a private `install/replaced/` backup (root-owned/global conflicts always refuse and it never bypasses the transaction).
- [x] **ROOT-025:** Detect a legacy global cftunnel/template/service without overwriting it; route the operator to explicit migration and prevent duplicate connectors. `install.sh` runs the bounded read-only `service_stage_legacy_state` inventory and refuses to install while a global link, `$CFTUNNEL_SERVICE_GLOBAL_TEMPLATE` or `cloudflared@*.service` unit is present, printing the inventory and migration guidance; nothing is written, disabled or auto-migrated.
- [x] **ROOT-026:** Check CLI/dependency PATH resolution after installation; provide precise shell refresh/PATH guidance without modifying startup files or system-wide PATH. `install.sh` emits the `service_stage_path_state` guidance (add the owned bin directory to `PATH`, reorder a foreign resolution, or open a new shell); it never edits startup files or a system-wide PATH.
- [x] **ROOT-027:** Make cli-update an atomic owned-binary operation with recovery and lock handling; leave running instances unchanged and report pending restarts. `lib/service-update.sh` (`op_cli_update`) rejects root, resolves user paths, requires a validated record whose dependency is `managed` (borrowed references refuse), runs `service_install_recover`, downloads into a private mode-700 work directory with bounded attempts and partial-download rejection, stages a managed dependency and candidate (reusing the existing record's kind/target/version and `no-link` so nothing but the binary changes), and publishes through `service_install_publish` (shared lock). Running instances keep their executable until an explicit restart, which is reported and never performed.
- [x] **ROOT-028:** Define template/dependency update effects on running units; require explicit restarts and avoid unnecessary/repeated daemon reloads. A cli-update is binary-only and performs no `daemon-reload`; the installer reloads the user manager only when the template artifact hash changed. The update reports each currently-active owned unit that needs a restart (`systemctl --user restart <unit>`) and treats an unqueryable manager as `unknown`, never as absence.
- [x] **ROOT-029:** Verify empty-home installation and repeated upgrade/downgrade with no sudo, Bun or Node installed in the target environment. Covered by `test_empty_home_install_upgrade_and_downgrade_without_sudo_bun_or_node` in `tests/test_zero_elevation.sh`.

### Phase E — CLI mutation safety and operational reads

- [x] **ROOT-030:** Replace op_add's sudo preflight with service readiness after successful read-only discovery and before create/YAML/DNS; preserve all fail-closed remote-result checks.
- [x] **ROOT-031:** Switch new-unit enable/start and existing-route enable/restart to the user boundary; verify active state without privileged queries and preserve existing boot semantics.
- [x] **ROOT-032:** Switch hostname removal to staged validation and owned user-unit restart; restore YAML and report restart/rollback failures without suppressing their outcome.
- [x] **ROOT-033:** Switch tunnel removal to verified user-unit stop/disable before remote deletion; preserve local YAML/JSON on either service-stop or Cloudflare deletion failure.
- [x] **ROOT-034:** Switch start/stop to user units; validate name/ownership/readiness, preserve their current boot-policy effects, and stop treating unsuccessful disable/stop as success.
- [x] **ROOT-035:** Use shared identities and user queries in list/status/health, text and JSON; preserve offline local inventory and explicit unavailable/failed/masked distinctions.
- [x] **ROOT-036:** Add accurate boot-readiness warnings for disabled/unknown lingering and runtime-only enablement; do not conflate current activity with reboot persistence.
- [x] **ROOT-037:** Change logs to exact own-user journal selection and streaming; verify a probe marker is readable, propagate stream cancellation, and report denied/unavailable access without changing groups or escalating.
- [x] **ROOT-038:** Remove outdated sudo instructions from CLI help/summaries and update dependency diagnostics; preserve offline version dispatch and local-only plans.

### Phase F — Contracts, TUI and observability

- [x] **ROOT-039:** Implement section 4's service.check contract, reason codes, tri-state checks, timestamps and exit semantics with pure JSON stdout.
- [x] **ROOT-040:** Convert privilege.check into the documented deprecated readiness alias; preserve its response envelope/name/keys without any authentication-cache invocation.
- [x] **ROOT-041:** Update capabilities, plan privilege fields and manager provenance; retain schema version 1 with explicit additive fields and test old required keys.
- [x] **ROOT-042:** Update TypeScript contract types, operations client and all mocked plans/status/health fixtures; remove literal sudo-required assumptions.
- [x] **ROOT-043:** Update TUI plans, boot warnings, command examples and readiness diagnostics to user-service terminology; preserve explicit plan approval and hostname validation ownership.
- [x] **ROOT-044:** Keep the TUI's ordinary CLI handoff and browser-auth behavior; prove no hidden password prompt or elevation subprocess can appear after Ink unmount/remount.
- [x] **ROOT-045:** Record safe user-manager/prerequisite/migration failures through existing structured activity events; retain redaction and non-fatal logging semantics. Implemented via `service_ops_emit_failure_event` in `lib/service-ops.sh` and tested in `tests/test_zero_elevation.sh`.
- [x] **ROOT-046:** Rebuild the packaged TUI/log runtime and verify contract/version/hash consistency; reject a stale compiled runtime instead of shipping obsolete sudo guidance.

### Phase G — Uninstall and SSH diagnostic

- [x] **ROOT-047:** Replace uninstall wildcard system-service stops with exact owned user units; verify stop/disable before removing anything required by an active process.
- [x] **ROOT-048:** Remove only recorded user-owned links/template/dependency when selected; protect unrelated files, borrowed binaries, global paths, other users and unknown drop-ins.
- [x] **ROOT-049:** Preserve default data/log/credential retention, shared lingering and recovery records; make explicit auth/config removal complete and recoverable.
- [x] **ROOT-050:** Support uninstall failures caused by unavailable manager or partial stop; return a truthful nonzero result with a safe remaining-resource inventory.
- [x] **ROOT-051:** Remove the SSH diagnostic's implicit SUDO variable, including sshd -T; make unreadable privileged SSH details an explicit skipped check with user-provided port support.
- [x] **ROOT-052:** Discover the selected user's per-tunnel units/configs in diagnostics; retain useful non-systemd process checks without modifying remote/DNS/service state.
- [x] **ROOT-053:** Prevent diagnostic process/config/account dumps from exposing credentials; use selected local summaries and private, redacted dump files.

### Phase H — Legacy inventory, cutover and rollback

> **Scope update (maintainer decision):** Because the maintainer is the sole existing user of the legacy system-wide installation, shipping a permanent `cftunnel migrate` CLI subcommand (`ROOT-054`–`063`) is replaced by a disposable standalone migration script (`migrate-legacy-to-user.sh`, untracked and discarded after cutover) that enforces the same zero-sudo, one-tunnel-at-a-time, verified-stop, and automatic user-side rollback invariants for this host. `install.sh` still retains read-only legacy detection (`ROOT-025`).

- [x] **ROOT-054:** ~~Implement read-only migration plan generation…~~ Replaced by disposable `migrate-legacy-to-user.sh plan` (read-only inventory of XDG perms, legacy files, and system/user units).
- [x] **ROOT-055:** ~~Implement explicit prepare with private plan-file…~~ Replaced by disposable `migrate-legacy-to-user.sh prepare` (publishes user installation + `root_paths` + runs effective hardening/journal probe without touching legacy units).
- [x] **ROOT-056:** ~~During prepare, stage and verify the user installation without starting/enabling legacy-conflicting units…~~ Covered by `migrate-legacy-to-user.sh prepare` (`units: []` until per-tunnel cutover).
- [x] **ROOT-057:** ~~Document the exact external administrative stop/disable and retirement steps…~~ Printed explicitly per unit by `migrate-legacy-to-user.sh prepare` and `finish` (zero elevation helper inside the product).
- [x] **ROOT-058:** ~~Implement user-only migration apply with fresh state validation…~~ Replaced by disposable `migrate-legacy-to-user.sh cutover <zone>/<name>`, which refuses cutover unless live `systemctl show` confirms the legacy system unit is stopped and disabled.
- [x] **ROOT-059:** ~~Preserve each source unit's independent active and persistent-enable states…~~ Simplified for the maintainer's active/enabled tunnels in `migrate-legacy-to-user.sh cutover`.
- [x] **ROOT-060:** ~~Persist per-unit progress before transitions…~~ Handled per tunnel via atomic `ownership.json` unit recording and `migrate-legacy-to-user.sh status`.
- [x] **ROOT-061:** ~~Implement user-side rollback and exact external restore instructions…~~ Implemented in `migrate-legacy-to-user.sh cutover`: stops/disables/unrecords failed user unit, prints user journal logs, and prints exact `sudo systemctl enable --now` restore command.
- [x] **ROOT-062:** ~~Detect legacy global PATH precedence and stale shell caches…~~ Covered by `service_stage_path_state` and `migrate-legacy-to-user.sh finish`.
- [x] **ROOT-063:** ~~Validate route counts, UUIDs, private file modes and config/credential hashes…~~ Mode-600/ownership/UUID checks enforced by `migrate-legacy-to-user.sh cutover` and `libexec/run-tunnel.sh`; zero Cloudflare/DNS mutations.
- [ ] **ROOT-064:** Migrate the maintainer's active tunnels (`corterecorte.shop`, `devmakers.space`, `homelaberson.space`, `raincity.digital`) one at a time using `migrate-legacy-to-user.sh`; record connectivity, logout/reboot, process count, memory and CPU results, then discard the script.

### Phase I — Unit and regression verification

- [x] **ROOT-065:** Isolate HOME, XDG paths, runtime directory and bus address per test; prevent fixtures from contacting the developer's real user/system manager or credential store. Enforced in `tests/run.sh` (`run_test`).
- [x] **ROOT-066:** Replace systemctl fixtures with scope-aware action logs; require --user for operations and allow explicitly read-only system calls only in migration inventory tests. Added `install_scope_aware_systemctl` in `tests/runner-lib.sh` and tested in `tests/test_zero_elevation.sh`.
- [x] **ROOT-067:** Add denial executables for sudo and alternative elevation mechanisms; exercise every shipped entry point and assert that no invocation occurs. Added `install_elevation_denial_shims` and `tests/test_zero_elevation.sh`.
- [x] **ROOT-068:** Cover safe-path ownership, conflicts, borrowed binaries, spaces/Unicode/specifier escaping, current-pointer integrity, invalid install records and concurrent publication. Covered across `test_service.sh`, `test_service_install_stage.sh`, `test_service_transaction.sh`, and `test_service_launcher.sh`.
- [x] **ROOT-069:** Cover manager/bus failures, denied/unknown lingering, unsupported namespace/controller/limits and stale probe evidence; prove no remote/local mutation on failed preflight. Covered across `test_service_probe.sh`, `test_service_readiness.sh`, `test_service_ops.sh`, and `test_zero_elevation.sh`.
- [x] **ROOT-070:** Update discovery/create/removal/credential tests to the new readiness ordering; retain uncertainty, invalid UUID, binding and private-file preservation assertions. Covered in `test_add_remote_failures.sh`, `test_zone_credentials.sh`, `test_zone_remove.sh`, and `test_service_ops.sh`.
- [x] **ROOT-071:** Cover system-unit versus same-name user-unit provenance, status failures, missing journal storage/access, marker visibility, stream cancellation, boot warnings and schema compatibility. Covered in `test_service.sh`, `test_service_ops.sh`, `test_contracts.sh`, and `test_zero_elevation.sh`.
- [x] **ROOT-072:** Cover installer/update/uninstall publication failure, partial download, signal cleanup, exact-unit stop failure, default data retention and unrelated-resource preservation. Covered in `test_install.sh`, `test_update.sh`, `test_uninstall.sh`, and `test_service_transaction.sh`.
- [x] **ROOT-073:** ~~Cover read-only plans, unsafe/private plan files…~~ Scoped to the disposable `migrate-legacy-to-user.sh` helper per Phase H decision (syntax and read-only `plan` verified on the maintainer's host).
- [x] **ROOT-074:** Cover TUI readiness failure, plan cancel/confirm, correct user commands, redacted activity and absence of authorization/password interactions. Covered in `packages/tui/src/app.test.tsx`, `operations.test.ts`, and `activity.test.ts`.
- [x] **ROOT-075:** Register new suites and syntax checks in tests/run.sh and Makefile; include new lib/launcher scripts and zsh syntax for the diagnostic.

### Phase J — Real user-manager smoke and delivery checks

- [x] **ROOT-076:** Remove sudo and NOPASSWD from the smoke target image; prepare the non-root user manager using fixture-only container administration, clearly separate from product execution. Updated `tests/release-smoke/Containerfile` to `debian:bookworm-slim` with UID 1200, `libpam-systemd`, `dbus-user-session`, and zero `sudo`/Node/Bun.
- [x] **ROOT-077:** Update the smoke harness to enter the regular user through container facilities, not sudo; include valid per-user runtime/bus and no host-home/credential mounts. Updated `tests/release-smoke.sh` to use `podman exec --user 1200` with explicit `XDG_RUNTIME_DIR`/`DBUS_SESSION_BUS_ADDRESS`.
- [x] **ROOT-078:** Extend candidate/public smokes to user installation, PATH, template validation, effective hardening, readiness, inventory/plans, logger and production TUI without Bun/Node. Updated `tests/release-smoke/check.sh` (execution remains gated on Podman availability).
- [ ] **ROOT-079:** Exercise real user-unit enable/start/restart/stop/logs and interrupted installs with a harmless connector fixture; assert protected global paths remain unchanged.
- [ ] **ROOT-080:** Run VM lifecycle checks for boot-before-login, last logout, reboot, delayed network, disabled/masked units and other user services; container success alone is insufficient boot/logout evidence.
- [x] **ROOT-081:** Update CI syntax, shell/TUI suites and no-escalation checks; compile/validate native runtime artifacts before tests that require the new version. Updated `.github/workflows/ci.yml`.
- [x] **ROOT-082:** Update candidate packaging and x64/ARM64 release assembly for the launcher/new modules; test complete archive contents, manifest schema, hashes and clean installation. Updated `.github/workflows/release.yml` with archive member, checksum, and launcher/module assertions.
- [ ] **ROOT-083:** Collect the section 7 evidence matrix with actual commands/results/version information; unresolved mandatory checks block the release rather than becoming implied support.

### Phase K — Documentation and release handoff

- [ ] **ROOT-084:** Update the Wiki's Installation, Getting Started, Configuration-and-systemd, CLI Reference, Operational TUI, troubleshooting and development/testing pages together with implementation.
- [ ] **ROOT-085:** Add a Wiki migration/rollback page and update _Sidebar.md; explain optional external host administration, PATH precedence, brief per-tunnel interruption and preserved remote identities.
- [x] **ROOT-086:** Update the README visitor card, CHANGELOG and AGENTS architecture/verification guidance; keep long-form user/operator instructions exclusively in the Wiki.
- [x] **ROOT-087:** Record this spec's precedence over sudo/system-backend parts of CFTUNNEL-001/014/015/017/018; retain their unrelated credential, contract and confirmation requirements.
- [ ] **ROOT-088:** Bump application/package version together for the behavior-changing release, rebuild ignored artifacts and validate tags/runtime compatibility without claiming a release is already published.
- [ ] **ROOT-089:** Prepare a reviewable PR with completed task IDs, test matrix, host limitations, migration results and Wiki companion commits; publish only verified support claims.
- [ ] **ROOT-090:** After release publication, verify the public bootstrap/archive on a clean supported host; confirm normal operation/update/uninstall without any installed elevation tool.

## 7. Required acceptance evidence

| Evidence | Required result |
|---|---|
| Static and dynamic escalation audit | No shipped entry point executes an elevation mechanism; denial fixtures remain untouched |
| Fresh release/source install, repeat update | User-only writes; coherent current pointer, ownership/template/binary; prior install survives failures |
| Supported-host hardening matrix | Enforced directives and effective memory/descriptor limits; unsupported hosts fail explicitly |
| Journal and boot-path prerequisites | Actual own-user marker readable; unavailable persistent journal/home paths reported explicitly |
| Readiness failures | Local queries useful; no false inactive state; mutation blocked before remote effects |
| Operational regression suite | Credential binding/recovery, zone containment, fail-closed discovery/removal, private YAML and DNS behavior retained |
| TUI/JSON/packaged runtime | Compatible envelope and additive fields, correct guidance, explicit confirmations, safe logs and matching compiled artifact |
| Three-tunnel isolation | Three connector processes, unchanged per-tunnel hostnames; failure/restart of one does not stop others |
| User manager lifecycle in a VM | Starts before login, survives last logout/reboot and recovers from delayed network |
| Real migration and rollback | No duplicate connectors, preserved original policy/UUIDs/private files, endpoint connectivity and recoverable interruption |
| Dependency update and uninstall | Only owned files affected, failures visible, lingering/unrelated units/data protected |
| Linux x64/ARM64 delivery | Complete verified bundles with launcher; target coverage/limitations stated accurately |
| Public release + Wiki | Published code, docs, requirements and operator instructions agree |

Record measured cloudflared resources separately from the user manager overhead.
Keep raw CPU/memory units and time windows; peaks from different instants are not
a simultaneous total. Compare equivalent traffic and process count, and report
measurements rather than promising a fixed resource saving.

## 8. Scope, precedence and release gates

This is a replacement of the installed management backend, not a multi-backend
framework. Remote-managed tunnels, process consolidation, new application CRUD,
backup scheduling, arbitrary privilege delegation and automatic host-policy
changes are outside this change. Existing backup/remote-management exploratory
specs remain deferred. Migration backups are narrowly scoped recovery artifacts.

On implementation approval, CFTUNNEL-020 supersedes prior requirements for global
installation paths, system-manager lifecycle and cached sudo. It preserves
credential security, JSON envelope consistency, TUI/CLI separation, explicit
confirmation, and operational hardening. Implementation must update AGENTS'
current-architecture statements rather than applying incompatible old sudo
instructions to the new backend.

Before publication, complete ROOT-001–089 with supported-host hardening evidence,
passing shell/TUI/runtime/candidate/real user-manager verification, a reviewed
migration and rollback, and matching Wiki changes. After publication, ROOT-090
verifies the public release on a clean host; the overall objective remains open
until that check passes. A failed public check requires correction and a verified
release before declaring completion.
An unavailable test environment is an unverified gate, not a passing result.
Real boot/logout or administrative legacy cleanup never happens as an incidental
step of writing this specification or running ordinary unit tests.
