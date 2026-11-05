"""No Docker, credentials, simulator, shared ports or real account writes."""
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch
import urllib.error

import config
import deploy
import probe

REVISION = 'a' * 40
CONFIG_HASH = 'b' * 64


class PrivateConfigTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.identity = self.root / 'identity.env'
        self.path = self.root / 'runtime.env'
        self.values = {
            'SUPABASE_URL': 'https://fixture.supabase.co', 'SUPABASE_ANON_KEY': 'public-fixture',
            'SUPABASE_SERVICE_ROLE_KEY': 'SYNTHETIC_PRIVATE_' * 3, 'NOMADS_PROXY_SECRET': 'SYNTHETIC_PROXY_' * 3,
            'NEXT_PUBLIC_MAPBOX_TOKEN': 'pk.' + 'PUBLIC_FIXTURE_' * 3,
        }
        config.write_private(self.identity, config.env_text({key: self.values[key] for key in ['SUPABASE_URL', 'SUPABASE_ANON_KEY']}))

    def load(self, values=None):
        config.write_private(self.path, config.env_text(values or self.values))
        return config.load_config(self.path, self.identity)

    def test_public_build_surface_excludes_all_server_credentials(self):
        values = self.load()
        public, digest = config.public_config(values)
        self.assertEqual(set(public), {'NEXT_PUBLIC_MAPBOX_TOKEN'})
        self.assertNotIn('SYNTHETIC_PRIVATE', config.env_text(public))
        changed = {**values, 'NOMADS_PROXY_SECRET': 'OTHER_PRIVATE_' * 4}
        self.assertEqual(config.public_config(changed)[1], digest)
        changed['NEXT_PUBLIC_MAPBOX_TOKEN'] += 'changed'
        self.assertNotEqual(config.public_config(changed)[1], digest)

    def test_unsupported_model_key_process_options_and_public_secrets_rejected(self):
        for key in ['DEEPSEEK_API_KEY', 'NODE_OPTIONS', 'NEXT_PUBLIC_SUPABASE_SERVICE_ROLE_KEY', 'LD_PRELOAD', 'SUPABASE_KEY']:
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.load({**self.values, key: 'SYNTHETIC_PRIVATE_' * 3})

    def test_different_identity_missing_fields_and_private_map_token_rejected(self):
        variants = [
            {**self.values, 'SUPABASE_URL': 'https://other.supabase.co'},
            {**self.values, 'SUPABASE_ANON_KEY': 'other'},
            {**self.values, 'NEXT_PUBLIC_MAPBOX_TOKEN': 'sk.' + 'PRIVATE_' * 4},
            {**self.values, 'NEXT_PUBLIC_MAPBOX_TOKEN': 'pk.placeholder_token'},
            {key: value for key, value in self.values.items() if key != 'NOMADS_PROXY_SECRET'},
        ]
        for values in variants:
            with self.subTest(fields=list(values)), self.assertRaises(ValueError):
                self.load(values)

    def test_private_path_mode_symlink_duplicate_and_interpolation_rejected(self):
        self.load()
        self.path.chmod(0o644)
        with self.assertRaises(ValueError):
            config.load_config(self.path, self.identity)
        self.path.unlink()
        self.path.symlink_to(self.identity)
        with self.assertRaises(ValueError):
            config.load_config(self.path, self.identity)
        self.path.unlink()
        for suffix in ['SUPABASE_URL=duplicate\n', 'OTHER=$SECRET\n', ' export TOKEN=fixture\n']:
            config.write_private(self.path, config.env_text(self.values) + suffix)
            with self.assertRaises(ValueError):
                config.load_config(self.path, self.identity)

    def test_template_server_and_public_values_cannot_pass_as_real_configuration(self):
        for key, value in [('NEXT_PUBLIC_MAPBOX_TOKEN', 'pk.EXISTING_SITE_PUBLIC_MAPBOX_TOKEN'),
                           ('SUPABASE_SERVICE_ROLE_KEY', 'EXISTING_PROJECT_SERVER_ONLY_SERVICE_ROLE_KEY'),
                           ('NOMADS_PROXY_SECRET', 'EXISTING_ROAMORROW_NOMADS_PROXY_SECRET')]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.load({**self.values, key: value})

    def test_stale_atomic_write_file_does_not_block_future_receipts(self):
        (self.root / 'runtime.env.new').write_text('synthetic interrupted write')
        (self.root / 'runtime.env.abcd.new').write_text('synthetic interrupted unique write')
        self.load()
        self.assertEqual(config.load_config(self.path, self.identity), self.values)


