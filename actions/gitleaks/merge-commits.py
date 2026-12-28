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
itself with each new line replaced. The paths and line numbers of a finding are
then those of the merge.

Why Python: a shell needs several git processes for each file, and a merge of
1500 files took minutes.
"""

import os
import re
import subprocess
import sys

ARMOUR = re.compile(rb"-----(BEGIN|END)[ A-Z0-9_-]*PRIVATE KEY( BLOCK)?-----")
KEY_BODY = re.compile(rb"[A-Za-z0-9+/=]{40}")


def git(*args, stdin=b""):
    return subprocess.run(["git", *args], input=stdin, stdout=subprocess.PIPE, check=True).stdout


def fields(line):
    """The modes and blob IDs of a raw diff line: one per parent, then the result."""
    count = len(line) - len(line.lstrip(b":")) + 1
    words = line.lstrip(b":").split(b" ")
    return words[:count], words[count : 2 * count]


def raw_diff(*args):
    """Yield (modes, blob IDs, path) for each file of a raw diff."""
    out = git("diff-tree", "-r", "-z", "--raw", "--no-renames", "--no-commit-id", *args).split(b"\0")
    for entry, path in zip(out[::2], out[1::2]):
        yield (*fields(entry), path)


def blobs(ids):
    """Yield the content of each blob ID, in order."""
    out = git("cat-file", "--batch", stdin=b"".join(i + b"\n" for i in ids))
    pos = 0
    for _ in ids:
        end = out.index(b"\n", pos)
        size = int(out[pos:end].split(b" ")[2])
        yield out[end + 1 : end + 1 + size]
        pos = end + 1 + size + 1


def is_bare_armour(line):
    """Whether a line starts or ends a private key and holds nothing of it.

    Not a line with both markers: that is a whole key, or a made-up one, and is
    old when a parent has it.
    """
    return len(ARMOUR.findall(line)) == 1 and not KEY_BODY.search(ARMOUR.sub(b"\n", line))


def is_file(mode):
    # 000000 is a file that is not there, 160000 a submodule.
    return mode not in (b"000000", b"160000")


def old_lines(sha, parents):
    """Every line of every file that the merge changed or deleted from a parent.

    Not only the file of the same name: the other side may have renamed it.
    """
    ids = set()
    for parent in parents:
        for modes, shas, _ in raw_diff(parent, sha):
            if is_file(modes[0]):
                ids.add(shas[0])
    lines = set()
    for data in blobs(sorted(ids)):
        # git takes a file with a NUL byte near the start for binary, so
        # gitleaks never read these lines.
        if b"\0" not in data[:8000]:
            lines.update(data.split(b"\n"))
    # The first and last line of a private key are the same in every key, and
    # gitleaks needs them to see a new one.
    return {line for line in lines if not is_bare_armour(line)}


def without_new_lines(data, old):
    """The content of a merged file with each line that is not old replaced."""
    lines = data.split(b"\n")
    # An empty line is no secret, so it counts as old.
    new = [bool(line) and line not in old for line in lines]
    # A private key with a new line in it is new as a whole. gitleaks needs it
    # in one piece, and the empty line after its headers would split it.
    begin = None
    for n, line in enumerate(lines):
        marker = ARMOUR.search(line)
        if marker and marker[1] == b"BEGIN":
            begin = n
        elif marker and begin is not None:
            if any(new[begin + 1 : n]):
                new[begin:n] = [True] * (n - begin)
            begin = None
    # Each new line gets its own text. Were they all empty, git could match them
    # with real empty lines and show old lines as moved, so as new.
    return b"\n".join(b"new line %d" % n if new[n] else line for n, line in enumerate(lines))


def make(sha, parents, index):
    # The files that differ from every parent. A file taken from one parent was
    # read in the commit it came from.
    files = [(modes[-1], shas[-1], path) for modes, shas, path in raw_diff("-c", sha) if is_file(modes[-1])]
    if not files:
        return None
    old = old_lines(sha, parents)
    changed = []
    for (mode, _, path), data in zip(files, blobs([f[1] for f in files])):
        base = without_new_lines(data, old)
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
