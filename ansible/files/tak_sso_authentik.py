#!/usr/bin/env python3
"""TAK Server's sign-in through Authentik, the Authentik side, for a cluster (cluster-sso.yml):
exactly what infra-TAK's console makes for one server (_tak_sso_ensure_authentik), with
infra-TAK's own module (modules/takserver_sso.py, from the console's checkout on this VM), so a
console that later looks at it sees its own:

  * its own signing key pair (TAK checks only the signature: a pair shared with another
    application would let that application's tokens in),
  * the provider written whole (one exact redirect address, confidential, authorization_code and
    refresh_token), the application tak-server-sso (hidden from the launcher; open to every
    Authentik user: TAK's own tak_ groups decide what each may do),
  * users may not rename themselves (TAK matches on the username).

  tak_sso_authentik.py present <tak host> <authentik host>   -> {"client_id", "client_secret", "changed"}
  tak_sso_authentik.py absent                                -> {"changed"}

The API token comes on stdin. Prints the client's secret: the caller keeps it out of its log.
"""
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

# infra-TAK's checkout (TAK_SSO_INFRATAK: the tests').
sys.path.insert(0, os.environ.get('TAK_SSO_INFRATAK', '/opt/infratak'))
from modules import takserver_sso as sso  # noqa: E402

AK = 'http://127.0.0.1:9090/api/v3/'
TOKEN = ''
changed = False


def api(method, path, body=None):
    req = urllib.request.Request(AK + path, method=method, data=json.dumps(body).encode() if body is not None else None,
                                 headers={'Authorization': f'Bearer {TOKEN}', 'Content-Type': 'application/json'})
    # A small management VM can take a minute over a write: 120 s, not 30.
    raw = urllib.request.urlopen(req, timeout=120).read()
    return json.loads(raw) if raw else {}


def find(path, key, value):
    return next((r for r in api('GET', path).get('results', []) if r.get(key) == value), None)


def absent():
    global changed
    app = find(f'core/applications/?slug={sso.SLUG}&superuser_full_list=true', 'slug', sso.SLUG)
    if app:
        api('DELETE', f'core/applications/{sso.SLUG}/')
        changed = True
    prov = find('providers/oauth2/?page_size=100&search=' + urllib.parse.quote(sso.PROVIDER_NAME), 'name', sso.PROVIDER_NAME)
    if prov:
        api('DELETE', f"providers/oauth2/{prov['pk']}/")
        changed = True
    return {'changed': changed}


def present(tak_host, ak_host):
    global changed
    if not (sso.is_public_host(tak_host) and sso.is_public_host(ak_host)):
        raise SystemExit(f'not host names: {tak_host!r} {ak_host!r}')
    flows = api('GET', 'flows/instances/?designation=authorization&ordering=slug').get('results', [])
    flow_pk = next((f['pk'] for f in flows if 'implicit' in f.get('slug', '')), flows[0]['pk'] if flows else None)
    inv = api('GET', 'flows/instances/?designation=invalidation&ordering=slug').get('results', [])
    inv_pk = next((f['pk'] for f in inv if 'provider' in f.get('slug', '')), inv[0]['pk'] if inv else None)
    if not flow_pk or not inv_pk:
        raise SystemExit('Authentik has no authorization or invalidation flow yet')
    maps = api('GET', 'propertymappings/provider/scope/?ordering=scope_name&page_size=100').get('results', [])
    scope_pks = [m['pk'] for m in maps if m.get('scope_name') in sso.SCOPES
                 and str(m.get('managed') or '').startswith('goauthentik.io/providers/oauth2/scope-')]
    if len(scope_pks) < len(sso.SCOPES):
        raise SystemExit('Authentik is missing the openid/profile/email scopes')

    kp_path = 'crypto/certificatekeypairs/?page_size=100&has_key=true&name=' + urllib.parse.quote(sso.KEYPAIR_NAME)
    kp = find(kp_path, 'name', sso.KEYPAIR_NAME)
    if not kp:
        api('POST', 'crypto/certificatekeypairs/generate/', {'common_name': sso.KEYPAIR_NAME, 'subject_alt_name': '', 'validity_days': 3650})
        kp = find(kp_path, 'name', sso.KEYPAIR_NAME)
        changed = True
    if not kp:
        raise SystemExit('could not make the signing key pair')

    want = sso.provider_payload(tak_host, flow_pk, inv_pk, kp['pk'], scope_pks)
    prov = find('providers/oauth2/?page_size=100&search=' + urllib.parse.quote(sso.PROVIDER_NAME), 'name', sso.PROVIDER_NAME)
    if prov:
        now = {k: prov.get(k) for k in want}
        now['redirect_uris'] = [{'matching_mode': u.get('matching_mode'), 'url': u.get('url')} for u in prov.get('redirect_uris') or []]
        norm = lambda d: json.dumps(dict(d, property_mappings=sorted(d.get('property_mappings') or []),
                                         grant_types=sorted(d.get('grant_types') or [])), sort_keys=True)
        if norm(now) != norm(want):
            api('PATCH', f"providers/oauth2/{prov['pk']}/", want)
            changed = True
        pk = prov['pk']
    else:
        pk = api('POST', 'providers/oauth2/', want)['pk']
        changed = True

    app = find(f'core/applications/?slug={sso.SLUG}&superuser_full_list=true', 'slug', sso.SLUG)
    body = sso.app_payload(pk)
    if not app:
        api('POST', 'core/applications/', body)
        changed = True
    elif any(app.get(k) != v for k, v in body.items()):
        api('PATCH', f'core/applications/{sso.SLUG}/', body)
        changed = True

    patch = sso.self_service_off(api('GET', 'admin/settings/'))
    if patch:
        api('PATCH', 'admin/settings/', patch)
        changed = True

    detail = api('GET', f'providers/oauth2/{pk}/')
    if not detail.get('client_id') or not detail.get('client_secret'):
        raise SystemExit('Authentik gave the provider no client id or secret')
    return {'client_id': detail['client_id'], 'client_secret': detail['client_secret'], 'changed': changed}


def main():
    global TOKEN
    TOKEN = sys.stdin.read().strip()
    try:
        out = present(sys.argv[2], sys.argv[3]) if sys.argv[1] == 'present' else absent()
    except urllib.error.HTTPError as e:
        raise SystemExit(f'Authentik answered {e.code} for {e.url}: {e.read()[:300].decode(errors="replace")}')
    print(json.dumps(out))


if __name__ == '__main__':
    main()
