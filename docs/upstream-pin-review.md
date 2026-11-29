# Building on infra-TAK v10.4.7-alpha — review against our automation

**Date:** 2026-11-25
**Question asked:** "can we upgrade to 10.4.7?"
**Answer:** nothing is deployed yet, so there is nothing to upgrade — the question is which
release we *build on*. **Yes, build on v10.4.7-alpha.** Three changes in our automation, all
small, all made. One upstream caveat worth knowing.

---

## Why this is an easy yes for a greenfield build

Pinning to v10.3.5-alpha only made sense while it was the release the automation had been read
against. Building on a 20-day-old alpha would mean deploying and then immediately facing the
console's Update button — on a life-safety system, with a 16-release gap, and with the security work
in that gap still unapplied. Taking it now costs one review, which is this document.

**The delta:** 16 releases, 453 files, **+100,770 / −4,811**. `app.py` alone is +18,203 / −1,783.

---

## What breaks in our automation — all three fixed

### 1. A CSRF baseline now gates every state-changing `/api/` call

Since v10.3.12 (*"security update, every web site has a login, ports closed, the console locked
down"*), `ensure_session_valid()` rejects any POST/PUT/PATCH/DELETE under `/api/` that is not
same-origin:

```python
if request.method in ('POST','PUT','PATCH','DELETE') and request.path.startswith('/api/'):
    if not _same_origin_ok():
        return jsonify({'error': 'CSRF validation failed (same-origin required).'}), 403
```

`_same_origin_ok()` accepts an exact `Origin` host match, or a `Referer` prefix match when
`Origin` is absent. **A non-browser client that sends neither gets a 403** — which is precisely
what Ansible's `uri` module does by default. Every console POST in our playbooks would have
failed on the first run against 10.4.7, with an error that reads like an authentication problem
and is not one.

**Fixed:** `console_origin` in `group_vars/all/10-defaults.yml`, added to the header blocks in the
`takserver` and `guarddog` roles. `/login` is unaffected — the gate only covers paths under
`/api/`.

### 2. The console password floor is now 12 characters

`CONSOLE_PASSWORD_MIN_LEN = 12`, enforced in **both** `start.sh` and
`reset-console-password.sh`, which exits 1 below it. Our unattended install writes a throwaway
`auth.json` and then sets the real password through their own reset script, so a shorter
password would fail the install at the last step.

**Fixed:** documented as `console_password_min_len` in `group_vars/all/10-defaults.yml`. **Check the value
of `console_admin_password` in the vault file before the first run.**

### 3. Rate limits exist now, and one of them is low

Per client IP: **12 login attempts per 5 minutes**, and 240 state-changing `/api/` calls per
minute. Our run is comfortably inside both — but a retry loop around the login task, or several
operators testing at once from the same egress address, will hit the login limit and get a 429.
Worth knowing before it looks like a password problem.

---

## What does not break — checked, not assumed

| Dependency | Status in v10.4.7 |
|---|---|
| `/api/takserver/deployment-config` | present |
| `/api/takserver/external-db/provision` | present |
| `/api/takserver/external-db/test-connection` | present |
| `/api/upload/takserver` | present |
| `/api/deploy/takserver`, `/api/deploy/log` | present |
| `install_method: native` honoured explicitly | yes |
| `_AZURE_EXTENSIONS_RECOMMENDED` | byte-identical to our Bicep value |
| Unattended-install gate `if [ ! -f "$AUTH_FILE" ]` | unchanged |
| Deploy opens 22 / 8089 / 8443 / 8446 / **5001** and enables ufw | unchanged — the console does not lock itself out |
| Native deploy still `rm -rf /opt/tak/certs/files` at the cert step | unchanged — the deploy button still destroys the CA |
| 30-minute idle lock | present; our 15-second deploy polling keeps the session alive |

---

## What we gain, in the order it matters to this build

1. **Reboot recovery, twice.** v10.4.4 *"servers recover on their own after a reboot"* and
   v10.4.7 *"firewall recovery after a reboot"*. The reboot test has never been run on any
   infra-TAK deployment of ours, and it is a Phase 7 exit criterion — these are exactly the
   fixes that test would otherwise have found.
2. **The v10.3.12 security pass** — a login on every web surface, ports closed, console locked
   down — plus console sign-in hardening in v10.4.1 and v10.4.2, and CA key handling in v10.4.2.
3. **v10.4.5** warns on the Linux kernel CVE-2026-98432 and pins TAK Portal and CloudTAK to
   tested versions.
4. **v10.3.8** fixes the in-place Ubuntu 24.04 upgrade.
5. **v10.4.0** adds an ETL Runner so CloudTAK ETLs run on the server with no AWS account —
   relevant only if CloudTAK is in scope (decision 0.2).

---

## The caveat: their Authentik pin is marked unvalidated

v10.4.7 ships `AUTHENTIK_VETTED_RELEASE = "2026.8.6"` with their own comment attached:

> `ops #1087: PENDING gated T&E (do not merge before it is green on every box)`

A same-minor bugfix release with no security fix and no named migration — so the risk is low —
but upstream's own note says it has not finished validation. On a life-safety system that is worth
one explicit check: after Authentik deploys, confirm SSO works on every module and that LDAP
bind still answers, rather than assuming the pin was tested. If it misbehaves, their rollback
path to 2026.8.5 is supported.

---

## Changes made

- `ansible/inventory/group_vars/all/10-defaults.yml` — pin raised to `v10.4.7-alpha`; `console_origin`
  added; `console_password_min_len: 12` documented.
- `ansible/roles/takserver/tasks/main.yml` — `Origin` header on the console session.
- `ansible/roles/guarddog/tasks/main.yml` — same.
- `docs/deviation-register.md` §F — delta and review status updated.

The exact tree this was read against is tag `v10.4.7-alpha` in the `infra-TAK` mirror repo.

---

*Prepared 2026-11-25, from the v10.3.5-alpha..v10.4.7-alpha diff in
`takwerx/infra-TAK`. Nothing here has been run — the review is static, against the code.*
