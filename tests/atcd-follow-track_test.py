"""Test of the blob URLs that recipes-core/atc/atcd_0.1.0.bb fetches.

The test covers two things: what atcd_follow_track does with an index, and the
URLs of SRC_URI as the recipe writes them now. It runs the Python functions of
the recipe with a stand-in for bitbake's `d` and `bb`, on an index in a local
directory. It also runs on changed recipes, and must fail there.

It does not parse bitbake syntax. An override, an append or another form that
the recipe does not use now is outside this test.

Usage: atcd-follow-track_test.py <atcd_0.1.0.bb>
"""

import copy
import http.server
import json
import os
import re
import string
import sys
import tempfile
import threading
import types
import unittest.mock
import urllib.error

OLD = 'https://atc.dev/agency/blobs/sha256/'
CI = 'https://atc.dev/agency/ci/blobs/sha256/'
TARGETS = {'x86-64': 'linux-x86_64-musl', 'aarch64': 'linux-aarch64-musl'}

recipe_path = sys.argv[1]
recipe = open(recipe_path).read()
pinned_index = json.load(open(os.path.join(os.path.dirname(recipe_path), 'files/atcd-release/index.json')))
installer = re.search(r'^ATCD_INSTALLER_SHA256 = "(.*)"$', recipe, re.M).group(1)
installer = '%s%s;downloadfilename=install-atcd-%s.sh;sha256sum=%s' % (OLD, installer, installer, installer)
FOLLOW = r'^def atcd_follow_track\(d\):\n(?:(?: .*)?\n)+'
# A skip message can hold text from the server. It must have plain characters only.
PLAIN = r'''[A-Za-z0-9_ \[\]().,:;/'"%=+?-]+'''
SPECIAL = string.punctuation + '\x1b\u00e9'


class SkipRecipe(Exception):
    pass


class WrongIndex(Exception):
    pass


class Data:
    """The variables of the recipe, in the forms that it uses now, with one architecture override."""

    def __init__(self, text, arch, **settings):
        joined = text.replace('\\\n', '')
        self.values = {}
        for name, op, value in re.findall(r'^([A-Z0-9_]+(?::[a-z0-9-]+)?) (\?=|=|\+=) "(.*)"$', joined, re.M):
            if op == '+=':
                value = self.values.get(name, '') + ' ' + value
            self.values[name] = value
        self.values.update(settings)
        self.arch = arch

    def getVar(self, name):
        value = self.values.get(name + ':' + self.arch, self.values.get(name))
        return value and re.sub(r'\$\{([A-Z0-9_]+)\}', lambda m: self.getVar(m.group(1)) or '', value)

    def setVar(self, name, value):
        self.values[name] = value

    def prependVar(self, name, value):
        self.values[name] = value + self.values.get(name, '')


class Redirect(http.server.BaseHTTPRequestHandler):
    """Redirects each index URL to a second path, which serves a good index."""

    def do_GET(self):
        body = json.dumps(index_at(CI, CI, CI)).encode()
        self.send_response(200 if self.path.startswith('/second') else 302)
        self.send_header('Location', '/second' + self.path)
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass


def fetched(text, arch, index=None, base=None):
    """The SRC_URI entries that are not in the layer: of the pin, or of a followed index."""
    with tempfile.TemporaryDirectory() as tmp:
        d = Data(text, arch)
        if index is not None:
            os.mkdir(os.path.join(tmp, 'nightly'))
            for name, content in (('index.json', json.dumps(index)), ('index.json.sig', 'sig')):
                with open(os.path.join(tmp, 'nightly', name), 'w') as f:
                    f.write(content)
            d = Data(text, arch, ATCD_FOLLOW_TRACK='nightly', ATCD_BASE_URL=base or 'file://' + tmp,
                     ATCD_FOLLOW_DIR=os.path.join(tmp, 'follow'))
        bb = types.SimpleNamespace(
            parse=types.SimpleNamespace(SkipRecipe=SkipRecipe),
            fetch2=types.SimpleNamespace(NetworkAccess=OSError, check_network_access=lambda *a: None),
            utils=types.SimpleNamespace(mkdirhier=lambda p: os.makedirs(p, exist_ok=True)),
            debug=lambda *a: None)
        body = re.search(FOLLOW, text, re.M).group(0)
        exec(body, scope := {'bb': bb})
        # bitbake runs each anonymous function, in the order of the recipe.
        for hook in re.findall(r'^python \(\) \{\n(.*?)^\}$', text, re.S | re.M):
            exec('def hook(d):\n' + hook, scope)
            scope['hook'](d)
        if index is not None:
            # do_compile gives the track, and the index that FILESEXTRAPATHS finds first, to install-atcd.sh.
            release = os.path.join((d.getVar('FILESEXTRAPATHS') or '').split(':')[0], 'atcd-release')
            for name in ('index.json', 'index.json.sig'):
                with open(os.path.join(tmp, 'nightly', name)) as f:
                    want = f.read()
                path = os.path.join(release, name)
                if not os.path.exists(path) or open(path).read() != want:
                    raise WrongIndex('the build does not get the %s of the track' % name)
            if d.getVar('ATCD_TRACK') != 'nightly':
                raise WrongIndex('the build gets the track %s' % d.getVar('ATCD_TRACK'))
    return {u for u in d.getVar('SRC_URI').split() if not u.startswith('file://')}


