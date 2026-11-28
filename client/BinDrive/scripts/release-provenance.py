#!/usr/bin/env python3
"""Bind a completed Release build to its exact inputs; never stamp old outputs."""
import argparse
import getpass
import hashlib
import json
import os
from pathlib import Path
import subprocess

ROOTS = ('Configuration', 'Resources', 'scripts', 'Sources', 'Tests', 'Tools', 'vendor', 'third_party')
IGNORED_NAMES = {'.DS_Store'}


def is_generated(path):
    return (path.name in IGNORED_NAMES
            or path.suffix in {'.pyc', '.pyo'}
            or '__pycache__' in path.parts)


def file_digest(path):
    # Chunked reads: build helpers can be hundreds of MB and read_bytes()
    # would hold the whole file in memory just to hash it.
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


def digest_tree(root):
    result = {}
    for path in sorted(root.rglob('*')):
        if is_generated(path.relative_to(root)):
            continue
        if path.is_symlink():
            result[str(path.relative_to(root))] = 'link:' + os.readlink(path)
        elif path.is_file():
            result[str(path.relative_to(root))] = file_digest(path)
    return result


def inputs(root):
    result = {}
    for name in ROOTS:
        directory = root / name
        if not directory.is_dir():
            raise ValueError('缺少源码目录: ' + str(directory))
        result.update({name + '/' + k: v for k, v in digest_tree(directory).items()})
    result['project.yml'] = file_digest(root / 'project.yml')
    # The executable helper is already included in Resources. Keep its source
    # in the receipt too, normalized between checkout and frozen layout.
    helper = root / 'TailscaleHelperSource'
    if not helper.is_dir():
        helper = root.parent / 'TailscaleHelper'
    if not helper.is_dir():
        raise ValueError('缺少 TailscaleHelper 源码')
    result.update({'TailscaleHelperSource/' + k: v for k, v in digest_tree(helper).items()})
    return result


def receipt_path(app):
    return app.parent / (app.name + '.provenance.json')


def snapshot_inputs(root, output):
    document = dict(schema=1, inputs=inputs(root))
    temporary = output.with_suffix(output.suffix + '.tmp')
    temporary.write_text(json.dumps(document, ensure_ascii=False, sort_keys=True) + '\n')
    temporary.replace(output)


def verify_input_snapshot(root, snapshot):
    document = json.loads(snapshot.read_text())
    if document.get('schema') != 1 or document.get('inputs') != inputs(root):
        raise ValueError('源码与打包前清单不一致，请丢弃本次发行包并重新构建')


def verify(root, app):
    receipt = json.loads(receipt_path(app).read_text())
    if receipt.get('schema') != 1 or receipt.get('inputs') != inputs(root):
        raise ValueError('源码与构建记录不一致，请重新构建')
    if receipt.get('artifact') != digest_tree(app) or not receipt['artifact']:
        raise ValueError('App 与构建记录不一致，请重新构建')


def build(root, app, derived):
    # Keep the previous receipt until the replacement is fully validated: a
    # failed or tampered build must not strip verification from the last good
    # artifact on disk. The receipt is swapped in atomically at the end.
    before = inputs(root)
    # xcodegen resolves the current user from USER/LOGNAME; bare environments
    # (launchd, minimal shells) may export neither and fail with "Couldn't
    # find current username".
    os.environ.setdefault('USER', getpass.getuser())
    os.environ.setdefault('LOGNAME', os.environ['USER'])
    subprocess.run(
        ['xcodegen', 'generate', '--spec', 'project.yml'],
        cwd=root, check=True, timeout=120
    )
    # A clean build prevents a stale incremental product being certified.
    subprocess.run(['xcodebuild', '-project', str(root / 'BinDrive.xcodeproj'),
                    '-scheme', 'BinDrive', '-configuration', 'Release',
                    '-derivedDataPath', str(derived), '-allowProvisioningUpdates',
                    'clean', 'build'], cwd=root, check=True, timeout=1800)
    subprocess.run(
        ['codesign', '--verify', '--deep', '--strict', str(app)],
        check=True, timeout=60
    )
    if inputs(root) != before:
        raise ValueError('构建期间源码变化，拒绝生成构建记录')
    artifact = digest_tree(app)
    if not artifact:
        raise ValueError('构建产物为空')
    destination = receipt_path(app)
    temporary = destination.with_suffix('.tmp')
    temporary.write_text(json.dumps(dict(schema=1, inputs=before, artifact=artifact), ensure_ascii=False, sort_keys=True))
    temporary.replace(destination)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['build', 'verify', 'snapshot-inputs', 'verify-inputs'])
    parser.add_argument('--project', type=Path, required=True)
    parser.add_argument('--app', type=Path)
    parser.add_argument('--derived', type=Path)
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    root = args.project.resolve()
    derived = (args.derived or root / 'work/signing-derived').resolve()
    app = (args.app or derived / 'Build/Products/Release/BinDrive.app').resolve()
    if args.action == 'snapshot-inputs':
        if args.output is None:
            parser.error('snapshot-inputs 必须指定 --output')
        snapshot_inputs(root, args.output.resolve())
    elif args.action == 'verify-inputs':
        if args.output is None:
            parser.error('verify-inputs 必须指定 --output')
        verify_input_snapshot(root, args.output.resolve())
    elif args.action == 'build':
        if app != derived / 'Build/Products/Release/BinDrive.app':
            parser.error('build 的 App 必须为指定 derived 目录的 Release 产物')
        build(root, app, derived)
    else:
        verify(root, app)
