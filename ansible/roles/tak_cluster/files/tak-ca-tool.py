#!/usr/bin/env python3
"""TAK Server's CA files, as infra-TAK handles them on one server, for the cluster operations.

infra-TAK (app.py) rotates a TAK Server's CA on its own host: Rotate Intermediate CA, Revoke Old
CA, Rotate Root CA and the server-certificate signer switch. On a cluster member its console
refuses them (one host of several), so the cluster operations (cluster-ca-*.yml) do the same
steps on the primary with this tool, and roles/tak_cluster copies the result to every member.
Each subcommand is one of infra-TAK's helpers; its name is given beside it. A few more serve
the other cluster operations: the sign-in (cluster-ldap.yml) and a directory user's certificates
and connections (cluster-directory-user.yml), through TAK's API as its admin certificate.

Run as root on a TAK host. Certificates are made as the tak user, with TAK's own makeCert.sh
and makeRootCa.sh, in /opt/tak/certs.
"""
import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time

CERTS = '/opt/tak/certs'
FILES = os.path.join(CERTS, 'files')
# The "working slot" makeCert.sh signs with, and the root's files (_TAK_WORKING_CA_FILES).
WORKING_CA = (('ca.pem', 'root-ca.pem'),
              ('ca-do-not-share.key', 'root-ca-do-not-share.key'),
              ('ca-trusted.pem', 'root-ca-trusted.pem'))
# What is the member's own, never copied between members: its server certificate.
OWN = re.compile(r'^(takserver(\.|-trusted\.pem$)|config-takserver\.cfg$)')
CA_NAME = re.compile(r'^[A-Za-z0-9][A-Za-z0-9.-]{0,63}$')
# A certificate name makeCert.sh may be given (the client-cert operation's own pattern).
CERT_NAME = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')
# This tool's own working files, left only if it was killed: never shared with the members.
TRANSIENT = re.compile(r'\.(w1hold|reissue|ca-tool|pre-rotate)$')


def now():
    """UTC, naive, as openssl's dates are read."""
    return datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)


def die(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)


def run(argv, stdin=None, check=True, cwd=None):
    r = subprocess.run(argv, input=stdin, capture_output=True, text=True, cwd=cwd)
    if check and r.returncode != 0:
        die(f"{' '.join(argv[:4])}: exit {r.returncode}: {(r.stderr or r.stdout).strip()[:300]}")
    return r


def as_tak(argv, stdin=None, check=True, cwd=None):
    return run(['runuser', '-u', 'tak', '--'] + argv, stdin=stdin, check=check, cwd=cwd)


def openssl_field(path, field):
    r = run(['openssl', 'x509', '-noout', '-' + field, '-nameopt', 'RFC2253', '-in', path], check=False)
    return r.stdout.split('=', 1)[1].strip() if r.returncode == 0 and '=' in r.stdout else ''


def cn(path):
    m = re.search(r'(?:^|,)CN=([^,]+)', openssl_field(path, 'subject'))
    return m.group(1) if m else ''


def pem_body(text):
    return ''.join(text.split('-----BEGIN CERTIFICATE-----', 1)[-1]
                   .split('-----END CERTIFICATE-----', 1)[0].split())


def cert_password():
    """TAK's certificate password: PASS as makeCert.sh reads it (cert-metadata.sh, sourced)."""
    # As tak: the file is tak's, and sourced as root it would run whatever tak put in it as root.
    r = as_tak(['bash', '-c', 'cd "$1" && . ./cert-metadata.sh >/dev/null 2>&1; printf %s "$PASS"', '-', CERTS],
               check=False)
    return r.stdout or 'atakatak'


# --- the server certificate ----------------------------------------------------------------
def mode():
    """_tak_server_cert_mode: who signed takserver.pem, root or intermediate."""
    issuer = openssl_field(os.path.join(FILES, 'takserver.pem'), 'issuer')
    if issuer and issuer == openssl_field(os.path.join(FILES, 'root-ca.pem'), 'subject'):
        return 'root'
    if issuer and issuer == openssl_field(os.path.join(FILES, 'ca.pem'), 'subject'):
        return 'intermediate'
    return 'unknown'


def copy_keep_owner(src, dst):
    """cp -p: contents, mode and owner. shutil.copy2 run as root leaves a new file root's, and
    makeCert.sh runs as tak: a CA key it cannot read signs nothing. Created unreadable to others
    (the copies are CA keys) until copy2 gives it the source's mode."""
    old = os.umask(0o077)
    try:
        shutil.copy2(src, dst)
    finally:
        os.umask(old)
    st = os.stat(src)
    os.chown(dst, st.st_uid, st.st_gid)


