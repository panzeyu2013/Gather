#!/usr/bin/env python3
"""Count the cleanup and performance ratchets with one visit per Swift file."""

import argparse
import contextlib
import io
import json
import os
import re
import sys
import tempfile
from pathlib import Path

NATIVE = Path('desktop/native')
SOURCES = tuple(NATIVE / package / 'Sources' for package in ('gather-core', 'gather-app'))
TESTS = tuple(source.parent / 'Tests' for source in SOURCES)
SERVICES = SOURCES[0] / 'GatherApplication/Services'
MIN_SOURCE_FILES = {'cleanup': 300, 'perf': 600}
SOURCE_SCOPE = 'desktop/native/*/Sources/**/*.swift'
TEST_SCOPE = 'desktop/native/*/Tests/**/*.swift'
COMMENT = re.compile(r'^\s*(//|\*)')
BLOCK_COMMENT = re.compile(r'/\*.*?\*/', re.S)
UNCHECKED = re.compile(r'@unchecked\s+Sendable')
BOUNDARY = r'(^|[^A-Za-z0-9_])'

CLEANUP = {
    'unchecked_sendable': (SOURCE_SCOPE, None),
    'try_optional': (SOURCE_SCOPE, r'try\?'),
    'try_bang': (SOURCE_SCOPE, r'try!'),
    'as_bang': (SOURCE_SCOPE, r'as!'),
    'fatal_error': (SOURCE_SCOPE, r'fatalError'),
    'nonisolated_unsafe': (SOURCE_SCOPE, r'nonisolated\(unsafe\)'),
    'services_prepare': (str(SERVICES / '**/*.swift'), r'prepare\('),
    'todo_fixme': ('desktop/native/*/Sources + desktop/native/*/Tests', r'TODO|FIXME'),
    'with_known_issue': (TEST_SCOPE, r'withKnownIssue'),
}
PERF = {
    key: (SOURCE_SCOPE, BOUNDARY + expression)
    for key, expression in {
        'raw_date_formatter': r'DateFormatter\(\)',
        'raw_iso_formatter': r'ISO8601DateFormatter\(\)',
        'raw_json_encoder': r'JSONEncoder\(\)',
        'raw_json_decoder': r'JSONDecoder\(\)',
        'raw_json_encode_chain': r'JSONEncoder\(\)\s*\.\s*encode',
        'raw_json_decode_chain': r'JSONDecoder\(\)\s*\.\s*decode',
        'raw_regex_compile': r'NSRegularExpression\(',
        'raw_byte_formatter': r'ByteCountFormatter\(\)',
        'blocking_sleep': r'Thread\.sleep\(',
    }.items()
}


def swift_files(root):
    def raise_walk_error(error):
        raise error

    for folder, dirs, files in os.walk(root, onerror=raise_walk_error):
        if '.build' in dirs:
            dirs.remove('.build')
        for name in files:
            path = Path(folder) / name
            if path.suffix == '.swift' and not path.is_symlink() and path.is_file():
                yield path


def count_metrics(root, kind):
    cleanup = kind == 'cleanup'
    metrics = CLEANUP if cleanup else PERF
    scopes = (*SOURCES, *TESTS) if cleanup else SOURCES
    required = (*scopes, SERVICES) if cleanup else scopes
    for scope in required:
        if not (root / scope).is_dir():
            raise ValueError(f'缺少扫描根：{scope}')

    counts = dict.fromkeys(metrics, 0)
    expressions = {key: re.compile(expr) for key, (_, expr) in metrics.items() if expr is not None}
    source_count = 0
    for scope in scopes:
        source = scope in SOURCES
        for path in swift_files(root / scope):
            if source:
                source_count += 1
            text = path.read_text(encoding='utf-8')
            if not cleanup:
                keys = expressions.keys()
            elif not source:
                keys = ('todo_fixme', 'with_known_issue')
            else:
                stripped = BLOCK_COMMENT.sub('', text)
                stripped = '\n'.join(line for line in stripped.splitlines() if not COMMENT.match(line))
                counts['unchecked_sendable'] += len(UNCHECKED.findall(stripped))
                keys = ('try_optional', 'try_bang', 'as_bang', 'fatal_error', 'nonisolated_unsafe', 'todo_fixme')
                if (root / SERVICES) in path.parents:
                    keys += ('services_prepare',)
            active = [(key, expressions[key]) for key in keys]
            for line in text.split('\n'):
                if not COMMENT.match(line):
                    for key, expression in active:
                        counts[key] += bool(expression.search(line))
    return counts, source_count


