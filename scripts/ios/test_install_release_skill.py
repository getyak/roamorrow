import importlib.util
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('install_release_skill', Path(__file__).with_name('install_release_skill.py'))
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class InstallSkillTests(unittest.TestCase):
    def source(self, root):
        source = root / 'source'
        source.mkdir()
        (source / 'SKILL.md').write_text('---\nname: roamorrow-testflight-release\ndescription: Use when publishing Roamorrow.\n---\n')
        return source

    def test_host_views_resolve_to_same_install_and_refresh(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = self.source(root)
            home = root / 'home'
            target = installer.install(source, home)
            views = [home / p / 'roamorrow-testflight-release' for p in ['.codex/skills', '.agents/skills']]
            self.assertTrue(all(p.resolve() == target for p in views))
            (source / 'reference.md').write_text('updated release procedure')
            installer.install(source, home)
            self.assertEqual((views[0] / 'reference.md').read_text(), 'updated release procedure')

    def test_foreign_host_directory_is_preserved_before_any_install(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = self.source(root)
            home = root / 'home'
            foreign = home / '.agents/skills/roamorrow-testflight-release'
            foreign.mkdir(parents=True)
            (foreign / 'user.txt').write_text('keep')
            with self.assertRaises(ValueError):
                installer.install(source, home)
            self.assertEqual((foreign / 'user.txt').read_text(), 'keep')
            self.assertFalse((home / '.codex/skills/roamorrow-testflight-release').exists())

    def test_unmanaged_install_target_is_preserved(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = self.source(root)
            home = root / 'home'
            target = home / '.local/share/roamorrow/skills/roamorrow-testflight-release'
            target.mkdir(parents=True)
            (target / 'user.txt').write_text('keep')
            with self.assertRaises(ValueError):
                installer.install(source, home)
            self.assertEqual((target / 'user.txt').read_text(), 'keep')


if __name__ == '__main__':
    unittest.main()
