import importlib.util
from pathlib import Path
import plistlib
import tempfile
import unittest
import json
import os
import subprocess
import sys
import zipfile
from unittest.mock import patch

spec = importlib.util.spec_from_file_location('roamorrow_testflight', Path(__file__).with_name('testflight.py'))
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)


class ReleaseLauncherTests(unittest.TestCase):
    def test_interrupted_status_write_preserves_the_original_recovery_record(self):
        with tempfile.TemporaryDirectory() as tmp:
            receipt = Path(tmp) / 'release.json'
            initial = {'version': '0.1.333', 'build': '1789', 'archive_verified': True,
                       'upload_attempted': True, 'uploaded': False,
                       'apple_status_history': [{'found': False}]}
            original = json.dumps(initial).encode()
            receipt.write_bytes(original)
            program = '''
import importlib.util, resource, signal, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location('release_under_test', sys.argv[1])
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)
signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
resource.setrlimit(resource.RLIMIT_FSIZE, (1, 1))
try:
    release.apply_status(Path(sys.argv[2]), {
        'app_id': '6766460734', 'bundle_id': release.IDENTIFIER,
        'version': '0.1.333', 'build': '1789', 'found': True,
        'apple_build_id': 'exact-build', 'processing_state': 'VALID'})
except OSError:
    sys.exit(0)
sys.exit('Expected the constrained filesystem write to fail')
'''
            result = subprocess.run([sys.executable, '-c', program,
                str(Path(release.__file__).resolve()), str(receipt)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(receipt.read_bytes(), original)
            self.assertEqual(list(Path(tmp).iterdir()), [receipt])

    def test_failed_status_replacement_preserves_the_original_recovery_record(self):
        with tempfile.TemporaryDirectory() as tmp:
            receipt = Path(tmp) / 'release.json'
            original = json.dumps({'version': '0.1.333', 'build': '1789',
                'archive_verified': True, 'upload_attempted': True, 'uploaded': False})
            receipt.write_text(original)
            with patch.object(release.os, 'replace', side_effect=OSError('replacement failed')):
                with self.assertRaises(OSError):
                    release.apply_status(receipt, {'app_id': '6766460734',
                        'bundle_id': release.IDENTIFIER, 'version': '0.1.333',
                        'build': '1789', 'found': True, 'apple_build_id': 'exact-build'})
            self.assertEqual(receipt.read_text(), original)
            self.assertEqual(list(Path(tmp).iterdir()), [receipt])

    def test_uploaded_release_can_finish_tag_after_network_failure_without_uploading_again(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo, remote = root / 'repo', root / 'remote.git'
            subprocess.run(['git', 'init', '-q', str(repo)], check=True)
            subprocess.run(['git', 'init', '--bare', '-q', str(remote)], check=True)
            def git(*args):
                return subprocess.check_output(['git', '-C', str(repo), *args], text=True).strip()
            git('config', 'user.name', 'Release Test')
            git('config', 'user.email', 'release@example.invalid')
            (repo / 'source').write_text('app')
            git('add', 'source'); git('commit', '-qm', 'source')
            sha = git('rev-parse', 'HEAD')
            git('remote', 'add', 'origin', str(root / 'temporarily-unavailable.git'))
            receipt = root / 'release.json'
            receipt.write_text(json.dumps({'version': '0.1.333', 'source_commit': sha,
                'archive_verified': True, 'uploaded': True}))
            previous = release.ROOT
            release.ROOT = repo
            try:
                with self.assertRaises(subprocess.CalledProcessError):
                    release.finalize_publication(receipt, os.environ.copy())
                self.assertTrue(json.loads(receipt.read_text())['uploaded'])
                git('remote', 'set-url', 'origin', str(remote))
                release.finalize_publication(receipt, os.environ.copy())
                release.finalize_publication(receipt, os.environ.copy())
                self.assertEqual(json.loads(receipt.read_text())['release_tag'], 'v0.1.333')
                self.assertEqual(subprocess.check_output(['git', '--git-dir', str(remote),
                    'rev-parse', 'refs/tags/v0.1.333^{}'], text=True).strip(), sha)
            finally:
                release.ROOT = previous

    def test_status_can_reconcile_uncertain_upload_but_rejects_another_build(self):
        with tempfile.TemporaryDirectory() as tmp:
            receipt = Path(tmp) / 'release.json'
            initial = {'version': '0.1.333', 'build': '1789', 'archive_verified': True,
                       'upload_attempted': True, 'uploaded': False}
            receipt.write_text(json.dumps(initial))
            exact = {'app_id': '6766460734', 'bundle_id': release.IDENTIFIER,
                     'version': '0.1.333', 'build': '1789', 'found': True,
                     'apple_build_id': 'exact-build', 'processing_state': 'PROCESSING',
                     'internal_build_state': None}
            with self.assertRaises(ValueError):
                release.apply_status(receipt, {**exact, 'build': '1790'})
            self.assertFalse(json.loads(receipt.read_text())['uploaded'])
            release.apply_status(receipt, {**exact, 'found': False})
            self.assertFalse(json.loads(receipt.read_text())['uploaded'])
            release.apply_status(receipt, exact)
            updated = json.loads(receipt.read_text())
            self.assertTrue(updated['uploaded'])
            self.assertEqual(updated['apple']['processing_state'], 'PROCESSING')
            self.assertNotIn('release_tag', updated)
            receipt.write_text(json.dumps({**initial, 'archive_verified': False, 'upload_attempted': False}))
            release.apply_status(receipt, exact)
            self.assertFalse(json.loads(receipt.read_text())['uploaded'])

    def test_exported_ipa_identity_is_verified_and_not_just_its_presence(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            archive = root / 'App.xcarchive'
            app = archive / 'Products/Applications/SoloCompass.app'
            widget = app / 'PlugIns/SoloCompassWidgets.appex'
            widget.mkdir(parents=True)
            for path, identifier in [(app, release.IDENTIFIER), (widget, release.IDENTIFIER + '.widgets')]:
                (path / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': identifier,
                    'CFBundleShortVersionString': '0.1.333', 'CFBundleVersion': '1789'}))
            ipa = root / 'App.ipa'
            ipa.write_text('not an IPA')
            with patch.object(release, 'run'):
                with self.assertRaises(ValueError):
                    release.verify_archive(archive, ipa, '0.1.333', '1789')
            with zipfile.ZipFile(ipa, 'w') as exported:
                for path in [app, widget]:
                    info = plistlib.loads((path / 'Info.plist').read_bytes())
                    info['CFBundleVersion'] = '1790'
                    relative = 'Payload/SoloCompass.app/' + str(path.relative_to(app) / 'Info.plist')
                    exported.writestr(relative, plistlib.dumps(info))
            with patch.object(release, 'run'):
                with self.assertRaises(ValueError):
                    release.verify_archive(archive, ipa, '0.1.333', '1789')

            with zipfile.ZipFile(ipa, 'w') as exported:
                for path in [app, widget]:
                    relative = 'Payload/SoloCompass.app/' + str(path.relative_to(app) / 'Info.plist')
                    exported.writestr(relative, (path / 'Info.plist').read_bytes())
            verified_bundles = []
            def external_tool(args, **kwargs):
                if args[0] == 'ditto':
                    with zipfile.ZipFile(args[3]) as payload:
                        payload.extractall(args[4])
                elif args[0] == 'codesign':
                    verified_bundles.append(Path(args[-1]))
            with patch.object(release, 'run', side_effect=external_tool):
                release.verify_archive(archive, ipa, '0.1.333', '1789')
            self.assertEqual(len(verified_bundles), 2)
            self.assertEqual(verified_bundles[-1].parts[-2:], ('Payload', 'SoloCompass.app'))
            with zipfile.ZipFile(ipa, 'a') as exported:
                exported.writestr('../outside', 'unsafe')
            with patch.object(release, 'run'):
                with self.assertRaisesRegex(ValueError, 'Unsafe IPA'):
                    release.verify_archive(archive, ipa, '0.1.333', '1789')

    def test_missing_host_session_helper_fails_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            with self.assertRaisesRegex(ValueError, 'dev-ios-session'):
                release.archive_under_session(Path(tmp), {'PATH': '/usr/bin',
                    'DEV_IOS_SESSION_BIN': str(Path(tmp) / 'missing-helper')})

    def test_changed_ipa_is_rejected_before_transport(self):
        with tempfile.TemporaryDirectory() as tmp:
            ipa = Path(tmp) / 'App.ipa'
            ipa.write_bytes(b'verified export')
            digest = release.hashlib.sha256(ipa.read_bytes()).hexdigest()
            release.verify_ipa_hash(ipa, digest)
            ipa.write_bytes(b'replaced export')
            with self.assertRaises(ValueError):
                release.verify_ipa_hash(ipa, digest)

    def test_archive_steps_share_the_host_session_lock(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source, binary = root / 'source', root / 'bin'
            (source / 'scripts').mkdir(parents=True)
            binary.mkdir()
            lock = root / 'machine.lock'
            log = root / 'lock-observations'
            probe = root / 'probe.py'
            probe.write_text('import fcntl,os\np=open(os.environ["PROBE_LOCK"],"a")\ntry: fcntl.flock(p,fcntl.LOCK_EX|fcntl.LOCK_NB); result="unlocked"\nexcept BlockingIOError: result="locked"\nopen(os.environ["PROBE_LOG"],"a").write(result+"\\n")\n')
            (source / 'scripts/generate_secrets.sh').write_text('"$PROBE_PYTHON" "$PROBE_SCRIPT"\n')
            for name in ['xcodegen', 'bundle']:
                tool = binary / name
                tool.write_text('#!/bin/sh\n"$PROBE_PYTHON" "$PROBE_SCRIPT"\n')
                tool.chmod(0o700)
            helper = root / 'dev-ios-session'
            helper.write_text('#!' + release.sys.executable + '\nimport fcntl,os,subprocess,sys\nf=open(os.environ["PROBE_LOCK"],"a")\nfcntl.flock(f,fcntl.LOCK_EX)\nraise SystemExit(subprocess.run(sys.argv[sys.argv.index("--")+1:]).returncode)\n')
            helper.chmod(0o700)
            env = {**os.environ, 'DEV_IOS_SESSION_BIN': str(helper),
                   'PATH': str(binary) + os.pathsep + os.environ['PATH'],
                   'PROBE_LOCK': str(lock), 'PROBE_LOG': str(log),
                   'PROBE_PYTHON': release.sys.executable, 'PROBE_SCRIPT': str(probe)}
            release.archive_under_session(source, env)
            self.assertEqual(log.read_text().splitlines(), ['locked', 'locked', 'locked'])

    def test_failed_transport_is_reconciled_and_finalized_without_resubmission(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            home, repo, artifact = root / 'home', root / 'repo', root / 'artifact'
            (repo / 'fastlane').mkdir(parents=True)
            for name in ['Fastfile', 'release_config.rb']:
                (repo / 'fastlane' / name).write_text('release tooling fixture')
            (repo / 'scripts/travel-backend').mkdir(parents=True)
            for name in ('archive_receipt.py', 'probe.py'):
                (repo / 'scripts/travel-backend' / name).write_text('validator fixture')
            artifact.mkdir()
            runtime = root / 'app.env'
            runtime.write_text('SOLO_FIRST_PARTY_AUTH=true\nSOLO_HARNESS_BASE_URL=https://api.example.test\n')
            config = root / 'release.env'
            config.write_text('ROAMORROW_APP_ENV_FILE=' + str(runtime) + '\n')
            config.chmod(0o600)
            sha, calls = 'a' * 40, []
            def command(args, **kwargs):
                args = [str(x) for x in args]
                calls.append(args)
                if args[:3] == ['ps', '-axo', 'comm=']:
                    return ''
                if args[:3] == ['git', 'rev-parse', '--verify']:
                    return sha
                if args[:3] == ['git', 'tag', '--list']:
                    return 'v0.1.332' if args[-1] == 'v*' else ''
                if args[:3] == ['git', 'var', 'GIT_COMMITTER_IDENT']:
                    return 'Release Fixture'
                if args[:3] == ['git', 'rev-list', '--count']:
                    return '1789'
                if args[:2] == ['dev-storage-guard', 'new-artifact']:
                    return str(artifact)
                if args[:3] == ['git', 'worktree', 'add']:
                    (Path(args[-2]) / 'fastlane').mkdir(parents=True)
                if args[:2] == ['git', 'ls-remote']:
                    return ''
                if args[-1] == 'upload_beta':
                    raise subprocess.CalledProcessError(1, args)
                if args[-1] == 'release_status':
                    env = kwargs['env']
                    Path(env['ROAMORROW_STATUS_OUTPUT']).write_text(json.dumps({
                        'app_id': '6766460734', 'bundle_id': release.IDENTIFIER,
                        'version': env['RELEASE_VERSION'], 'build': env['RELEASE_BUILD_NUMBER'],
                        'found': True, 'apple_build_id': 'exact-build',
                        'processing_state': 'VALID', 'internal_build_state': 'IN_BETA_TESTING'}))
            def archive(source, env):
                self.assertEqual(source, artifact / 'Source')
                self.assertEqual(Path(env['ROAMORROW_ARCHIVE_VERIFIER']),
                                 repo / 'scripts/travel-backend/archive_receipt.py')
                exported = Path(env['ROAMORROW_OUTPUT_DIR'])
                exported.mkdir()
                (exported / 'SoloCompass.ipa').write_bytes(b'verified fixture export')
            def invoke(action, *args):
                with patch.object(release.sys, 'argv', ['testflight.py', action, '--config', str(config), *args]):
                    release.main()
            with patch.object(release.Path, 'home', return_value=home), \
                    patch.object(release, 'ROOT', repo), \
                    patch.object(release, 'run', side_effect=command), \
                    patch.object(release, 'archive_under_session', side_effect=archive), \
                    patch.object(release, 'verify_archive'), \
                    patch.object(release.os, 'umask', return_value=0o077):
                with self.assertRaises(subprocess.CalledProcessError):
                    invoke('publish')
                receipt = artifact / 'release.json'
                pending = home / '.local/state/roamorrow/pending-publication'
                self.assertTrue(pending.exists())
                self.assertTrue(json.loads(receipt.read_text())['upload_attempted'])
                self.assertFalse(json.loads(receipt.read_text())['uploaded'])
                with self.assertRaisesRegex(ValueError, 'previous upload'):
                    invoke('publish')
                invoke('status', '--receipt', str(receipt))
                self.assertTrue(json.loads(receipt.read_text())['uploaded'])
                invoke('finalize', '--receipt', str(receipt))
                self.assertFalse(pending.exists())
                self.assertEqual(json.loads(receipt.read_text())['release_tag'], 'v0.1.333')
            self.assertEqual(sum(args[-1] == 'upload_beta' for args in calls), 1)

    def test_next_version_uses_semantic_sort_and_ignores_non_release_tags(self):
        self.assertEqual(release.next_version('v0.1.9\nv0.1.332\nv0.1.20\nv0.1.333-beta'), '0.1.333')
        with self.assertRaises(ValueError):
            release.next_version('unversioned')

    def test_private_configuration_rejects_group_readable_secrets(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'release.env'
            path.write_text("ROAMORROW_APP_PROFILE='App Store with spaces'\n")
            path.chmod(0o644)
            with self.assertRaises(ValueError):
                release.read_config(path)
            path.chmod(0o600)
            self.assertEqual(release.read_config(path)['ROAMORROW_APP_PROFILE'], 'App Store with spaces')

    def test_archive_rejects_widget_version_mismatch_before_upload(self):
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / 'App.xcarchive'
            app = archive / 'Products/Applications/SoloCompass.app'
            widget = app / 'PlugIns/SoloCompassWidgets.appex'
            widget.mkdir(parents=True)
            for path, bundle, version in [(app, release.IDENTIFIER, '0.1.333'),
                                          (widget, release.IDENTIFIER + '.widgets', '0.1.332')]:
                (path / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': bundle,
                    'CFBundleShortVersionString': version, 'CFBundleVersion': '1789'}))
            with self.assertRaisesRegex(ValueError, 'version mismatch'):
                release.verify_archive(archive, Path(tmp) / 'App.ipa', '0.1.333', '1789')


if __name__ == '__main__':
    unittest.main()
