# CFTUNNEL-020 — Audit and initial implementation evidence

Date: 2026-10-10. Baseline: `f3945c2`, application 0.18.1.
This is an engineering record, not installation or migration instructions.
The installed/operational backend has not been switched. No production tunnel,
credential, DNS record, host unit, global binary or host lingering was modified.

## Audit inventory — ROOT-001

The audit covered tracked shell/Zsh entry points, every `lib/` module, runtime
TypeScript subprocesses/types/UI, package/build manifests, CI/release workflows,
generated unit bodies, release archive assembly, and current test fixtures.
Ignored compiled runtime behavior must be rebuilt from the audited source when
the contract changes; it is not a separate source of permission to escalate.

| Surface | Privilege or scope dependency | Implementation tasks |
|---|---|---|
| `run.sh` startup | RUN_USER selects the login home; root template hardcoded; current privilege command dispatch bypasses zone loading | ROOT-006, 020, 038–041 |
| `lib/tunnel.sh` plans | Both plans declare sudo_required=true; existing identity uses the canonical domain, not its slug | ROOT-007, 041–043 |
| `lib/tunnel.sh` hostname removal | sudo authentication precedes replace/restart; restart rollback suppresses its own failure | ROOT-032 |
| `lib/tunnel.sh` add | sudo cache check before remote create; global enable/restart/reload/active/status; output recommends sudo journalctl | ROOT-030–031, 037–038 |
| `lib/tunnel.sh` remove/start/stop/logs | Authentication plus system-manager lifecycle/journal; failed disable/stop is suppressed; removal can continue after unsuccessful service stop | ROOT-033–034, 037 |
| `lib/contracts.sh` | System is-active/is-failed/is-enabled can confuse failed manager connection with inactivity; privilege.check invokes sudo -n -v | ROOT-035, 039–041 |
| `lib/health.sh` | Constructs unit names separately and uses those system-manager helpers | ROOT-007, 035–036 |
| `install.sh` | Global dependency installation, duplicated root/non-root unit generation with embedded shell, global CLI replacement, sudo tee/install/rm/ln/reload; SUDO_USER affects template identity | ROOT-013–028 |
| `install-cftunnel.sh` | Own release tree but fixed HOME layout and global CLI link; automatically adds force when old global link targets its release tree | ROOT-020–026 |
| `lib/cloudflared.sh` updater | Updates /usr/local/bin via sudo mv/chmod; temporary download is not an owned atomic same-filesystem transaction; dependency discovery depends on interactive PATH | ROOT-023–028 |
| `uninstall.sh` | Global files and cloudflared@* wildcard stops; ignored stop failures; global cloudflared removal paths | ROOT-047–050 |
| `cf-ssh-diagnose.zsh` | SUDO variable indirectly prefixes sshd/systemctl/journalctl; assumes standalone cloudflared.service; full process/config diagnostic output can expose sensitive arguments | ROOT-051–053 |
| TUI source and bundled runtime | Two literal true privilege types; UI sudo guidance; Bun.spawn delegates plans/read queries and confirmed mutations to the CLI, without directly controlling systemd | ROOT-042–046 |
| Activity logger | Existing per-user XDG state/redaction; CLI exit trap starts the logger subprocess. No independent elevation or systemd owner | ROOT-045–046, 068, 074 |
| `lib/common.sh`, `dns.sh`, `zone.sh`, `tui-runtime.sh` | No independent elevation/backend. Preserve validators, binding/recovery, DNS fallback, version and runtime verification while changing consumers | ROOT-006–007, 014, 021, 030, 065, 070 |
| `packages/tui/scripts/build-runtime.sh`, package manifest | Build-time Bun; compiled CLI/log/TUI runtime and manifest must match the application version/target/hash | ROOT-046, 081–082, 088 |
| CI/release workflows | Shell/TUI validation and archive manifests; adding libexec needs explicit packaging; new modules under lib are included by the existing directory packaging | ROOT-081–082 |
| Existing tests and release smoke | System-scoped mocks; smoke image installs sudo and a NOPASSWD rule, then uses sudo to enter the fixture user and manage services | ROOT-065–083 |
| README, Wiki, CHANGELOG, AGENTS, earlier specs | Global paths/sudo rules must change alongside operational behavior; preserve historical engineering records with explicit precedence | ROOT-084–089 |

Discovery used both literal searches (`sudo`, `SUDO`, global paths, manager/journal
commands) and inspection of wrappers, interpolated shell commands, generated
templates, subprocess argument arrays and package contents. A literal-string
audit alone would miss the SSH wrapper, packaged UI and generated launcher.

Two compatibility findings are preserved by the foundation:

- Real identities retain dots in canonical domains. The old "zone-slug" wording
  is inaccurate for generated unit identities and must not drive renaming.
- The existing template can use a flat `<zone>_<name>.yml` when the zoned config
  is absent. Lookup preserves that fallback and zoned-file precedence; an
  unsafe existing primary file blocks lookup. Inventory stays route-centric
  and does not start listing root YAML.

## Shared foundation — ROOT-006–009, 035, 068–071

`lib/service.sh` is deliberately not sourced by operational `run.sh` yet.
It is ready for the subsequent installer/launcher/ownership integration:

- Passive loading: no path discovery, manager call, authentication or write.
- Effective UID/login-home and absolute XDG resolution. Reject cross-user
  selection, unsafe ownership, writable ancestors, control characters, traversal
  and symlinks in base/derived service directories. Clear stale context on error.
- Explicit zone/name identity and local config mapping, including legacy flat
  files. Existing configs require own ownership, mode 600 and safe parents.
- Current-user runtime ownership/mode, real socket and inherited address checks.
  No creation of runtime directories or borrowing a foreign/TCP/fallback bus.
- Bounded systemctl --user queries with no password agent and a kill deadline.
  Invalid units are rejected before runtime/subprocess access.
- Snapshots preserve manager provenance, activity, boot policy and absence.
  Unreachable/timed-out manager is unavailable; malformed output is unknown.
  Neither becomes an inactive/disabled/not-found result.

ROOT-009's shared runtime validation is implemented and covered. ROOT-006–008
remain incomplete until all operational consumers use the new boundary and
mutation ownership checks are implemented. No zero-sudo runtime claim is made.

## Isolated hardening evidence — ROOT-003–005