class ProbeTests(unittest.TestCase):
    def opener(self, override=None):
        class Response(io.BytesIO):
            def __init__(self, code, body):
                self.code = code
                super().__init__(body)

        class Opener:
            paths = []

            def open(inner, request, timeout):
                path = request.full_url.removeprefix('http://127.0.0.1:14301')
                inner.paths.append(path)
                fixtures = {
                    '/api/health': (200, json.dumps({'status': 'ready', 'revision': REVISION, 'publicConfigSha256': CONFIG_HASH}).encode()),
                    '/': (200, b'<html>Roamorrow</html>'),
                    '/app': (200, b'<html><script src="/_next/static/chunks/runtime.js"></script></html>'),
                    '/_next/static/chunks/runtime.js': (200, b'/* synthetic javascript */'),
                    '/brand/roamorrow-mark.svg': (200, b'<svg></svg>'),
                    '/api/experiences/nearby': (400, b'{"error":"coordinates required"}'),
                    '/nomads/': (200, b'<html>Nomads</html>'),
                }
                if override:
                    fixtures.update(override)
                code, body = fixtures[path]
                if code >= 300:
                    raise urllib.error.HTTPError(request.full_url, code, 'synthetic error', {}, io.BytesIO(body))
                return Response(code, body)
        return Opener()

    def test_pages_assets_rewrites_and_validation_are_read_only(self):
        opener = self.opener()
        result = probe.run_probe('http://127.0.0.1:14301', REVISION, CONFIG_HASH, opener)
        self.assertTrue(result['staticAssets'])
        self.assertIn('/nomads/', opener.paths)
        self.assertTrue(all('?' not in path and '/api/agent' not in path for path in opener.paths))

    def test_stale_source_config_missing_asset_redirect_and_oversize_fail(self):
        cases = [
            {'/api/health': (200, b'{"status":"ready","revision":"old"}')},
            {'/api/health': (200, json.dumps({'status': 'ready', 'revision': REVISION, 'publicConfigSha256': 'c' * 64}).encode())},
            {'/brand/roamorrow-mark.svg': (404, b'not found')},
            {'/': (302, b'redirect')},
            {'/app': (200, b'x' * 2_000_001)},
            {'/nomads/': (503, b'unavailable')},
        ]
        for overrides in cases:
            with self.subTest(paths=list(overrides)), self.assertRaises(RuntimeError):
                probe.run_probe('http://127.0.0.1:14301', REVISION, CONFIG_HASH, self.opener(overrides))

    def test_foreign_origins_credentials_and_nonsha_probes_rejected(self):
        for origin in ['http://localhost:14300', 'https://roamorrow.com.evil.test', 'https://name:secret@roamorrow.com', 'https://roamorrow.com?key=fixture']:
            with self.assertRaises(ValueError):
                probe.run_probe(origin, REVISION, CONFIG_HASH, self.opener())
        with self.assertRaises(ValueError):
            probe.run_probe('http://127.0.0.1:14301', 'development', CONFIG_HASH, self.opener())


class FakeDocker:
    def __init__(self):
        self.containers = {}
        self.counter = 0
        self.events = []
        self.fail_stable_once = False

    def current(self, name='roamorrow-web'):
        return self.containers.get(name)

    def start(self, image, env, release, candidate=False, operation='stable'):
        name = 'roamorrow-web-candidate' if candidate else 'roamorrow-web'
        if name in self.containers:
            raise RuntimeError('Name conflict')
        self.counter += 1
        cid = f'{self.counter:064x}'
        self.containers[name] = {'Id': cid, 'Image': image, 'Config': {'Labels': {deploy.SERVICE_LABEL: 'web', deploy.RELEASE_LABEL: release, deploy.OPERATION_LABEL: operation}}}
        self.events.append(('start', release, candidate))
        return cid

    def wait(self, cid):
        if self.fail_stable_once and self.containers.get('roamorrow-web', {}).get('Id') == cid:
            self.fail_stable_once = False
            raise RuntimeError('Synthetic stable readiness failure')

    def remove(self, cid):
        name = next(name for name, data in self.containers.items() if data['Id'] == cid)
        self.events.append(('remove', self.containers[name]['Config']['Labels'][deploy.RELEASE_LABEL], name.endswith('candidate')))
        del self.containers[name]


class PromotionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.state = Path(self.temp.name)
        self.old = 'a' * 40 + '-' + 'b' * 16 + '-20261103T000000Z'
        self.new = 'c' * 40 + '-' + 'd' * 16 + '-20261103T000000Z'
        self.docker = FakeDocker()
        self.deployment = deploy.Deployment(self.state, self.docker)
        for release in [self.old, self.new]:
            deploy.release_dir(self.state, release).mkdir()
        self.deployment.receipt = lambda release: {'release': release, 'revision': release[:40], 'publicConfigSha256': CONFIG_HASH, 'imageId': 'sha256:' + 'e' * 64}
        self.deployment.probe = lambda *args, **kwargs: {'synthetic': True}
        cid = self.docker.start('sha256:' + 'e' * 64, 'synthetic', self.old)
        deploy.save_json(self.state / 'active.json', {'release': self.old, 'containerId': cid, 'previous': None})

    def test_new_readiness_failure_restores_previous_release_and_runtime_snapshot(self):
        self.docker.fail_stable_once = True
        with self.assertRaises(RuntimeError):
            self.deployment.activate(self.new)
        self.assertEqual(deploy.read_json(self.state / 'active.json')['release'], self.old)
        self.assertEqual(self.docker.current()['Config']['Labels'][deploy.RELEASE_LABEL], self.old)
        self.assertIsNone(self.docker.current('roamorrow-web-candidate'))
        self.assertFalse((self.state / 'pending.json').exists())

    def test_candidate_failure_never_stops_active_release(self):
        def fail(*args, **kwargs):
            raise RuntimeError('Synthetic candidate asset mismatch')
        self.deployment.probe = fail
        with self.assertRaises(RuntimeError):
            self.deployment.activate(self.new)
        self.assertEqual(self.docker.current()['Config']['Labels'][deploy.RELEASE_LABEL], self.old)
        self.assertNotIn(('remove', self.old, False), self.docker.events)
        self.assertIsNone(self.docker.current('roamorrow-web-candidate'))

    def test_accepted_cutover_retains_previous_release_for_explicit_rollback(self):
        self.deployment.activate(self.new)
        active = deploy.read_json(self.state / 'active.json')
        self.assertEqual((active['release'], active['previous']), (self.new, self.old))
        self.deployment.activate(active['previous'])
        self.assertEqual(deploy.read_json(self.state / 'active.json')['release'], self.old)

    def test_interrupted_cutover_requires_recovery_and_restores_old_release(self):
        old = deploy.read_json(self.state / 'active.json')
        deploy.save_json(self.state / 'pending.json', {'release': self.new, 'old': old})
        self.docker.remove(old['containerId'])
        image = 'sha256:' + 'e' * 64
        self.docker.start(image, 'synthetic', self.new)
        candidate = self.docker.start(image, 'synthetic', self.new, True, 'fixture-operation')
        deploy.save_json(self.state / 'candidate.json', {'release': self.new, 'imageId': image, 'operationId': 'fixture-operation', 'containerId': candidate})
        with self.assertRaises(RuntimeError):
            self.deployment.activate(self.new)
        self.deployment.recover()
        self.assertEqual(deploy.read_json(self.state / 'active.json')['release'], self.old)
        self.assertIsNone(self.docker.current('roamorrow-web-candidate'))
        self.deployment.activate(self.new)
        self.assertEqual(deploy.read_json(self.state / 'active.json')['release'], self.new)

    def test_interruption_before_pending_and_captured_id_is_recoverable(self):
        image = 'sha256:' + 'e' * 64
        self.docker.start(image, 'synthetic', self.new, True, 'fixture-operation')
        deploy.save_json(self.state / 'candidate.json', {'release': self.new, 'imageId': image, 'operationId': 'fixture-operation', 'containerId': None})
        self.deployment.recover()
        self.assertIsNone(self.docker.current('roamorrow-web-candidate'))
        self.assertEqual(deploy.read_json(self.state / 'active.json')['release'], self.old)
        self.deployment.activate(self.new)

    def test_candidate_recovery_does_not_remove_replacement_from_another_operation(self):
        image = 'sha256:' + 'e' * 64
        self.docker.start(image, 'synthetic', self.new, True, 'other-operation')
        deploy.save_json(self.state / 'candidate.json', {'release': self.new, 'imageId': image, 'operationId': 'fixture-operation', 'containerId': None})
        before = len(self.docker.events)
        with self.assertRaises(RuntimeError):
            self.deployment.recover()
        self.assertEqual(len(self.docker.events), before)

    def test_missing_rollback_snapshot_does_not_stop_current_service(self):
        old = deploy.read_json(self.state / 'active.json')
        deploy.save_json(self.state / 'pending.json', {'release': self.new, 'old': old})
        def missing(release):
            raise RuntimeError('Synthetic missing retained image')
        self.deployment.receipt = missing
        before = len(self.docker.events)
        with self.assertRaises(RuntimeError):
            self.deployment.recover()
        self.assertEqual(len(self.docker.events), before)

    def test_recovery_does_not_remove_unrelated_current_release(self):
        old = deploy.read_json(self.state / 'active.json')
        deploy.save_json(self.state / 'pending.json', {'release': self.new, 'old': old})
        self.docker.current()['Config']['Labels'][deploy.RELEASE_LABEL] = 'unrelated'
        before = len(self.docker.events)
        with self.assertRaises(RuntimeError):
            self.deployment.restore_pending()
        self.assertEqual(len(self.docker.events), before)


class ReleaseGateTests(unittest.TestCase):
    def test_unmerged_or_dirty_source_cannot_build(self):
        for outputs in [['dirty'], ['', REVISION, 'c' * 40 + '\trefs/heads/main']]:
            with patch.object(deploy, 'output', side_effect=outputs), self.assertRaises(RuntimeError):
                deploy.merged_source()

    def test_resource_pause_rejects_before_any_host_command(self):
        with patch.object(deploy.Path, 'exists', return_value=True), patch.object(deploy, 'command') as command:
            with self.assertRaises(RuntimeError):
                deploy.resource_gate()
            command.assert_not_called()


if __name__ == '__main__':
    unittest.main()
