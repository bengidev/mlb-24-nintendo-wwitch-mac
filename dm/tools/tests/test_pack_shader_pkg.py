"""The Mac app's two ways to carry shaders (dm/mac/pack_app.py --msl / --shader-pkg, dm/host/front_mac.m sp_prepare): the packer's coverage gate, the tool tree it bundles for the
app's first launch (dm/gfx/tools, the chain header, dm/games/game.py and the profile), and the completion stamp whose order the cache's next launch trusts.
No game, no shader package and no 187 MB split output: a tiny fake map, a fake package and fake tools."""

import contextlib
import io
import os
from pathlib import Path
import re
import shutil
import tempfile
import unittest
from unittest import mock

REPO = Path(__file__).resolve().parents[3]
FRONT = REPO / 'dm/host/front_mac.m'
TID = '01008CF01BAAC000'
KEYS = ['0000000000000001', '0000000000000002', '0000000000000003']
CHAIN = '0123456789ab'
TEST_ROOT = Path(os.environ.get('NXNATIVE_TEST_ROOT', tempfile.gettempdir()))

import importlib.util
spec = importlib.util.spec_from_file_location('pack_app', REPO / 'dm/mac/pack_app.py')
pack_app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pack_app)


def map_text(keys=KEYS, images=('cs_romfs.bin', 'ps_romfs.bin')):
    """A shader_map.tsv as shader_split.py writes it: a '#' comment line, the column header row that is itself a data row, then one row per key."""
    rows = ['# shader map for the test game (fake)',
            'package\tindex\tstage\tdm_ctl_sha16\tsource']
    for i, k in enumerate(keys):
        rows.append(f'{images[i % len(images)]}\t{i}\tcompute\t{k}\t/0C/CS.{i:016x}.shader#GLSLC')   # the 4th field is the key
    return '\n'.join(rows) + '\n'