def entries(index, arch):
    """The SRC_URI entries that a build for arch must have. The tasks read these file names."""
    target = TARGETS[arch]
    out = {installer}
    for product, t, name in (('agency/atcd', target, 'atcd-%s-%s' % (index['version'], target)),
                             ('agency/podman', target, 'podman-SHA.tar.zst'),
                             ('agency/atcd-boot-confirm', 'any', 'atcd-boot-confirm-SHA.sh')):
        entry = index['artifacts'][product][t]
        sha = entry['digest'].split(':')[1]
        out.add('%s;downloadfilename=%s;sha256sum=%s%s' % (
            entry['url'], name.replace('SHA', sha), sha, ';unpack=0' if product == 'agency/podman' else ''))
    return out


def index_at(atcd, guard, podman):
    """A nightly index with the blobs of each artifact at the given prefix."""
    artifacts, n = {}, 0
    for name, targets, prefix in (('agency/atcd', TARGETS.values(), atcd), ('agency/podman', TARGETS.values(), podman),
                                  ('agency/atcd-boot-confirm', ['any'], guard)):
        artifacts[name] = {}
        for target in targets:
            n += 1
            artifacts[name][target] = {'digest': 'sha256:%064x' % n, 'url': prefix + '%064x' % n}
    return {'track': 'nightly', 'version': '9.9.9', 'artifacts': artifacts}


def not_skipped(text, index, base=None):
    """Why the recipe does not safely refuse the index, or None."""
    try:
        fetched(text, 'x86-64', index, base)
    except SkipRecipe as e:
        return None if re.fullmatch(PLAIN, str(e)) else 'the skip message is not plain: %r' % str(e)
    except WrongIndex:
        pass
    return 'the recipe is not skipped'


def refused(good):
    """Each index that the recipe must refuse, with a name. All other fields agree with the bad one."""
    for product, targets in good['artifacts'].items():
        for target, entry in targets.items():
            sha = entry['digest'].split(':')[1]
            changes = [
                ('foreign host', {'url': CI.replace('atc.dev', 'example.com') + sha}),
                ('host with another character', {'url': CI.replace('atc.dev', 'atcxdev') + sha}),
                ('host with a suffix', {'url': CI.replace('atc.dev', 'atc.dev.example.com') + sha}),
                ('http', {'url': CI.replace('https', 'http') + sha}),
                ('other path', {'url': 'https://atc.dev/agency/pr/blobs/sha256/' + sha}),
                ('digest of another blob', {'url': CI + 'f' * 64}),
                ('parameter in the url', {'url': CI + sha + ';name=x'}),
                ('newline in the url', {'url': CI + sha + '\n'}),
                ('list as the url', {'url': [CI + sha]}),
                ('no url', {'url': None}),
                ('special characters in the url', {'url': CI + SPECIAL}),
            ]
            for name, bad in (('parameter in the digest', sha + ';name=x'), ('newline in the digest', sha + '\n'),
                              ('upper case digest', 'F' * 64), ('special characters in the digest', SPECIAL)):
                changes.append((name, {'digest': 'sha256:' + bad, 'url': CI + bad}))
            for name, change in changes:
                index = copy.deepcopy(good)
                index['artifacts'][product][target].update(change)
                yield '%s, %s %s' % (name, product, target), index
    for name, change in (('parameter in the version', {'version': '9.9.9;name=x'}),
                         ('newline in the version', {'version': '9.9.9\n'}),
                         ('path in the version', {'version': '../x'}),
                         ('special characters in the version', {'version': '9.9.9' + SPECIAL}),
                         ('no url key', {'artifacts': {**good['artifacts'], 'agency/podman': {
                             t: {'digest': e['digest']} for t, e in good['artifacts']['agency/podman'].items()}}}),
                         ('other track', {'track': 'stable'}),
                         ('special characters in the track', {'track': SPECIAL})):
        yield name, {**good, **change}