Reproduction harness: `tests/user-systemd/run.sh`; fixture provisioning:
`tests/user-systemd/Containerfile`; behavior checks: `probe.sh` and
`verify-sandbox.py`. Provisioning runs as container root; probes run as UID 1200.
No sudo, doas, pkexec, run0, Bun or Node is installed in these new fixtures.
Only test scripts, the shared service module and a copied public cloudflared executable are mounted; no
host home, Cloudflare credentials or production configs are mounted.

Commands executed:

```sh
bash tests/user-systemd/run.sh debian12 --cloudflared /usr/local/bin/cloudflared
bash tests/user-systemd/run.sh ubuntu2404 --cloudflared /usr/local/bin/cloudflared --prepare-linger
```

| Observed environment | Debian fixture | Ubuntu fixture |
|---|---|---|
| Distribution | Debian 12 | Ubuntu 24.04.5 LTS |
| systemd | 252.39-1~deb12u2 | 255.4-1ubuntu8.17 |
| Shared host kernel / architecture | 6.12.86+deb13-amd64 / x64 | Same |
| cloudflared | 2026.9.3 | Same copied binary |
| Ordinary-user own lingering request | Passed with explicit UID and no password | Blocked by fixture policy-daemon startup; preparation done explicitly by fixture administrator |
| Actual shared service boundary | Own runtime/bus validated; missing cloudflared user unit classified as not-found | Passed |
| NoNewPrivileges | Effective NoNewPrivs=1 | Passed |
| PrivateTmp + PrivateUsers | Marker invisible outside unit | Passed |
| Address families | AF_INET/AF_INET6 allowed without connecting; AF_UNIX denied | Passed |
| Realtime | Unit retains restriction; ordinary process SCHED_FIFO request denied | Passed |
| File descriptor limit | Effective soft/hard 65536 | Passed |
| MemoryMax | cgroup memory.max=268435456 and allocation terminated as oom-kill | Passed |
| Journal | Exact own-unit marker readable | Passed |
| Restart/start-limit properties | on-failure, interval 30s, burst 5 retained | Passed; recovery timing not yet tested |
| Real cloudflared under required sandbox | Version reporting and local ingress validation passed | Passed |

Memory allocation verification sets MemorySwapMax=0 and Restart=no only on its
short-lived test unit; this makes the memory limit observable without retrying
OOMs. These are fixture overrides, not additions to the installed template.
No remote tunnel/account/DNS command ran. Temporary exact units are stopped and
cleared on exit; the harness stops/removes its own disposable container.

Prerequisite failures observed and resolved only in disposable fixtures:

1. Old release-smoke image lacked libpam-systemd, so the user manager could not
   initialize a valid runtime environment. The new image includes it.
2. A private user-manager socket can let ordinary systemctl queries work while
   the user session bus is absent. Waiting/streaming operations then fail. The
   new fixture includes dbus-user-session; runtime validation requires its bus.
3. loginctl without an explicit UID selected session ownership and failed in a
   podman-exec context. The specification now requires the verified numeric UID.
4. Ubuntu's policy service requested CAP_SYS_ADMIN and exited 217/USER under the
   rootless container's capability boundary. No capability or product protection
   was weakened. Its self-linger failure remains recorded; the successful Ubuntu
   sandbox run explicitly pre-enabled lingering through fixture administration.

These containers share the Debian 13 host kernel. They do not prove native
Ubuntu kernel/AppArmor support, ARM64 behavior, boot-before-login, encrypted-home
availability, last logout, network recovery, live connector health, migration or
production rollout. ROOT-003–005 are partial evidence, not completed release
gates or a published support guarantee. VM/native checks remain mandatory.

## Verification and next dependency

The new shell tests cover passive loading, safe/XDG paths, canonical identities,
legacy precedence and unsafe fallbacks, runtime/socket/address validation,
query scope/deadlines, and missing/failed/masked/runtime-enabled/unavailable states.
They are registered in the normal suite and the Makefile syntax phase.
The full shell suite passed **173 checks, 0 failures**, including **31 new
service tests**. Shell syntax and the Python probe's syntax were validated;
both isolated hardening runs passed with the limitations recorded above.
Unix socket/ownership tests need a normal test environment; the Codex sandbox
blocks socket creation and remaps root-owned ancestors to an unmapped UID.

Next: installation ownership/transaction records, the shared mutation boundary,
and the actual user template/launcher. Operational switches, contract/TUI/Wiki
changes and legacy cutover follow those dependencies. Keep the existing backend
until those pieces are coherent; this foundation does not alter live services.

## Installation ownership and lock foundation

`lib/service-install.sh` is a passive internal module, not yet connected to the
operational installer or CLI. Revision 1 ownership records contain the numeric
UID, source/release target, application/runtime versions, template, dependency
path and managed/borrowed ownership, artifact hashes or exact controlled link
values, and exact user-manager unit/config pairs. Unknown fields, multiple JSON
documents, duplicate artifacts/units, noncanonical identities, mismatched zone
configs, global publication paths, public records, hard links and symlink records
fail closed. Records are private mode 600. Borrowed system binaries can be
referenced read-only; their paths never enter the publisher's allowlist.

Artifact inspection distinguishes missing, owned and conflicting files; absence
of an ownership record is a separate `missing_record` failure. File changes,
group/other write permission, foreign ownership and unexpected symlinks prevent
an artifact from being classified as owned. Enumeration reads exact recorded
units, with no wildcard service discovery and no service or credential effects.
This is structural authority validation, not proof of a usable installation:
manifest verification, effective unit/drop-in ownership, readiness and inventory
reconciliation still need integration before destructive operations are enabled.

The shared mutation wrapper uses nonblocking `flock`, a private install directory
and mode-600 single-link lock file. It verifies the opened descriptor's inode,
releases locks on callback failure/exit, rejects concurrent mutation, and blocks
normal callbacks when a pending transaction exists. `flock` and Linux `/proc`
are explicit dependencies of this boundary. Recovery/publication is not yet
implemented: ROOT-010 and ROOT-011 remain unchecked until complete integration,
interruption recovery and failure injection are verified. No installer, updater,
uninstaller or migration has been switched to this wrapper yet.