class Fixture(unittest.TestCase):
    """A checkout-shaped folder (dm/), a profile folder and the packer's options; nothing is packed unless a test asks for it."""
    def setUp(self):
        TEST_ROOT.mkdir(parents=True, exist_ok=True)
        self.tmp = Path(tempfile.mkdtemp(prefix='shader-pkg-', dir=TEST_ROOT)).resolve()
        self.addCleanup(shutil.rmtree, self.tmp)
        t = self.tmp
        self.dm = t / 'source'   # the checkout's dm/, with the packer in dm/mac
        (self.dm / 'mac').mkdir(parents=True)
        (self.dm / 'mac/launcher.c').write_bytes(b'launcher source\n')   # pack_app digests these as inputs of the bundle
        (self.dm / 'host').mkdir()
        (self.dm / 'host/romfs_image.h').write_bytes(b'romfs\n')
        (self.dm / 'tools').mkdir()
        (self.dm / 'tools/romfs.py').write_bytes(b'# romfs helper\n')
        for swift in ('mac/Launcher.swift', 'ios/Sources/LauncherSettings.swift', 'ios/Sources/LauncherRow.swift'):   # swift_sources(): all three are bundle inputs
            (self.dm / swift).parent.mkdir(parents=True, exist_ok=True)
            (self.dm / swift).write_bytes(b'// settings window\n')
        chain_files = {'gfx/tools/dmsh_chain.py': b'# chain version\n', 'gfx/tools/dmsh_chain.lock': b'lock\tx\n',
                       'gfx/tools/dmsh_xlate_bin/dmsh_xlate': b'translator\n', 'gfx/tools/spirv_cross_bin/spirv-cross': b'spv\n',
                       'gfx/nvn/dmsh_abi.h': b'abi\n', 'gfx/nvn/dmsh_chain.h': f'#define DMSH_CHAIN "{CHAIN}"\n'.encode(),
                       'ios/tools/ios_metal.py': b'metal\n', 'games/game.py': b'def load(): pass\n'}
        for n, data in chain_files.items():
            (self.dm / n).parent.mkdir(parents=True, exist_ok=True)
            (self.dm / n).write_bytes(data)
        (self.dm / 'gfx/tools/__pycache__').mkdir()
        (self.dm / 'gfx/tools/__pycache__/dmsh_chain.cpython-39.pyc').write_bytes(b'stale bytecode')
        self.tables = t / 'profile'
        self.tables.mkdir()
        (self.tables / 'shader_map.tsv').write_text(map_text())
        (self.tables / 'shader_facts.tsv').write_text('# facts\n')
        (self.tables / 'bf_want.tsv').write_text('')
        for d in ('patched', 'romfs', 'msl', 'pkg', 'font', 'host'):
            (t / d).mkdir()
        (t / 'host/dmhost').write_bytes(b'host')
        (t / 'patched/main.patched.bin').write_bytes(b'code')
        (t / 'patched/main.fixups.tsv').write_bytes(b'fixups\n')
        (t / 'romfs/0C').mkdir()   # the RomFS marker pack_app checks: <romfs>/<--marker>
        (t / 'font/nintendo_ext.ttf').write_bytes(b'font')
        for image in ('cs_romfs.bin', 'ps_romfs.bin', 'vs_romfs.bin', 'gs_romfs.bin'):
            (t / 'pkg' / image).write_bytes(b'split output')
        for k in KEYS[:2]:   # the msl folder lacks the third key
            (t / 'msl' / f'{k}_b.metallib').write_bytes(b'library')
            (t / 'msl' / f'{k}_bp.metallib').write_bytes(b'pulling library')   # <key>_bp is not the key's library
        self.args = ['--host', str(t / 'host/dmhost'), '--patched', str(t / 'patched'), '--romfs', str(t / 'romfs'),
                     '--tables', str(self.tables), '--font', str(t / 'font'), '--title-id', TID, '--name', 'Test Game 27', '--marker', '0C']

    def parse(self, *extra):
        with mock.patch.object(pack_app, 'HERE', self.dm / 'mac'):
            return pack_app.parse([str(self.tmp / 'Game.app')] + self.args + list(extra))

    def gate(self, *extra):
        """selected_inputs' stdout and the SystemExit message it raises ('' when it passes)."""
        a = self.parse(*extra)
        out = io.StringIO()
        try:
            with mock.patch.object(pack_app, 'HERE', self.dm / 'mac'), mock.patch.object(pack_app, 'chain_of', return_value=(CHAIN, ['tools/dmsh_chain.py', 'nvn/dmsh_abi.h', '../ios/tools/ios_metal.py'])), \
                 mock.patch.object(pack_app, 'run', side_effect=AssertionError('the gate must not run a tool')), contextlib.redirect_stdout(out):
                pack_app.selected_inputs(a)
            return out.getvalue(), ''
        except SystemExit as e:
            return out.getvalue(), str(e)


class Gate(Fixture):
    """One of --msl and --shader-pkg, and its own completeness check."""
    def test_one_shader_way(self):
        self.assertIn('give one of', self.gate()[1])
        self.assertIn('give one of', self.gate('--msl', str(self.tmp / 'msl'), '--shader-pkg', str(self.tmp / 'pkg'))[1])

    def test_incomplete_library_stops_the_pack(self):
        out, err = self.gate('--msl', str(self.tmp / 'msl'))
        self.assertEqual(err, f'1 of 3 shader keys in {self.tables}/shader_map.tsv have no library in {self.tmp}/msl: '
                              f'dm/gfx/tools/dmsh_build.py <shader package> {self.tmp}/msl builds them (first missing: {KEYS[2]})')

    def test_complete_library_passes(self):   # and the pulling variants are not mistaken for the keys
        (self.tmp / 'msl' / f'{KEYS[2]}_b.metallib').write_bytes(b'library')
        out, err = self.gate('--msl', str(self.tmp / 'msl'))
        self.assertEqual(err, '')
        self.assertIn('shader libraries complete (3 keys)', out)

    def test_package_must_hold_the_maps_stage_images(self):
        (self.tmp / 'pkg/ps_romfs.bin').unlink()
        out, err = self.gate('--shader-pkg', str(self.tmp / 'pkg'))
        self.assertIn(f'the shader package in {self.tmp}/pkg lacks ps_romfs.bin', err)
        self.assertIn('shader_split.py', err)

    def test_complete_package_names_the_first_launch(self):   # the map's own header row ('package') is not a stage image
        out, err = self.gate('--shader-pkg', str(self.tmp / 'pkg'))
        self.assertEqual(err, '')
        self.assertIn('shader package complete for 3 keys (2 stage images)', out)
        self.assertIn('~/Library/Caches/nxnative/<title ID>/b-<chain>', out)

    def test_package_without_a_map(self):
        (self.tables / 'shader_map.tsv').unlink()
        out, err = self.gate('--shader-pkg', str(self.tmp / 'pkg'))
        self.assertIn('cannot be checked without a shader_map.tsv', err)