def make_cert(kind, name):
    """_rotate_reissue_cert: makeCert.sh <kind> <name>. Every file of the old certificate is
    moved aside first (keytool's overwrite prompt cannot leave the old keystores in place, and a
    failed run leaves a key and a .pem that holds only the CA's chain); all of it is put back
    unless makeCert.sh made a certificate for this name and its keystore."""
    files = [os.path.join(FILES, f'{name}{ext}')
             for ext in ('.pem', '.key', '.csr', '-trusted.pem', '.p12', '.jks')]
    aside = []
    for p in files:
        if os.path.exists(p):
            os.replace(p, p + '.reissue')
            aside.append(p)
    if not CERT_NAME.fullmatch(name) or kind not in ('ca', 'server', 'client'):
        die(f'not a certificate name makeCert.sh is given: {kind} {name!r}')
    r = as_tak(['./makeCert.sh', kind, name], stdin='y\n', check=False, cwd=CERTS)
    pem, p12 = os.path.join(FILES, f'{name}.pem'), os.path.join(FILES, f'{name}.p12')
    made = (r.returncode == 0 and os.path.exists(p12) and os.path.exists(pem)
            and cn(pem) == name)
    if made:
        for p in aside:
            os.remove(p + '.reissue')
        return
    for p in files:
        if os.path.exists(p):
            os.remove(p)
    for p in aside:
        os.replace(p + '.reissue', p)
    die(f'makeCert.sh {kind} {name} failed: {(r.stderr or r.stdout).strip()[-300:]}')


def issue_server(signer):
    """_tak_server_cert_issue: makeCert.sh server takserver, signed by the intermediate (the
    working CA) or by the root - put in the working slot for this one run and ALWAYS taken out
    again: left there, every client certificate after it would be root-signed too."""
    if signer == 'intermediate':
        make_cert('server', 'takserver')
        return
    held = []
    try:
        for slot, src in WORKING_CA:
            copy_keep_owner(os.path.join(FILES, slot), os.path.join(FILES, slot + '.w1hold'))
            held.append(slot)
        for slot, src in WORKING_CA:
            copy_keep_owner(os.path.join(FILES, src), os.path.join(FILES, slot))
        make_cert('server', 'takserver')
    finally:
        for slot in held:
            os.replace(os.path.join(FILES, slot + '.w1hold'), os.path.join(FILES, slot))


# --- client certificates -------------------------------------------------------------------
def client_names(skip=()):
    """_rotate_client_cert_names: every NAME.p12 that is a client's, not TAK's or a CA's."""
    names = []
    for f in sorted(os.listdir(FILES)):
        if not f.endswith('.p12'):
            continue
        n = f[:-4]
        if (n.startswith('truststore-') or n.endswith('-signing') or n in skip
                or n in ('takserver', 'root-ca', 'ca', 'takserver-le')
                or os.path.exists(os.path.join(FILES, n + '.crl'))
                or os.path.exists(os.path.join(FILES, f'truststore-{n}.jks'))):
            continue
        names.append(n)
    return names


def root_dependents():
    """_tak_root_signed_dependents (the certificate folder's half): client certificates the root
    signed directly. While there are any, the root stays in the truststore."""
    root = openssl_field(os.path.join(FILES, 'root-ca.pem'), 'subject')
    return [n for n in client_names()
            if os.path.exists(os.path.join(FILES, n + '.pem'))
            and openssl_field(os.path.join(FILES, n + '.pem'), 'issuer') == root]


# --- truststores ---------------------------------------------------------------------------
def entries(store, password):
    """{alias: PEM body} of every trusted certificate in a keystore."""
    out = run(['keytool', '-list', '-rfc', '-keystore', store, '-storepass', password]).stdout
    found = {}
    for block in re.split(r'\n(?=Alias name: )', out):
        m = re.match(r'Alias name: (.+)', block)
        if m and 'trustedCertEntry' in block and '-----BEGIN CERTIFICATE-----' in block:
            found[m.group(1).strip()] = pem_body(block)
    return found