Verification for this increment: **189 shell checks passed, 0 failures**,
including 15 additional ownership/locking regressions and syntax validation of
the new module. Concurrent callbacks, lock release after failure, pending
recovery guards, borrowed system dependency boundaries, duplicate inventories,
multiple JSON documents, cross-zone configs, global artifact rejection, private
record permissions, symlink rejection and externally changed artifacts are
covered. Production services and installed files were not modified.

## Recoverable publication foundation

`lib/service-transaction.sh` adds a shared-lock publication/recovery API. Its
input is a validated private ownership record plus private payloads named by
SHA-256. It refuses existing unowned artifacts, changed owned artifacts,
ownership drops and borrowed dependency publication. Previous files retain their
recorded mode on rollback; newly published binaries use 755, templates and state
use 600, private stage/scratch directories use 700. Controlled links retain their
exact recorded targets. Backups and the intent manifest are flushed with GNU
`sync -f` before any live replacement. Destination-local scratch directories
allow atomic per-file renames when XDG roots use different filesystems; actual
cross-filesystem integration is still a verification gate.

Intent enumerates exact previous/next images, hashes and paths, with the ownership
record published last. Recovery validates all authority/images before writing,
accepts only previous/next live images, and preserves an unexpected external edit
with pending state intact. Interrupted unconfirmed publication restores the old
set. A flushed commit marker selects the new set and finishes cleanup instead.
Interrupted rollback is retryable. Retirement validates directory contents and
never follows transaction/scratch symlinks or recursively removes unknown state.
Failure before publishing intent leaves live artifacts unchanged; a failed or
corrupt recovery blocks ordinary mutations through the existing lock guard.
Process failure cannot be handled solely with a trap: durable state survives
SIGKILL. Normal failures/signals additionally attempt immediate recovery.

Eighteen isolated regression functions cover fresh installation and
update with spaces/Unicode/percent/dollar paths, mode preservation, borrowed dependency references, unowned/external
conflicts, payload damage, failure before intent, failure and SIGKILL at every
live rename, initial-install rollback to absence, repeated recovery, SIGKILL in
rollback, durable committed cleanup, damaged backups, manifest/record authority
mismatch, global-path and symlink rejection, unknown snapshot preservation, partial scratch
copy recovery, and unlocked callback rejection.
No systemd or Cloudflare commands are part of these tests.

This is an internal foundation, not a migrated installation. Operational
consumers, staged-runtime/readiness validation, journal/drop-in reconciliation,
daemon reload handling, legacy migration and remaining staging/fsync/cleanup
failure injection are pending. Abandoned pre-intent stage directories or retired
backups after an untrappable failure may remain private; verified cleanup policy
is still required in installer/uninstaller integration. ROOT-011 and ROOT-022
remain unchecked rather than treating these tests as the complete rollout gate.

Verification: the full shell suite passed **209 checks, 0 failures**. After final
review of trap scope, complete-image verification and unknown snapshot handling,
all **18 transaction regressions were rerun successfully** against the final
module. Shell syntax and staged whitespace checks passed. No live installation,
service, Cloudflare resource or application version was changed.


## Packaged user connector launcher

The internal `lib/service-launcher.sh` module and `libexec/run-tunnel.sh` now
provide the generated user template and startup boundary. UUID validation was
moved unchanged into common.sh for reuse. The launcher validates the exact owned
unit/config, installation identity/version, unchanged current pointer/template,
private JSON UUID/account/secret, and managed dependency digest before replacing
itself with the recorded binary. It never consults account/default-zone state,
uses remote discovery, changes DNS, invokes a service manager or repairs state.
A shared nonblocking installation lock protects preparation and is released
before the resident exec. Clean environment and explicit empty alternative
authentication flags prevent inherited/YAML tokens from superseding UUID JSON.
Custom secrets of at least 32 decoded bytes remain accepted, matching upstream
cloudflared. Historical flat zoned YAML remains an explicit recorded fallback;
a present zoned primary must match the record.

The generated template preserves every required protection and adds
PrivateUsers, default.target, absolute stable launcher path, explicit XDG roots,
WorkingDirectory=%h and ExecStart's literal-environment prefix. Percent signs,
backslashes and quotes receive systemd escaping; spaces, dollars and Unicode
were exercised in actual units. Configuration failure exits EX_CONFIG (78),
preventing pointless automatic retries. RestartSec=10 preserves burst 5 / 30s
while bounding automatic crash frequency below that limit; lock contention is
retryable (75). This is not evidence of real delayed-network recovery.

Actual unit execution exposed root ancestors appearing as overflow UID inside
PrivateUsers. Root metadata is now captured and validated outside the namespace
and stored privately as optional schema-1 root_paths. Startup requires that field
inside the exact self-UID namespace, bootstraps it without symlink traversal and
validates path/mode/device/inode before interpreting overflow ownership as root.
It does not trust inherited proof or accept overflow ownership outside the
namespace. Borrowed root executable metadata must also be captured by future
setup; replacing or remounting attested paths requires explicit revalidation.
These metadata helpers do not activate the production installer.

Disposable Debian 12 (systemd 252) and Ubuntu 24.04 (systemd 255) fixtures passed
with the generated template and packaged entry, using sample-only resident
connectors. Each exercised two independent processes, no resident launcher child,
default.target enablement, readable journal markers, effective NoNewPrivileges,
descriptor/socket/realtime restrictions and memory limit, released startup lock,
clean authentication environment, escaped paths and startup independent of an
invalid sample account certificate. Five consecutive SIGKILL/restart cycles of
one connector left the other PID unchanged. A credential permission fault exited
78 without a restart loop. The base fixture separately verified MemoryMax with
an actual cgroup OOM and real cloudflared 2026.9.3 version/local ingress validation.
No real tunnel connections or account API operations were attempted.

Both fixtures share the host kernel (6.12.86 x86_64); they do not establish native
Ubuntu AppArmor policy, ARM64 support, boot before login, survival after logout,
encrypted/network-home availability or actual connector network recovery.
Ubuntu lingering was prepared by fixture administration, not product privilege
fallback. Temporary units/containers are retired by the isolated harness.
ROOT-013/014/015 are complete; readiness, installation/update/removal integration,
migration and the remaining supported-host gates stay open. Application version
and the host installation/services remain unchanged.


Verification for this increment: **232 shell checks passed, 0 failures**, including
19 launcher/namespace regressions. Python fixtures compile without writing
bytecode; shell syntax and whitespace checks passed. The installed cloudflared
2026.9.3 accepts the launch flag grammar in a clean-environment `run --help`
invocation with nonexistent sample paths, without credential reads or network
operations. Runtime compatibility preflight for other borrowed versions remains
part of installer integration.


