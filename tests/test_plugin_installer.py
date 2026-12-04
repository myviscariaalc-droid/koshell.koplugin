"""Exercise installation and rollback in an isolated KOReader tree."""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

BUNDLE = Path(__file__).resolve().parents[1]
FILES = (BUNDLE / 'PLUGIN-UPDATE-FILES').read_text().splitlines()


class PluginInstallerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='koshell installer test ')
        self.root = Path(self.temp.name)
        self.package = self.root / 'update package'
        self.reader = self.root / 'KOReader folder'
        self.plugin = self.reader / 'plugins/koshell.koplugin'
        self.package.mkdir()
        self.plugin.mkdir(parents=True)
        shutil.copy2(BUNDLE / 'install-plugin-update.sh', self.package)
        shutil.copy2(BUNDLE / 'PLUGIN-UPDATE-FILES', self.package)
        for relative in FILES:
            new = self.package / 'koshell.koplugin' / relative
            new.parent.mkdir(parents=True, exist_ok=True)
            if relative.startswith('assets/'):
                shutil.copy2(BUNDLE / 'koshell.koplugin' / relative, new)
            else:
                new.write_text("return { version = 'updated' }\n")
            if not relative.startswith('assets/') and relative not in ['koshell/ui/navigation.lua', 'koshell/ui/preferences.lua', 'koshell/device/web.lua']:
                old = self.plugin / relative
                old.parent.mkdir(parents=True, exist_ok=True)
                old.write_text("return { version = 'original' }\n")
        for relative in ['configuration.lua', 'apikeys.lua', 'other.lua']:
            (self.plugin / relative).write_text('protected data ' + relative)
        (self.reader / 'settings/koshell_sessions').mkdir(parents=True)
        (self.reader / 'settings/koshell_sessions/test-chat.txt').write_text('protected chat')
        (self.reader / 'settings/koshell_settings.lua').write_text('protected settings')
        (self.reader / 'settings.reader.lua').write_text('protected reader settings')
        (self.reader / 'luajit').symlink_to(shutil.which('luajit'))
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        (self.bin / 'pidof').write_text('''#!/bin/sh
test "${KOSHELL_TEST_READER_RUNNING:-0}" = 1
''')
        (self.bin / 'mv').write_text('''#!/bin/sh
for argument do target=$argument; done
case "$target" in
  */koshell/ui/dialogs.lua)
    if [ "${KOSHELL_TEST_FAIL_MOVE:-0}" = 1 ]; then exit 13; fi ;;
esac
exec ''' + shutil.which('mv') + ''' "$@"
''')
        for path in self.bin.iterdir():
            path.chmod(0o755)
        self.env = dict(os.environ, PATH=str(self.bin) + ':' + os.environ['PATH'])
        self.manifest()
        self.original = self.snapshot()

    def tearDown(self):
        self.temp.cleanup()

    def manifest(self):
        paths = ['install-plugin-update.sh', 'PLUGIN-UPDATE-FILES']
        paths += ['koshell.koplugin/' + relative for relative in FILES]
        lines = []
        for relative in paths:
            if not (self.package / relative).exists():
                continue
            checksum = hashlib.sha256((self.package / relative).read_bytes()).hexdigest()
            lines.append(checksum + '  ' + relative)
        (self.package / 'PLUGIN-UPDATE-SHA256SUMS').write_text('\n'.join(lines) + '\n')

    def snapshot(self):
        result = {}
        for path in self.reader.rglob('*'):
            if path.is_file() and 'koshell-backups' not in path.parts:
                result[str(path.relative_to(self.reader))] = path.read_bytes()
        return result

    def run_installer(self, *args, **env):
        return subprocess.run(['sh', str(self.package / 'install-plugin-update.sh'), *map(str, args)],
                              env=dict(self.env, **env), capture_output=True, text=True, timeout=30)

    def test_install_and_restore_preserve_data_and_missing_modules(self):
        result = self.run_installer(self.reader)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        backup = Path(next(line[8:] for line in result.stdout.splitlines() if line.startswith('Backup: ')))
        for relative in FILES:
            self.assertEqual((self.plugin / relative).read_bytes(),
                             (self.package / 'koshell.koplugin' / relative).read_bytes())
        changed = {'plugins/koshell.koplugin/' + relative for relative in FILES}
        for relative, data in self.original.items():
            if relative not in changed:
                self.assertEqual((self.reader / relative).read_bytes(), data)
        restored = self.run_installer('--restore', backup, self.reader)
        self.assertEqual(restored.returncode, 0, restored.stdout + restored.stderr)
        self.assertEqual(self.snapshot(), self.original)

    def test_checksum_failure_changes_nothing(self):
        (self.package / 'koshell.koplugin/main.lua').write_text('altered after signing')
        result = self.run_installer(self.reader)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('checksum verification failed', result.stderr)
        self.assertEqual(self.snapshot(), self.original)

    def test_obsolete_generation_modules_are_removed_and_restorable(self):
        removed = ['koshell/api/images.lua', 'koshell/api/image_response.lua', 'koshell/ui/attachments.lua']
        for name in removed:
            (self.package / 'koshell.koplugin' / name).unlink()
        self.manifest()
        result = self.run_installer(self.reader)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for name in removed:
            self.assertFalse((self.plugin / name).exists())
        backup = Path(next(line[8:] for line in result.stdout.splitlines() if line.startswith('Backup: ')))
        restored = self.run_installer('--restore', backup, self.reader)
        self.assertEqual(restored.returncode, 0, restored.stdout + restored.stderr)
        self.assertEqual(self.snapshot(), self.original)

    def test_incomplete_update_changes_nothing(self):
        (self.package / 'koshell.koplugin/koshell/ui/workspace.lua').unlink()
        result = self.run_installer(self.reader)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.snapshot(), self.original)

    def test_syntax_failure_changes_nothing(self):
        (self.package / 'koshell.koplugin/main.lua').write_text('not valid Lua !!!')
        self.manifest()
        result = self.run_installer(self.reader)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Lua syntax check failed', result.stderr)
        self.assertEqual(self.snapshot(), self.original)

    def test_running_reader_changes_nothing(self):
        result = self.run_installer(self.reader, KOSHELL_TEST_READER_RUNNING='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Close KOReader', result.stderr)
        self.assertEqual(self.snapshot(), self.original)

    def test_invalid_bundled_font_changes_nothing(self):
        (self.package / 'koshell.koplugin/assets/fonts/SourceSerif4-Regular.ttf').write_bytes(b'not a font')
        self.manifest()
        result = self.run_installer(self.reader)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Invalid font file', result.stderr)
        self.assertEqual(self.snapshot(), self.original)

    def test_failed_move_restores_all_old_files(self):
        result = self.run_installer(self.reader, KOSHELL_TEST_FAIL_MOVE='1')
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('restored the previous plugin', result.stderr)
        self.assertEqual(self.snapshot(), self.original)
        backups = list((self.reader / 'settings/koshell-backups').glob('*/.koshell-plugin-backup-v2'))
        self.assertEqual(len(backups), 1)
        self.assertFalse(list(self.plugin.glob('.koshell-update-stage-*')))

    def test_tampered_backup_cannot_be_restored(self):
        result = self.run_installer(self.reader)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        backup = Path(next(line[8:] for line in result.stdout.splitlines() if line.startswith('Backup: ')))
        current = self.snapshot()
        (backup / 'original-plugin/main.lua').write_text('tampered backup')
        result = self.run_installer('--restore', backup, self.reader)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('Backup checksum verification failed', result.stderr)
        self.assertEqual(self.snapshot(), current)


if __name__ == '__main__':
    unittest.main()
