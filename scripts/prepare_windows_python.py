"""把 CPython 运行时打进 Windows 安装包（2026-12-15，⑤ Windows py 源支持）。

 flutter build windows 之后、package_release 之前调用。优先直接复制构建机上
 setup-python 安装的完整 CPython（含 python.exe + Lib + DLLs），稳定不依赖下载；
 复制失败时才回退到下载官方 embeddable CPython。

 失败不阻断主构建：Python 桥不可用时 App 其它功能照常（PyBridge.status
 会返回 unavailable，导入 py 源时给出明确提示）。
"""
import os
import shutil
import sys
import urllib.request
import zipfile
from pathlib import Path

# Windows 控制台默认 cp1252，中文 print 会抛 UnicodeEncodeError 中断整个脚本。
try:
    sys.stdout.reconfigure(encoding='utf-8', errors='replace')
    sys.stderr.reconfigure(encoding='utf-8', errors='replace')
except (AttributeError, ValueError):
    pass

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = ROOT / 'build' / 'windows' / 'x64' / 'runner' / 'Release'
DEST = BUNDLE / 'python'
PY_VERSION = '3.11.9'
EMBED_URLS = [
    f'https://www.python.org/ftp/python/{PY_VERSION}/python-{PY_VERSION}-embed-amd64.zip',
    f'https://mirrors.huaweicloud.com/python/{PY_VERSION}/python-{PY_VERSION}-embed-amd64.zip',
]
CACHE = ROOT / 'build' / 'cpython-embed-amd64.zip'


def _copy_installed_python():
    """优先：复制当前解释器所在的完整 Python 安装。返回是否成功。"""
    prefix = Path(sys.prefix)
    exe = prefix / 'python.exe'
    if not exe.is_file():
        # setup-python 的 python.exe 有时在 prefix 根，兼容 python3.exe
        exe = prefix / 'python3.exe'
    lib = prefix / 'Lib'
    dlls = prefix / 'DLLs'
    if not exe.is_file() or not lib.is_dir():
        print(f'当前 Python 安装不完整，跳过直接复制: prefix={prefix}')
        return False
    print(f'直接复制已安装的 CPython: {prefix}')
    tmp = DEST.parent / '_python_stage'
    if tmp.exists():
        shutil.rmtree(tmp, ignore_errors=True)
    tmp.mkdir(parents=True, exist_ok=True)
    # 核心文件：python.exe / python3.dll / python3xx.dll + Lib + DLLs
    for name in ('python.exe', 'pythonw.exe', 'python3.dll'):
        src = prefix / name
        if src.is_file():
            shutil.copy2(src, tmp / name)
    for dll in prefix.glob('python3*.dll'):
        shutil.copy2(dll, tmp / dll.name)
    if dlls.is_dir():
        shutil.copytree(dlls, tmp / 'DLLs', dirs_exist_ok=True)
    # 标准库（排除 site-packages 里的第三方包，体积可控；保留ensurepip等无害）
    lib_dst = tmp / 'Lib'
    lib_dst.mkdir(exist_ok=True)
    for item in lib.iterdir():
        if item.name == 'site-packages':
            continue
        if item.is_dir():
            shutil.copytree(item, lib_dst / item.name, dirs_exist_ok=True)
        else:
            shutil.copy2(item, lib_dst / item.name)
    if not (tmp / 'python.exe').is_file():
        print('复制后缺少 python.exe')
        shutil.rmtree(tmp, ignore_errors=True)
        return False
    if DEST.exists():
        shutil.rmtree(DEST, ignore_errors=True)
    tmp.rename(DEST)
    print(f'已复制完整 CPython 到 {DEST}')
    return True


def download():
    if CACHE.is_file() and CACHE.stat().st_size > 5_000_000:
        print(f'复用已缓存 CPython: {CACHE} ({CACHE.stat().st_size} bytes)')
        return CACHE
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    last = None
    # 清除可能干扰 urllib 的代理环境变量（china_mirror_environment 可能注入）
    saved = {k: os.environ.pop(k) for k in ('HTTP_PROXY', 'HTTPS_PROXY', 'http_proxy', 'https_proxy') if k in os.environ}
    try:
        for url in EMBED_URLS:
            try:
                print(f'下载 CPython: {url}')
                req = urllib.request.Request(url, headers={'User-Agent': 'moyi-build/1.0'})
                with urllib.request.urlopen(req, timeout=180) as r, open(CACHE, 'wb') as f:
                    shutil.copyfileobj(r, f)
                if CACHE.stat().st_size > 5_000_000:
                    print(f'下载完成: {CACHE.stat().st_size} bytes')
                    return CACHE
            except Exception as ex:  # noqa: BLE001
                last = ex
                CACHE.unlink(missing_ok=True)
    finally:
        os.environ.update(saved)
    raise RuntimeError(f'CPython 下载失败: {last}')