class Tree(Fixture):
    """What the app's first launch reads: the tools the chain version hashes, the chain header, the profile and the two programs."""
    def files(self):
        with mock.patch.object(pack_app, 'chain_of', return_value=(CHAIN, ['tools/dmsh_chain.py', 'nvn/dmsh_abi.h', '../ios/tools/ios_metal.py'])):
            return pack_app.shader_tree_files(self.dm, self.tables)

    def test_tree_holds_the_hashed_files_the_header_and_the_profile(self):
        names = {(p.relative_to(self.dm) if p.is_relative_to(self.dm) else Path('games') / TID / p.name).as_posix() for p in self.files()}
        for want in ('gfx/tools/dmsh_chain.py', 'gfx/nvn/dmsh_abi.h', 'gfx/nvn/dmsh_chain.h', 'ios/tools/ios_metal.py',
                     'games/game.py', f'games/{TID}/shader_map.tsv'):
            self.assertIn(want, names)
        self.assertFalse(any('__pycache__' in n for n in names))

    def test_copy_mirrors_dm_and_puts_the_profile_under_the_title_id(self):
        dst = self.tmp / 'app/Contents/Resources/dm/shader/tree'
        pack_app.copy_shader_tree(self.files(), self.dm, self.tables, TID, dst)
        self.assertTrue((dst / 'dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate').is_file())
        self.assertEqual((dst / 'dm/gfx/nvn/dmsh_chain.h').read_text(), f'#define DMSH_CHAIN "{CHAIN}"\n')
        self.assertTrue((dst / f'dm/games/{TID}/shader_map.tsv').is_file())
        self.assertFalse((dst / 'dm/gfx/tools/__pycache__').exists())
        self.assertEqual((dst / 'dm/games/game.py').read_bytes(), (self.dm / 'games/game.py').read_bytes())   # imported through dm/gfx/tools on sys.path, so unchanged

    def test_bundled_tools_must_reproduce_the_apps_chain(self):
        dst = self.tmp / 'app/Contents/Resources/dm/shader/tree'
        pack_app.copy_shader_tree(self.files(), self.dm, self.tables, TID, dst)
        with mock.patch.object(pack_app, 'chain_of', return_value=('ffffffffffff', ['tools/dmsh_chain.py'])):
            with self.assertRaisesRegex(SystemExit, f'\\[RED\\] the bundled shader tree makes chain ffffffffffff, not {CHAIN}'):
                pack_app.verify_shader_tree(dst, CHAIN)

    def test_bundled_tools_need_the_translator(self):
        dst = self.tmp / 'app/Contents/Resources/dm/shader/tree'
        pack_app.copy_shader_tree(self.files(), self.dm, self.tables, TID, dst)
        (dst / 'dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate').unlink()
        with mock.patch.object(pack_app, 'chain_of', return_value=(CHAIN, ['tools/dmsh_chain.py'])):
            with self.assertRaisesRegex(SystemExit, '\\[RED\\] the bundled shader tree has no gfx/tools/dmsh_xlate_bin/dmsh_xlate'):
                pack_app.verify_shader_tree(dst, CHAIN)