## Readiness, lingering and effective hardening — ROOT-012/016–018

`lib/service-probe.sh` and `lib/service-readiness.sh` add the shared readiness
boundary. Both are passive internal modules: sourcing performs no discovery,
service call or write. They are not yet sourced by `run.sh`; the operational
backend is unchanged and `service.check` is still unimplemented (phase F).

Effective hardening (ROOT-016): a uniquely named, non-networked transient user
unit is started with the same directive set the template uses
(`service_probe_required_properties`, asserted against the generated template so
they cannot drift). The unit reports NoNewPrivs, soft/hard descriptor limits and
the one-UID namespace mapping, writes a private-tmp marker and a journal marker,
then stays resident so the effective `memory.max` can be read from the cgroup.
Socket-family and realtime restrictions are observed by a second one-shot unit
that attempts the syscalls (AF_UNIX must be denied, AF_INET allowed, SCHED_FIFO
denied). Results are reduced to tri-state per requirement: a definite failure is
`unsupported`, an unobservable value stays `unknown` and never passes. Evidence
is a mode-600, schema-versioned, non-secret file under the private state
directory; it is revalidated against the current kernel/systemd/template context
on every read and becomes `unknown` when missing, stale, public, symlinked or
corrupt. Read-only commands never create probe units. Probes run in a subshell
that stops both units and removes markers on every exit/signal path.

Lingering (ROOT-017/018): `service_linger_state` uses the explicit numeric UID
and `--no-ask-password`; `service_linger_enable` is an explicit setup action that
never invokes a password/elevation agent, enables only the caller's own UID,
re-reads the state and fails closed on a denied policy, missing logind or unknown
state. Availability (bus/manager), lingering and enablement are separate facts;
the read-only readiness aggregate never enables lingering.

Readiness (ROOT-012): `service_readiness_collect` emits the section 4 `data`
object with `ready`, a canonical first `reason`, all failing/unknown `blockers`,
`manager:"user"` and the eight tri-state `checks`. `legacy_conflict=false` is the
only passing conflict value; a legacy conflict is an active or boot-enabled
*system* connector for a recorded unit (read-only unprivileged query), and an
unqueryable system manager is `legacy_state_unknown`. A pending publication is
reported as `migration_incomplete`. A failure blocks mutation rather than falling
back to the system manager. `lib/service.sh` gained a bounded, explicit
`--user` wrapper (`service_bounded`/`service_user_command`/`service_manager_version`);
`service_user_query` now reuses it with no behavior change.

A real bug was found and fixed by running the probe against the live manager: the
behaviour helper was written under `/tmp`, which the probe unit's own
`PrivateTmp=true` hides, so socket/realtime were reported `unknown`. The code now
travels as an argv element (`python3 -c`), with a regression test asserting no
`/tmp` file path is used.

Live execution on the maintainer's Debian 13 host (kernel 6.12.86 x86_64, user
manager systemd 257.9) produced, with no leftover probe units:

```
hardening=supported journal=available
nnp=1 nofile=65536/65536 uid_map=1 memory_max=268435456 tmp_isolated=1
unix=denied inet=allowed rt=denied
```

Limitations: this is one x86_64 Debian 13 user manager, not the isolated Debian
12/Ubuntu 24.04 fixtures and not ARM64. It is not boot-before-login, last-logout,
AppArmor, encrypted/network-home or real-connectivity evidence. The readiness
aggregate is not yet wired to any command, so success here is not an
operational zero-sudo claim. `legacy_conflict` enumerates only already-recorded
units; broad pre-migration discovery remains phase H.

Verification for this increment: the full shell suite passed **255 checks, 0
failures**, including 7 new probe regressions, 12 new readiness regressions, and
syntax validation of both modules. `bash -n` and the Makefile smoke phase cover
the new files. No live installation, service, Cloudflare resource or application
version was changed. ROOT-012/016–018 remain unchecked until their rule is
actually applied by the operational commands (and, for 016, until the probe
cleanup is exercised on the supported-host fixtures).

## Confirmed decisions — ROOT-002

The section 3 decisions were confirmed with the maintainer before dependent
commands were implemented:

1. **One backend.** The current user's systemd manager replaces the system/sudo
   paths entirely; there is no system-service fallback and no user/system
   auto-selection for mutations. System-manager reads remain allowed only for
   explicit legacy inventory/migration verification.
2. **No installed base.** The project is greenfield with no third-party
   installations, so legacy detection (ROOT-025) concerns only the maintainer's
   own host cutover.
3. **Internal until consumed.** The readiness/probe/hardening and
   ownership/transaction boundaries stay passive internal foundations until
   their operational consumers are migrated; tri-state checks must never let
   `unknown` pass as success.

The path, ownership, transaction and schema decisions in sections 3.2–3.3 and 5
are implemented consistently by `lib/service.sh`, `lib/service-install.sh` and
`lib/service-transaction.sh`; no spec discrepancy was found. The one ordering
nuance is that ROOT-006/007/008/010/011 cannot be fully closed until their
operational consumers exist (phases D–F); this is tracked, not a disagreement
with the specification.

## Effective unit and drop-in ownership — ROOT-010

`lib/service-install.sh` now derives an *effective* ownership state per recorded
unit from the user manager instead of trusting the record's structural shape.
`service_install_unit_effective_state UNIT TEMPLATE` consults the bounded
`systemctl --user show` wrapper for
`LoadState,FragmentPath,SourcePath,DropInPaths,Transient` and classifies:

- `owned`: the manager loads the unit from our recorded template, with no
  drop-ins, no generator `SourcePath`, not transient, and the template is a
  regular, own file that group/other cannot write.
- `unmanaged`: the manager loads a same-named unit from a different fragment
  path, i.e. a foreign or per-instance unit shadowing the template.
- `conflicting`: a transient unit, any drop-in, a generator source, or a
  template that is symlinked, foreign-owned or group/other-writable.
- `missing`: `not-found` with no template file present.
- `unknown`: manager unreachable, malformed output, or `not-found` while the
  template still exists (stale/masked manager view). It is never treated as
  absence or success.

