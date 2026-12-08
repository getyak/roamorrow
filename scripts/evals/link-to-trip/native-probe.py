#!/usr/bin/env python3
"""Run the isolated production-component iOS probe on the shared primary device.

External account/model/search boundaries are explicit stubs. This is not a full
Roamorrow app build, live model/provider write, or physical-device acceptance.
"""
import argparse
import importlib.util
import json
from pathlib import Path
import shutil
import subprocess

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
spec = importlib.util.spec_from_file_location('travel_eval', HERE / 'run.py')
api = importlib.util.module_from_spec(spec)
spec.loader.exec_module(api)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--artifact-dir', type=Path, required=True)
    args = parser.parse_args()
    out = args.artifact_dir.resolve()
    out.mkdir(parents=True, exist_ok=True)
    revision, fingerprint = api.source_identity(ROOT)
    source = ROOT / 'apps/ios/SoloCompass'
    files = [source / 'Services/AgentRuntime' / name for name in ['AgentRuntimeModels.swift', 'AgentToolPolicy.swift', 'AgentToolExecutor.swift', 'FileAgentExecutionJournal.swift']]
    files += [source / 'Models' / name for name in ['TravelResearch.swift', 'TripImportMarkdown.swift', 'CalendarCoordination.swift']]
    files += [source / 'Services' / name for name in ['KeychainStore.swift', 'AccountBrowserAuthorization.swift']]
    files += sorted((source / 'Services/TravelResearch').glob('*.swift'))
    files += sorted((source / 'Views/CompanionHome').glob('Travel*.swift'))
    for name in ['Boundaries.swift', 'ProbeApp.swift', 'ProbeTests.swift']:
        shutil.copyfile(HERE / 'native' / name, out / name)
    for language in ['en', 'zh-Hans']:
        target = out / 'Resources' / (language + '.lproj')
        target.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source / 'Resources' / (language + '.lproj') / 'Localizable.strings', target / 'Localizable.strings')
    project = {
        'name': 'TravelEval', 'options': {'bundleIdPrefix': 'com.solocompass'},
        'settings': {'SWIFT_VERSION': '5.10', 'SWIFT_STRICT_CONCURRENCY': 'complete'},
        'targets': {
            'TravelEval': {'type': 'application', 'platform': 'iOS', 'deploymentTarget': '17.0',
                           'sources': ['ProbeApp.swift', 'Boundaries.swift', 'Resources'] + [str(path) for path in files],
                           'info': {'path': 'Info.plist', 'properties': {'CFBundleDisplayName': 'Travel Eval', 'UILaunchScreen': {}}},
                           'settings': {'PRODUCT_BUNDLE_IDENTIFIER': 'com.solocompass.travel-eval'}},
            'TravelEvalTests': {'type': 'bundle.ui-testing', 'platform': 'iOS', 'deploymentTarget': '17.0',
                                'sources': ['ProbeTests.swift'], 'settings': {'GENERATE_INFOPLIST_FILE': 'YES'}, 'dependencies': [{'target': 'TravelEval'}]}},
        'schemes': {'TravelEval': {'build': {'targets': {'TravelEval': 'all', 'TravelEvalTests': ['test']}}, 'test': {'targets': ['TravelEvalTests']}}}}
    project_file = out / 'project.json'
    project_file.write_text(json.dumps(project, indent=2))
    subprocess.run(['xcodegen', 'generate', '--spec', str(project_file)], check=True)
    result = out / 'NativeProbe.xcresult'
    if result.exists():
        raise SystemExit('Use a fresh artifact directory; existing xcresult evidence is never overwritten.')
    # The helper selects the existing primary profile and owns the machine lock.
    script = 'xcodebuild test -project "$1" -scheme TravelEval -destination "platform=iOS Simulator,id=$IOS_SIMULATOR_ID" -derivedDataPath "$2" -resultBundlePath "$3" -jobs 2 CODE_SIGNING_ALLOWED=NO'
    command = ['/Users/cubxxw/.local/bin/dev-ios-session', 'run', '--', 'bash', '-c', script, 'travel-native-eval', str(out / 'TravelEval.xcodeproj'), str(out / 'DerivedData'), str(result)]
    log = out / 'native.log'
    with log.open('w') as stream:
        completed = subprocess.run(command, cwd=ROOT, stdout=stream, stderr=subprocess.STDOUT)
    after = api.source_identity(ROOT)
    records = []
    if after == (revision, fingerprint) and completed.returncode == 0:
        records = [
            {'caseId': 'A30', 'layer': 'native', 'status': 'pass', 'evidence': str(result), 'test': 'testA30SystemEditorCanCancelWithoutCalendarReads'},
            {'caseId': 'A45', 'layer': 'native', 'status': 'unverified', 'evidence': str(result), 'test': 'testA45EditPreviewRejectAndRelaunchWithLargeText', 'note': 'large font, keyboard edit, 44pt stop control, reject and relaunch passed; VoiceOver and compact profile remain unverified'}]
    run = {'sourceRevision': revision, 'sourceFingerprint': fingerprint, 'sourceUnchanged': after == (revision, fingerprint), 'command': command, 'exitCode': completed.returncode, 'records': records}
    (out / 'native-evidence.json').write_text(json.dumps(run, ensure_ascii=False, indent=2) + '\n')
    print('Native component probe exit:', completed.returncode, 'source unchanged:', after == (revision, fingerprint))
    raise SystemExit(completed.returncode or (0 if after == (revision, fingerprint) else 3))


if __name__ == '__main__':
    main()
