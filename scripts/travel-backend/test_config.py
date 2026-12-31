import importlib.util
from pathlib import Path
import tempfile
import unittest
import plistlib
import zipfile
import io
import json
import subprocess
import sys


def module(name):
    spec=importlib.util.spec_from_file_location(name,Path(__file__).with_name(name+'.py'))
    loaded=importlib.util.module_from_spec(spec);spec.loader.exec_module(loaded);return loaded


class RuntimeConfigTests(unittest.TestCase):
    def setUp(self):
        self.config=module('config');self.probe=module('probe')
        self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup)
        self.path=Path(self.temp.name)/'runtime.env'
        password='A'*32
        self.good='\n'.join(['POSTGRES_USER=travel','POSTGRES_DB=travel','POSTGRES_PASSWORD='+password,'HARNESS_DATABASE_URL=postgres://travel:'+password+'@db:5432/travel?sslmode=disable','SUPABASE_URL=https://approved-project.supabase.co','SUPABASE_ANON_KEY=public-fixture'])+'\n'

    def load(self,text):
        self.path.write_text(text);self.path.chmod(0o600);return self.config.load_runtime(self.path)

    def test_scoped_apns_keys(self):
        production = dict.fromkeys(self.config.BRIEF_APNS, 'fixture')
        sandbox = dict.fromkeys(self.config.APNS_SANDBOX, 'fixture')
        validate = self.config.validate_daily_brief
        validate(production)
        validate({**production, **sandbox})
        with self.assertRaises(ValueError):
            validate(sandbox)
        with self.assertRaises(ValueError):
            validate({**production, 'HARNESS_DAILY_BRIEF_APNS_SANDBOX_KEY_ID': 'x'})

    def test_companion_runtime_and_social_connector(self):
        first_party = self.good.split('SUPABASE_URL=')[0] + 'HARNESS_FIRST_PARTY_AUTH=true\n'
        worker = 'HARNESS_DAILY_BRIEF_WORKER_URL=http://agent-worker:4368\nHARNESS_DAILY_BRIEF_WORKER_TOKEN=' + 'a'*32 + '\n'
        with self.assertRaises(ValueError):
            self.load(first_party + worker + 'HARNESS_COMPANION_RUNTIME=legacy\n')
        for provider in ('dsh_openai', 'dsh_deepseek'):
            setting = 'HARNESS_COMPANION_RUNTIME=' + provider + '\n'
            cfg = self.load(first_party + worker + setting + 'TIKHUB_API_KEY=fixture\n')
            self.assertEqual(cfg['HARNESS_COMPANION_RUNTIME'], provider)
            with self.assertRaises(ValueError):
                self.load(first_party + setting)
        with self.assertRaises(ValueError):
            self.load(self.good + 'TIKHUB_API_KEY=fixture\n')
        with self.assertRaises(ValueError):
            self.load(first_party + worker + 'HARNESS_COMPANION_RUNTIME=other\n')

    def test_literal_config_for_own_database_is_valid(self):
        self.assertEqual(self.load(self.good)['POSTGRES_DB'],'travel')

    def test_voice_requires_account_and_both_credentials(self):
        first = self.good.split('SUPABASE_URL=')[0] + 'HARNESS_FIRST_PARTY_AUTH=true\n'
        keys = 'DOUBAO_ASR_APP_ID=fixture\nDOUBAO_ASR_ACCESS_TOKEN=fixture\n'
        owner = 'HARNESS_DOUBAO_ACCOUNT=11a00000-0000-4000-8000-000000000001\n'
        self.assertIn('HARNESS_DOUBAO_ACCOUNT', self.load(first + keys + owner))
        for invalid in (first + owner, first + keys, self.good + keys + owner, first + keys + 'HARNESS_DOUBAO_ACCOUNT=invalid\n'):
            with self.assertRaises(ValueError):
                self.load(invalid)

    def test_scoped_public_routes(self):
        first_party = self.good.split('SUPABASE_URL=')[0] + 'HARNESS_FIRST_PARTY_AUTH=true\n'
        key = 'GOOGLE_ROUTES_API_KEY=fixture\n'
        scope = 'HARNESS_GOOGLE_ROUTES_ACCOUNT=11a00000-0000-4000-8000-000000000001\n'
        self.assertIn('HARNESS_GOOGLE_ROUTES_ACCOUNT', self.load(first_party + key + scope))
        for invalid in (self.good + key, first_party + scope, first_party + key + 'HARNESS_GOOGLE_ROUTES_ACCOUNT=invalid\n'):
            with self.assertRaises(ValueError):
                self.load(invalid)

    def test_compose_normalized_authority_cannot_bypass_guard(self):
        for line in ['DEEPSEEK_API_KEY = fixture',' DEEPSEEK_API_KEY=fixture','export DEEPSEEK_API_KEY=fixture','DEEPSEEK_API_KEY=fixture','GOOGLE_CLIENT_SECRET=fixture','LD_PRELOAD=fixture']:
            with self.subTest(line=line),self.assertRaises(ValueError):self.load(self.good+line+'\n')

    def test_interpolation_duplicate_fields_and_external_database_rejected(self):
        for text in [self.good+'SUPABASE_ANON_KEY=duplicate\n',self.good.replace('public-fixture','$OTHER_SECRET'),self.good.replace('@db:5432','@other-service:5432')]:
            with self.assertRaises(ValueError):self.load(text)

    def test_private_file_permissions_required(self):
        self.load(self.good);self.path.chmod(0o644)
        with self.assertRaises(ValueError):self.config.load_runtime(self.path)

    def test_companion_overpass_coordinate_scope(self):
        primary = 'HARNESS_DAILY_BRIEF_OVERPASS_URL=https://example.test/api/interpreter\n'
        service = 'HARNESS_COMPANION_OVERPASS_REGION_URL=https://region.example.test/api/interpreter\n'
        scope = 'HARNESS_COMPANION_OVERPASS_BOUNDS=67,0,146,49\n'
        self.assertIn('HARNESS_COMPANION_OVERPASS_BOUNDS', self.load(self.good + primary + service + scope))
        for bad in [service, scope, service + scope.replace('67,0','180,0'),
                    service + scope.replace('146,49','NaN,49'), service.replace('https:', 'http:') + scope]:
            with self.assertRaises(ValueError):
                self.load(self.good + primary + bad)

    def test_daily_brief_requires_narrow_optional_provider_configuration(self):
        brief = (
            "HARNESS_DAILY_BRIEF_ENABLED=true\n"
            "HARNESS_DAILY_BRIEF_OVERPASS_URL=https://geography.example.test/api/interpreter\n"
            "HARNESS_DAILY_BRIEF_WORKER_URL=http://agent-worker:4368\n"
            "HARNESS_DAILY_BRIEF_WORKER_TOKEN=" + "A" * 48 + "\n"
        )
        self.assertEqual(self.load(self.good + brief)['HARNESS_DAILY_BRIEF_ENABLED'], 'true')
        regional = 'HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_URL=https://regional.example.test/api/interpreter\n'
        cities = 'HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_DESTINATIONS=Thun,Lausanne\n'
        self.assertEqual(self.load(self.good + brief + regional + cities)[
            'HARNESS_DAILY_BRIEF_OVERPASS_FALLBACK_DESTINATIONS'], 'Thun,Lausanne')
        for value in (
            brief.replace('true', 'yes'),
            brief.replace('agent-worker', 'unknown-service'),
            brief.replace('https://geography', 'http://geography'),
            brief[:brief.index("HARNESS_DAILY_BRIEF_WORKER_TOKEN")],
            brief + regional,
            brief + cities,
            brief + regional.replace('regional.example', 'geography.example') + cities,
            brief + regional + cities.replace('Thun,Lausanne', 'Thun,'),
        ):
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.load(self.good + value)

    def test_release_origin_rejects_credentials_and_insecure_urls(self):
        for raw in ['http://api.example.test','https://name:secret@api.example.test','https://api.example.test/path','https://api.example.test?token=private','https://localhost']:
            with self.assertRaises(ValueError):self.probe.validated_origin(raw)
        self.assertEqual(self.probe.validated_origin('https://api.example.test/'),'https://api.example.test')

    def test_archive_receipt_requires_first_party_route_in_main_executable(self):
        receipt_module = module('archive_receipt')
        origin = 'https://api.example.test'
        values = {'SOLO_FIRST_PARTY_AUTH': 'true', 'SOLO_HARNESS_BASE_URL': origin}
        ipa = Path(self.temp.name) / 'fixture.ipa'
        info = {
            'CFBundleExecutable': 'SoloCompass', 'CFBundleIdentifier': 'com.solocompass.app',
            'CFBundleShortVersionString': '1.0.1', 'CFBundleVersion': '1',
            'RoamorrowSourceRevision': 'a' * 40, 'RoamorrowFirstPartyAuth': 'true',
        }

        def write(binary, **overrides):
            with zipfile.ZipFile(ipa, 'w') as bundle:
                bundle.writestr('Payload/SoloCompass.app/Info.plist', plistlib.dumps(dict(info, **overrides)))
                bundle.writestr('Payload/SoloCompass.app/SoloCompass', binary)
                bundle.writestr('Payload/SoloCompass.app/irrelevant.txt', origin)

        write(origin)
        receipt = receipt_module.verify_archive(ipa, values, 'a' * 40)
        self.assertEqual(receipt['publicBackendOrigin'], origin)
        self.assertFalse(receipt['supabaseConfigurationPresent'])
        with self.assertRaises(ValueError):
            receipt_module.verify_archive(ipa, values, 'b' * 40)

        for field in ('DEEPSEEK_API_KEY', 'SUPABASE_URL', 'SUPABASE_ANON_KEY',
                      'FOURSQUARE_API_KEY', 'OPENWEATHER_API_KEY', 'SOLO_API_BASE_URL'):
            with self.subTest(field=field), self.assertRaises(ValueError):
                receipt_module.verify_archive(ipa, dict(values, **{field: 'private-fixture'}), 'a' * 40)
        for origin_value in ('http://api.example.test', 'https://user:secret@api.example.test',
                             'https://api.example.test/path', 'https://api.example.test?value=private'):
            with self.subTest(origin=origin_value), self.assertRaises(ValueError):
                receipt_module.verify_archive(ipa, dict(values, SOLO_HARNESS_BASE_URL=origin_value), 'a' * 40)

        write('unconfigured executable')
        with self.assertRaises(ValueError):
            receipt_module.verify_archive(ipa, values, 'a' * 40)
        write(origin, RoamorrowFirstPartyAuth='false')
        with self.assertRaises(ValueError):
            receipt_module.verify_archive(ipa, values, 'a' * 40)

        legacy = {'SOLO_HARNESS_BASE_URL': origin, 'SUPABASE_URL': 'https://fixture.supabase.co',
                  'SUPABASE_ANON_KEY': 'public-fixture'}
        write(' '.join(legacy.values()), RoamorrowFirstPartyAuth='false')
        with self.assertRaises(ValueError):
            receipt_module.verify_archive(ipa, legacy, 'a' * 40)

    def test_public_first_party_probe_checks_footprint_mcp_port(self):
        origin = 'https://api.example.test:8443'
        resource = {'resource': origin + '/mcp/footprints', 'authorization_servers': [origin]}
        issuer = {'issuer': origin, 'registration_endpoint': origin + '/oauth/footprints/register',
                  'authorization_endpoint': origin + '/oauth/footprints/authorize',
                  'token_endpoint': origin + '/oauth/footprints/token'}
        routes = {
            '/readyz': {'status': 'ready', 'revision': 'a'*40},
            '/v1/travel/plans': {},
            '/auth/v1/settings': {'account_provider': 'roamorrow'},
            '/v1/harness/capabilities': {'database': True, 'email_auth': True, 'deepseek': True},
            '/.well-known/oauth-protected-resource/mcp/footprints': resource,
            '/.well-known/oauth-authorization-server': issuer,
            '/v1/travel/public-source': {'contractVersion': 1, 'status': 'ok', 'data': {'contentBlocks': ['ok']}},
        }
        class Opener:
            def open(inner, request, timeout):
                self.assertTrue(request.full_url.startswith(origin + '/'))
                path = request.full_url[len(origin):]
                response = io.BytesIO(json.dumps(routes[path]).encode())
                response.code = 401 if path.endswith('/plans') else 200
                return response

        def run():
            return self.probe.run_probe(origin, 'a'*40, Opener(), first_party_auth=True)

        self.assertTrue(run()['ready'])
        for document in (resource, issuer):
            for key, value in list(document.items()):
                with self.subTest(field=key):
                    document[key] = json.loads(json.dumps(value).replace(':8443', ':10001'))
                    with self.assertRaises(RuntimeError):
                        run()
                    document[key] = value

    def test_public_probe_requires_body_and_exact_revision(self):
        class Response(io.BytesIO):
            def __init__(self,code,data):super().__init__(json.dumps(data).encode());self.code=code
        class Opener:
            def __init__(self,blocked=False):self.blocked=blocked
            def open(inner,request,timeout):
                if request.full_url.endswith('/readyz'):return Response(200,{'status':'ready','revision':'a'*40})
                if request.full_url.endswith('/plans'):return Response(401,{'error':'unauthorized'})
                self.assertIn('japan.travel',json.loads(request.data)['url'])
                return Response(200,{'contractVersion':1,'status':'blocked' if inner.blocked else 'partial','data':{'contentBlocks':[] if inner.blocked else [{'text':'fixture body'}]}})
        self.assertTrue(self.probe.run_probe('https://api.example.test','a'*40,Opener())['publicSourceContract'])
        with self.assertRaises(RuntimeError):self.probe.run_probe('https://api.example.test','b'*40,Opener())
        with self.assertRaises(RuntimeError):self.probe.run_probe('https://api.example.test','a'*40,Opener(blocked=True))

    def test_archive_receipt_cli_verifies_the_selected_export_and_revision(self):
        root=Path(self.temp.name)
        ipa=root/'export'/'SoloCompass.ipa';ipa.parent.mkdir()
        output=ipa.parent/'testflight-archive-receipt.json'
        values={'SOLO_FIRST_PARTY_AUTH':'true','SOLO_HARNESS_BASE_URL':'https://api.example.test'}
        self.path.write_text('\n'.join(k+'='+v for k,v in values.items())+'\n')
        info={'CFBundleExecutable':'SoloCompass','CFBundleIdentifier':'com.solocompass.app','CFBundleShortVersionString':'1.0.1','CFBundleVersion':'1','RoamorrowSourceRevision':'a'*40,'RoamorrowFirstPartyAuth':'true'}
        with zipfile.ZipFile(ipa,'w') as archive:
            archive.writestr('Payload/SoloCompass.app/Info.plist',plistlib.dumps(info))
            archive.writestr('Payload/SoloCompass.app/SoloCompass',' '.join(values.values()))
        command=[sys.executable,str(Path(__file__).with_name('archive_receipt.py')),
                 '--ipa',str(ipa),'--receipt',str(output),'--env-file',str(self.path),'--revision','a'*40]
        result=subprocess.run(command,text=True,capture_output=True)
        self.assertEqual(result.returncode,0,result.stderr)
        record=json.loads(output.read_text())
        self.assertEqual(record['sourceRevision'],'a'*40)
        self.assertFalse(record['supabaseConfigurationPresent'])
        result=subprocess.run(command[:-1]+['b'*40],text=True,capture_output=True)
        self.assertNotEqual(result.returncode,0)
        self.assertEqual(json.loads(output.read_text()),record)


if __name__=='__main__':unittest.main()