def load_baseline(path):
    if not path.exists():
        return None
    baseline = json.loads(path.read_text(encoding='utf-8'))
    if not isinstance(baseline, dict) or not isinstance(baseline.get('metrics'), dict):
        raise ValueError(f'基线格式错误：{path}')
    return baseline


def valid_metric(value):
    return type(value) is int and value >= 0


def update_baseline(path, kind, counts, old, allow_growth):
    old_metrics = old['metrics'] if old else {}
    if old and not allow_growth:
        for key, current in counts.items():
            previous = old_metrics.get(key)
            if not valid_metric(previous):
                raise ValueError(f'旧基线缺 key 或值无效：{key}')
            if current > previous:
                raise ValueError(f'REFUSED — {key} {previous} → {current}。确需增长时使用 --allow-growth 并记账。')
    metrics = CLEANUP if kind == 'cleanup' else PERF
    baseline = {
        'schema': 2,
        'generated_by': f'scripts/check-{kind}-ratchet.sh --write-baseline',
        'counting': 'matching non-comment lines (lines whose first non-space chars are // or * are ignored)',
        'metrics': counts,
        'scopes': {key: scope for key, (scope, _) in metrics.items()},
    }
    if old:
        # Keep descriptive metadata, including documented exceptions.
        baseline = {**old, 'schema': 2, 'metrics': counts}
        baseline.pop('generated_at', None)
    elif kind == 'perf':
        baseline['scope'] = SOURCE_SCOPE + ' (Tests excluded; no file-level exclusions)'
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, prefix='.' + path.stem + '.',
                                     mode='w', encoding='utf-8', delete=False) as file:
        temporary_path = Path(file.name)
        try:
            json.dump(baseline, file, indent=2, ensure_ascii=False)
            file.write('\n')
            file.close()
            temporary_path.chmod(0o644)
            temporary_path.replace(path)
        finally:
            if temporary_path.exists():
                temporary_path.unlink()


def run_gate(root, kind, *, write=False, allow_growth=False):
    name = f'check-{kind}-ratchet'
    path = root / 'docs/baselines' / f'{kind}-baseline.json'
    counts, source_count = count_metrics(root, kind)
    minimum = MIN_SOURCE_FILES[kind]
    if source_count < minimum:
        raise ValueError(f'Sources 只扫到 {source_count} 个 Swift 文件（<{minimum}）')
    old = load_baseline(path)
    if write:
        update_baseline(path, kind, counts, old, allow_growth)
        print(f'{name}: baseline 已写入 {path.relative_to(root)}')
        for key, value in counts.items():
            print(f'  {key:<22} {value}')
        return 0
    if old is None:
        raise ValueError(f'缺少 {path.relative_to(root)}，可用 --write-baseline 建立基线')
    if kind == 'perf':
        print(f'{name}: Sources {source_count} 个 Swift 文件')
    print(f'{"metric":<22} {"current":>8} {"baseline":>8}  status')
    failed = False
    for key, count in counts.items():
        base = old['metrics'].get(key)
        if not valid_metric(base):
            status = 'FAIL (baseline 缺 key 或值无效)'
            base = '?'
        elif count > base:
            status = f'FAIL (+{count - base})'
        elif count < base:
            status = f'ok (improved {base - count}; 可收紧 baseline)'
        else:
            status = 'ok'
        failed |= status.startswith('FAIL')
        print(f'{key:<22} {count:>8} {base:>8}  {status}')
    print('----')
    if failed:
        print(f'{name}: FAILED — 指标不得高于 baseline', file=sys.stderr)
        return 1
    print(f'{name}: OK（全部指标不超过 baseline）')
    return 0


