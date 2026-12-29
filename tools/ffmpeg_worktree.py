"""Export tracked FFmpeg working files, including edits, without touching the user index."""
from pathlib import Path
import os
import subprocess
import uuid

root = Path(__file__).resolve().parents[1]
src = root / 'third_party/ffmpeg'
out = root / 'build/ffmpeg-worktree'

def snapshot():
    out.mkdir(parents=True, exist_ok=True)
    index = out / (uuid.uuid4().hex + '.index')
    env = dict(os.environ, GIT_INDEX_FILE=str(index))
    def git(*args):
        return subprocess.check_output(['git','-C',str(src),*args],env=env).decode().strip()
    if not (src / '.git').exists():
        raise RuntimeError('Initialize third_party/ffmpeg first')
    try:
        commit = git('rev-parse','HEAD')
        git('read-tree','HEAD')
        git('add','-u','--','.')
        tree = git('write-tree')
        archive = out / (tree + '.tar.gz')
        if not archive.exists() or archive.stat().st_mtime < Path(__file__).stat().st_mtime:
            stage = index.with_suffix('.tar.gz')
            git('-c','core.autocrlf=input','-c','core.eol=lf','archive','--format=tar.gz','--prefix=ffmpeg/',f'--output={stage}',tree)
            stage.replace(archive)
        return commit,tree
    finally:
        index.unlink(missing_ok=True)

if __name__=='__main__':
    import sys, shutil
    commit,tree=snapshot()
    if len(sys.argv)>1:
        if sys.argv[1]!=tree:
            raise RuntimeError("FFmpeg source changed since native build")
        shutil.copyfile(out/(tree+'.tar.gz'),sys.argv[2])
    print(commit,tree)