# 用户导入的 py 蜘蛛高频依赖；全部为纯 Python 包，跨平台可复制。
# cryptography / pycryptodome 可选：红果脚本有纯 Python AES 兜底，不强依赖，
# 但装上能显著加速解密；requests 是必需的（其 urllib 兜底在红果脚本里有 bug）。
REQUIRED_PACKAGES = ['requests']
OPTIONAL_PACKAGES = ['pycryptodome', 'cryptography']


def _site_packages_of(interpreter):
    """取指定解释器的 site-packages 路径（用解释器自己算，最准）。"""
    import subprocess
    code = ('import sysconfig,site;'
            'print(sysconfig.get_paths().get("purelib") or site.getsitepackages()[0])')
    try:
        out = subprocess.check_output(
            [interpreter, '-c', code],
            text=True, stderr=subprocess.DEVNULL, timeout=30,
        ).strip().splitlines()
        for line in reversed(out):
            line = line.strip()
            if line and os.path.isdir(line):
                return Path(line)
    except Exception as ex:
        print(f'读取 site-packages 失败: {ex}')
    return None


def _copy_packages(src_site, names, dest_site, required):
    """从源 site-packages 复制包名（含 dist-info/metadata）到目标。"""
    copied = []
    if src_site is None:
        return copied
    for name in names:
        # 规范化顶层包名（点号/中划线 -> 下划线），覆盖常见发行包名。
        stems = {name, name.replace('-', '_'), name.split('.')[0].replace('-', '_')}
        found = []
        for item in src_site.iterdir():
            top = item.name.split('-')[0]
            if item.is_dir() and (item.name in stems or top in stems or
                                  item.name.lower().startswith(tuple(s.lower() for s in stems))):
                found.append(item)
        if not found:
            msg = f'  未找到包 {name} @ {src_site}'
            print(msg if not required else 'WARNING: ' + msg)
            continue
        for item in found:
            dst = dest_site / item.name
            if dst.exists():
                if dst.is_dir():
                    shutil.rmtree(dst, ignore_errors=True)
                else:
                    dst.unlink()
            if item.is_dir():
                shutil.copytree(item, dst, dirs_exist_ok=True)
            else:
                shutil.copy2(item, dst)
        copied.append(name)
        print(f'  已复制依赖 {name}: {[f.name for f in found]}')
    return copied


def _download_wheels(dest_site):
    """最后兜底：pip 不可用且构建机无依赖时，直接下载 wheel 解包。"""
    import subprocess
    try:
        # 让 pip 下载到临时目录（download 只拉 wheel 不安装），再逐个解压。
        tmp = DEST.parent / '_whl_stage'
        if tmp.exists():
            shutil.rmtree(tmp, ignore_errors=True)
        tmp.mkdir(parents=True, exist_ok=True)
        proc = subprocess.run(
            [sys.executable, '-m', 'pip', 'download', '--no-deps',
             '--dest', str(tmp), *REQUIRED_PACKAGES],
            text=True, capture_output=True, timeout=300,
        )
        if proc.returncode != 0:
            print(f'wheel 下载失败: {(proc.stderr or "")[-200:]}')
            return
        for whl in tmp.glob('*.whl'):
            with zipfile.ZipFile(whl) as zf:
                zf.extractall(dest_site)
            print(f'  解包 wheel: {whl.name}')
        # 递归确保传递依赖（urllib3/idna/certifi/charset_normalizer）也在。
        proc = subprocess.run(
            [sys.executable, '-m', 'pip', 'download',
             '--dest', str(tmp), *REQUIRED_PACKAGES],
            text=True, capture_output=True, timeout=300,
        )
        if proc.returncode == 0:
            for whl in tmp.glob('*.whl'):
                with zipfile.ZipFile(whl) as zf:
                    zf.extractall(dest_site)
        shutil.rmtree(tmp, ignore_errors=True)
    except Exception as ex:
        print(f'wheel 兜底异常: {ex}')


