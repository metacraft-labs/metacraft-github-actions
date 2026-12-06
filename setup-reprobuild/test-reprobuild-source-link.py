"""The compatibility link at the old `.reprobuild-src`, and its Git exclude.

Property protected: when the source route ran, the workspace directory's
`.reprobuild-src` (the consumer's checkout in the default layout) is a link to
the checkout under RUNNER_TEMP, so workflows that read
`$GITHUB_WORKSPACE/.reprobuild-src` keep working, and the consumer's
`git status --porcelain` is unchanged because the link is excluded in the
repository that contains it. A stale or dangling link from an earlier job is
replaced. The clone a setup-reprobuild older than the move to RUNNER_TEMP left
there is renamed into RUNNER_TEMP and replaced by the link; any other real
directory or file there is refused and left untouched. The source checkout
gets an ownership marker in its Git directory. The
step's `published-directory` output is the link, the spelling the build steps
put on PATH and in REPROBUILD_NIX_DAEMON_BIN, and the checkout itself only
when there is no workspace directory to link from.

What runs: the step `Link the source checkout where it used to be`, its real
body with the environment its `env:` block gives it, evaluated from a table of
the values the roots step produces. PATH holds only bash, git, rm, ln, mv and
mkdir, as on a self-hosted macOS runner without coreutils.
"""

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
ACTION = HERE / 'action.yml'
STEP = 'Link the source checkout where it used to be'
EXPR = re.compile(r'\$\{\{\s*(.*?)\s*\}\}')
# The origin every setup-reprobuild that cloned into the workspace gave it.
LEGACY_URL = 'https://github.com/metacraft-labs/reprobuild.git'


def step_lines(name):
    lines = ACTION.read_text().splitlines()
    start = lines.index('    - name: ' + name)
    end = next((i for i in range(start + 1, len(lines))
                if lines[i].startswith('    - name: ')), len(lines))
    return lines[start:end]


def step_field(name, key):
    prefix = '      ' + key + ': '
    return next(line[len(prefix):] for line in step_lines(name) if line.startswith(prefix))


def step_env(name):
    lines = step_lines(name)
    start = lines.index('      env:')
    env = {}
    for line in lines[start + 1:]:
        if not line.startswith('        ') or line.startswith('         '):
            break
        k, _, v = line.strip().partition(': ')
        env[k] = v
    return env


def evaluate(text, context):
    def one(match):
        if match.group(1) not in context:
            raise AssertionError(f'expression not in the test table: {match.group(1)}')
        return context[match.group(1)]
    return EXPR.sub(one, text)


def run(*args, **kwargs):
    return subprocess.run(args, check=True, text=True, capture_output=True, **kwargs)