def problem(text):
    """The first wrong result of the recipe, or None."""
    if re.search(FOLLOW, text, re.M).group(0).count('SkipRecipe(') != 1:
        return 'a skip message has no filter'
    one_target = index_at(OLD, OLD, OLD)
    for product in ('agency/atcd', 'agency/podman'):
        entry = one_target['artifacts'][product]['linux-x86_64-musl']
        entry['url'] = entry['url'].replace(OLD, CI)
    for arch in TARGETS:
        for name, index in (('old path', index_at(OLD, OLD, OLD)), ('CI path', index_at(CI, CI, CI)),
                            ('CI path for atcd only', index_at(CI, OLD, OLD)),
                            ('CI path for the guard only', index_at(OLD, CI, OLD)),
                            ('CI path for podman only', index_at(OLD, OLD, CI)),
                            ('CI path for x86-64 only', one_target)):
            want = entries(index, arch)
            try:
                got = fetched(text, arch, index)
            except SkipRecipe as e:
                return '%s: the recipe is skipped: %s' % (name, e)
            except WrongIndex as e:
                return '%s: %s' % (name, e)
            if got != want:
                return '%s: the recipe fetches %s' % (name, sorted(got - want))
    good = index_at(CI, CI, CI)
    for name, index in refused(good):
        found = not_skipped(text, index)
        if found:
            return '%s: %s' % (name, found)
    # The server writes the reason of an HTTP error.
    error = urllib.error.HTTPError('https://atc.dev/', 500, SPECIAL, {}, None)
    with unittest.mock.patch('urllib.request.OpenerDirector.open', side_effect=error):
        found = not_skipped(text, good)
    if found:
        return 'special characters in an HTTP error: %s' % found
    found = not_skipped(text, good, redirect_url)
    if found:
        return 'redirect of the index: %s' % found
    for arch in TARGETS:
        if fetched(text, arch) != entries(pinned_index, arch):
            return 'the pin does not fetch the URLs of its index'
    return None


server = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Redirect)
threading.Thread(target=server.serve_forever, daemon=True).start()
redirect_url = 'http://127.0.0.1:%d' % server.server_port

failures = 0
found = problem(recipe)
if found:
    print('FAIL: ' + found, file=sys.stderr)
    failures += 1
else:
    print('ok: the recipe fetches the URLs of the index, and refuses any other')