def _install_thirdparty():
    """把 requests（必需）与加密库（可选，加速）放进打包运行时。

    优先 pip --target 直接装进 DEST/Lib/site-packages（自动处理依赖）；
    失败则从构建机 site-packages 复制。任一必需包装不上仅告警，不阻断构建。
    """
    dest_site = DEST / 'Lib' / 'site-packages'
    dest_site.mkdir(parents=True, exist_ok=True)
    exe = DEST / 'python.exe'
    installed = False
    try:
        import subprocess
        all_pkgs = REQUIRED_PACKAGES + OPTIONAL_PACKAGES
        print(f'pip 安装 py 蜘蛛依赖到 {dest_site}: {all_pkgs}')
        # 用构建机解释器装（它有 pip 且已配好镜像源）；打包的 python.exe
        # 复制自 CPython 但 site-packages 被排除、通常没有 pip，故不能直接用。
        # --target 指定目标目录，构建机与打包均为 Python 3.11，wheel 兼容。
        cmd = [sys.executable, '-m', 'pip', 'install', '--no-input',
               '--disable-pip-version-check', '--target', str(dest_site), *all_pkgs]
        proc = subprocess.run(cmd, text=True, capture_output=True, timeout=300)
        if proc.returncode == 0:
            print('pip 安装成功')
            installed = True
        else:
            print(f'pip 安装失败，回退复制: {(proc.stderr or "")[-300:]}')
    except Exception as ex:
        print(f'pip 安装异常，回退复制: {ex}')

    if not installed:
        src_site = _site_packages_of(sys.executable)
        print(f'从构建机复制依赖: {src_site}')
        got = _copy_packages(src_site, REQUIRED_PACKAGES, dest_site, required=True)
        _copy_packages(src_site, OPTIONAL_PACKAGES, dest_site, required=False)
        # 构建机通常没装 requests：直接从 PyPI 下 wheel 解包作最后兜底。
        if not got:
            _download_wheels(dest_site)

    # 自检：requests 必须能被打包解释器 import，否则导入源仍会失败。
    try:
        import subprocess
        probe = subprocess.run(
            [str(exe), '-c', 'import requests; print(requests.__version__)'],
            text=True, capture_output=True, timeout=30,
        )
        if probe.returncode == 0:
            print(f'requests 自检通过: {probe.stdout.strip()}')
        else:
            print(f'WARNING: requests 自检失败: {(probe.stderr or "")[-200:]}')
    except Exception as ex:
        print(f'WARNING: requests 自检异常: {ex}')


def prepare():
    # 主路径：复制已安装 CPython（最可靠）
    if not _copy_installed_python():
        # 回退：下载 embeddable
        archive = download()
        if DEST.exists():
            shutil.rmtree(DEST)
        DEST.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(archive) as zf:
            zf.extractall(DEST)
        pth = next(DEST.glob('python3*._pth'), None)
        if pth is not None:
            lines = [
                line for line in pth.read_text(encoding='utf-8').splitlines()
                if line.strip() and not line.lstrip().startswith('#import site')
            ]
            if '.' not in lines:
                lines.append('.')
            if 'Lib\\site-packages' not in lines:
                lines.append('Lib\\site-packages')
            pth.write_text('\n'.join(lines) + '\n', encoding='utf-8')
            print(f'已配置 {pth.name}: {lines}')

    # 放入第三方依赖（2026-12-15）：用户导入的 py 蜘蛛（红果 rank/new、
    # 路漫漫等）普遍直接 `import requests`，虽然脚本写了 urllib 兜底，但
    # 兜底路径在红果脚本里有 bug（无 requests 时 categoryContent/detailContent
    # 抛 AttributeError 返回空，界面表现就是「分类出不来 / 该站未返回详情」）。
    # 打包时上面复制 CPython 明确排除了 site-packages，所以这里显式补装
    # requests 及其纯 Python 依赖，保证导入源在 Windows 桌面端可用。
    _install_thirdparty()

    # 放入 host 脚本（与 Android/iOS 同一份蜘蛛宿主 + Windows stdio 包装）。
    host_src = ROOT / 'android' / 'app' / 'src' / 'main' / 'python' / 'py_spider_host.py'
    wrapper_src = ROOT / 'windows' / 'py_host.py'
    for src in (host_src, wrapper_src):
        if not src.is_file():
            raise RuntimeError(f'缺少 Python 宿主脚本: {src}')
        shutil.copy2(src, DEST / src.name)
        print(f'已放入 {src.name}')

    exe = DEST / 'python.exe'
    if not exe.is_file():
        raise RuntimeError('CPython 准备后缺少 python.exe')
    print(f'Windows Python 运行时就绪: {exe}')


if __name__ == '__main__':
    try:
        prepare()
    except Exception as error:  # noqa: BLE001
        # 不阻断主构建：Python 桥不可用时 App 其余功能正常。
        print(f'WARNING: Windows Python 运行时准备失败（py 源不可用）: {error}')