Because the installer publishes only the shared template and no per-instance
unit files, requiring `FragmentPath` to equal the recorded template detects both
a shadowing instance unit and a legacy global template. A live `systemctl --user
show` on a packaged template instance confirmed the field semantics
(`FragmentPath` = the template file, empty `SourcePath`/`DropInPaths`,
`Transient=no`).

All three functions fail closed with `paths_uninitialized` when the boundary was
never resolved, so an empty resolved-template value can never compare equal to an
empty argument and reach the live manager.

`service_install_unit_enablement_state UNIT` keeps boot enablement a separate
fact: `enabled` requires an own `default.target.wants` link that resolves to the
existing template; a foreign, misdirected or dangling link is `conflicting`;
absence is `disabled`. `service_install_verify_units` requires a valid record
and aggregates every recorded unit into
`{"units":[{"unit","state"}],"owned":bool}`, where `owned` is true only when all
units are `owned`.

This is the effective-ownership half of ROOT-010; the record/artifact halves
already existed. Operational integration (consumers calling this before any
destructive operation) and readiness wiring remain pending, so ROOT-010 stays
unchecked.

Verification for this increment: the full shell suite passed **262 checks, 0
failures**, including 7 new ownership regressions. `bash -n` passed for the
module and its tests. No live installation, service, Cloudflare resource or
application version was changed.

## Installation staging core — ROOT-020, -021, -023, -024, -025, -026

The first block-3 increment adds `lib/service-install-stage.sh`, an internal
boundary that turns an install request into a validated private candidate record
plus content-addressed payloads for `service_install_publish`. It is not yet
sourced by `run.sh`; the legacy system-wide `install.sh`/`install-cftunnel.sh`
still run until the installer is rewired.

- `service_stage_install_directory` / `service_stage_candidate_path` derive the
  mode-700 `$CFTUNNEL_SERVICE_STATE_DIR/install` directory (created on demand)
  and the candidate path under it, failing closed with `paths_uninitialized`
  unless the user boundary is resolved and `EUID != 0`.
- `service_stage_validate_executable` accepts only an absolute, single-link,
  readable, executable, non-world-writable regular file that actually runs
  `--version`; a root-owned or own-uid owner is permitted, anything else is
  `foreign_dependency`.
- `service_stage_dependency_managed SOURCE PAYLOADS` validates the source,
  copies it to a mode-600 content-addressed payload without touching the source,
  re-verifies the staged digest, and emits
  `{dependency:{path,ownership:"managed"},artifact:{...}}`. A partial or
  non-running executable is rejected before any payload exists.
- `service_stage_dependency_borrowed PATH PAYLOADS` validates an external
  executable and references it in place with no artifact and no payload; a path
  inside the owned bin directory is rejected (`invalid_dependency`) because it
  must be managed.
- `service_stage_legacy_state` performs a bounded, read-only inventory
  (`service_stage_system_unit_files` is the sole system-manager read) of the
  global command resolution, `/etc/systemd/system/cloudflared@.service` and
  `cloudflared@*.service` system units. Missing `systemctl`/`timeout` or a failed
  query yields `system_units=unknown`, never `absent`; nothing is written.
- `service_stage_path_state` reports `on_path`, `resolution`
  (`owned`/`foreign`/`absent`) and precise guidance without editing startup files
  or a system PATH.
- `service_stage_candidate` assembles the candidate record: template payload
  rendered by `service_user_template`, the `current` pointer and (unless
  `no-link`) the `bin/cftunnel` link, plus the managed binary artifact. Existing
  `units` and any old artifact not replaced are preserved (no ownership drop);
  replacing a managed binary with a borrowed one fails closed
  (`dependency_adoption_required`). The candidate is written mode 600 and
  validated by `service_install_record_validate` before it is returned.

Verification for this increment: 14 new checks (12 `test_service_install_stage.sh`
regressions covering managed/borrowed staging, invalid-executable rejection,
legacy inventory and unqueryable-manager handling, PATH resolution, candidate
assembly plus publication, link omission/carry-forward, unit preservation on
update, managed→borrowed rejection, unsafe-input rejection and unresolved-path
failure; the module also joins the `lib/*.sh` and explicit smoke syntax loops).
The full shell suite passed **276 checks, 0 failures**. `bash -n` and
`make smoke` passed. No live installation, service, Cloudflare resource or
application version was changed, and `run.sh` does not source the new module.

## Installer rewired to the user boundary — ROOT-017, -020–026

The second block-3 increment rewrites `install.sh` and `install-cftunnel.sh` as
user-only consumers of the staging/publication boundary. Everything is written
inside the invoking user's own directories; there is no `sudo`/`su`/`doas`/
`pkexec` call, no write to `/etc` or `/usr/local`, and root is rejected before
any staging.

Installation order in `install.sh`: reject root (`EUID != 0`) → `need` jq,
sha256sum, stat, mktemp → `service_resolve_paths` → read-only
`service_stage_legacy_state` with explicit refusal and migration guidance on
`legacy_present` → require `service_manager_state == available` → explicit
`service_linger_enable` → `service_install_recover` → resolve target and detect
`install_kind` (`release` only for `<data>/cftunnel/releases/<one-component>`) →
read and validate `VERSION` → verify the bundled runtime/manifest
(`verify_cftunnel_runtime` retains platform/arch/version/hash checks, Bun only
rebuilds under `--force`) → create a private mode-700 payloads and work directory
→ stage the dependency → assemble the candidate with `service_stage_candidate` →
resolve user-owned conflicts → publish with `service_install_publish` → reload
the user manager only when the template artifact hash changed → emit PATH
guidance.

- Managed dependency: an existing owned `bin/cloudflared` is kept, otherwise a
  real `cloudflared` found with `type -P` (the shell wrapper function is ignored)
  is copied, otherwise it is downloaded to a private work file with five bounded
  retries; an empty/partial/failed download never produces a payload
  (`unsafe_dependency`/`failed to download…`).
- `--skip-cloudflared` stages a borrowed reference; borrowing the owned path is
  refused, and a managed→borrowed downgrade fails closed
  (`dependency_adoption_required`) with the record unchanged.
- `--skip-symlink` passes `no-link`, which omits a fresh `bin/cftunnel` on a first
  install and preserves an existing one on reinstall.
- `--force` moves a conflicting *user-owned* artifact (one our record does not
  own) into a private mode-700 `install/replaced/` backup before publishing;
  root-owned or global conflicts always refuse, and `--force` never bypasses the
  transactional integrity checks.
