#!/usr/bin/env python3
"""Produce current-source eval evidence; run.py reports missing layers honestly."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
spec = importlib.util.spec_from_file_location('travel_eval', HERE / 'run.py')
api = importlib.util.module_from_spec(spec)
spec.loader.exec_module(api)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifact-dir', type=Path, required=True)
    parser.add_argument('--go', required=True)
    parser.add_argument('--pnpm-js', type=Path, required=True)
    parser.add_argument('--postgres-dsn-file', type=Path)
    parser.add_argument('--real-sources', action='store_true')
    parser.add_argument('--muse-url-file', type=Path)
    parser.add_argument('--live-model', action='store_true')
    parser.add_argument('--model-env-file', type=Path)
    parser.add_argument('--native-evidence', type=Path)
    args = parser.parse_args()
    out = args.artifact_dir.resolve()
    out.mkdir(parents=True, exist_ok=True)
    out.chmod(0o700)
    if (out / 'evidence.json').exists():
        raise SystemExit('Use a fresh artifact directory to preserve the previous evidence run.')
    revision, fingerprint = api.source_identity(ROOT)
    runs = []
    checks = []

    def execute(label, command, cwd=ROOT, additions=None, parse_passes=False, layer='contract'):
        env = dict(os.environ)
        if additions:
            env.update(additions)
        log = out / (label + '.log')
        with log.open('w') as stream:
            completed = subprocess.run(command, cwd=cwd, env=env, stdout=stream, stderr=subprocess.STDOUT)
        current = api.source_identity(ROOT) == (revision, fingerprint)
        record = {'sourceRevision': revision, 'sourceFingerprint': fingerprint, 'sourceUnchanged': current,
                  'command': command, 'exitCode': completed.returncode if current else 3, 'records': []}
        if parse_passes:
            for line in log.read_text().splitlines():
                match = re.match(r'^(PASS|FAIL) ((?:A\d{2} ?)+) (.+)$', line)
                if match:
                    for case_id in re.findall(r'A\d{2}', match[2]):
                        record['records'].append({'caseId': case_id, 'layer': layer, 'status': match[1].lower(), 'evidence': str(log), 'test': match[3]})
        checks.append({'name': label, 'exitCode': record['exitCode'], 'log': str(log)})
        runs.append(record)
        print(label, record['exitCode'], flush=True)
        return record, log

    env = {'GOTOOLCHAIN': 'local', 'GOMAXPROCS': '2'}
    if args.postgres_dsn_file:
        env['TRAVEL_TEST_DATABASE_URL'] = args.postgres_dsn_file.read_text().strip()
    if args.real_sources:
        env['TRAVEL_REAL_SOURCE_EVAL'] = '1'
        if args.muse_url_file:
            env['TRAVEL_EVAL_MUSE_URL'] = args.muse_url_file.read_text().strip()
    go, log = execute('go', [str(Path(args.go).resolve()), 'test', '-p', '1', '-json', './...', '-count=1'], cwd=ROOT / 'apps/api', additions=env)
    go['records'] = api.import_go(log, revision, fingerprint, go['exitCode'])['records']
    execute('travel-host', ['bash', 'scripts/qa/travel-research-host.sh'], additions={'TRAVEL_EVAL_ARTIFACT_DIR': str(out / 'travel-host')}, parse_passes=True)
    execute('service-host', ['bash', 'scripts/evals/link-to-trip/service-host.sh'], additions={'TRAVEL_EVAL_ARTIFACT_DIR': str(out / 'service-host')}, parse_passes=True)
    execute('chat-host', ['bash', 'scripts/qa/companion-chat-host.sh'], additions={'COMPANION_CHAT_ARTIFACT_DIR': str(out / 'chat-host')})
    execute('runtime-host', ['bash', 'scripts/qa/agent-runtime-host.sh'], additions={'AGENT_RUNTIME_ARTIFACT_DIR': str(out / 'runtime-host')})
    pnpm = ['node', str(args.pnpm_js.resolve())]
    execute('core-typecheck', pnpm + ['--filter', '@solo-compass/core', 'typecheck'])
    execute('core-tests', pnpm + ['--filter', '@solo-compass/core', 'test'])
    execute('parity', pnpm + ['parity:check'])
    execute('localization', pnpm + ['localization:check'])
    execute('report-tests', ['python3', '-m', 'unittest', 'discover', '-s', 'scripts/evals/link-to-trip', '-p', 'test_*.py'])
    execute('diff-check', ['git', 'diff', '--check'])
    if args.live_model:
        model_env = {'TRAVEL_LIVE_MODEL_EVAL': '1', 'TRAVEL_EVAL_ARTIFACT_DIR': str(out / 'live-model')}
        if args.model_env_file:
            for line in args.model_env_file.read_text().splitlines():
                name, sep, value = line.partition('=')
                if sep and name in {'DEEPSEEK_API_KEY', 'DEEPSEEK_BASE_URL', 'DEEPSEEK_MODEL'}:
                    model_env[name] = value.strip().strip('\"\'')
        execute('live-model', ['bash', 'scripts/evals/link-to-trip/live-model.sh'], additions=model_env, parse_passes=True, layer='live_model')
    if args.native_evidence:
        runs.append(json.loads(args.native_evidence.read_text()))
    unchanged = api.source_identity(ROOT) == (revision, fingerprint)
    evidence = {'sourceRevision': revision, 'sourceFingerprint': fingerprint, 'sourceUnchanged': unchanged, 'checks': checks, 'runs': runs}
    (out / 'evidence.json').write_text(json.dumps(evidence, ensure_ascii=False, indent=2) + '\n')
    cases = json.loads((HERE / 'cases.json').read_text())['cases']
    report = api.evaluate(cases, runs, revision, fingerprint)
    report['checks'] = checks
    report['sourceUnchanged'] = unchanged
    (out / 'report.json').write_text(json.dumps(report, ensure_ascii=False, indent=2) + '\n')
    print(json.dumps(report['counts']), flush=True)
    raise SystemExit(1 if any(check['exitCode'] != 0 for check in checks) or report['counts']['fail'] else 2 if report['counts']['unverified'] else 0)


if __name__ == '__main__':
    main()