SKIP_FILTER = r"""re.sub(r'''[^A-Za-z0-9_ \[\]().,:;/'"%=+-]''', '?', message)"""
URL_CHECK = "if url == 'https://atc.dev/agency/%s/sha256/%s' % (blob_dir, digest.group(1)):"
for name, old, new, want in (
    ('no CI path', "('blobs', 'ci/blobs')", "('blobs',)", 'CI path: the recipe is skipped'),
    ('no old path', "('blobs', 'ci/blobs')", "('ci/blobs',)", 'old path: the recipe is skipped'),
    ('follow mode never runs', '        atcd_follow_track(d)\n', '        pass\n', 'does not get the index.json'),
    ('a fixed path for atcd', 'agency/${ATCD_BLOB_DIR}/', 'agency/blobs/', 'CI path: the recipe fetches'),
    ('a fixed path for the guard', 'agency/${ATCD_GUARD_BLOB_DIR}/', 'agency/blobs/', 'CI path: the recipe fetches'),
    ('a fixed path for podman', 'agency/${ATCD_PODMAN_BLOB_DIR}/', 'agency/blobs/', 'CI path: the recipe fetches'),
    ('the guard at the path of atcd', 'agency/${ATCD_GUARD_BLOB_DIR}/', 'agency/${ATCD_BLOB_DIR}/', 'atcd only'),
    ('atcd at the path of the guard', "'ATCD_BLOB_DIR:' + override, blob_dir", "'ATCD_BLOB_DIR:' + override, guard_dir",
     'atcd only'),
    ('one path for both targets', "'ATCD_PODMAN_BLOB_DIR:' + override", "'ATCD_PODMAN_BLOB_DIR'", 'x86-64 only'),
    ('no filter of the message', SKIP_FILTER, 'message', 'the skip message is not plain'),
    *(('%s in the message' % c, '%=+-]', '%=+' + re.escape(c) + '-]', 'the skip message is not plain')
      for c in string.punctuation if not re.fullmatch(PLAIN, c)),
    ('server text in the message', "skip('atcd: cannot read", "raise bb.parse.SkipRecipe('atcd: cannot read",
     'a skip message has no filter'),
    ('a fixed message with no filter', "skip('atcd: %s changed", "raise bb.parse.SkipRecipe('atcd: %s changed",
     'a skip message has no filter'),
    ('no filter of an HTTP error', "'?', message))", "'?', message) if 'cannot read' not in message else message)",
     'special characters in an HTTP error'),
    ('a redirect', 'build_opener(NoRedirect)', 'build_opener()', 'redirect of the index'),
    ('another file name for the guard', 'downloadfilename=${ATCD_GUARD_FILE}', 'downloadfilename=guard.sh',
     'the recipe fetches'),
    ('one more fetch', 'SRC_URI += "', 'SRC_URI += "http://example.com/extra ', 'the recipe fetches'),
    ('any host', URL_CHECK, "if url and str(url).endswith('/agency/%s/sha256/%s' % (blob_dir, digest.group(1))):",
     'foreign host'),
    ('a dot that matches any character', URL_CHECK,
     "if re.fullmatch('https://atc.dev/agency/%s/sha256/%s' % (blob_dir, digest.group(1)), str(url)):",
     'host with another character'),
    ('a default for the url', "entry.get('url')", "entry.get('url', 'https://atc.dev/agency/blobs/sha256/' + digest.group(1))",
     'no url key'),
    ('the digest of any blob', URL_CHECK, "if str(url).startswith('https://atc.dev/agency/%s/sha256/' % blob_dir):",
     'digest of another blob'),
    ('any text as the digest', "r'sha256:([0-9a-f]{64})'", "r'sha256:(.*)'", 'parameter in the digest'),
    ('any 64 characters as the digest', "r'sha256:([0-9a-f]{64})'", "r'sha256:(.{64})'", 'upper case digest'),
    ('any text as the version', "r'[0-9A-Za-z][0-9A-Za-z.+_-]*', version", "r'.*', version",
     'parameter in the version'),
    ('a version check that allows a newline', "re.fullmatch(r'[0-9A-Za-z][0-9A-Za-z.+_-]*', version)",
     "re.match(r'[0-9A-Za-z][0-9A-Za-z.+_-]*$', version)", 'newline in the version'),
    ('any host that starts with atc.dev', URL_CHECK,
     "if str(url).startswith('https://atc.dev') and str(url).endswith('/agency/%s/sha256/%s' % (blob_dir, digest.group(1))):",
     'host with a suffix'),
    ('the index of the pin', "    d.prependVar('FILESEXTRAPATHS', release + ':')\n", '', 'does not get the index.json'),
    ('no signature file', "(('index.json', index), ('index.json.sig', sig))", "(('index.json', index),)",
     'does not get the index.json.sig'),
    ('an empty index file', 'f.write(data)', "f.write(b'')", 'does not get the index.json'),
    ('the track of the pin', "    d.setVar('ATCD_TRACK', track)\n", '', 'the build gets the track stable'),
    ('any track', "if doc['track'] != track:", 'if False:', 'other track'),
    ('a pin at another path', 'ATCD_PODMAN_BLOB_DIR = "', 'ATCD_PODMAN_BLOB_DIR = "x/', 'the pin'),
    ('the installer at the CI path', 'agency/blobs/sha256/${ATCD_INSTALLER_SHA256}',
     'agency/ci/blobs/sha256/${ATCD_INSTALLER_SHA256}', 'the recipe fetches'),
):
    changed = recipe.replace(old, new)
    found = problem(changed)
    if changed == recipe or not found or want not in found:
        print('FAIL: mutation %r: %s' % (name, found), file=sys.stderr)
        failures += 1
    else:
        print('ok: mutation %r is caught: %s' % (name, found))

if failures:
    sys.exit('atcd-follow-track_test: %d failure(s)' % failures)
print('atcd-follow-track_test: OK')
