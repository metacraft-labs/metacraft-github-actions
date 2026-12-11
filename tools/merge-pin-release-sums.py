"""Merge one platform's SHA256SUMS into a pin prerelease's SHA256SUMS.

    python3 -I tools/merge-pin-release-sums.py <ours> [<published>] > merged

The prerelease `pin-<commit>` carries one SHA256SUMS for all its archives:
the Windows zip and the Linux tarball, built by separate jobs on separate
runners. The `pins` workflow's pin-release-publish job publishes the
prerelease once, with every file at once, and never changes it afterwards,
so it uploads the union of both builds' manifests, written by this tool: one
line per archive. A manifest without the other platform's line would leave
that platform's archive unverifiable, and install-release.sh would treat it
as missing rather than verify it.

<ours> is one build's manifest and <published> the other's (the name is the
tool's older use, merging into a published manifest); omit it, or pass a path
that does not exist, for one manifest alone. A line of <ours> replaces a line
of <published> for the same archive, which the publish job never produces: it
requires one line per archive it uploads. Every line of both must be GNU sha256sum's text form,
`<64 lowercase hex>  <name>`, as reprobuild's release legs write it, with a
plain file name; anything else is refused, so a malformed manifest is never
republished. The output is sorted by name, one line per archive.
"""
from pathlib import Path
import re
import sys

LINE = re.compile(r'([0-9a-f]{64})  ([A-Za-z0-9][A-Za-z0-9._+-]*)')


def read(path, what):
    entries = {}
    for number, line in enumerate(Path(path).read_text().splitlines(), 1):
        if not line:
            continue
        match = LINE.fullmatch(line)
        if match is None:
            sys.exit(f'merge-pin-release-sums: {what} {path}:{number} is not '
                      f'`<sha256>  <name>`: {line!r}')
        digest, name = match.groups()
        if name in entries and entries[name] != digest:
            sys.exit(f'merge-pin-release-sums: {what} {path} names {name} twice '
                      'with different digests')
        entries[name] = digest
    return entries


def main(argv):
    if len(argv) not in (2, 3):
        sys.exit(__doc__.strip().splitlines()[2].strip())
    ours = read(argv[1], 'our manifest')
    if not ours:
        sys.exit(f'merge-pin-release-sums: our manifest {argv[1]} is empty')
    published = {}
    if len(argv) == 3 and Path(argv[2]).exists():
        published = read(argv[2], 'the published manifest')
    merged = {**published, **ours}
    for name in sorted(merged):
        if name in published and published[name] != merged[name]:
            print(f'merge-pin-release-sums: replacing the published digest of {name}',
                  file=sys.stderr)
        print(f'{merged[name]}  {name}')


if __name__ == '__main__':
    main(sys.argv)