def cert_facts(body):
    pem = '-----BEGIN CERTIFICATE-----\n' + body + '\n-----END CERTIFICATE-----\n'
    r = run(['openssl', 'x509', '-noout', '-subject', '-issuer', '-enddate', '-nameopt', 'RFC2253'],
            stdin=pem)
    f = dict(line.split('=', 1) for line in r.stdout.strip().splitlines())
    end = datetime.datetime.strptime(f['notAfter'].strip(), '%b %d %H:%M:%S %Y %Z')
    name = re.search(r'(?:^|,)CN=([^,]+)', f['subject'])
    return {'self_signed': f['subject'] == f['issuer'], 'expired': end < now(),
            'cn': name.group(1) if name else ''}


def carry_forward(new, prev, old_ca, password):
    """_rotate_carry_forward_truststore: every CA the live truststore trusts goes into the new
    one (not roots, not expired ones), and the old intermediate at least, so clients holding
    certificates from any of them keep connecting through the window."""
    have = entries(new, password)
    bodies = set(have.values())
    for alias, body in entries(prev, password).items():
        facts = cert_facts(body)
        if body in bodies or facts['self_signed']:
            continue
        if facts['expired']:
            print(f'  not carried: {alias} ({facts["cn"]}) has expired')
            continue
        dest = alias
        for candidate in (alias, facts['cn'] or alias, f'{facts["cn"] or alias}-prev'):
            dest = candidate
            if dest.lower() not in {a.lower() for a in have}:
                break
        as_tak(['keytool', '-importkeystore', '-srckeystore', prev, '-srcstorepass', password,
                '-srcalias', alias, '-destkeystore', new, '-deststorepass', password,
                '-destalias', dest, '-noprompt'])
        have[dest] = body
        bodies.add(body)
        print(f'  carried: {facts["cn"] or alias}')
    old_pem = os.path.join(FILES, f'{old_ca}.pem')
    with open(old_pem) as f:
        if pem_body(f.read()) not in bodies:
            as_tak(['keytool', '-import', '-trustcacerts', '-file', old_pem, '-keystore', new,
                    '-alias', old_ca, '-deststorepass', password, '-noprompt'])
            print(f'  carried: {old_ca}')


def drop_roots(store, password):
    """_tak_truststore_drop_roots: TAK trusts intermediates; a root in the truststore would
    admit any certificate it signed directly. Never empties the store."""
    found = entries(store, password)
    roots = [a for a, b in found.items() if cert_facts(b)['self_signed']]
    if roots and len(roots) == len(found):
        die(f'{store} holds only roots; not emptying it')
    for alias in roots:
        as_tak(['keytool', '-delete', '-alias', alias, '-keystore', store, '-storepass', password])
        print(f'  root left the truststore: {alias}')


def rebuild_p12(jks, password):
    """_tak_client_truststore_rebuild: the .p12 clients download, from the .jks, plus the root."""
    p12 = jks[:-4] + '.p12'
    tmp = p12 + '.new'
    if os.path.exists(tmp):
        os.remove(tmp)
    as_tak(['keytool', '-importkeystore', '-srckeystore', jks, '-srcstoretype', 'JKS',
            '-srcstorepass', password, '-destkeystore', tmp, '-deststoretype', 'PKCS12',
            '-deststorepass', password, '-noprompt'])
    as_tak(['keytool', '-importcert', '-alias', 'root-ca', '-file', os.path.join(FILES, 'root-ca.pem'),
            '-keystore', tmp, '-storetype', 'PKCS12', '-storepass', password, '-noprompt'])
    os.replace(tmp, p12)


# --- CoreConfig ----------------------------------------------------------------------------
def read(path):
    with open(path) as f:
        return f.read()


def write(path, text):
    st = os.stat(path)
    tmp = path + '.ca-tool'
    with open(tmp, 'w') as f:
        f.write(text)
    os.chown(tmp, st.st_uid, st.st_gid)
    os.chmod(tmp, st.st_mode & 0o7777)
    os.replace(tmp, path)


TLS = re.compile(r'(<security\b.*?<tls\b[^>]*?\btruststoreFile=")([^"]*)(")', re.S)
SIGNING = re.compile(r'(<TAKServerCAConfig\b[^>]*?\bkeystoreFile=")([^"]*)(")', re.S)
VALIDITY = re.compile(r'(<TAKServerCAConfig\b[^>]*?\bvalidityDays=")(\d+)(")', re.S)


def names(path):
    """The truststore and signing keystore a CoreConfig names (what the members copy)."""
    text = read(path)
    t, s = TLS.search(text), SIGNING.search(text)
    return (t.group(2) if t else '', s.group(2) if s else '')


