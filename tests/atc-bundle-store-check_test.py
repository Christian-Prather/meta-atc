"""Test of atc_bundle_store_check in recipes-core/bundles/atc-bundle.bb.

The test takes the function text from the recipe and runs it with a stand-in
for bitbake's `d` and `bb`, on sparse files. Each case also runs on a changed
function, and must fail there.

Usage: atc-bundle-store-check_test.py <atc-bundle.bb>
"""

import os
import re
import shutil
import sys
import tempfile
import types

MIB = 1048576

recipe = open(sys.argv[1]).read()
match = re.search(r'^python atc_bundle_store_check\(\) \{\n(.*?)^\}$', recipe, re.S | re.M)
if not match:
    sys.exit('FAIL: the recipe has no atc_bundle_store_check')
body = match.group(1)
if not re.search(r'^do_bundle\[postfuncs\] \+= "atc_bundle_store_check"$', recipe, re.M):
    sys.exit('FAIL: do_bundle does not run atc_bundle_store_check')


def warnings(text, size_mib, uda_size=None, slot_delta='1'):
    """The warnings of the function for a bundle of size_mib."""
    out = []
    b = tempfile.mkdtemp()
    try:
        with open(os.path.join(b, 'bundle.raucb'), 'wb') as f:
            f.truncate(size_mib * MIB)
        values = {'B': b, 'ATC_TEGRA_UDA_SIZE': uda_size, 'ATC_OS_SLOT_DELTA': slot_delta}
        d = types.SimpleNamespace(getVar=values.get)
        bb = types.SimpleNamespace(warn=out.append)
        exec('def check(d, bb):\n' + text, scope := {})
        scope['check'](d, bb)
    finally:
        shutil.rmtree(b)
    return out


def problem(text):
    """The first wrong result of the function, or None."""
    # 3 x 887 MiB + 1 GiB is just below 90% of 4 GiB, and 888 MiB is above.
    for slot_delta in ('1', '0'):
        if warnings(text, 887, slot_delta=slot_delta):
            return 'a bundle that fits gives a warning'
        out = warnings(text, 888, slot_delta=slot_delta)
        if len(out) != 1 or '888 MiB' not in out[0] or '4096 MiB' not in out[0]:
            return 'a bundle that does not fit, ATC_OS_SLOT_DELTA = %s, gives %r' % (slot_delta, out)
        if ('set ATC_OS_SLOT_DELTA' in out[0]) != (slot_delta == '1'):
            return 'wrong advice with ATC_OS_SLOT_DELTA = %s' % slot_delta
    if warnings(text, 888, str(8192 * MIB)):
        return 'a larger UDA still gives a warning'
    if not warnings(text, 2200, str(8192 * MIB)):
        return 'a bundle too large for a larger UDA gives no warning'
    return None


failures = 0
found = problem(body)
if found:
    print('FAIL: ' + found, file=sys.stderr)
    failures += 1
else:
    print('ok: the warning comes at the right size')

for name, old, new, want in (
    ('no earlier bundle', '3 * size', '2 * size', 'that does not fit'),
    ('no check with the slot delta', '    import os\n',
     "    import os\n    if d.getVar('ATC_OS_SLOT_DELTA') == '1':\n        return\n", 'that does not fit'),
    ('the same advice always', "if d.getVar('ATC_OS_SLOT_DELTA') == '1':", 'if True:', 'wrong advice'),
    ('no margin', ' + 1073741824', '', 'that does not fit'),
    ('the whole partition', ' * 9 // 10', '', 'that does not fit'),
    ('a fixed store size', "int(d.getVar('ATC_TEGRA_UDA_SIZE') or 4294967296)", '4294967296', 'a larger UDA'),
):
    changed = body.replace(old, new)
    found = problem(changed)
    if changed == body or not found or want not in found:
        print('FAIL: mutation "%s": %s' % (name, found), file=sys.stderr)
        failures += 1
    else:
        print('ok: mutation "%s" is caught: %s' % (name, found))

if failures:
    sys.exit('atc-bundle-store-check_test: %d failure(s)' % failures)
print('atc-bundle-store-check_test: OK')
