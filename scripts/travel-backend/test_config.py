import importlib.util
from pathlib import Path
import tempfile
import unittest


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

    def test_release_origin_rejects_credentials_and_insecure_urls(self):
        for raw in ['http://api.example.test','https://name:secret@api.example.test','https://api.example.test/path','https://api.example.test?token=private','https://localhost']:
            with self.assertRaises(ValueError):self.probe.validated_origin(raw)
        self.assertEqual(self.probe.validated_origin('https://api.example.test/'),'https://api.example.test')


if __name__=='__main__':unittest.main()
