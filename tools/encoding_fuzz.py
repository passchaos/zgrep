#!/usr/bin/env python3
"""Seeded malformed-byte differential checks against ripgrep 16."""
import argparse
import base64
import json
import os
import random
import subprocess
from pathlib import Path
from differential import executable, file_sha256, utc_now

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--zgrep', default='zig-out/bin/zgrep')
    parser.add_argument('--rg', default='/home/passchaos/Work/ripgrep/target/release/rg')
    parser.add_argument('--cases', type=int, default=80, help='random inputs per encoding')
    parser.add_argument('--seed', type=int, default=20261215)
    parser.add_argument('--output')
    args = parser.parse_args()
    zgrep, rg = executable(args.zgrep), executable(args.rg)
    binaries = {'zgrep': zgrep, 'rg': rg}
    hashes = {name: file_sha256(path) for name, path in binaries.items()}
    environment = dict(os.environ)
    environment.pop('RIPGREP_CONFIG_PATH', None)
    randomizer = random.Random(args.seed)
    report = {'kind': 'zgrep-encoding-malformed-differential', 'seed': args.seed,
              'started_at_utc': utc_now(), 'executables': binaries, 'sha256_start': hashes, 'failures': []}
    count = 0
    encodings = ('utf-8', 'utf-16le', 'utf-16be', 'gbk', 'gb18030', 'big5', 'shift_jis', 'euc-jp', 'euc-kr', 'iso-2022-jp')
    boundary = (b'\x81\x30\x7f', b'\x81\x30\x81A', b'\x8f\x00', b'\x8f\xa1', b'\x8e\x00',
                b'\xe0\x80', b'\xf0\x9fA', b'\x1b\x24', b'\x1b\x24B\x24', b'\x1b\x28B\x1b\x28B')
    for encoding in encodings:
        samples = list(boundary) + [bytes(randomizer.randrange(256) for _ in range(randomizer.randrange(25))) for _ in range(args.cases)]
        for data in samples:
            results = {name: subprocess.run([path, '--no-mmap', '-a', '-E', encoding, '-n', '-b', '--column', '', '-'],
                                           input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                           timeout=10, env=environment) for name, path in binaries.items()}
            count += 1
            reference, actual = results['rg'], results['zgrep']
            if (reference.returncode, reference.stdout) != (actual.returncode, actual.stdout):
                report['failures'].append({'encoding': encoding, 'input_base64': base64.b64encode(data).decode(),
                    **{name: {'returncode': result.returncode, 'stdout_base64': base64.b64encode(result.stdout).decode(),
                              'stdout': result.stdout.decode('utf-8', 'backslashreplace'),
                              'stderr': result.stderr.decode('utf-8', 'backslashreplace')} for name, result in results.items()}})
    report['sha256_end'] = {name: file_sha256(path) for name, path in binaries.items()}
    report['binary_integrity_verified'] = hashes == report['sha256_end']
    report['finished_at_utc'] = utc_now()
    report['summary'] = {'total': count, 'passed': count-len(report['failures']), 'failed': len(report['failures'])}
    text = json.dumps(report, ensure_ascii=False, indent=2) + '\n'
    if args.output:
        path = Path(args.output); path.parent.mkdir(parents=True, exist_ok=True); path.write_text(text)
    print(text, end='')
    return 0 if not report['failures'] and report['binary_integrity_verified'] else 1

if __name__ == '__main__':
    raise SystemExit(main())
