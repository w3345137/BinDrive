#!/usr/bin/env python3
"""Prune only explicitly managed, manifest-complete state snapshots after install."""
import argparse,json,shutil
from pathlib import Path

def eligible(path):
    if path.is_symlink() or not path.is_dir(): return False
    try:
        m=json.loads((path/'manifest.json').read_text())
        if m.get('kind')!='slim-update-snapshot' or m.get('retentionClass')!='local-update-state-v1': return False
        names=set(m['files'])
        allowed={'metadata-nas.sqlite','onedrive-archive.sqlite','uploads.sqlite','LocalUploads/Kernel/kernel.sqlite',
                 'Tailscale/State/tailscaled.state','Tailscale/nas-target.txt',
                 'clipboard-history.json','app-preferences.plist','group-preferences.plist'}
        if not names <= allowed: return False
        actual=set()
        for p in path.rglob('*'):
            if p.is_symlink(): return False
            if p.is_file(): actual.add(p.relative_to(path).as_posix())
            elif not p.is_dir(): return False
        auxiliaries={n+s for n in names if n.endswith('.sqlite') for s in ('-wal','-shm')}
        return names <= actual and actual <= names|auxiliaries|{'manifest.json'}
    except (OSError,ValueError,KeyError,TypeError): return False

def main():
    p=argparse.ArgumentParser();p.add_argument('--root',type=Path,required=True);p.add_argument('--keep',type=Path,required=True);p.add_argument('--keep-source-build',type=int);a=p.parse_args()
    root=a.root.resolve();keep=a.keep.resolve()
    if keep.parent!=root or not eligible(keep): raise SystemExit('当前快照未通过清理边界核验，保留全部快照')
    current=json.loads((keep/'manifest.json').read_text())
    if current.get('databaseSnapshot')!='common-sqlite-read-point':
        raise SystemExit('缺少同一时点的数据库快照，保留旧版本')
    for name,entry in current['files'].items():
        if entry['bytes'] != (keep/name).stat().st_size or (name.endswith('.sqlite') and not entry['bytes']):
            raise SystemExit('新快照尺寸异常，保留旧版本')
    for candidate in root.glob('local-upgrade-*'):
        if candidate.resolve()!=keep and eligible(candidate):
            prior=json.loads((candidate/'manifest.json').read_text())
            if not all(current['files'].get(name,{}).get('bytes',0)>0 for name, entry in prior['files'].items() if entry.get('bytes',0)>0):
                continue
            if a.keep_source_build is not None and str(prior.get('sourceBuild')) == str(a.keep_source_build):
                continue
            shutil.rmtree(candidate)
            print('清理已被当前回退替代的受管状态快照：'+candidate.name)
if __name__=='__main__':main()
