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