def point(path, truststore, signing, old_ca=None, new_ca=None):
    """_coreconfig_point_at_ca: the TLS truststore and the signing keystore; for a rotation also
    the old CA's name wherever else it appears, and validityDays capped at the new CA's days
    left (_coreconfig_clamp_issued_validity)."""
    text = read(path)
    text = TLS.sub(lambda m: m.group(1) + truststore + m.group(3), text, count=1)
    text = SIGNING.sub(lambda m: m.group(1) + signing + m.group(3), text, count=1)
    # A rotation only, as infra-TAK's: capped every day, it would change every day.
    if old_ca and new_ca:
        text = text.replace(old_ca, new_ca)
        end = datetime.datetime.strptime(openssl_field(os.path.join(FILES, 'ca.pem'), 'enddate'),
                                          '%b %d %H:%M:%S %Y %Z')
        left = (end - now()).days - 1
        text = VALIDITY.sub(lambda m: m.group(1) + str(min(int(m.group(2)), max(left, 1))) + m.group(3),
                            text, count=1)
    if text != read(path):
        write(path, text)
        print(f'changed {path}')


def digest():
    """One sha256 of the shared set (everything but the member's own server certificate)."""
    h = hashlib.sha256()
    for f in sorted(os.listdir(FILES)):
        p = os.path.join(FILES, f)
        if os.path.isfile(p) and not OWN.match(f) and not TRANSIENT.search(f):
            h.update(f.encode() + b'\0')
            with open(p, 'rb') as fh:
                h.update(hashlib.sha256(fh.read()).digest())
    return h.hexdigest()


# --- 8446: the web certificate ---------------------------------------------------------------
# infra-TAK's install_le_cert_on_8446 puts Caddy's certificate, or an uploaded one, on 8446 of
# its own host. On a cluster member its console stands down (the certificate is the cluster's),
# so the web-cert operation (cluster-web-cert.yml) does the same on every member with these.
WEB_KEYSTORE = os.path.join(FILES, 'takserver-le.jks')
# _TAK_8446_CONNECTOR_RE: the 8446 connector, with or without a namespace prefix.
CONNECTOR_8446 = re.compile(r'<(?:[A-Za-z][\w-]*:)?connector\b[^>]*?\bport="8446"[^>]*?/\s*>')
# What TAK Server's own CoreConfig has, and infra-TAK's when 8446 serves the web certificate.
CONNECTOR_TAK = '<connector port="8446" clientAuth="false" _name="cert_https"/>'


def connector_web(password):
    return ('<connector port="8446" clientAuth="false" _name="LetsEncrypt" '
            'keystore="JKS" keystoreFile="certs/files/takserver-le.jks" '
            f'keystorePass="{password}" enableAdminUI="true" enableWebtak="true" '
            'enableNonAdminUI="false"/>')


def keystore_leaf(store, password):
    """The PEM body of the first certificate in a keystore's key entry, or ''."""
    if not os.path.exists(store):
        return ''
    r = run(['keytool', '-list', '-rfc', '-keystore', store, '-storepass:env', 'TAK_CA_TOOL_PASS'],
            check=False)
    return pem_body(r.stdout) if r.returncode == 0 and '-----BEGIN CERTIFICATE-----' in r.stdout else ''


def web_keystore(cert, key, name, password):
    """install_le_cert_on_8446 steps A and B: the PEM pair into takserver-le.jks (tak, 0640),
    unless the keystore already holds this certificate."""
    with open(cert) as f:
        leaf = pem_body(f.read())
    if leaf and leaf == keystore_leaf(WEB_KEYSTORE, password):
        print('unchanged')
        return
    tmp = WEB_KEYSTORE + '.ca-tool'
    p12 = tmp + '.p12'
    old = os.umask(0o077)
    try:
        for p in (tmp, p12):
            if os.path.exists(p):
                os.remove(p)
        run(['openssl', 'pkcs12', '-export', '-in', cert, '-inkey', key, '-out', p12,
             '-name', name, '-password', 'env:TAK_CA_TOOL_PASS'])
        run(['keytool', '-importkeystore', '-srckeystore', p12, '-srcstoretype', 'pkcs12',
             '-srcstorepass:env', 'TAK_CA_TOOL_PASS', '-destkeystore', tmp, '-deststoretype', 'JKS',
             '-deststorepass:env', 'TAK_CA_TOOL_PASS', '-noprompt'])
        if keystore_leaf(tmp, password) != leaf:
            die(f'{tmp} does not hold the certificate in {cert}')
        shutil.chown(tmp, 'tak', 'tak')
        os.chmod(tmp, 0o640)
        os.replace(tmp, WEB_KEYSTORE)
    finally:
        os.umask(old)
        for p in (tmp, p12):
            if os.path.exists(p):
                os.remove(p)
    print('changed')


