# Security Policy

`bloodstack-workflow` (`bloodstack_workflow`) — Durable workflow engine in pure Blood: ordered steps, event-log replay, exponential-backoff retries, saga compensation, timers, and signals.

This package follows the
[Bloodstack umbrella security policy](https://github.com/0xLulzSec/bloodstack/blob/main/SECURITY.md).
Where this file is stricter, this file wins for this package.

Blood is early pre-alpha, and this package inherits that reality.
Event-log records carry a monotone sequence number and a Blake3
hash chain (128-bit truncated digest over previous digest, sequence
and body), so deleting, duplicating, swapping or editing a record
is detected on replay. That is tamper *evidence*, not
authentication: the chain is unkeyed, so anyone who can rewrite the
whole log can recompute it. Nothing here is audited or certified.
Do not treat a green test or lint result from this package as a
security audit of your own code.

## Reporting a vulnerability

**Do not open a public issue for a security vulnerability.**

Report it privately through GitHub private vulnerability reporting
for this repository:
<https://github.com/0xLulzSec/bloodstack-workflow/security/advisories/new>
or by email to <anonymous@rebirth666.com>.

A useful report includes:

- the package name and exact version, and the Blood toolchain version
  (`blood --version`);
- the affected component and the security property that fails;
- a minimal reproduction: code, configuration, and steps;
- the impact you observed, and the conditions needed to trigger it.

Please do not include real credentials, tokens, or private data from
third parties. Redact secrets and use synthetic values.

## Responsible disclosure

- Coordinated-disclosure window: **90 days** from the private report,
  or until a fix is released, whichever comes first. If a fix needs
  longer, maintainers will say so in the private thread and agree a
  new date with the reporter.
- Do not access, modify, or exfiltrate data that is not yours while
  testing. Test against your own installation and your own data.
- Do not run denial-of-service tests against infrastructure you do
  not own.
- Good-faith reporters are credited in the advisory and changelog,
  unless they ask not to be named.
- There is currently **no paid bug-bounty program**.

## What to expect from maintainers

Targets for an independently maintained project, not an SLA:

| Step | Target |
|---|---|
| Acknowledge a private report | within 7 days |
| Confirm or dispute the issue, with reasoning | within 14 days |
| Fix released, or a dated plan shared with the reporter | within 90 days |
| Public advisory with the fix | together with the fixed release |

## Supported versions

| Scope | Supported |
|---|---|
| This package | The **latest released version**, on the Blood toolchain version stated in its release notes. |
| Older releases | **Not supported.** Security fixes land in a new release; upgrade to the latest. |
| Unreleased branches and forks | Not supported. |
| Before the first tag | Only the current `main`; no version is labeled shipped. |
| Blood itself | Upstream — report toolchain vulnerabilities to the Blood project. |

## Declared surface

- Capabilities (`caps`): none in the manifest (`caps: []`) —
  functions declare `needs { std.sys.Fs }` at the function level
  for the caller to grant, scoped to the event-log path the caller
  names
- FFI / native bridges: none
- Dependencies: none (`deps: []`)
- External services / data leaving the machine: none of its own —
  the engine owns no socket; activity, timer and signal steps run
  through caller-supplied handlers

The event log contains workflow definitions, inputs, step outcomes
and idempotency keys (`"<uid>:<step>"`): treat it as containing the
user's data, and do not put secrets in workflow inputs expecting
the log to hide them. A handler's idempotency key identifies the
logical operation across retries; it is not a credential and does
not authenticate the caller. Who may start, signal or compensate a
workflow is the caller's authorization decision, not the engine's.

Anything beyond this declared surface is a defect; report it as above.

## Scope

In scope: this package's code and its published release artifacts.
Out of scope: the Blood toolchain itself (report upstream),
third-party services this package merely connects to, and
vulnerabilities that require an attacker to already control the
machine, the deployment environment, or the application's own
secrets. When in doubt, report privately and let maintainers triage.
