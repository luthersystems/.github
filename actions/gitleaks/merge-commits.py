#!/usr/bin/env python3
"""Make each merge commit of a range readable for gitleaks.

Usage: merge-commits.py RANGE, in the clone, with GIT_OBJECT_DIRECTORY set to
a directory for the new objects. Prints "MERGE MADE" for each merge that has
lines of its own: MADE is a new commit whose diff is exactly those lines.

Why: `git log -p`, which gitleaks reads, shows nothing for a merge, so a key
typed while resolving one was never scanned. The diff to a parent would show
the whole other branch with its old, already handled findings. git's own merge
diffs do not work either: gitleaks cannot parse the combined one, and
--remerge-diff has none for a merge of three branches and holds notes that
gitleaks takes for the start of a commit. So the parent of MADE is the merge
itself with each new line blanked. The paths and line numbers of a finding are
then those of the merge.

Why Python: a shell needs several git processes for each file, and a merge of
1500 files took minutes.
"""

import os
import subprocess
import sys


def git(*args, stdin=b""):
    return subprocess.run(["git", *args], input=stdin, stdout=subprocess.PIPE, check=True).stdout


def fields(line):
    """The modes and blob IDs of a raw diff line: one per parent, then the result."""
    count = len(line) - len(line.lstrip(b":")) + 1
    words = line.lstrip(b":").split(b" ")
    return words[:count], words[count : 2 * count]


def blobs(ids):
    """Yield the content of each blob ID, in order."""
    out = git("cat-file", "--batch", stdin=b"".join(i + b"\n" for i in ids))
    pos = 0
    for _ in ids:
        end = out.index(b"\n", pos)
        size = int(out[pos:end].split(b" ")[2])
        yield out[end + 1 : end + 1 + size]
        pos = end + 1 + size + 1


def is_file(mode):
    # 000000 is a file that is not there, 160000 a submodule.
    return mode not in (b"000000", b"160000")


def old_lines(sha, parents):
    """Every line of every file that the merge changed or deleted from a parent.

    Not only the file of the same name: the other side may have renamed it.
    """
    ids = set()
    for parent in parents:
        for entry in git("diff-tree", "-r", "-z", "--no-renames", parent, sha).split(b"\0"):
            if entry.startswith(b":"):
                modes, shas = fields(entry)
                if is_file(modes[0]):
                    ids.add(shas[0])
    lines = set()
    for data in blobs(sorted(ids)):
        lines.update(data.split(b"\n"))
    # The first and last line of a private key are the same in every key, and
    # gitleaks needs them to see a new one.
    return {line for line in lines if b"PRIVATE KEY" not in line}


def make(sha, parents, index):
    # The files that differ from every parent. A file taken from one parent was
    # read in the commit it came from.
    raw = git("diff-tree", "-r", "-c", "-z", "--raw", "--no-commit-id", sha).split(b"\0")
    files = []
    for entry, path in zip(raw[::2], raw[1::2]):
        modes, shas = fields(entry)
        if is_file(modes[-1]):
            files.append((modes[-1], shas[-1], path))
    if not files:
        return None
    old = old_lines(sha, parents)
    changed = []
    for (mode, _, path), data in zip(files, blobs([f[1] for f in files])):
        base = b"\n".join(line if line in old else b"" for line in data.split(b"\n"))
        if base != data:
            changed.append((mode, path, base))
    if not changed:
        return None

    # fast-import writes all the files in one process.
    stream = [b"blob\nmark :%d\ndata %d\n%s\n" % (n, len(c[2]), c[2]) for n, c in enumerate(changed, 1)]
    marks = index + ".marks"
    git("fast-import", "--quiet", "--export-marks=" + marks, stdin=b"".join(stream))
    with open(marks, "rb") as f:
        made = dict(line.split() for line in f)
    info = b"".join(b"%s %s\t%s\0" % (mode, made[b":%d" % n], path) for n, (mode, path, _) in enumerate(changed, 1))
    git("read-tree", sha)
    git("update-index", "-z", "--index-info", stdin=info)
    tree = git("write-tree").strip().decode()
    parent = git("commit-tree", "-m", "without the new lines of " + sha, tree).strip().decode()
    return git("commit-tree", "-p", parent, "-m", "merge " + sha, sha + "^{tree}").strip().decode()


def main():
    index = os.path.join(os.environ["GIT_OBJECT_DIRECTORY"], "merge-index")
    os.environ["GIT_INDEX_FILE"] = index
    for who in ("AUTHOR", "COMMITTER"):
        os.environ[f"GIT_{who}_NAME"] = "gitleaks"
        os.environ[f"GIT_{who}_EMAIL"] = "gitleaks@localhost"
    for line in git("rev-list", "--min-parents=2", "--parents", sys.argv[1]).decode().splitlines():
        sha, *parents = line.split()
        made = make(sha, parents, index)
        if made:
            print(sha, made)


if __name__ == "__main__":
    main()
