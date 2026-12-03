#!/usr/bin/env python3
"""Fixture-only checks; sockets are created without binding or connecting."""
import errno
import os
import resource
import socket

with open('/proc/self/status', encoding='utf-8') as process_status:
    fields = dict(line.split(':', 1) for line in process_status if ':' in line)
assert fields['NoNewPrivs'].strip() == '1'
assert resource.getrlimit(resource.RLIMIT_NOFILE) == (65536, 65536)

for family in (socket.AF_INET, socket.AF_INET6):
    with socket.socket(family):
        pass
try:
    with socket.socket(socket.AF_UNIX):
        pass
except OSError as failure:
    assert failure.errno in (errno.EPERM, errno.EACCES, errno.EAFNOSUPPORT), failure
else:
    raise AssertionError('AF_UNIX socket was allowed inside the restricted unit')

original_policy = os.sched_getscheduler(0)
original_parameter = os.sched_getparam(0)
try:
    os.sched_setscheduler(0, os.SCHED_FIFO, os.sched_param(1))
except PermissionError:
    pass
else:
    os.sched_setscheduler(0, original_policy, original_parameter)
    raise AssertionError('realtime scheduling was allowed')
print('effective NoNewPrivileges, descriptor limit, address-family behavior and realtime denial passed')