def web_connector(path, on, password):
    """install_le_cert_on_8446 step C: the 8446 connector at takserver-le.jks, or back to TAK
    Server's own certificate."""
    text = read(path)
    if not CONNECTOR_8446.search(text):
        die(f'{path}: no 8446 connector')
    want = connector_web(password) if on else CONNECTOR_TAK
    new = CONNECTOR_8446.sub(lambda m: want, text, count=1)
    if new != text:
        write(path, new)
        print(f'changed {path}')


# --- TAK sign-in through Authentik (cluster-ldap.yml) --------------------------------------
# _apply_coreconfig_ldap_auth_et's attributes: TAK binds Authentik's LDAP outpost as
# adm_ldapservice, users are cn=NAME in ou=users, TAK groups are Authentik's tak_* groups.
LDAP_ATTRS = (
    ('url', None),
    ('userstring', 'cn={username},ou=users,dc=takldap'),
    ('updateinterval', '30000'),            # TAK_LDAP_UPDATE_INTERVAL_MS: milliseconds
    ('groupprefix', 'cn=tak_'),
    ('groupNameExtractorRegex', 'cn=tak_(.*?)(?:,|$)'),
    ('serviceAccountDN', 'cn=adm_ldapservice,ou=users,dc=takldap'),
    ('serviceAccountCredential', None),
    ('groupBaseRDN', 'ou=groups,dc=takldap'),
    ('userBaseRDN', 'ou=users,dc=takldap'),
    ('dnAttributeName', 'DN'),
    ('nameAttr', 'CN'),
    ('adminGroup', 'ROLE_ADMIN'),
    ('enableConnectionPool', 'true'),
)
AUTH_ATTRS = (
    ('default', 'ldap'),
    ('x509groups', 'true'),
    ('x509addAnonymous', 'false'),
    ('x509useGroupCache', 'true'),
    ('x509useGroupCacheDefaultActive', 'true'),
    ('x509checkRevocation', 'true'),
    ('x509useGroupCacheRequiresExtKeyUsage', 'false'),
)
AUTH = re.compile(r'(<auth\b[^>]*?)(\s*>)(.*?)(</auth>)', re.S)
LDAP_ELEMENT = re.compile(r'\s*<ldap\b[^>]*?/>|\s*<ldap\b[^>]*?>.*?</ldap>', re.S)
URL = re.compile(r'^ldaps?://[A-Za-z0-9.:-]+:[0-9]+$')


def xml_attr(value):
    return (value.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;')
            .replace('"', '&quot;'))


def attrs(element):
    """An element's attributes, unescaped."""
    return {k: v.replace('&quot;', '"').replace('&lt;', '<').replace('&gt;', '>').replace('&amp;', '&')
            for k, v in re.findall(r'([A-Za-z_][\w.-]*)="([^"]*)"', element)}


def set_attr(tag, name, value):
    """One attribute of an opening tag, replaced where it is, appended where it is not."""
    pair = f'{name}="{xml_attr(value)}"'
    at = re.compile(rf'\b{re.escape(name)}="[^"]*"')
    return at.sub(lambda m: pair, tag, count=1) if at.search(tag) else f'{tag} {pair}'


