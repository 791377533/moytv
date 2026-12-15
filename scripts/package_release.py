import argparse
import hashlib
import re
import shutil
import zipfile
from pathlib import Path

from app_build import BuildVariant, add_variant_argument
from package_macos import package_macos
from package_windows import package_windows

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument('--platform', choices=['android', 'windows', 'macos'], required=True)
parser.add_argument('--abi', action='append', choices=['arm64-v8a', 'armeabi-v7a', 'x86_64'])
add_variant_argument(parser)
options = parser.parse_args()
variant = BuildVariant(options.all_sources)
match = re.search(r'^version:\s*([\w.+-]+)\s*$', (root / 'pubspec.yaml').read_text(encoding='utf-8'), re.MULTILINE)
if not match:
    raise SystemExit('pubspec.yaml 缺少合法版本号。')
version = match.group(1)
output = root / 'dist' / options.platform
output.mkdir(parents=True, exist_ok=True)
artifacts = []

if options.platform == 'android':
    fat = root / 'build' / 'app' / 'outputs' / 'flutter-apk' / 'app-release.apk'
    abis = options.abi or ['arm64-v8a', 'armeabi-v7a', 'x86_64']
    per_abi_dir = root / 'build' / 'app' / 'outputs' / 'flutter-apk'
    fat_only = fat.is_file() and not any((per_abi_dir / f'app-{abi}-release.apk').is_file() for abi in abis)
    if fat_only:
        with zipfile.ZipFile(fat) as archive:
            names = set(archive.namelist())
            required = [f'lib/{abi}/{library}' for abi in abis for library in
                        ['libmoyi_core.so', 'libflutter.so', 'libapp.so', 'libmpv.so', 'libffmpegkit.so']]
            missing = set(required) - names
            if missing:
                raise SystemExit('APK 缺少原生库：' + str(sorted(missing)))
        target = output / f'{variant.slug}-{version}-v7a-v8a.apk'
        shutil.copy2(fat, target)
        artifacts.append(target)
    for abi in ([] if fat_only else abis):
        source = root / 'build' / 'app' / 'outputs' / 'flutter-apk' / f'app-{abi}-release.apk'
        if not source.is_file():
            single = root / 'build' / 'app' / 'outputs' / 'flutter-apk' / 'app-release.apk'
            if len(options.abi or []) == 1 and single.is_file():
                source = single
            else:
                raise SystemExit('缺少 APK：' + str(source))
        with zipfile.ZipFile(source) as archive:
            names = set(archive.namelist())
            required = [f'lib/{abi}/{library}' for library in
                        ['libmoyi_core.so', 'libflutter.so', 'libapp.so', 'libmpv.so', 'libffmpegkit.so']]
            missing = set(required) - names
            if missing:
                raise SystemExit('APK 缺少原生库：' + str(sorted(missing)))
        target = output / f'{variant.slug}-{version}-{abi}.apk'
        shutil.copy2(source, target)
        artifacts.append(target)
elif options.platform == 'windows':
    try:
        artifacts.extend(package_windows(root, variant, version, output))
    except ValueError as error:
        raise SystemExit(str(error)) from error
else:
    try:
        artifacts.extend(package_macos(root, variant, version, output))
    except ValueError as error:
        raise SystemExit(str(error)) from error

checksums = []
for artifact in sorted(output.glob(f'*-{version}-*')):
    digest = hashlib.sha256()
    with artifact.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
    checksums.append(f'{digest.hexdigest()}  {artifact.name}')
    print(artifact)
(output / 'SHA256SUMS.txt').write_text('\n'.join(checksums) + '\n', encoding='ascii')
