#!/usr/bin/env python3
"""The real nxnative iOS app around the synthetic guest (guest/), packed as an IPA for LCSign. macOS with Xcode and XcodeGen only.

It follows nxnative's dm/ios/tools/build_smoke.py (the upstream CI's production-project build) step by step, with two differences:
  - the embedded module is the synthetic guest rewritten by patch_nso.py (guest/out/rewritten), not zero-filled pages, so the app boots;
  - the unsigned app gets the profiler preset as dm/env.txt and an ad-hoc signature carrying the memory entitlements, then is zipped as an IPA.
No game files are used: the RomFS is one marker file. Usage:
  DM_GAMES_DIR=<ios-poc>/profiles/games python3 scripts/build_guest_ipa.py --nxnative <ios-poc>/nxnative --rewritten guest/out/rewritten --output <new dir>
"""
import argparse, json, os, plistlib, shutil, subprocess, sys, zipfile
from pathlib import Path

GUEST_ID = '0100F00D0000A000'
ENTITLEMENTS = {'com.apple.developer.kernel.increased-memory-limit': True,
                'com.apple.developer.kernel.extended-virtual-addressing': True}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--nxnative', required=True, type=Path)
    ap.add_argument('--rewritten', required=True, type=Path, help='patch_nso.py output of the guest (main.patched.bin, main.fixups.tsv, ...)')
    ap.add_argument('--output', required=True, type=Path, help='new directory')
    ap.add_argument('--env', type=Path, default=Path(__file__).resolve().parents[1] / 'profiles/env-profiler.txt')
    a = ap.parse_args()
    repo, rewritten = a.nxnative.resolve(), a.rewritten.resolve()
    sys.path.insert(0, str(repo / 'dm/games'))
    import game
    profile = game.load(GUEST_ID)
    modules = profile.words('modules')
    assert modules == ['main'], modules
    for n in modules:
        for ext in ('patched.bin', 'fixups.tsv'):
            if not (rewritten / f'{n}.{ext}').is_file(): sys.exit(f'missing {rewritten}/{n}.{ext}: run guest/build_guest.sh first')

    root = a.output.resolve(); root.mkdir(parents=True)
    ios = repo / 'dm/ios'; project = root / 'project'; gen = project / 'Gen'; tables = gen / 'dm'
    tables.mkdir(parents=True)
    for name in ('Sources', 'tools'):
        (project / name).symlink_to(ios / name, target_is_directory=True)
    shutil.copyfile(ios / 'project.yml', project / 'project.yml')
    assets = gen / 'Assets.xcassets'; assets.mkdir()
    (assets / 'Contents.json').write_text(json.dumps({'info': {'author': 'xcode', 'version': 1}}))
    # The rewriter's tables beside the embedded image, as build_ipa.sh copies them (fixups, gates, cuts, observations, sites)
    for f in rewritten.iterdir():
        if f.suffix == '.tsv': shutil.copyfile(f, tables / f.name)

    env = dict(os.environ, GAME=GUEST_ID, DM_GAME=GUEST_ID,
               DM_BUNDLE_ID='dev.local.nxguest', DM_DISPLAY_NAME='NxGuest',
               DM_APP_VERSION='0.1', DM_APP_CATEGORY=profile.get('app_category'),
               DM_TEAM_ID='', DM_SCHEME_NAME='DmIOS', DM_APPICON='',
               DM_SHOW_FPS='YES', DM_LANG='pt-BR')

    def run(*command, capture=False):
        print('+', ' '.join(str(c) for c in command), flush=True)
        return subprocess.run([str(c) for c in command], cwd=project, env=env, check=True, text=True,
                              stdout=subprocess.PIPE if capture else None)

    config = run(sys.executable, ios / 'tools/gen_build.py', repo / 'dm/host', gen, capture=True).stdout
    flags = run(sys.executable, ios / 'tools/gen_embed.py', rewritten, gen / 'embed.S', *modules, capture=True).stdout.strip()
    (gen / 'dm.xcconfig').write_text(config + f'OTHER_LDFLAGS = $(inherited) $(DM_FRAMEWORKS) {flags}\n')
    run('xcodegen', 'generate')

    romfs = root / 'romfs'; shaders = root / 'shaders'
    romfs.mkdir(); shaders.mkdir()
    marker = profile.get('romfs_marker')
    (romfs / marker).write_text('nxnative synthetic guest: no game data.\n')
    (shaders / marker).write_text('nxnative synthetic guest: no shader library.\n')
    chain_h = repo / 'dm/gfx/nvn/dmsh_chain.h'
    chain = next(line.split('"')[1] for line in chain_h.read_text().splitlines() if line.startswith('#define DMSH_CHAIN "'))
    derived = root / 'derived'
    run(sys.executable, ios / 'tools/gen_resources.py', project, romfs, marker, shaders, f'b-{chain}', '', derived, chain_h)
    run('xcodebuild', '-project', project / 'DmIOS.xcodeproj', '-scheme', 'DmIOS',
        '-configuration', 'Release', '-destination', 'generic/platform=iOS',
        '-derivedDataPath', derived, '-jobs', str(os.cpu_count() or 3),
        'CODE_SIGNING_ALLOWED=NO', 'CODE_SIGNING_REQUIRED=NO', 'CODE_SIGN_IDENTITY=',
        f'DM_XCODE_OUTPUT_ROOT={derived}', f'SYMROOT={derived}/Build/Products',
        f'OBJROOT={derived}/Build/Intermediates.noindex', 'build')

    app = derived / 'Build/Products/Release-iphoneos/DmIOS.app'
    info = plistlib.loads((app / 'Info.plist').read_bytes())
    exe = app / info['CFBundleExecutable']
    if not exe.is_file(): sys.exit(f'no linked executable: {exe}')
    # The profiler preset as the bundled env file (main.m reads <App>/dm/env.txt after Documents/env.txt)
    (app / 'dm').mkdir(exist_ok=True)
    shutil.copyfile(a.env, app / 'dm/env.txt')
    # Ad-hoc signature carrying the entitlements: the installer re-signs (LCSign applies its profile's, as the device POC showed)
    ent = root / 'guest.entitlements'; ent.write_bytes(plistlib.dumps(ENTITLEMENTS))
    subprocess.run(['xattr', '-cr', str(app)], check=False)
    subprocess.run(['codesign', '--force', '--sign', '-', '--entitlements', str(ent), str(app)], check=True)
    ipa = root / 'NxGuest.ipa'
    with zipfile.ZipFile(ipa, 'w', zipfile.ZIP_DEFLATED) as z:
        for p in sorted(app.rglob('*')):
            arc = Path('Payload') / app.name / p.relative_to(app)
            if p.is_symlink(): continue
            if p.is_file():
                zi = zipfile.ZipInfo(str(arc), date_time=(2026, 1, 1, 0, 0, 0))
                zi.external_attr = (p.stat().st_mode & 0xFFFF) << 16
                zi.compress_type = zipfile.ZIP_DEFLATED
                z.writestr(zi, p.read_bytes())
    print(f'guest IPA: {ipa} ({ipa.stat().st_size / 1e6:.1f} MB), executable {exe}', flush=True)


if __name__ == '__main__':
    main()
