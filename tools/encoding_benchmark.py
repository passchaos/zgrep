#!/usr/bin/env python3
"""Verify and measure explicit-encoding file searches with alternating samples."""
import argparse
import hashlib
import json
import os
import statistics
import subprocess
import tempfile
import time
from pathlib import Path
from benchmark import run, summarize
from differential import ENCODING_SPECS, encode_fixture, executable, file_sha256, utc_now

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--zgrep', default='zig-out/bin/zgrep')
    parser.add_argument('--rg', default='/home/passchaos/Work/ripgrep/target/release/rg')
    parser.add_argument('--encoding', action='append', choices=list(ENCODING_SPECS))
    parser.add_argument('--size-mib', type=int, default=8)
    parser.add_argument('--samples', type=int, default=7)
    parser.add_argument('--cpu', type=int)
    parser.add_argument('--timeout', type=float, default=120)
    parser.add_argument('--build-label')
    parser.add_argument('--output')
    args = parser.parse_args()
    if args.samples < 5 or args.size_mib < 1:
        parser.error('use at least five samples and one MiB')
    if args.cpu is not None and args.cpu not in os.sched_getaffinity(0):
        parser.error('CPU is not available to this process')
    binaries = {'rg': executable(args.rg), 'zgrep': executable(args.zgrep)}
    hashes = {name: file_sha256(path) for name, path in binaries.items()}
    report = {'kind': 'zgrep-encoded-search-benchmark', 'started_at_utc': utc_now(),
              'build_label': args.build_label, 'executables': binaries, 'sha256_start': hashes,
              'methodology': {'samples': args.samples, 'cpu': args.cpu, 'cache': 'warm',
                              'verification': 'exact count stdout and exit on every invocation',
                              'timing': 'process wall time including startup and output capture'},
              'load_average_start': list(os.getloadavg()), 'scenarios': []}
    environment = dict(os.environ); environment.pop('RIPGREP_CONFIG_PATH', None)
    report['versions'] = {name: subprocess.run([path, '--version'], stdout=subprocess.PIPE,
        stderr=subprocess.PIPE, check=False, env=environment).stdout.decode('utf-8', 'backslashreplace')
        for name, path in binaries.items()}
    encodings = args.encoding or ['utf-8', 'windows-1252', 'utf-16le', 'gb18030', 'big5', 'shift_jis', 'iso-2022-jp']
    with tempfile.TemporaryDirectory(prefix='zgrep-encoding-benchmark-') as temporary:
        root = Path(temporary)
        for index, encoding in enumerate(encodings):
            token = ENCODING_SPECS[encoding][1]
            row = encode_fixture(encoding, f'alpha {token} log value '.ljust(127) + '\n')
            rows = (args.size_mib * 1024 * 1024 + len(row) - 1) // len(row)
            path = root / 'encoded.log'
            digest = hashlib.sha256()
            with path.open('wb') as stream:
                remaining = rows
                block_rows = max(1, 65536 // len(row)); block = row * block_rows
                while remaining:
                    count = min(remaining, block_rows); data = block if count == block_rows else row * count
                    stream.write(data); digest.update(data); remaining -= count
            query = ['--no-mmap', '--color=never', '--no-heading', '--threads=1', '-a', '-E', encoding,
                     '--count-matches', token, 'encoded.log']
            commands = {name: [binary, *query] for name, binary in binaries.items()}
            reference = run(commands['rg'], root, args.timeout, args.cpu)
            expected = (reference['returncode'], reference['stdout'])
            samples = {name: [] for name in binaries}; orders = []
            for iteration in range(args.samples + 1):
                order = ['rg', 'zgrep'] if (iteration + index) % 2 == 0 else ['zgrep', 'rg']
                for name in order:
                    result = run(commands[name], root, args.timeout, args.cpu)
                    if (result['returncode'], result['stdout']) != expected:
                        raise ValueError(f'count verification failed: {encoding} {name}')
                    if iteration: samples[name].append(result['seconds'])
                if iteration: orders.append(order)
            size = path.stat().st_size
            actual = summarize(samples['zgrep'], size); reference = summarize(samples['rg'], size)
            report['scenarios'].append({'encoding': encoding, 'input_bytes': size, 'rows': rows,
                'corpus_sha256': digest.hexdigest(), 'args': query, 'sample_orders': orders,
                'count_stdout': expected[1].decode('ascii'), 'returncode': expected[0], 'verified': True,
                'rg': reference, 'zgrep': actual,
                'speedup_rg_over_zgrep': reference['median_seconds'] / actual['median_seconds']})
    report['sha256_end'] = {name: file_sha256(path) for name, path in binaries.items()}
    report['binary_integrity_verified'] = hashes == report['sha256_end']
    report['finished_at_utc'] = utc_now(); report['load_average_end'] = list(os.getloadavg())
    report['success'] = report['binary_integrity_verified']
    text = json.dumps(report, ensure_ascii=False, indent=2) + '\n'
    if args.output:
        path = Path(args.output); path.parent.mkdir(parents=True, exist_ok=True); path.write_text(text)
    print(text, end='')
    return 0 if report['success'] else 2

if __name__ == '__main__':
    raise SystemExit(main())
