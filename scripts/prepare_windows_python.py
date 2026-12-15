"""把 CPython 运行时打进 Windows 安装包（2026-12-15，⑤ Windows py 源支持）。

 flutter build windows 之后、package_release 之前调用。下载官方 embeddable
 CPython，解压到 bundle/python/，放入 py_spider_host.py 与 py_host.py，
 并改写 ._pth 让 Python 能 import 标准库与同目录脚本。

 失败不阻断主构建：Python 桥不可用时 App 其它功能照常（PyBridge.status
 会返回 unavailable，导入 py 源时给出明确提示）。
"""
import shutil
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
BUNDLE = ROOT / 'build' / 'windows' / 'x64' / 'runner' / 'Release'
DEST = BUNDLE / 'python'
PY_VERSION = '3.11.9'
EMBED_URLS = [
    f'https://www.python.org/ftp/python/{PY_VERSION}/python-{PY_VERSION}-embed-amd64.zip',
    f'https://mirrors.huaweicloud.com/python/{PY_VERSION}/python-{PY_VERSION}-embed-amd64.zip',
]
CACHE = ROOT / 'build' / 'cpython-embed-amd64.zip'


def download():
    if CACHE.is_file() and CACHE.stat().st_size > 5_000_000:
        print(f'复用已缓存 CPython: {CACHE} ({CACHE.stat().st_size} bytes)')
        return CACHE
    CACHE.parent.mkdir(parents=True, exist_ok=True)
    last = None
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
    raise RuntimeError(f'CPython 下载失败: {last}')


def prepare():
    archive = download()
    if DEST.exists():
        shutil.rmtree(DEST)
    DEST.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(archive) as zf:
        zf.extractall(DEST)

    # 让 embeddable 版能 import 标准库 zip 与同目录脚本：
    # 默认 python311._pth 只含 python311.zip，注释掉 import site 且不含 '.'。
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
        raise RuntimeError('CPython 解压后缺少 python.exe')
    print(f'Windows Python 运行时就绪: {exe}')


if __name__ == '__main__':
    try:
        prepare()
    except Exception as error:  # noqa: BLE001
        # 不阻断主构建：Python 桥不可用时 App 其余功能正常。
        print(f'WARNING: Windows Python 运行时准备失败（py 源不可用）: {error}')