def ldap_auth(path, url, password):
    """CoreConfig's <auth>: Authentik's LDAP as TAK's default sign-in, with infra-TAK's attributes
    (_apply_coreconfig_ldap_auth_et). <File> stays. url None: <ldap> goes and file sign-in is
    the default again; the x509 attributes stay (they mean the same with file sign-in)."""
    text = read(path)
    m = AUTH.search(text)
    if not m:
        die(f'{path}: no <auth> element')
    tag, close, body, end = m.groups()
    values = {'url': url, 'serviceAccountCredential': password}
    want = {k: v if v is not None else values[k] for k, v in LDAP_ATTRS}
    have = LDAP_ELEMENT.search(body)
    # TAK rewrites conf/CoreConfig.xml at every start, in its own attribute order and with
    # attributes of its own: an element that already says everything asked for stays.
    if url is not None and have and all(
            attrs(have.group(0)).get(k) == v for k, v in want.items()) and len(LDAP_ELEMENT.findall(body)) == 1:
        keep = have.group(0)
    else:
        keep = None
    body = LDAP_ELEMENT.sub('', body) if keep is None else body
    if url is None:
        tag = re.sub(r'\s+default="[^"]*"', '', tag)
    else:
        if not URL.match(url):
            die(f'{url}: not an ldap:// or ldaps:// URL with a host and a port')
        if not password:
            die('no LDAP service account password on stdin')
        for name, value in AUTH_ATTRS:
            tag = set_attr(tag, name, value)
        if keep is None:
            ldap = '<ldap ' + ' '.join(f'{k}="{xml_attr(v)}"' for k, v in want.items()) + '/>'
            indent = re.search(r'\n([ \t]*)<', body)
            indent = indent.group(1) if indent else '        '
            oauth = re.search(r'\n[ \t]*<oauth\b', body)
            if oauth:
                # The schema's order is ldap, File, oauth (cluster-sso.yml's sign-in block).
                body = body[:oauth.start()] + f'\n{indent}{ldap}' + body[oauth.start():]
            else:
                outer = re.search(r'\n([ \t]*)$', body)
                body = body.rstrip() + f'\n{indent}{ldap}\n' + (outer.group(1) if outer else '    ')
    new = text[:m.start()] + tag + close + body + end + text[m.end():]
    if new != text:
        write(path, new)
        print(f'changed {path}')


def infratak_sso():
    """infra-TAK's modules/takserver_sso.py, from the console's checkout (TAK_CA_TOOL_INFRATAK: the tests')."""
    sys.path.insert(0, os.environ.get('TAK_CA_TOOL_INFRATAK', '/opt/infratak'))
    from modules import takserver_sso
    return takserver_sso


def oauth_sso(path, spec):
    """CoreConfig's <oauth>: TAK Server's sign-in through Authentik (cluster-sso.yml), the block
    infra-TAK's console writes on one server, made by infra-TAK's own module (the console's
    checkout on this member, modules/takserver_sso.py). spec None: no block. Else spec has
    tak_host, authentik_host, client_id and client_secret."""
    sso = infratak_sso()
    text = read(path)
    if spec is None:
        new = sso.remove_blocks(text)
    else:
        with open(os.environ.get('TAK_CA_TOOL_XSD', '/opt/tak/CoreConfig.xsd'), encoding='utf-8', errors='replace') as f:
            features = sso.schema_features(f.read())
        args = (features, spec['tak_host'], spec['authentik_host'], spec['client_id'], spec['client_secret'])
        if sso.block_matches(text, *args):
            return
        try:
            new = sso.insert_block(text, sso.build_block(*args))
        except sso.SsoConfigError as e:
            die(f'{path}: {e}')
    if new != text:
        write(path, new)
        print(f'changed {path}')


def oauth_name(path):
    """The Authentik address a CoreConfig's <oauth> discovers, or nothing."""
    block = infratak_sso().parse_block(read(path))
    return (block or {}).get('discovery', {}).get('configurationUri', '')


def ldap_url(path):
    """The LDAP URL a CoreConfig signs in through, or nothing."""
    m = AUTH.search(read(path))
    ldap = re.search(r'<ldap\b[^>]*?\burl="([^"]*)"', m.group(3)) if m else None
    return ldap.group(1) if ldap and m and re.search(r'\bdefault="ldap"', m.group(1)) else ''


# --- a user's certificates and connections (cluster-directory-user.yml) -------------------------
API = 'https://127.0.0.1:8443/Marti/api'


def curl_config(password):
    """curl's settings for TAK's admin certificate, read from stdin: never on a command line."""
    quoted = password.replace('\\', '\\\\').replace('"', '\\"')
    return f'cert-type = "P12"\ncert = "{FILES}/admin.p12:{quoted}"\n'


def tak_api(path, password, method='GET'):
    """TAK's API on this member, as TAK's admin certificate."""
    r = run(['curl', '-sfk', '-X', method, '-K', '-', API + path], stdin=curl_config(password), check=False)
    if r.returncode != 0:
        die(f'TAK API {method} {path}: curl exit {r.returncode}')
    return r.stdout


def listed(body):
    """A TAK API answer's list: the body itself, or its data."""
    data = json.loads(body)
    return data.get('data', []) if isinstance(data, dict) else data


def source(sub):
    """Where a connection comes from, as its member sees it (address:port), or nothing."""
    address = (sub.get('ipAddress') or '').strip()
    return f"{address}:{sub['port']}" if address and sub.get('port') not in (None, '') else ''


