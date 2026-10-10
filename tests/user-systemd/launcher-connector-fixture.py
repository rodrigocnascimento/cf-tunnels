#!/usr/bin/env python3
"""Sample-data connector only: no account/API/DNS requests or network bindings."""
import fcntl
import json
import os
import pathlib
import runpy
import time
import sys

args = sys.argv[1:]
assert len(args) == 14, args
assert args[:3] == ['tunnel', '--no-autoupdate', '--config'], args
assert args[4:6] == ['run', '--credentials-file'], args
assert args[7:13] == ['--credentials-contents', '', '--token', '', '--token-file', ''], args
uuid = args[-1]
assert uuid in ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa', 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb')
assert not any(name.startswith('TUNNEL_') for name in os.environ)
assert 'BASH_ENV' not in os.environ
runpy.run_path('/opt/verify-sandbox.py')
with open('/proc/self/cgroup', encoding='utf-8') as source:
    cgroup = next(line.strip().split('::', 1)[1] for line in source if line.startswith('0::'))
assert pathlib.Path('/sys/fs/cgroup' + cgroup + '/memory.max').read_text().strip() == '268435456'
# Startup must release its validation lock before becoming a resident connector.
lock_path = pathlib.Path(os.environ['HOME']) / '.local/state/cftunnel/install/lock'
with lock_path.open('rb') as lock:
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    fcntl.flock(lock, fcntl.LOCK_UN)
os.umask(0o077)
report = pathlib.Path(os.environ['HOME']) / ('cftunnel-launcher-sample-' + uuid + '.json')
report.write_text(json.dumps({'sample_data': True, 'pid': os.getpid(), 'args': args}), encoding='utf-8')
print('packaged launcher reached isolated sample connector; no network operations', flush=True)
while True:
    time.sleep(1)