class Pack(Fixture):
    """The bundle the app carries: the package, the tool tree beside it, no library, and the chain in Info.plist."""
    def pack(self, *extra):
        out = self.tmp / 'Game.app'
        a = self.parse(*extra)
        built = []

        def launcher(dst, *rest):
            Path(dst).write_bytes(b'launcher'); built.append(Path(dst))
        with mock.patch.object(pack_app, 'HERE', self.dm / 'mac'), mock.patch.object(pack_app, 'can_clone', return_value=False), \
             mock.patch.object(pack_app, 'build_launcher', launcher), mock.patch.object(pack_app, 'sign', return_value=None), \
             mock.patch.object(pack_app, 'min_os', return_value='14.0'), \
             mock.patch.object(pack_app, 'chain_of', return_value=(CHAIN, ['tools/dmsh_chain.py'])), contextlib.redirect_stdout(io.StringIO()):
            pack_app.pack(a)
        return out, a

    def test_package_and_tools_are_in_the_bundle(self):
        out, a = self.pack('--shader-pkg', str(self.tmp / 'pkg'))
        res = out / 'Contents/Resources'
        self.assertEqual((res / 'dm/shader/pkg/ps_romfs.bin').read_bytes(), b'split output')
        self.assertTrue((res / 'dm/shader/tree/dm/gfx/tools/dmsh_xlate_bin/dmsh_xlate').is_file())
        self.assertTrue((res / f'dm/shader/tree/dm/games/{TID}/shader_map.tsv').is_file())
        self.assertFalse((res / 'msl').exists())   # the app compiles the library instead of carrying it
        self.assertIn('<key>DMChain</key>', (out / 'Contents/Info.plist').read_text())
        self.assertEqual((out / 'Contents/Resources/dm/env.txt').exists(), False)
        self.assertEqual((out / 'Contents/MacOS/dmhost').read_bytes(), b'host')

    def test_library_and_package_together_are_refused(self):
        with self.assertRaisesRegex(SystemExit, 'give one of'):
            self.pack('--msl', str(self.tmp / 'msl'), '--shader-pkg', str(self.tmp / 'pkg'))


class Stamp(unittest.TestCase):
    """The completion stamp's contract, read from dm/host/front_mac.m: the app's preparation needs a Mac session to run, so the order and the file names it must obey are checked here
    instead of in a window. The behaviour itself is in docs/notes/mac-first-launch-shaders.md (a first launch, a cancellation and a failed build, all run by hand)."""
    src = FRONT.read_text(encoding='utf-8') if FRONT.is_file() else ''

    def body(self, name):
        m = re.search(rf'^static [^\n]*\b{name}\(.*?^}}', self.src, re.S | re.M)
        self.assertIsNotNone(m, f'{name} is not in {FRONT}')
        return m.group(0)

    def test_stamp_is_written_last_and_atomically(self):
        prepare = self.body('sp_prepare')
        verify = prepare.index('if (missing.count)')   # the check: a library with a missing key is not complete
        tables = prepare.index('c1_guard.py')
        write = prepare.index('complete.tsv.tmp')
        self.assertLess(verify, write, 'the stamp must follow the verification')
        self.assertLess(tables, write, 'the stamp must follow the shader tables the host reads')
        self.assertIn('rename(stamp_tmp.fileSystemRepresentation', prepare)
        self.assertLess(prepare.index('complete.tsv"'), write)   # removed before the build: nothing trusts a half-written cache

    def test_fast_path_needs_the_stamp_the_library_stamp_and_the_tables(self):
        ok = self.body('sp_cache_ok')
        self.assertIn('complete.tsv', ok)
        self.assertIn('inputs.tsv', ok)
        self.assertIn('c1_full.tsv', ok)
        self.assertIn('profile', ok)   # the bundled profile's digest: a repack with other tables prepares again
        self.assertIn('_b.metallib', ok)   # and the files themselves count, not only the stamp

    def test_host_reads_the_cache_and_its_own_tables(self):
        env = self.body('sp_paths_for_host')
        self.assertIn('setenv("DM_MSL_DIR", cache.fileSystemRepresentation, 1)', env)   # the parent of b-<chain> (nvn_mtl.m appends it)
        self.assertIn('DM_NVN_SHMAP', env)
        self.assertIn('/games/%@/shader_map.tsv', env)   # the tables the build wrote, not the bundle's stale copy

    def test_cancel_reaches_the_whole_build(self):
        prepare = self.body('sp_prepare')
        self.assertIn('kill(-pid, SIGTERM)', prepare)   # the process group: the translator and the Metal compiler too
        self.assertIn('kill(-pid, SIGKILL)', prepare)
        self.assertIn('POSIX_SPAWN_SETPGROUP', self.src)


if __name__ == '__main__':
    unittest.main()