def user_connections(subs, user, clients):
    """The sources and clients of the user's connections in subscriptions/all: those under the
    user's name, and those of a client the user had (TAK blanks the name of a connection once the
    directory disables its user)."""
    mine = [s for s in subs if s.get('username') == user or (s.get('clientUid') or '') in clients - {''}]
    return {source(s) for s in mine} - {''}, {s['clientUid'] for s in mine if s.get('clientUid')}


def user_certs(certs, user):
    """The ids, and enrolling clients, of the user's certificates in certadmin's list."""
    mine = [c for c in certs if c.get('userDn') == user]
    return [str(c['id']) for c in mine], {c['clientUid'] for c in mine if c.get('clientUid')}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest='cmd', required=True)
    sub.add_parser('mode', help='who signed the server certificate: root, intermediate, unknown')
    p = sub.add_parser('issue-server', help='reissue the server certificate')
    p.add_argument('signer', choices=['root', 'intermediate'])
    p = sub.add_parser('client-names', help='the client certificates in the folder')
    p.add_argument('--skip', default='')
    p = sub.add_parser('reissue-clients', help='makeCert.sh client NAME for each one')
    p.add_argument('--skip', default='')
    p = sub.add_parser('make-client', help='makeCert.sh client NAME')
    p.add_argument('name')
    sub.add_parser('root-dependents', help='client certificates the root signed directly')
    p = sub.add_parser('carry-forward', help="the live truststore's CAs into the new one")
    p.add_argument('new'), p.add_argument('prev'), p.add_argument('old_ca')
    p = sub.add_parser('drop-roots', help='roots out of a truststore')
    p.add_argument('store')
    p = sub.add_parser('remove', help='one CA out of a truststore (Revoke Old CA)')
    p.add_argument('store'), p.add_argument('alias')
    p = sub.add_parser('aliases', help="a truststore's entries: alias, CN, self-signed")
    p.add_argument('store')
    p = sub.add_parser('rebuild-p12', help="the clients' .p12 truststore from the .jks")
    p.add_argument('store')
    p = sub.add_parser('names', help="the truststore and signing keystore a CoreConfig names")
    p.add_argument('coreconfig')
    p = sub.add_parser('point', help='a CoreConfig at a truststore and signing keystore')
    p.add_argument('coreconfig'), p.add_argument('truststore'), p.add_argument('signing')
    p.add_argument('--rename', nargs=2, metavar=('OLD', 'NEW'))
    sub.add_parser('digest', help="the shared set's sha256")
    p = sub.add_parser('check-name', help='a new CA name infra-TAK would accept')
    p.add_argument('name')
    p = sub.add_parser('web-keystore', help="a PEM certificate and key into 8446's takserver-le.jks")
    p.add_argument('cert'), p.add_argument('key'), p.add_argument('name')
    p = sub.add_parser('web-connector', help="a CoreConfig's 8446 connector: web certificate or TAK's own")
    p.add_argument('coreconfig'), p.add_argument('use', choices=['web', 'tak'])
    p = sub.add_parser('ldap-auth', help="a CoreConfig's sign-in: Authentik's LDAP (password on stdin) or file")
    p.add_argument('coreconfig'), p.add_argument('url', help="ldap://HOST:PORT, or 'off'")
    p = sub.add_parser('ldap-url', help='the LDAP URL a CoreConfig signs in through, or nothing')
    p.add_argument('coreconfig')
    p = sub.add_parser('oauth-sso', help="a CoreConfig's sign-in through Authentik: infra-TAK's <oauth> (JSON on stdin), or 'off'")
    p.add_argument('coreconfig'), p.add_argument('state', choices=['on', 'off'])
    p = sub.add_parser('oauth-url', help="the Authentik address a CoreConfig's <oauth> discovers, or nothing")
    p.add_argument('coreconfig')
    p = sub.add_parser('user-connections', help="a user's connections, as JSON sources and clients")
    p.add_argument('user'), p.add_argument('--clients', default='', help='clients known to be the user\'s')
    p.add_argument('--watch', type=int, default=0, help='seconds to keep looking: TAK lists late')
    p = sub.add_parser('user-certs', help="the certificates TAK issued a user, as JSON; --revoke them")
    p.add_argument('user'), p.add_argument('--revoke', action='store_true')
    p = sub.add_parser('still-listed', help='those of the sources TAK still lists')
    p.add_argument('sources', nargs='*')
    a = ap.parse_args()
    if a.cmd == 'ldap-url':      # no certificate password needed: nothing here runs as tak
        print(ldap_url(a.coreconfig))
        return
    if a.cmd == 'oauth-url':
        print(oauth_name(a.coreconfig))
        return
    if a.cmd == 'oauth-sso':
        oauth_sso(a.coreconfig, json.loads(sys.stdin.read()) if a.state == 'on' else None)
        return
    if a.cmd == 'ldap-auth':
        ldap_auth(a.coreconfig, None if a.url == 'off' else a.url,
                  None if a.url == 'off' else sys.stdin.read().strip())
        return
    password = cert_password()
    # For keytool's -storepass:env and openssl's env: - never on a command line, which every
    # local account can read in ps.
    os.environ['TAK_CA_TOOL_PASS'] = password

    if a.cmd == 'user-connections':
        clients = set(filter(None, a.clients.split(',')))
        sources, end = set(), time.monotonic() + a.watch
        while True:
            found, seen = user_connections(listed(tak_api('/subscriptions/all', password)), a.user, clients)
            sources |= found
            clients |= seen
            if time.monotonic() >= end:
                break
            time.sleep(5)
        print(json.dumps({'sources': sorted(sources), 'clients': sorted(clients)}))
    elif a.cmd == 'user-certs':
        ids, clients = user_certs(listed(tak_api('/certadmin/cert/active', password)), a.user)
        if a.revoke and ids:
            tak_api('/certadmin/cert/revoke/' + ','.join(ids), password, method='DELETE')
        print(json.dumps({'ids': ids, 'clients': sorted(clients), 'revoked': a.revoke and bool(ids)}))
    elif a.cmd == 'still-listed':
        now_listed = {source(s) for s in listed(tak_api('/subscriptions/all', password))}
        print(json.dumps(sorted(set(a.sources) & now_listed)))
    elif a.cmd == 'mode':
        print(mode())
    elif a.cmd == 'issue-server':
        issue_server(a.signer)
    elif a.cmd == 'client-names':
        print('\n'.join(client_names(set(filter(None, a.skip.split(','))))))
    elif a.cmd == 'reissue-clients':
        failed = []
        for n in client_names(set(filter(None, a.skip.split(',')))):
            try:
                make_cert('client', n)
                print(f'  reissued: {n}')
            except SystemExit:
                failed.append(n)
        if failed:
            print(f'  NOT reissued: {", ".join(failed)}')
    elif a.cmd == 'make-client':
        make_cert('client', a.name)
    elif a.cmd == 'root-dependents':
        print('\n'.join(root_dependents()))
    elif a.cmd == 'carry-forward':
        carry_forward(a.new, a.prev, a.old_ca, password)
    elif a.cmd == 'drop-roots':
        drop_roots(a.store, password)
    elif a.cmd == 'remove':
        found = {k.lower(): k for k in entries(a.store, password)}
        if a.alias.lower() not in found:
            die(f'{a.alias} is not in {a.store}')
        as_tak(['keytool', '-delete', '-alias', found[a.alias.lower()], '-keystore', a.store,
                '-storepass', password])
    elif a.cmd == 'aliases':
        for alias, body in entries(a.store, password).items():
            f = cert_facts(body)
            print(f'{alias}\t{f["cn"]}\t{"root" if f["self_signed"] else "ca"}\t{body[:64]}')
    elif a.cmd == 'rebuild-p12':
        rebuild_p12(a.store, password)
    elif a.cmd == 'names':
        print('\n'.join(names(a.coreconfig)))
    elif a.cmd == 'point':
        old, new = a.rename if a.rename else (None, None)
        point(a.coreconfig, a.truststore, a.signing, old, new)
    elif a.cmd == 'digest':
        print(digest())
    elif a.cmd == 'web-keystore':
        web_keystore(a.cert, a.key, a.name, password)
    elif a.cmd == 'web-connector':
        web_connector(a.coreconfig, a.use == 'web', password)
    elif a.cmd == 'check-name':
        if not CA_NAME.match(a.name):
            die(f'{a.name}: letters, digits, dots and dashes, 1-64, starting with a letter or digit')
        taken = [f for f in os.listdir(FILES)
                 if f.lower().startswith(a.name.lower() + '.') or f.lower().startswith(a.name.lower() + '-')
                 or f.lower().startswith(f'truststore-{a.name.lower()}.')]
        if taken:
            die(f'{a.name} is already in the certificate folder ({taken[0]}): choose another name')


if __name__ == '__main__':
    main()
