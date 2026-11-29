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

    def test_literal_config_for_own_database_is_valid(self):
        self.assertEqual(self.load(self.good)['POSTGRES_DB'],'travel')

    def test_compose_normalized_authority_cannot_bypass_guard(self):
        for line in ['DEEPSEEK_API_KEY = fixture',' DEEPSEEK_API_KEY=fixture','export DEEPSEEK_API_KEY=fixture','DEEPSEEK_API_KEY=fixture','GOOGLE_CLIENT_SECRET=fixture','LD_PRELOAD=fixture']:
            with self.subTest(line=line),self.assertRaises(ValueError):self.load(self.good+line+'\n')

    def test_interpolation_duplicate_fields_and_external_database_rejected(self):
        for text in [self.good+'SUPABASE_ANON_KEY=duplicate\n',self.good.replace('public-fixture','$OTHER_SECRET'),self.good.replace('@db:5432','@other-service:5432')]:
            with self.assertRaises(ValueError):self.load(text)

    def test_private_file_permissions_required(self):
        self.load(self.good);self.path.chmod(0o644)
        with self.assertRaises(ValueError):self.config.load_runtime(self.path)

    def test_daily_brief_requires_narrow_optional_provider_configuration(self):
        brief = (
            "HARNESS_DAILY_BRIEF_ENABLED=true\n"
            "HARNESS_DAILY_BRIEF_OVERPASS_URL=https://geography.example.test/api/interpreter\n"
            "HARNESS_DAILY_BRIEF_WORKER_URL=http://agent-worker:4368\n"
            "HARNESS_DAILY_BRIEF_WORKER_TOKEN=" + "A" * 48 + "\n"
        )
        self.assertEqual(self.load(self.good + brief)['HARNESS_DAILY_BRIEF_ENABLED'], 'true')
        for value in (
            brief.replace('true', 'yes'),
            brief.replace('agent-worker', 'unknown-service'),
            brief.replace('https://geography', 'http://geography'),
            brief[:brief.index("HARNESS_DAILY_BRIEF_WORKER_TOKEN")],
        ):
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.load(self.good + value)

    def test_release_origin_rejects_credentials_and_insecure_urls(self):
        for raw in ['http://api.example.test','https://name:secret@api.example.test','https://api.example.test/path','https://api.example.test?token=private','https://localhost']:
            with self.assertRaises(ValueError):self.probe.validated_origin(raw)
        self.assertEqual(self.probe.validated_origin('https://api.example.test/'),'https://api.example.test')

    def test_archive_receipt_checks_main_executable_without_leaking_auth_key(self):
        receipt_module=module('archive_receipt')
        values={'SUPABASE_URL':'https://project.supabase.co','SUPABASE_ANON_KEY':'public-fixture-token','SOLO_HARNESS_BASE_URL':'https://api.example.test'}
        ipa=Path(self.temp.name)/'fixture.ipa'
        info={'CFBundleExecutable':'SoloCompass','CFBundleIdentifier':'com.solocompass.app','CFBundleShortVersionString':'1.0.1','CFBundleVersion':'1','RoamorrowSourceRevision':'a'*40}
        def write(binary):
            with zipfile.ZipFile(ipa,'w') as z:
                z.writestr('Payload/SoloCompass.app/Info.plist',plistlib.dumps(info))
                z.writestr('Payload/SoloCompass.app/SoloCompass',binary)
                z.writestr('Payload/SoloCompass.app/irrelevant.txt',' '.join(values.values()))
        write(' '.join(values.values()))
        receipt=receipt_module.verify_archive(ipa,values,'a'*40)
        self.assertEqual(receipt['build'],'1')
        self.assertNotIn(values['SUPABASE_ANON_KEY'],str(receipt))
        with self.assertRaises(ValueError):receipt_module.verify_archive(ipa,values,'b'*40)
        write('unconfigured executable')
        with self.assertRaises(ValueError):receipt_module.verify_archive(ipa,values,'a'*40)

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
        values={'SUPABASE_URL':'https://project.supabase.co','SUPABASE_ANON_KEY':'public-fixture-token','SOLO_HARNESS_BASE_URL':'https://api.example.test'}
        self.path.write_text('\n'.join(k+'='+v for k,v in values.items())+'\n')
        info={'CFBundleExecutable':'SoloCompass','CFBundleIdentifier':'com.solocompass.app','CFBundleShortVersionString':'1.0.1','CFBundleVersion':'1','RoamorrowSourceRevision':'a'*40}
        with zipfile.ZipFile(ipa,'w') as archive:
            archive.writestr('Payload/SoloCompass.app/Info.plist',plistlib.dumps(info))
            archive.writestr('Payload/SoloCompass.app/SoloCompass',' '.join(values.values()))
        command=[sys.executable,str(Path(__file__).with_name('archive_receipt.py')),
                 '--ipa',str(ipa),'--receipt',str(output),'--env-file',str(self.path),'--revision','a'*40]
        result=subprocess.run(command,text=True,capture_output=True)
        self.assertEqual(result.returncode,0,result.stderr)
        record=json.loads(output.read_text())
        self.assertEqual(record['sourceRevision'],'a'*40)
        self.assertNotIn(values['SUPABASE_ANON_KEY'],result.stdout)
        result=subprocess.run(command[:-1]+['b'*40],text=True,capture_output=True)
        self.assertNotEqual(result.returncode,0)
        self.assertEqual(json.loads(output.read_text()),record)


if __name__=='__main__':unittest.main()