- `install-cftunnel.sh` no longer creates `/usr/local/bin/cftunnel` and no longer
  forces `--force`; it resolves the release root through the bundled
  `lib/service.sh` (`service_resolve_paths` → `<data>/cftunnel/releases`),
  verifies the checksum/members/runtime, installs the release directory and
  delegates to the rewritten `install.sh`.

Deliberate deferrals recorded here (also in spec §5.1): the effective-hardening
probe is not yet a pre-publish install gate, because `service_probe_context`
needs the published template and the socket/realtime observation needs `python3`;
the gate is deferred to the Phase F `service check` surface instead of adding a
runtime Python dependency. The operational CLI (`run.sh`, `lib/tunnel.sh`,
`uninstall.sh`) still uses the legacy system scope, so this branch is not a
shippable replacement until Phases E–G land, and the README/Wiki install
instructions still describe the released system-scoped flow until Phase H.

Host prerequisite found while validating here: `service_safe_directory` rejects
any installation ancestor that is group- or other-writable unless it is
root-owned and sticky. The maintainer's `~/.local` is currently mode `775`
(group-writable), so on that host `service_resolve_paths` fails with
`service: writable_path` before any staging; the directory must be made
non-group-writable (`chmod g-w ~/.local`) before the new installer can run. The
installer does not change such permissions itself. Isolated tests use mode-700
home fixtures and are unaffected.

The optional `tests/release-smoke.sh`
flow was updated to the user-scoped expectations (user manager/lingering bring-up,
`~/.local/bin` artifacts, `systemctl --user`, no `/etc`/`/usr/local` writes) and
its candidate archive now includes `libexec`; it was not run locally because
`podman` is not available and container evidence is not boot evidence.

Verification: `tests/test_install.sh` adds 11 regressions (fresh source install
publishes the user artifacts; release target constraints; `--skip-symlink`
carries an existing link forward; managed→borrowed refusal; borrowed install;
legacy refusal; missing user manager refusal; lingering failure refusal;
`--force` conflict backup; missing-runtime refusal; partial-download rejection)
and `tests/test_installer.sh` is adapted to the kind detection and option
parsing. The suite runs the new file in the smoke-syntax loop and Phase 3, and
`tests/Makefile` smoke includes it. The full shell suite passed **289 checks, 0
failures**; `bash -n` and `make smoke` passed.

## cli-update rewired to the publication boundary — ROOT-027, -028

The third block-3 increment replaces the legacy, sudo-based `update_cloudflared`
(`lib/cloudflared.sh`, which wrote `/usr/local/bin/cloudflared`) with
`op_cli_update` in the new `lib/service-update.sh`. The legacy function and its
only caller were removed; `run.sh` now loads the user-systemd boundary lazily
(`load_service_boundary`) and dispatches `cli-update) op_cli_update`.

Order in `op_cli_update`: reject root → `need` jq, sha256sum, stat, mktemp and
require curl/wget → `service_resolve_paths` → require a validated ownership
record → require `dependency.ownership == managed` (a borrowed reference refuses
with its path) → `service_install_recover` → download the latest cloudflared for
the host architecture into a private mode-700 work directory (five bounded
attempts; empty/partial/failed downloads are always removed) →
`service_stage_dependency_managed` validates the executable and re-derives its
content-addressed digest → if the digest equals the recorded managed artifact,
report "already the latest" and publish nothing → otherwise
`service_stage_candidate` reuses the record's `install_kind`, `active_target`,
`application_version` and `runtime_version` with `no-link` (so the template,
`current` pointer and entry link are preserved; only the binary changes) and
`service_install_publish` performs the atomic, lock-protected publication.

- Recovery and lock handling: `service_install_recover` before staging, and the
  shared user lock is held by `service_install_publish`. A live binary that was
  modified out-of-band fails closed (`modified_artifact`); a missing one is
  recreated.
- Running units are left untouched: the running cloudflared processes keep their
  executable. `service_update_report_restarts` lists every currently-active owned
  unit with the exact `systemctl --user restart <unit>` command and never
  restarts anything. `systemctl show --property=ActiveState` distinguishes
  inactive (skipped) from an unqueryable manager (`unknown`, reported, never
  treated as absence).
- No daemon reload: a cli-update is binary-only and reloads nothing; the
  installer already reloads the user manager only when the template hash changed.

Verification: `tests/test_update.sh` adds 7 regressions (atomic binary
replacement preserving template/pointers/link; no-op when already latest;
borrowed-dependency refusal; missing-record refusal; pending-restart reporting
for an active unit; tolerable unqueryable manager; partial-download rejection
without touching the installation). It is registered in the smoke-syntax loop
and Phase 3 of `tests/run.sh` and in `tests/Makefile` smoke. Current full-suite
result: **296 checks, 0 failures**.


## Main merge (`v0.20.0`) and operational CLI/TUI/Uninstall/SSH migration — Phases E–G

`main` (`c3eca9a`, v0.20.0: CFTUNNEL-021 cross-host conflict & rollback, CFTUNNEL-022 `upgrade` & rename `cli-update` → `cloudflared-update`, CFTUNNEL-023 TUI removal feedback, CFTUNNEL-024 `zone remove`) was merged into `codex/remove-sudo` (`a167b6b`), keeping the user-boundary `cloudflared-update` implementation and `cloudflared_for_zone()` while dropping the legacy sudo-based updater.

### Phase E & F CLI/Contracts (`3b10174`) — ROOT-006–008, 010, 012, 018, 030–041

