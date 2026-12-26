#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Exercise the trial with a synthetic palette and disk inventory, without network, KVM or a tablet."""
import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import runpy
import stat
import struct
import sys
import tempfile
import tomllib
import unittest
from unittest import mock
import warnings
import zipfile

ROOT = Path(__file__).resolve().parents[2]
TOOL = runpy.run_path(str(ROOT / 'tools/try-touch-keyboard'))
PIN, APP, PROGRAM = TOOL['PIN'], TOOL['APP'], TOOL['PROGRAM']
GATE = TOOL['trust_gate']
IDENTITY = dict(CFBundleIdentifier='org.erhai.inputmethod.touchkeyboard', CFBundleExecutable='ErhaiTouchKeyboard',
                InputMethodConnectionName='org.erhai.inputmethod.touchkeyboard_Connection', InputMethodType='palette',
                InputMethodServerControllerClass='TouchKeyboardController', ComponentInvisibleInSystemUI=True,
                LSUIElement=True, CFBundleVersion=PIN['version'])


class Trial(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name).resolve()
        self.build, self.inputs, self.out = self.base / 'build', self.base / 'cache', self.base / 'out'
        self.vol = self.build / 'desktop/volumes'
        for path in (self.vol, self.inputs, self.out):
            path.mkdir(parents=True)
        self.output = self.out / 'ram.img'
        self.zip = self.inputs / PIN['filename']
        self.profile = self.vol.parent / 'desktop.toml'
        self.bundle = self.build / 'BOOT.BIN'
        self.seed, self.project, self.root = (self.vol / p for p in ('scratch-disk.img', 'scratch-project.img', 'disk.img'))
        self.seed.write_bytes(b'seed')
        self.project.write_bytes(b'old')
        self.root.write_bytes(b'root')
        for name in ('stage0.bin', 'boot-esp-persistent.img', 'UniXNU.efi'):
            (self.build / name).write_bytes(b'input')
        self.stock = self.base / 'stock'
        self.stock.write_bytes(plistlib.dumps(IDENTITY))
        self.agent = 'opt/erhai/libexec/erhai-osk'
        self.files = [dict(volume='Project', path=p, source=str(self.stock), mode=0o644)
                      for p in [self.agent, *(APP + n for n in TOOL['STOCK'])]]
        self.files.append(dict(volume='Data', path=TOOL['OSK']['APP'], link='/' + APP.rstrip('/')))
        self.write_profile()
        self.enterContext(mock.patch.dict(PIN))
        self.archive()
        self.apple = struct.pack('<III16sI', 1, 8, 2, bytes(16), 0)
        (self.vol / 'apple.trustcache').write_bytes(self.apple)
        self.keyboard = dict(path=TOOL['EXECUTABLE'], cpu=0x100000c, subtype=0x80000002, filetype=2,
                             hash_type=2, cdhash='01' * 20)
        self.agent_record = dict(self.keyboard, path='/image/Project/' + self.agent, cdhash='02' * 20)
        self.root_record = dict(self.keyboard, path='/image/OS/bin/test', cdhash='03' * 20)
        self.records = [self.root_record, self.agent_record, self.keyboard]
        self.new = [self.root_record, self.agent_record, dict(self.keyboard, cdhash=PIN['cdhash'])]
        self.binding = GATE.root_binding(self.root)
        self.inventory = dict(self.binding, seed_sha256=GATE.file_sha256(self.seed),
                              project_sha256=GATE.file_sha256(self.project), records=self.records)
        (self.vol / 'inventory.json').write_text(json.dumps(self.inventory))
        (self.vol / 'root-inventory.json').write_text(json.dumps(dict(self.binding, records=[self.root_record])))
        self.kc = struct.pack('<4I', 0xfeedfacf, 0, 0, 12)
        self.fields = [self.kc, b'tree', b'seedold', GATE.make_trust(self.records, self.apple)]
        self.write_bundle()

    def write_profile(self):
        lines = ['project_mounts = ["opt/erhai"]', '[settings]', 'account = "private"']
        for item in self.files:
            lines.append('[[file]]')
            lines.extend(f'{k} = {json.dumps(v)}' for k, v in item.items())
        self.profile.write_text('\n'.join(lines))
        digest = TOOL['desktop']._recipe_volume_digests(self.profile)['Project']
        (self.vol.parent / 'project-recipe.sha256').write_text(digest)

    def write_bundle(self):
        self.bundle.write_bytes(struct.pack('<4I1024s', *map(len, self.fields), b'data-persist=1') + b''.join(self.fields))

    def archive(self, extra=(), omit=None, mode=stat.S_IFREG, **overrides):
        with zipfile.ZipFile(self.zip, 'w') as package:
            for name in [*sorted(TOOL['STOCK'] | TOOL['LICENSES']), *extra]:
                if name == omit:
                    continue
                entry = zipfile.ZipInfo('ErhaiTouchKeyboard.app/' + name)
                entry.external_attr = (mode | 0o644) << 16
                data = plistlib.dumps(dict(IDENTITY, **overrides)) if name == 'Contents/Info.plist' else name.encode()
                package.writestr(entry, data)
        PIN['sha256'] = GATE.file_sha256(self.zip)

    def recipe(self):
        return TOOL['trial_recipe'](self.profile, self.inputs, self.out)

    def test_only_palette_files_replaced(self):
        profile = tomllib.loads(self.recipe().read_text())
        self.assertEqual(set(profile), {'project_mounts', 'file'})
        self.assertEqual(profile['project_mounts'], ['opt/erhai'])
        self.assertEqual([f for f in profile['file'] if not f['path'].startswith(APP)], [self.files[0]])
        files = {f['path'][len(APP):]: f for f in profile['file'] if f['path'].startswith(APP)}
        self.assertEqual(files.keys(), TOOL['STOCK'] | TOOL['LICENSES'])
        self.assertEqual([p for p, f in files.items() if f['mode'] != 0o644], [PROGRAM])
        self.assertEqual(files[PROGRAM]['mode'], 0o755)
        self.assertEqual(Path(files[PROGRAM]['source']).read_bytes(), PROGRAM.encode())

    def test_corrupt_cached_release(self):
        self.zip.write_bytes(b'bad')
        with self.assertRaisesRegex(SystemExit, 'digest'):
            self.recipe()

    def test_refuse_wrong_archive(self):
        for case in [dict(omit=PROGRAM), dict(extra=['../../escape']), dict(extra=[PROGRAM]), dict(mode=stat.S_IFLNK),
                     dict(CFBundleVersion='wrong'), dict(InputMethodConnectionName='other'), dict(InputMethodType='other')]:
            with self.subTest(case=case), warnings.catch_warnings():
                warnings.filterwarnings('ignore', 'Duplicate name')
                self.archive(**case)
                with self.assertRaises(ValueError):
                    self.recipe()
                (self.out / self.zip.name).unlink()
                self.assertFalse((self.base / 'escape').exists())

    def test_require_stock_palette_and_link(self):
        self.files.pop()
        self.write_profile()
        with self.assertRaisesRegex(ValueError, 'Data link'):
            self.recipe()

    def test_exact_signed_slice_change(self):
        for records in (self.new[:-1], self.new + [self.keyboard], self.records,
                        [self.root_record, dict(self.agent_record, cdhash='10' * 20), self.new[-1]],
                        [*self.new[:-1], dict(self.new[-1], subtype=0)]):
            with self.subTest(records=records), self.assertRaises(ValueError):
                TOOL['check_replacement'](self.records, records)

    def run_cli(self, corrupt=False):
        def project(tools, recipe, work):
            path = work / 'trial.packed'
            path.write_bytes(b'new')
            return path

        def hook(*, no_android, output_path, bundle_path, **kwargs):
            self.assertTrue(no_android)
            payload = bundle_path.read_bytes()
            if corrupt:
                payload = payload.replace(b'tree', b'bad!')
            TOOL['HOOK']['write_file'](b'ANDROID!' + payload, output_path)

        argv = ['try-touch-keyboard', '--build', str(self.build), '--inputs', str(self.inputs),
                '--output', str(self.output)]
        scanned = dict(self.inventory, records=self.new, project_sha256=hashlib.sha256(b'new').hexdigest())
        with (mock.patch.object(sys, 'argv', argv), mock.patch.dict(os.environ), mock.patch.dict(TOOL['HOOK'], hook_boot_image=hook),
              mock.patch.object(TOOL['volume_tools'], 'prepare_guest', return_value=self.base), mock.patch.object(TOOL['tablet'], 'project_image', project),
              mock.patch.object(GATE, 'scan', return_value=scanned), mock.patch.object(GATE, 'prepare_scanner'),
              contextlib.redirect_stderr(io.StringIO()) as errors, contextlib.redirect_stdout(io.StringIO())):
            try:
                TOOL['main']()
            except SystemExit:
                return errors.getvalue()
        return ''

    def test_private_output_preserves_inputs_and_command(self):
        original = self.bundle.read_bytes()
        self.assertEqual(self.run_cli(), '')
        self.assertEqual(self.bundle.read_bytes(), original)
        self.assertEqual(self.output.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.output.read_bytes()[24:1048], original[16:1040])
        self.assertEqual(GATE.payload(self.output), [self.kc, b'tree', b'seednew', GATE.make_trust(self.new, self.apple)])
        self.assertEqual(list(self.out.iterdir()), [self.output])
        self.assertIn('new output', self.run_cli())
        self.output.unlink()
        self.output.symlink_to(self.base / 'missing')
        self.assertIn('new output', self.run_cli())
        self.assertFalse(self.output.exists())

    def test_extra_trusted_binary_rejected_before_fetch(self):
        self.fields[-1] = GATE.make_trust(self.records + [self.new[-1]], self.apple)
        self.write_bundle()
        with mock.patch.dict(TOOL['assemble'].__globals__, stage_file=mock.Mock(side_effect=AssertionError)):
            self.assertIn('BOOT.BIN', self.run_cli())
        self.assertFalse(list(self.out.iterdir()))

    def test_incomplete_or_stale_build(self):
        self.stock.write_bytes(b'changed')
        self.assertIn('Project sources changed', self.run_cli())
        (self.build / 'stage0.bin').unlink()
        self.assertIn('stage0.bin', self.run_cli())
        self.assertFalse(list(self.out.iterdir()))

    def test_failed_final_gate_never_publishes(self):
        self.assertIn('final inventory', self.run_cli(corrupt=True))
        self.assertFalse(list(self.out.iterdir()))


if __name__ == '__main__':
    unittest.main()