def self_test(kind):
    with tempfile.TemporaryDirectory(prefix='.gather-swift-ratchet-') as directory:
        root = Path(directory)
        for scope in (*SOURCES, *TESTS, SERVICES):
            (root / scope).mkdir(parents=True, exist_ok=True)
        (root / SERVICES / 'Source name.swift').write_text(
            '  // try? prepare( DateFormatter()\n'
            '  * fatalError as!\n'
            '@unchecked /* gap */\n Sendable\n'
            '@unchecked Sendable @unchecked Sendable\n'
            'let a = try? a(try? b()) // prepare(\n'
            'let f = ISO8601DateFormatter(); let d = DateFormatter()\n'
            'let y = DateFormatter(); let z = DateFormatter()\n'
            'let x = MyDateFormatter()\n'
            'let e = JSONEncoder() . encode(x); let d = JSONDecoder().decode(T.self, from: x)\n'
            'Thread.sleep(forTimeInterval: 2)\n',
            encoding='utf-8',
        )
        (root / TESTS[1] / 'Tests.swift').write_text(
            'withKnownIssue("example") {} // FIXME\nlet _ = ByteCountFormatter()\n', encoding='utf-8')
        hidden = root / SOURCES[1] / '.build'
        hidden.mkdir()
        (hidden / 'Ignored.swift').write_text('fatalError()\nThread.sleep(forTimeInterval: 2)\n', encoding='utf-8')
        counts, size = count_metrics(root, kind)
        expected = (
            {'unchecked_sendable': 3, 'try_optional': 1, 'services_prepare': 1,
             'todo_fixme': 1, 'with_known_issue': 1}
            if kind == 'cleanup' else
            {'raw_date_formatter': 2, 'raw_iso_formatter': 1, 'raw_json_encoder': 1,
             'raw_json_decoder': 1, 'raw_json_encode_chain': 1, 'raw_json_decode_chain': 1,
             'blocking_sleep': 1}
        )
        if size != 1 or {key: value for key, value in counts.items() if value} != expected:
            raise ValueError(f'自测计数不符：{size} {counts}')
        for number in range(MIN_SOURCE_FILES[kind] - size):
            (root / SOURCES[1] / f'Empty{number}.swift').touch()
        path = root / 'docs/baselines' / f'{kind}-baseline.json'
        update_baseline(path, kind, counts, None, False)
        old = load_baseline(path)
        if old is None or old['metrics'] != counts or old['schema'] != 2:
            raise ValueError('自测基线写入和读取不符')
        unchanged = path.read_bytes()
        update_baseline(path, kind, counts, old, False)
        if path.read_bytes() != unchanged:
            raise ValueError('自测重复写入发生变化')
        key = 'try_optional' if kind == 'cleanup' else 'raw_date_formatter'
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            passed = run_gate(root, kind)
        if passed != 0:
            raise ValueError('自测合法基线应通过')
        over_limit = {**counts, key: counts[key] - 1}
        missing = {name: value for name, value in counts.items() if name != key}
        malformed = {**counts, key: str(counts[key])}
        for metrics in (over_limit, missing, malformed):
            broken = {**old, 'metrics': metrics}
            path.write_text(json.dumps(broken), encoding='utf-8')
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                failed = run_gate(root, kind)
            if failed != 1:
                raise ValueError(f'自测应拒绝错误基线：{metrics}')
            previous = path.read_bytes()
            try:
                update_baseline(path, kind, counts, broken, False)
            except ValueError:
                if path.read_bytes() != previous:
                    raise ValueError('自测拒写时原基线发生变化')
            else:
                raise ValueError('自测应拒绝基线上涨或缺 key')
    print(f'check-{kind}-ratchet: self-test OK')
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kind', choices=('cleanup', 'perf'))
    parser.add_argument('--self-test', action='store_true')
    parser.add_argument('--write-baseline', action='store_true')
    parser.add_argument('--allow-growth', action='store_true')
    args = parser.parse_args()
    if args.self_test and (args.write_baseline or args.allow_growth):
        parser.error('--self-test 只接受单独使用')
    try:
        if args.self_test:
            return self_test(args.kind)
        return run_gate(Path(__file__).resolve().parents[2], args.kind, write=args.write_baseline,
                        allow_growth=args.allow_growth)
    except (OSError, ValueError) as error:
        print(f'check-{args.kind}-ratchet: FAIL — {error}', file=sys.stderr)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