- `lib/service-ops.sh` connects the operational CLI (`run.sh`, `lib/tunnel.sh`, `lib/contracts.sh`, `lib/health.sh`, `lib/zone-remove.sh`, `lib/upgrade.sh`) to the user-systemd boundary:
  - Startup uses current-user paths and prefers the validated ownership-record `cloudflared` path over interactive PATH.
  - `op_add` runs `service_ops_require_start_readiness` after read-only discovery/conflict/DNS preflight and before remote create/YAML/DNS, atomically records the unit in `ownership.json` under the shared install lock, and activates via `systemctl --user`.
  - `op_hostname_remove` checks start readiness, validates staged ingress, restarts the user unit, and on failure restores mode-600 YAML and explicitly reports rollback restart outcomes without suppression.
  - `op_remove`, `op_stop`, and `op_zone_remove` use action-specific stop readiness (working even when lingering is disabled), verify user-unit stop/disable without `|| true`, fail closed before deleting remote tunnels or local files, and unrecord removed units.
  - `list`/`status`/`health` use centralized `service_unit_for` and user-manager queries (`systemd_unit_status`/`systemd_unit_boot_state` remain jq-free for text `list`), add `manager: "user"`, never convert unreachable bus failures into `inactive`/`disabled`, and emit accurate boot warnings (`service_ops_boot_warnings_json`) for disabled/unknown lingering and runtime-only enablement.
  - `op_logs` validates own-user journal availability without escalation or group-addition advice and streams `journalctl --user -fu`.
  - `cftunnel service check [--output text|json]` exposes `service.check`; `privilege check --output json` is now a deprecated read-only alias backed by `service_readiness_collect` with zero `sudo` invocations; `capabilities` advertises `service_manager: "user"`, `privilege_escalation: false`, `service.check`, and deprecated `privilege.check`.
  - `lib/upgrade.sh` defaults `CFTUNNEL_UPGRADE_LINK` to `$HOME/.local/bin/cftunnel`.
- Regressions: `tests/test_service_ops.sh` (8 new checks) plus updated `test_functions.sh`, `test_zone_credentials.sh`, `test_contracts.sh`, `test_add_remote_failures.sh`, and `test_zone_remove.sh`.

### Phase F TUI & Runtime (`f45ee49`) — ROOT-042–044, 046

- Updated `packages/tui/src/contracts.ts`, `operations.ts`, `app.tsx`, `app.test.tsx`, and `operations.test.ts`: changed plan `privilege.sudo_required` to literal `false` with additive `service_manager: "user"` and `prerequisites`, added `serviceCheck()` client and non-blocking readiness banner in `App`, switched startup warning guidance to `systemctl --user enable`, and removed all `sudo` wording from plan confirmations.
- Verified `tsc --noEmit`, 21/21 `bun test` checks passing, and rebuilt the production `bun-linux-x64` runtime (`packages/tui/dist/cftunnel-runtime`) for version `0.20.0`.

### Phase G Uninstall & SSH Diagnostics (`ad4f348`, `7980a86`) — ROOT-047–053, 075

- Rewrote `uninstall.sh` to reject root/foreign `RUN_USER`, acquire the shared user install lock, enumerate only exact recorded units from `ownership.json` (zero `cloudflared@*` wildcards), fail closed on unavailable manager or failed stop while preserving files needed by active processes, delete only verified owned user artifacts, preserve borrowed external binaries and shared lingering, and remove complete zone `{cert.pem, zone.json, .credential-transaction}` pairs under `--remove-auth`.
- Rewrote `cf-ssh-diagnose.zsh` to remove `SUDO` completely, report unreadable `sshd -T` as an explicit `[SKIP]` check with `--expected-port` support, discover per-tunnel user systemd units and `~/.cloudflared/zones/` configs (with `pgrep`/`ps` fallback), and emit mode-600 redacted dumps without exposing credentials or raw arguments.
- Static audit across `run.sh`, `install.sh`, `install-cftunnel.sh`, `uninstall.sh`, `cf-ssh-diagnose.zsh`, `lib/`, `libexec/`, and `packages/tui/src/`: **zero executable `sudo`/`su`/`doas`/`pkexec`/`run0` invocations remain**.
- Added `tests/test_uninstall.sh` (4 regressions), `tests/test_ssh_diagnose.sh` (2 regressions with elevation denial shims), and `zsh -n cf-ssh-diagnose.zsh` in `tests/run.sh`.
- Remaining work: Phase H (`cftunnel migrate --plan/--prepare/--apply` + cutover), `ROOT-029` (clean-home upgrade/downgrade), Phase I full denial/isolation matrix (`ROOT-065`–`074`), Phase J VM/smoke/CI/ARM64 gates (`ROOT-003`–`005`, `016`, `019`, `076`–`083`), and Phase K Wiki/release (`ROOT-084`–`090`).

### Phase H Scope Simplification & `root_paths` Staging Fix

- **Scope decision:** Since the maintainer is the only existing legacy installation user, `cftunnel migrate` will not be shipped as a permanent CLI subcommand. Instead, a disposable untracked script (`migrate-legacy-to-user.sh`: `plan`, `prepare`, `cutover <zone>/<name>`, `status`, `finish`) was created for the one-time cutover of the four active host tunnels (`corterecorte.shop`, `devmakers.space`, `homelaberson.space`, `raincity.digital`) and will be deleted afterward (`ROOT-064` remains open until the live cutover + reboot verification is completed).
- **Pre-cutover bug fixed in `lib/service-install-stage.sh`:** `service_stage_candidate` previously carried `root_paths` forward only when an existing `ownership.json` already contained it, omitting `root_paths` on fresh installations and causing `libexec/run-tunnel.sh` inside `PrivateUsers=true` to exit 78 (`invalid_root_metadata`). `service_stage_candidate` now captures `service_root_paths_snapshot` outside the namespace for all service roots (plus any borrowed dependency path), with regression coverage in `tests/test_service_install_stage.sh`.

### Phase I, J (CI/Smoke/Packaging) & K (Repo Docs/Precedence) — ROOT-029, 045, 065–074, 076–078, 081–082, 086–087