class ReprobuildSourceLink(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='rb-source-link-')
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        config = self.root / 'gitconfig'
        config.touch()
        self.env = {k: v for k, v in os.environ.items()
                    if not k.startswith(('GIT_', 'GITHUB_', 'MCL_', 'RUNNER_'))}
        # The ceiling keeps a scratch directory from being taken for part of
        # a repository that happens to contain the temporary directory.
        self.env.update(GIT_CONFIG_GLOBAL=str(config), GIT_CONFIG_NOSYSTEM='1', LC_ALL='C',
                        GIT_CEILING_DIRECTORIES=str(self.root))
        self.commit = ['-c', 'user.name=Fixture', '-c', 'user.email=fixture@example.invalid',
                        '-c', 'commit.gpgsign=false', 'commit', '-q', '-m']
        work = self.root / 'work'
        self.consumer = work / 'app' / 'app'
        self.make_repo(self.consumer)
        self.runner_temp = work / '_temp'
        self.source_root = self.runner_temp / 'rbsrc'
        self.source = self.source_root / '.reprobuild-src'
        (self.source / 'apps').mkdir(parents=True)
        (self.source / 'repro.lock').write_text('locked\n')
        (self.source_root / 'runquota').mkdir()
        self.tools = self.root / 'tools'
        self.tools.mkdir()
        self.github_output = self.root / 'github-output'
        for tool in ('bash', 'git', 'rm', 'ln', 'mv', 'mkdir'):
            (self.tools / tool).symlink_to(shutil.which(tool))

    def make_repo(self, path):
        path.mkdir(parents=True, exist_ok=True)
        run('git', 'init', '-q', '-b', 'agents', str(path), env=self.env)
        (path / 'README').write_text('consumer\n')
        run('git', '-C', str(path), 'add', '.', env=self.env)
        run('git', '-C', str(path), *self.commit, 'consumer', env=self.env)

    def run_step(self, workspace=None, check=True, extra_env=None):
        workspace = workspace or self.consumer
        context = {'steps.roots.outputs.workspace-directory': str(workspace),
                    'steps.roots.outputs.source-root': str(self.source_root)}
        self.github_output.write_text('')
        env = dict(self.env, GITHUB_ACTION_PATH=str(HERE), GITHUB_WORKSPACE=str(self.consumer),
                    RUNNER_TEMP=str(self.runner_temp), PATH=str(self.tools),
                    GITHUB_OUTPUT=str(self.github_output), **(extra_env or {}))
        for key, value in step_env(STEP).items():
            env[key] = evaluate(value, context)
        result = subprocess.run(['bash', '--noprofile', '--norc', '-e', '-o', 'pipefail',
                                  '-c', step_field(STEP, 'run')],
                                cwd=self.consumer, env=env, text=True,
                                capture_output=True, timeout=60)
        if check:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def published(self):
        outputs = [line.partition('=') for line in self.github_output.read_text().splitlines()]
        values = [value for name, _, value in outputs if name == 'published-directory']
        self.assertEqual(len(values), 1, outputs)
        return values[0]

    def exclude_lines(self, repo):
        path = run('git', '-C', str(repo), 'rev-parse', '--path-format=absolute',
                    '--git-path', 'info/exclude', env=self.env).stdout.strip()
        return Path(path).read_text().splitlines()

    def status(self, repo, *extra):
        return run('git', '-C', str(repo), 'status', '--porcelain', '--untracked-files=all',
                   *extra, env=self.env).stdout

    def assert_linked(self, link):
        self.assertTrue(link.is_symlink(), link)
        self.assertEqual(link.resolve(), self.source.resolve())
        # (a) A consumer reading the old path reads the source checkout.
        self.assertEqual((link / 'repro.lock').read_text(), 'locked\n')

    def test_step_runs_only_on_the_source_route(self):
        self.assertEqual(step_field(STEP, 'if'),
                          "${{ steps.decide.outputs.need-source == 'true' }}")
        names = [line[len('    - name: '):] for line in ACTION.read_text().splitlines()
                  if line.startswith('    - name: ')]
        # After the clone it links, before the long build.
        self.assertLess(names.index('Clone reprobuild source'), names.index(STEP))
        self.assertLess(names.index(STEP), names.index('Build repro CLI (Linux/macOS)'))
        self.assertLess(names.index(STEP), names.index('Build repro CLI (Windows)'))
        # The build steps read its output by this id.
        self.assertEqual(step_field(STEP, 'id'), 'link')

    def test_link_exclude_and_clean_status_across_two_runs(self):
        self.run_step()
        self.run_step()
        link = self.consumer / '.reprobuild-src'
        self.assert_linked(link)
        # The build publishes build/bin through the link, as it was spelled
        # before the checkout moved.
        self.assertEqual(self.published(), str(link))
        # (b) Excluded exactly once after two runs.
        self.assertEqual(self.exclude_lines(self.consumer).count('/.reprobuild-src'), 1)
        # (c) Not untracked; the only ignored entry is the link; no sibling.
        self.assertEqual(self.status(self.consumer), '')
        self.assertEqual(self.status(self.consumer, '--ignored'), '!! .reprobuild-src\n')
        self.assertFalse((self.consumer / 'runquota').exists())
        self.assertEqual(sorted(p.name for p in self.consumer.iterdir()),
                          ['.git', '.reprobuild-src', 'README'])

    def test_stale_link_is_replaced(self):
        # (d) A link to another directory, as an earlier job may have left.
        elsewhere = self.root / 'old-rbsrc' / '.reprobuild-src'
        elsewhere.mkdir(parents=True)
        (elsewhere / 'keep').write_text('other\n')
        (self.consumer / '.reprobuild-src').symlink_to(elsewhere)
        result = self.run_step()
        self.assertIn('links to another directory', result.stdout)
        self.assert_linked(self.consumer / '.reprobuild-src')
        self.assertEqual((elsewhere / 'keep').read_text(), 'other\n')

    def test_dangling_link_is_replaced(self):
        # (e) The RUNNER_TEMP an earlier job linked to has been emptied.
        (self.consumer / '.reprobuild-src').symlink_to(self.root / 'gone' / '.reprobuild-src')
        result = self.run_step()
        self.assertIn('dangling link', result.stdout)
        self.assert_linked(self.consumer / '.reprobuild-src')

    def test_real_directory_is_refused_and_left_alone(self):
        # (f) A directory this action did not make: an old clone, or work.
        real = self.consumer / '.reprobuild-src'
        (real / 'sub').mkdir(parents=True)
        (real / 'sub' / 'work.txt').write_text('mine\n')
        result = self.run_step(check=False)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn('::error::', result.stderr)
        self.assertEqual(self.github_output.read_text(), '')
        self.assertIn('is a directory, not a link', result.stderr)
        self.assertIn('it has no .git directory of its own', result.stderr)
        self.assertIn('Nothing was moved or deleted', result.stderr)
        self.assertFalse(real.is_symlink())
        self.assertEqual((real / 'sub' / 'work.txt').read_text(), 'mine\n')
        self.assertEqual(sorted(str(p.relative_to(real)) for p in real.rglob('*')),
                          ['sub', 'sub/work.txt'])

    def test_real_file_is_refused_and_left_alone(self):
        real = self.consumer / '.reprobuild-src'
        real.write_text('a file\n')
        result = self.run_step(check=False)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn('is a file, not a link', result.stderr)
        self.assertEqual(real.read_text(), 'a file\n')

    def test_correct_link_is_kept(self):
        # (g) The link of an earlier run of this job.
        link = self.consumer / '.reprobuild-src'
        link.symlink_to(self.source)
        before = os.lstat(link)
        result = self.run_step()
        self.assertIn('kept', result.stdout)
        self.assertEqual(self.published(), str(link))
        after = os.lstat(link)
        self.assertEqual((before.st_ino, before.st_mtime_ns), (after.st_ino, after.st_mtime_ns))
        self.assert_linked(link)

    def test_worktree_checkout_gets_the_exclude_in_its_common_directory(self):
        # (h) `.git` is a file: actions/checkout of a worktree-style layout.
        main = self.root / 'main'
        self.make_repo(main)
        worktree = self.root / 'work' / 'wt' / 'wt'
        run('git', '-C', str(main), 'worktree', 'add', '-q', '-b', 'wt', str(worktree),
            env=self.env)
        self.assertTrue((worktree / '.git').is_file())
        self.run_step(workspace=worktree)
        self.assert_linked(worktree / '.reprobuild-src')
        self.assertIn('/.reprobuild-src', (main / '.git' / 'info' / 'exclude').read_text().splitlines())
        self.assertEqual(self.status(worktree), '')
        self.assertEqual(self.status(main), '')

    def test_submodule_gets_the_exclude_in_its_modules_directory(self):
        superproject = self.root / 'super'
        self.make_repo(superproject)
        run('git', '-c', 'protocol.file.allow=always', '-C', str(superproject), 'submodule',
            'add', '-q', str(self.consumer), 'sub', env=self.env)
        sub = superproject / 'sub'
        self.assertTrue((sub / '.git').is_file())
        self.run_step(workspace=sub)
        self.assert_linked(sub / '.reprobuild-src')
        modules = superproject / '.git' / 'modules' / 'sub' / 'info' / 'exclude'
        self.assertIn('/.reprobuild-src', modules.read_text().splitlines())
        self.assertEqual(self.status(sub), '')

    def test_workspace_below_the_top_level_anchors_the_pattern_there(self):
        workspace = self.consumer / 'sdk'
        workspace.mkdir()
        self.run_step(workspace=workspace)
        self.assert_linked(workspace / '.reprobuild-src')
        self.assertIn('/sdk/.reprobuild-src', self.exclude_lines(self.consumer))
        self.assertEqual(self.status(self.consumer), '')

    def test_workspace_outside_git_gets_a_link_and_no_exclude(self):
        workspace = self.root / 'plain'
        workspace.mkdir()
        result = self.run_step(workspace=workspace)
        self.assert_linked(workspace / '.reprobuild-src')
        self.assertIn('not inside a Git checkout', result.stdout)
        self.assertNotIn('/.reprobuild-src', self.exclude_lines(self.consumer))

    def test_without_a_workspace_directory_the_checkout_is_published(self):
        result = self.run_step(workspace=self.root / 'missing')
        self.assertIn('no compatibility link is made', result.stdout)
        self.assertEqual(self.published(), str(self.source))

    def test_exclude_without_a_final_newline_is_not_joined(self):
        exclude = self.consumer / '.git' / 'info' / 'exclude'
        exclude.write_text('# mine\n*.tmp')
        self.run_step()
        self.assertEqual(exclude.read_text().splitlines()[-2:], ['*.tmp', '/.reprobuild-src'])

    def test_glob_characters_and_spaces_in_the_prefix_are_literal(self):
        # An exclude line is a glob: an unescaped `[1]` matches `1`, not `[1]`.
        workspace = self.consumer / 'my sdk [1] *?'
        workspace.mkdir()
        self.run_step(workspace=workspace)
        self.run_step(workspace=workspace)
        self.assert_linked(workspace / '.reprobuild-src')
        self.assertEqual(self.exclude_lines(self.consumer).count(
            '/my sdk \\[1] \\*\\?/.reprobuild-src'), 1)
        self.assertEqual(self.status(self.consumer), '')

    def test_inherited_git_dir_does_not_redirect_the_exclude(self):
        # A GIT_DIR or GIT_WORK_TREE in the job names another repository.
        other = self.root / 'other'
        self.make_repo(other)
        self.run_step(extra_env={'GIT_DIR': str(other / '.git'), 'GIT_WORK_TREE': str(other)})
        self.assert_linked(self.consumer / '.reprobuild-src')
        self.assertIn('/.reprobuild-src', self.exclude_lines(self.consumer))
        self.assertNotIn('/.reprobuild-src', self.exclude_lines(other))
        self.assertEqual(self.status(self.consumer), '')

    def test_windows_tools_on_a_linux_path_make_a_symlink(self):
        # WSL's interop puts powershell.exe and cmd.exe on a Linux PATH, where
        # there is no cygpath and no junction.
        for tool in ('powershell.exe', 'cmd.exe'):
            stub = self.tools / tool
            stub.write_text('#!/bin/sh\necho "$0 must not run" >&2\nexit 1\n')
            stub.chmod(0o755)
        result = self.run_step()
        self.assertNotIn('must not run', result.stderr)
        self.assert_linked(self.consumer / '.reprobuild-src')


    # -- The clone a setup-reprobuild older than the move to RUNNER_TEMP left.

    def make_legacy_clone(self, path, url=LEGACY_URL):
        """What the old `Clone reprobuild source` step and the build left:
        authenticated-clone.sh's `git init`, `git remote add origin <url>`, a
        depth-1 fetch checked out detached (here a local commit, packed, so
        the pack files are read-only as Git writes them), then `just build`'s
        untracked build/bin."""
        run('git', 'init', '-q', str(path), env=self.env)
        run('git', '-C', str(path), 'remote', 'add', 'origin', url, env=self.env)
        (path / 'apps').mkdir()
        (path / 'apps' / 'entrypoints.txt').write_text('apps/repro.nim\n')
        run('git', '-C', str(path), 'add', '.', env=self.env)
        run('git', '-C', str(path), *self.commit, 'reprobuild', env=self.env)
        run('git', '-C', str(path), 'checkout', '-q', '--detach', env=self.env)
        run('git', '-C', str(path), 'repack', '-q', '-a', '-d', env=self.env)
        (path / '.git' / 'shallow').write_text(
            run('git', '-C', str(path), 'rev-parse', 'HEAD', env=self.env).stdout)
        (path / 'build' / 'bin').mkdir(parents=True)
        (path / 'build' / 'bin' / 'repro').write_text('old engine\n')
        return path

    def stale(self):
        return sorted(self.runner_temp.glob('rbsrc-stale-*'))

    def snapshot(self, path):
        return sorted((str(p.relative_to(path)), p.is_file() and p.read_bytes())
                      for p in path.rglob('*'))

    def assert_refused_untouched(self, result, real, before, reason):
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn('::error::', result.stderr)
        self.assertIn(reason, result.stderr)
        self.assertIn('Nothing was moved or deleted', result.stderr)
        self.assertNotIn('::notice::', result.stdout)
        self.assertEqual(self.github_output.read_text(), '')
        self.assertFalse(real.is_symlink())
        self.assertEqual(self.snapshot(real), before)
        self.assertEqual(self.stale(), [])

    def test_legacy_clone_is_moved_to_runner_temp_and_linked(self):
        # (a) The pre-move layout on a self-hosted runner whose checkout step
        # did not clean it.
        old = self.make_legacy_clone(self.consumer / '.reprobuild-src')
        head = run('git', '-C', str(old), 'rev-parse', 'HEAD', env=self.env).stdout
        result = self.run_step()
        self.assertIn('::notice::', result.stdout)
        self.assertIn('older than the move to RUNNER_TEMP', result.stdout)
        link = self.consumer / '.reprobuild-src'
        self.assert_linked(link)
        self.assertEqual(self.published(), str(link))
        # Moved whole, not deleted: one stale checkout under RUNNER_TEMP, with
        # its history and its untracked build output.
        [moved] = self.stale()
        self.assertIn(str(moved), result.stdout)
        self.assertEqual((moved / 'build' / 'bin' / 'repro').read_text(), 'old engine\n')
        self.assertEqual(run('git', '-C', str(moved), 'rev-parse', 'HEAD', env=self.env).stdout,
                          head)
        url = run('git', '-C', str(moved), 'config', 'remote.origin.url', env=self.env)
        self.assertEqual(url.stdout.strip(), LEGACY_URL)
        self.assertEqual(self.exclude_lines(self.consumer).count('/.reprobuild-src'), 1)
        self.assertEqual(self.status(self.consumer), '')
        self.assertEqual(sorted(p.name for p in self.consumer.iterdir()),
                          ['.git', '.reprobuild-src', 'README'])
        # (g) The next job of the runner keeps the link and moves nothing.
        result = self.run_step()
        self.assertIn('kept', result.stdout)
        self.assertNotIn('::notice::', result.stdout)
        self.assert_linked(link)
        self.assertEqual(self.stale(), [moved])
        self.assertEqual(self.exclude_lines(self.consumer).count('/.reprobuild-src'), 1)

    def test_legacy_clone_in_a_workspace_outside_git_is_moved(self):
        # The SDK layout: the workspace directory is not the consumer's checkout.
        workspace = self.root / 'plain'
        workspace.mkdir()
        self.make_legacy_clone(workspace / '.reprobuild-src')
        self.run_step(workspace=workspace)
        self.assert_linked(workspace / '.reprobuild-src')
        self.assertEqual(len(self.stale()), 1)

    def test_other_remotes_are_refused_and_left_alone(self):
        # (b) The same clone with any other remote set is not this action's.
        # A credential in someone's URL is never printed.
        cases = {
            'another owner': ['https://github.com/someone/reprobuild.git'],
            'no .git suffix': ['https://github.com/metacraft-labs/reprobuild'],
            'ssh spelling': ['git@github.com:metacraft-labs/reprobuild.git'],
            'a credential in the URL':
                ['https://x-access-token:s3cr3t-value@github.com/metacraft-labs/reprobuild.git'],
            'a second remote': [LEGACY_URL, 'https://github.com/someone/reprobuild.git'],
            'no remote': [],
        }
        for case, urls in cases.items():
            with self.subTest(case):
                real = self.consumer / '.reprobuild-src'
                self.addCleanup(self.clear_old_place)
                self.make_legacy_clone(real, url=urls[0] if urls else LEGACY_URL)
                if not urls:
                    run('git', '-C', str(real), 'remote', 'remove', 'origin', env=self.env)
                for i, url in enumerate(urls[1:]):
                    run('git', '-C', str(real), 'remote', 'add', f'fork{i}', url, env=self.env)
                before = self.snapshot(real)
                try:
                    result = self.run_step(check=False)
                    self.assert_refused_untouched(
                        result, real, before, 'its remotes are not exactly origin = ' + LEGACY_URL)
                    self.assertNotIn('s3cr3t-value', result.stdout + result.stderr)
                finally:
                    self.clear_old_place()

    def clear_old_place(self):
        """Leave the next case the state setUp left: nothing at the old place
        and nothing moved into RUNNER_TEMP."""
        real = self.consumer / '.reprobuild-src'
        if real.is_symlink():
            real.unlink()
        elif real.exists():
            shutil.rmtree(real)
        for moved in self.stale():
            shutil.rmtree(moved)

    def test_directory_inside_another_repository_is_refused(self):
        # (d) No repository of its own: Git takes the consumer's for it, even
        # with the consumer's origin at Reprobuild's URL.
        run('git', '-C', str(self.consumer), 'remote', 'add', 'origin', LEGACY_URL, env=self.env)
        real = self.consumer / '.reprobuild-src'
        (real / '.git').mkdir(parents=True)
        (real / 'build' / 'bin').mkdir(parents=True)
        before = self.snapshot(real)
        result = self.run_step(check=False)
        self.assert_refused_untouched(result, real, before,
                                      'Git does not take it for the top level of a repository')

    def test_git_file_checkout_is_refused(self):
        # A worktree or an absorbed submodule of a Reprobuild clone: `.git` is
        # a file, which the old step never made.
        main = self.make_legacy_clone(self.root / 'rb-main')
        real = self.consumer / '.reprobuild-src'
        run('git', '-C', str(main), 'worktree', 'add', '-q', '--detach', str(real), env=self.env)
        before = self.snapshot(real)
        result = self.run_step(check=False)
        self.assert_refused_untouched(result, real, before, 'it has no .git directory of its own')

    def test_links_inside_the_clone_are_refused(self):
        # A `.git` that is a link to a real clone's, and a `.git/config` that
        # is a link to one: neither is the repository's own, and the probe
        # would test the filesystem of whatever the link leads to.
        main = self.make_legacy_clone(self.root / 'rb-main')
        real = self.consumer / '.reprobuild-src'
        cases = {
            'it has no .git directory of its own': lambda: (real / '.git').symlink_to(main / '.git'),
            'its .git/config is not a file of its own': lambda: (
                shutil.copytree(main / '.git', real / '.git', symlinks=True),
                (real / '.git' / 'config').unlink(),
                (real / '.git' / 'config').symlink_to(main / '.git' / 'config')),
        }
        for reason, make in cases.items():
            with self.subTest(reason):
                real.mkdir()
                (real / 'apps').mkdir()
                (real / 'apps' / 'entrypoints.txt').write_text('apps/repro.nim\n')
                make()
                before = self.snapshot(real)
                try:
                    result = self.run_step(check=False)
                    self.assert_refused_untouched(result, real, before, reason)
                    url = run('git', '-C', str(main), 'config', 'remote.origin.url', env=self.env)
                    self.assertEqual(url.stdout.strip(), LEGACY_URL)
                finally:
                    self.clear_old_place()

    def test_clone_tracked_by_the_consumer_is_refused(self):
        # A gitlink in the consumer at that path: the consumer's, not ours.
        real = self.make_legacy_clone(self.consumer / '.reprobuild-src')
        run('git', '-C', str(self.consumer), 'add', '.reprobuild-src', env=self.env)
        run('git', '-C', str(self.consumer), *self.commit, 'gitlink', env=self.env)
        before = self.snapshot(real)
        result = self.run_step(check=False)
        self.assert_refused_untouched(result, real, before, 'tracks it')

    @unittest.skipIf(os.geteuid() == 0, 'root renames out of a read-only directory')
    def test_failed_rename_is_refused_with_nothing_moved(self):
        # (f) The rename fails (here: the workspace directory is read-only;
        # on Windows, a file held open). Atomic: nothing moved, refused.
        real = self.make_legacy_clone(self.consumer / '.reprobuild-src')
        before = self.snapshot(real)
        self.consumer.chmod(0o555)
        self.addCleanup(self.consumer.chmod, 0o755)
        result = self.run_step(check=False)
        self.consumer.chmod(0o755)
        self.assert_refused_untouched(result, real, before, 'renaming it to')
        self.assertEqual(list(self.runner_temp.glob('rbsrc-stale-*.probe')), [])

    def test_different_filesystem_is_refused_with_nothing_moved(self):
        # (f) A hard link to RUNNER_TEMP fails, as it does across
        # filesystems: a move would be copy-and-delete, so none is tried.
        real = self.make_legacy_clone(self.consumer / '.reprobuild-src')
        before = self.snapshot(real)
        (self.tools / 'ln').unlink()
        (self.tools / 'ln').write_text(
            '#!%s\nif [ "$1" = -s ]; then exec %s "$@"; fi\n'
            'echo "ln: Invalid cross-device link" >&2\nexit 1\n'
            % (shutil.which('bash'), shutil.which('ln')))
        (self.tools / 'ln').chmod(0o755)
        result = self.run_step(check=False)
        self.assert_refused_untouched(result, real, before, 'on different filesystems')

    def test_checkout_gets_the_ownership_marker(self):
        # (e) Written into the Git directory, so the checkout stays clean.
        run('git', 'init', '-q', str(self.source), env=self.env)
        run('git', '-C', str(self.source), 'add', '.', env=self.env)
        run('git', '-C', str(self.source), *self.commit, 'source', env=self.env)
        self.run_step()
        marker = self.source / '.git' / 'setup-reprobuild-owned'
        self.assertIn('setup-reprobuild', marker.read_text())
        self.assertEqual(self.status(self.source), '')
        # Rewritten, not appended to, on the next run.
        self.run_step()
        self.assertEqual(len(marker.read_text().splitlines()), 1)

if __name__ == '__main__':
    unittest.main()