- **Structured failure activity logging (`ROOT-045`):** `service_ops_emit_failure_event` in `lib/service-ops.sh` records non-fatal redacted systemd prerequisite failures without polluting stdout or failing callers.
- **Test isolation & zero-elevation proof (`ROOT-029`, `ROOT-065`–`074`):** `tests/run.sh` now isolates `HOME`, `XDG_*`, `XDG_RUNTIME_DIR`, `DBUS_SESSION_BUS_ADDRESS`, and unsets `RUN_USER` per test subshell; `tests/runner-lib.sh` provides `install_elevation_denial_shims` and `install_scope_aware_systemctl`; `tests/test_zero_elevation.sh` verifies zero `sudo`/`su`/`doas`/`pkexec`/`run0` invocations across all CLI entry points, empty-home install/upgrade/downgrade without `sudo`/Bun/Node, scope-aware `systemctl --user` enforcement, blocked `op_add` with zero remote/local mutations + activity logging, and `op_logs` stream-cancellation propagation.
- **Smoke image, CI, and release packaging (`ROOT-076`–`078`, `ROOT-081`–`082`):** `tests/release-smoke/Containerfile` moved to `debian:bookworm-slim` (UID 1200, `libpam-systemd`, `dbus-user-session`, zero `sudo`/`NOPASSWD`/Node/Bun); `tests/release-smoke.sh` enters UID 1200 via `podman exec --user 1200`; `tests/release-smoke/check.sh` asserts absence of `sudo`/`doas`/`pkexec`/`run0`/`bun`/`node` and checks `service check` + `privilege check` + `sudo_required: false`. `.github/workflows/ci.yml` builds the packaged runtime before shell tests and runs a static zero-escalation gate; `.github/workflows/release.yml` verifies required user-systemd launcher/module members and checksum/archive safety.
- **Repo docs & historical spec precedence (`ROOT-086`, `ROOT-087`):** Updated `README.md`, `CHANGELOG.md` (`[Unreleased]`), and added explicit CFTUNNEL-020 precedence notes to `CFTUNNEL-001`, `014`, `015`, `017`, and `018`.
- **Verification:** Full shell suite `./tests/run.sh` passed **367 passed, 0 failed** across all 23 test suites (including `tests/test_zero_elevation.sh`), TUI `bun run typecheck` + `bun test` passed **21/21**, `make -C tests smoke` and `tests/test_release_installer.sh` passed, and the CI static zero-escalation grep gate exited 0 across all shipped scripts.
- **Container & zero-sudo release-smoke verification (`ROOT-079`):**
  - `bash tests/release-smoke.sh --candidate` passed on fresh `debian:bookworm-slim` (UID 1200, zero `sudo`/`doas`/`pkexec`/`run0`/Bun/Node): verified candidate `0.20.0` release install + managed `cloudflared`, user manager reload, `service check`, `privilege check` alias, `capabilities`, `zone use`, `--plan` (`sudo_required: false`), `log`, and standalone TUI runtime.
  - `bash tests/user-systemd/run.sh debian12 --cloudflared /usr/local/bin/cloudflared` passed on `Debian GNU/Linux 12 (bookworm)` / `systemd 252 (252.39-1~deb12u2)` / `kernel 6.12.86+deb13-amd64` with `Linger=yes`: verified `PrivateUsers=yes`, `NoNewPrivileges=yes`, `PrivateTmp=yes`, `RestrictAddressFamilies=AF_INET AF_INET6`, `RestrictRealtime=yes`, `LimitNOFILE=65536`, effective `memory.max: 268435456` (`oom-kill` fixture), `cloudflared 2026.9.3` version + ingress validation inside the sandbox, and two isolated sample connectors with `default.target`, 5x restart recovery, and `EX_CONFIG` checks.
- **GitHub Wiki documentation (`ROOT-084`, `ROOT-085`):** Updated and pushed `cf-tunnels.wiki.git` (`2720805`, 12 files): `Home.md`, `Getting-Started.md`, `Configuration-and-systemd.md`, `CLI-Reference.md`, `Operations-and-Troubleshooting.md`, `Security-Model.md`, `Development-and-Testing.md`, `Remove-a-Zone.md`, `New-Domain-Setup.md`, `_Sidebar.md`, plus new `Operational-TUI.md` and `Migrating-from-System-Services.md`.
- **Live maintainer host cutover (`ROOT-064`, Debian 13 / `systemd 257.9-1~deb13u1` / `kernel 6.12.86+deb13-amd64` / `Linger=yes`):**
  - Real-host bug discovered and fixed before cutover (`32dd143`): `cloudflared` writes tunnel `<uuid>.json` files as mode `400`; `service_launcher_credentials` in `lib/service-launcher.sh` now accepts private `400` or `600` (with regression test in `tests/test_service_launcher.sh`).
  - Published immutable per-user release (`0.20.0-32dd1435ce8d`), managed `~/.local/bin/cloudflared`, `~/.config/systemd/user/cloudflared@.service`, and `ownership.json` (with `root_paths`); effective hardening and own-user journal probe passed (`service check` -> `ready: true`, all 8 checks passing).
  - Migrated all 4 live tunnels one by one (canary `corterecorte.shop` first, then `devmakers.space`, `homelaberson.space`, `raincity.digital`): all 4 legacy system units are `inactive/disabled`; all 4 user units are `active/enabled` and recorded in `ownership.json`.
  - Verified exactly 4 resident `cloudflared` processes (all direct children of `systemd --user` PID 929, zero resident bash launcher process, user `rodrigo`):
    - `corterecorte.shop`: RSS 43.0 MB, cgroup `MemoryCurrent` 62.9 MB, CPU 0.0%, `https://corterecorte.shop` -> HTTP 200 (0.46s)
    - `devmakers.space`: RSS 42.6 MB, cgroup `MemoryCurrent` 23.3 MB, CPU 0.1%, `https://devmakers.space` -> HTTP 200 (0.42s)
    - `homelaberson.space`: RSS 44.9 MB, cgroup `MemoryCurrent` 23.1 MB, CPU 0.4%, `https://homelaberson.space` -> HTTP 200 (0.38s)
    - `raincity.digital`: RSS 42.8 MB, cgroup `MemoryCurrent` 23.8 MB, CPU 0.0%, `https://raincity.digital` -> HTTP 200 (0.37s)
  - Legacy global `/usr/local/bin/cftunnel` and `/etc/systemd/system/cloudflared@.service` were retired, `migrate-legacy-to-user.sh` was removed, and `cftunnel service check` reports `ready: true` (`legacy_conflict: false`) with all 4 user units `active/running` under `Linger=yes` (`default.target.wants`).
- **Release version alignment (`ROOT-088`):** Bumped `VERSION` and `packages/tui/package.json` to `0.21.0`, updated `CHANGELOG.md` (`## [0.21.0] - 2026-12-03`), updated `AGENTS.md`, and rebuilt the ignored standalone runtime (`packages/tui/dist/cftunnel-runtime` + manifest) for `0.21.0`.
- **Remaining external/post-PR gates (9 tasks):** `ROOT-003`–`005`, `016`, `019`, `080`, `083` (native VM Ubuntu 24.04 AppArmor / ARM64 / boot-before-login & reboot evidence matrix), `ROOT-089` (PR review/merge), and `ROOT-090` (post-publication clean-host check).
