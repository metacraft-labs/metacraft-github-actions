"""check-judged-siblings.py derives the judged siblings from the source and
fails on any drift from reveal-sibling-pin-ancestry.sh's JUDGED_SIBLINGS.

Property protected: a pin bump that brings an engine judging a sibling the
step does not deepen -- or that moves the judgement somewhere this check
cannot read -- fails the `pins` workflow, instead of a consumer's CI after the
bump lands.

The fixture is a reduced Reprobuild source tree with the shape of reprobuild
37a109c4 (`bootstrapSiblingPackagePathFlagsFor`'s `specs`, `resolveRunquotaRoot`,
the two engine judges, and `config.nims`'s io-mon block and
`addSiblingFirstPackagePath` calls, with the nim-exec-protocols call of
reprobuild 4a85aa64 in its two-line form), not a mock of anything the check calls:
the check reads files, and these are files. It is reduced because the real
tree is 2,000 Nim files fetched over the network; the `pins` workflow runs the
check against the real pinned tree (`--fetch`) as well. The step script
compared is the real one in this repository.
"""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parent
CHECK = HERE / 'check-judged-siblings.py'
ENGINE = 'libs/repro_interface_artifacts/src/repro_interface_artifacts.nim'

ENGINE_TEXT = '''\
## `observeSiblingCheckout` and `chooseSiblingSource(policy, obs)` in a doc comment are no calls.
proc observeSiblingCheckout*(checkout, pin: string): SiblingObservation =
  discard

proc staleSiblingRoot(sdkRoot: string): string =
  discard

proc resolveSiblingFirstPackagePath*(sdkRoot, envName: string;
    candidates: openArray[string]): string =
  let obs = observeSiblingCheckout(checkout, pin)
  let choice = chooseSiblingSource(policy, obs)

proc pinCheckedSiblingRoot(sdkRoot, envName, resolved: string): string =
  let choice = chooseSiblingSource(policy,
    observeSiblingCheckout(checkout, pin))

proc resolveCtTestRunnerAdapterPath(anchorRoot: string): string =
  let candidate = anchorRoot.parentDir / "reprobuild-ct-test-runner" /
    "libs" / "ct_test_runner_adapter" / "src"

proc resolveRunquotaRoot(anchorRoot, consumerParent: string): string =
  let marker = "libs" / "runquota_core" / "src" / "runquota_core.nim"
  for candidate in [explicitSourceEnv("RUNQUOTA_SRC"),
                    anchorRoot.parentDir / "runquota",
                    consumerParent / "runquota",
                    getEnv("RUNQUOTA_SRC")]:
    discard

proc bootstrapSiblingPackagePathFlagsFor*(reprobuildRoot: string;
    consumerParent: string): SiblingPackagePaths =
  let specs: seq[SiblingSpec] = @[
    ("REPRO_TEST_ADAPTERS_SRC", anchored([
      ".." / "reprobuild-test-adapters" / "src",
    ]), "repro_test_adapters" / "test_runner.nim"),
    ("FASTSTREAMS_SRC", anchored([
      "libs" / "nim-faststreams" / "src",
      ".." / "codetracer" / "libs" / "nim-faststreams",
      ".." / "nim-faststreams",
    ]), "faststreams" / "inputs.nim"),
    ("NIM_STEW_SRC", anchored([".." / "nim-stew"]), "stew" / "objects.nim"),
    ("NIM_SERIALIZATION_SRC", anchored([".." / "nim-serialization"]), "x.nim"),
    ("NIM_JSON_SERIALIZATION_SRC", anchored([".." / "nim-json-serialization"]), "x.nim"),
    ("NIM_TOML_SERIALIZATION_SRC", anchored([".." / "nim-toml-serialization"]), "x.nim"),
    ("SSZ_SERIALIZATION_SRC", anchored([".." / "nim-ssz-serialization"]), "x.nim"),
    ("NIMCRYPTO_SRC", anchored(["libs" / "nimcrypto", ".." / "nimcrypto"]), "x.nim"),
    ("IO_MON_SRC", anchored([".." / "io-mon" / "src"]), "io_mon.nim"),
    ("BEARSSL_SRC", anchored([".." / "nim-bearssl", "libs" / "nim-bearssl"]), "bearssl.nim"),
    ("RESULTS_SRC", anchored(["libs" / "results" / "src"]), "results.nim"),
    ("STACKABLE_HOOKS_SRC", anchored([
      ".." / "nim-stackable-hooks" / "src",
    ]), "stackable_hooks.nim"),
    ("GOSTI_SRC", anchored([".." / "gosti" / "src"]), "gosti.nim"),
    ("SHM_QUEUE_SRC", anchored([".." / "nim-shm-queue" / "src"]), "shm_queue.nim"),
    ("SHM_GSET_SRC", anchored([".." / "nim-shm-gset" / "src"]), "shm_gset.nim"),
    ("CLI_SPEC_SRC", anchored([".." / "nim-cli-spec" / "src"]), "clispec.nim"),
  ]
  for spec in specs:
    if spec.envName in SiblingFirstPackageEnvNames:
      resolved = resolveSiblingFirstPackagePath(reprobuildRoot,
        spec.envName, spec.candidates, spec.marker)
    else:
      resolved = pinCheckedSiblingRoot(reprobuildRoot,
        spec.envName, resolveBootstrapPackagePath(spec.envName, spec.candidates))
  for adapterPath in [resolveCtTestRunnerAdapterPath(reprobuildRoot)]:
    discard
  runquotaRoot = pinCheckedSiblingRoot(reprobuildRoot,
    "RUNQUOTA_SRC", resolveRunquotaRoot(reprobuildRoot, consumerParent))
'''

CONFIG_TEXT = '''\
proc observeSibling(sibling: string): SiblingObservation =
  discard

let ioMonSrc = block:
  ".." / "io-mon" / "src"
if repoFileExists(ioMonSrc / "io_mon.nim"):
  if ioMonSrc == ".." / "io-mon" / "src":
    let choice = chooseSiblingSource(policy,
      observeSibling(ioMonSrc, envPinPresent = false, policy))

addPackagePath("STACKABLE_HOOKS_SRC", [
  ".." / "nim-stackable-hooks" / "src",
], "stackable_hooks.nim")

proc addSiblingFirstPackagePath(sibling, envName, marker: string) =
  let choice = chooseSiblingSource(policy,
    observeSibling(sibling, envPinPresent, policy))

addSiblingFirstPackagePath(".." / "nim-shm-queue" / "src", "SHM_QUEUE_SRC",
  "shm_queue.nim")
addSiblingFirstPackagePath(".." / "nim-shm-gset" / "src", "SHM_GSET_SRC",
  "shm_gset.nim")
addSiblingFirstPackagePath(".." / "nim-cli-spec" / "src", "CLI_SPEC_SRC",
  "clispec.nim")
addSiblingFirstPackagePath(".." / "nim-entrypoints" / "src", "ENTRYPOINTS_SRC",
  "entrypoints.nim")
addSiblingFirstPackagePath(".." / "nim-exec-protocols" / "src",
  "EXEC_PROTOCOLS_SRC", "exec_protocols.nim")
# addSiblingFirstPackagePath(".." / "nim-commented-out", "X_SRC", "x.nim")
addSiblingFirstPackagePath(".." / "nim-confutils", "CONFUTILS_SRC",
  "confutils.nim")
'''


class CheckJudgedSiblings(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix='judged-siblings-')
        self.addCleanup(temporary.cleanup)
        self.source = Path(temporary.name) / 'reprobuild'
        self.write(ENGINE, ENGINE_TEXT)
        self.write('config.nims', CONFIG_TEXT)
        self.write('libs/repro_core/src/repro_core/sibling_source_policy.nim',
                    'proc chooseSiblingSource*(policy: SiblingPolicy): SiblingChoice =\n  discard\n')

    def write(self, relative, text):
        path = self.source / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def edit(self, relative, old, new):
        path = self.source / relative
        text = path.read_text()
        self.assertIn(old, text)
        path.write_text(text.replace(old, new, 1))

    def check(self, *extra):
        argv = [sys.executable, '-I', str(CHECK), '--source', str(self.source), *extra]
        return subprocess.run(argv, text=True, capture_output=True, timeout=60)

    def test_the_real_list_matches_a_source_of_the_pinned_shape(self):
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('matches the 19 siblings', result.stdout)

    def test_a_nested_or_vendored_candidate_is_not_a_judged_sibling(self):
        # `../codetracer/libs/<pkg>`, `libs/<pkg>` and the CodeTracer seam's
        # `<root> / "reprobuild-ct-test-runner" / "libs" / ...` are not
        # checkouts directly in a workspace root; the real list leaves them
        # out, and the check agrees (the test above passes without them).
        result = self.check()
        for name in ('codetracer', 'reprobuild-ct-test-runner', 'results', 'nim-commented-out'):
            self.assertNotIn(name, result.stdout)

    def test_a_new_spec_the_engine_judges_fails(self):
        self.edit(ENGINE, '    ("GOSTI_SRC",',
                  '    ("FOO_SRC", anchored([".." / "nim-foo" / "src"]), "foo.nim"),\n'
                  '    ("GOSTI_SRC",')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('missing from the list: nim-foo', result.stderr)

    def test_a_renamed_runquota_candidate_fails(self):
        self.edit(ENGINE, 'anchorRoot.parentDir / "runquota"', 'anchorRoot.parentDir / "run-quota"')
        self.edit(ENGINE, 'consumerParent / "runquota"', 'consumerParent / "run-quota"')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('missing from the list: run-quota', result.stderr)
        self.assertIn('not judged by the source: runquota', result.stderr)

    def test_a_new_sibling_first_package_in_config_nims_fails(self):
        self.write('config.nims', CONFIG_TEXT +
                    'addSiblingFirstPackagePath(".." / "nim-new" / "src", "NEW_SRC",\n  "new.nim")\n')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('missing from the list: nim-new', result.stderr)

    def test_a_listed_name_the_source_no_longer_judges_fails(self):
        self.edit(ENGINE, '    ("GOSTI_SRC", anchored([".." / "gosti" / "src"]), "gosti.nim"),\n', '')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('not judged by the source: gosti', result.stderr)

    # A reprobuild that no longer threads nim-shm-queue (io-mon stopped
    # importing it, io-mon 34306f1) judges no `../nim-shm-queue`. The step
    # keeps the name for consumers whose `repro-build-pin` is an older
    # reprobuild that does judge it -- the step only deepens a sibling the
    # source pins, so the name costs nothing against a newer source -- and a
    # pin bump onto the newer reprobuild must not fail over it.
    def drop_shm_queue(self):
        self.edit(ENGINE, '    ("SHM_QUEUE_SRC", anchored([".." / "nim-shm-queue" / "src"]),'
                  ' "shm_queue.nim"),\n', '')
        self.edit('config.nims', 'addSiblingFirstPackagePath(".." / "nim-shm-queue" / "src",'
                  ' "SHM_QUEUE_SRC",\n  "shm_queue.nim")\n', '')

    def test_a_source_that_no_longer_judges_nim_shm_queue_passes(self):
        self.drop_shm_queue()
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('matches the 18 siblings', result.stdout)
        self.assertIn('kept for older pins: nim-shm-queue', result.stdout)

    def test_a_retained_name_missing_from_the_list_fails(self):
        script = self.source / 'step.sh'
        script.write_text(
            'JUDGED_SIBLINGS="io-mon"\nRETAINED_FOR_OLDER_PINS="nim-shm-queue"\n')
        result = self.check('--script', str(script))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('RETAINED_FOR_OLDER_PINS names siblings JUDGED_SIBLINGS does not list:'
                      ' nim-shm-queue', result.stderr)

    def test_a_listed_name_neither_judged_nor_retained_still_fails(self):
        self.drop_shm_queue()
        self.edit(ENGINE, '    ("GOSTI_SRC", anchored([".." / "gosti" / "src"]), "gosti.nim"),\n', '')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('not judged by the source: gosti', result.stderr)
        self.assertNotIn('nim-shm-queue', result.stderr)

    # reprobuild 55dd963d3 and later: the io-mon judgement is a
    # `judgeFallbackSibling` call, and nim-stackable-hooks has one too.
    WRAPPED_CONFIG = CONFIG_TEXT.replace('''    let choice = chooseSiblingSource(policy,
      observeSibling(ioMonSrc, envPinPresent = false, policy))
''', '''    judgeFallbackSibling(ioMonSrc, "IO_MON_SRC")
''', 1).replace('''proc observeSibling(sibling: string): SiblingObservation =
  discard
''', '''proc observeSibling(sibling: string): SiblingObservation =
  discard

proc judgeFallbackSibling(sibling, envName: string) =
  let choice = chooseSiblingSource(policy,
    observeSibling(sibling, envPinPresent = false, policy))
''', 1).replace('''addPackagePath("STACKABLE_HOOKS_SRC", [''', '''block:
  let stackableHooksSibling = ".." / "nim-stackable-hooks" / "src"
  if repoFileExists(stackableHooksSibling / "stackable_hooks.nim"):
    judgeFallbackSibling(stackableHooksSibling, "STACKABLE_HOOKS_SRC")
addPackagePath("STACKABLE_HOOKS_SRC", [''', 1)

    def test_the_fallback_wrapper_of_55dd963d3_is_read(self):
        self.assertIn('judgeFallbackSibling(ioMonSrc', self.WRAPPED_CONFIG)
        self.assertIn('judgeFallbackSibling(stackableHooksSibling', self.WRAPPED_CONFIG)
        self.write('config.nims', self.WRAPPED_CONFIG)
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('matches the 19 siblings', result.stdout)

    def test_a_fallback_wrapper_naming_a_new_sibling_fails(self):
        self.write('config.nims', self.WRAPPED_CONFIG +
                    'if true:\n  judgeFallbackSibling(".." / "nim-new" / "src", "NEW_SRC")\n')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('missing from the list: nim-new', result.stderr)

    def test_a_fallback_wrapper_called_from_a_routine_fails(self):
        self.write('config.nims', self.WRAPPED_CONFIG +
                    'proc elsewhere(s: string) =\n  judgeFallbackSibling(s, "X_SRC")\n')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('calls judgeFallbackSibling in elsewhere', result.stderr)

    def test_a_judging_call_at_an_unknown_site_fails(self):
        self.write('libs/repro_core/src/repro_core/elsewhere.nim',
                    'proc judgeElsewhere*() =\n  discard chooseSiblingSource(spSibling)\n')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('elsewhere.nim:2 calls chooseSiblingSource in judgeElsewhere', result.stderr)

    def test_a_judging_call_in_a_test_directory_is_not_a_site(self):
        self.write('libs/repro_core/tests/t_policy.nim',
                    'proc t() =\n  discard chooseSiblingSource(spSibling)\n')
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_an_engine_judge_called_from_another_routine_fails(self):
        self.write(ENGINE, ENGINE_TEXT +
                    '\nproc elsewhere() =\n  discard pinCheckedSiblingRoot("", "X_SRC", "")\n')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('pinCheckedSiblingRoot is called from elsewhere', result.stderr)

    def test_a_moved_specs_list_fails_instead_of_passing(self):
        self.edit(ENGINE, '  let specs: seq[SiblingSpec]', '  let packageSpecs: seq[SiblingSpec]')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('has no `let specs` list', result.stderr)

    def test_a_judge_call_naming_no_sibling_fails(self):
        self.edit(ENGINE, 'resolveRunquotaRoot(reprobuildRoot, consumerParent)', 'someRoot')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('judges no sibling this check can name', result.stderr)

    # reprobuild 184e2741a and later: the call passes a copy of
    # `spec.candidates` that it extends with the same names re-rooted where
    # the recipe's configuration looks (`lookIn`), not `spec.candidates`.
    LOOK_IN = (
        '  for spec in specs:\n',
        '  for spec in specs:\n    var lookIn = @(spec.candidates)\n',
    )
    LOOK_IN_CALL = (
        'resolveBootstrapPackagePath(spec.envName, spec.candidates))',
        'resolveBootstrapPackagePath(spec.envName, lookIn))',
    )

    def test_the_look_in_copy_of_184e2741a_is_read(self):
        self.edit(ENGINE, *self.LOOK_IN)
        self.edit(ENGINE, *self.LOOK_IN_CALL)
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('matches the 19 siblings', result.stdout)

    def test_a_copy_of_something_other_than_the_candidates_fails(self):
        self.edit(ENGINE, '  for spec in specs:\n',
                  '  for spec in specs:\n    var lookIn = @(spec.extraRoots)\n')
        self.edit(ENGINE, *self.LOOK_IN_CALL)
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('judges no sibling this check can name', result.stderr)

    def test_a_new_spec_judged_through_the_look_in_copy_fails(self):
        self.edit(ENGINE, *self.LOOK_IN)
        self.edit(ENGINE, *self.LOOK_IN_CALL)
        self.edit(ENGINE, '    ("GOSTI_SRC",',
                  '    ("FOO_SRC", anchored([".." / "nim-foo" / "src"]), "foo.nim"),\n'
                  '    ("GOSTI_SRC",')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('missing from the list: nim-foo', result.stderr)

    # reprobuild 4b2f42a565 and later: a second judging call, over each
    # `BootstrapPackageLibraries` library's `specs` candidates.
    LIBRARY_TABLE = '''
const BootstrapPackageLibraries* = [
  ("IO_MON_SRC", @["STACKABLE_HOOKS_SRC", "SHM_GSET_SRC", "CLI_SPEC_SRC"])]
  ## `(package, libraries it builds on)`; "NOT_A_LIBRARY_SRC" in a doc comment is none.
'''
    LIBRARY_LOOP = '''  for (dependentName, libraryNames) in BootstrapPackageLibraries:
    for libraryName in libraryNames:
      var library = resolvedPackages[packageIndex(libraryName)]
      if not dependent.engineCopy:
        var checkoutRoot = ""
        for candidate in library.candidates:
          checkoutRoot = candidate
        # judged against the pins (`pinCheckedSiblingRoot`)
        if checkoutRoot.len > 0:
          var judged = ""
          try:
            judged = pinCheckedSiblingRoot(identity, reprobuildRoot,
              library.envName, library.marker, checkoutRoot,
              @workspaceRoots & configRoots, ignoredNotices)
          except SiblingSourceUnavailableError:
            judged = ""
'''

    def library_engine(self, table=None, loop=None):
        table = self.LIBRARY_TABLE if table is None else table
        anchor = 'proc observeSiblingCheckout*'
        text = ENGINE_TEXT.replace(anchor, table + '\n' + anchor, 1)
        return text + (self.LIBRARY_LOOP if loop is None else loop)

    # reprobuild 3ff1774ab and later: the library judgement moved into a
    # routine nested in the entry routine, over one resolved package, used
    # for both directions of the one-side rule.
    CONFIG_CHECKOUT_LOOP = '''  proc acceptableConfigCheckout(pkg: ResolvedBootstrapPackage): string =
    for candidate in pkg.candidates:
      let marked = candidate
      if not isWorkspaceSiblingCheckout(marked, reprobuildRoot, roots):
        continue
      var judged = ""
      try:
        judged = pinCheckedSiblingRoot(identity, reprobuildRoot,
          pkg.envName, pkg.marker, marked, roots, ignoredNotices)
      except SiblingSourceUnavailableError:
        judged = ""
      return judged
    ""
  for (dependentName, libraryNames) in BootstrapPackageLibraries:
    var dependent = resolvedPackages[packageIndex(dependentName)]
    for libraryName in libraryNames:
      var library = resolvedPackages[packageIndex(libraryName)]
      if not dependent.engineCopy:
        let checkoutRoot = acceptableConfigCheckout(library)
      else:
        let checkoutRoot = acceptableConfigCheckout(dependent)
'''

    def test_the_config_checkout_routine_of_3ff1774ab_is_read(self):
        self.write(ENGINE, self.library_engine(loop=self.CONFIG_CHECKOUT_LOOP))
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('matches the 19 siblings', result.stdout)

    def test_a_config_checkout_routine_called_outside_the_table_loop_fails(self):
        loop = self.CONFIG_CHECKOUT_LOOP + '  discard acceptableConfigCheckout(resolvedPackages[0])\n'
        self.write(ENGINE, self.library_engine(loop=loop))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('outside a loop over BootstrapPackageLibraries', result.stderr)

    def test_a_config_checkout_routine_not_reading_the_candidates_fails(self):
        loop = self.CONFIG_CHECKOUT_LOOP.replace('in pkg.candidates:', 'in pkg.extraRoots:')
        self.write(ENGINE, self.library_engine(loop=loop))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('does not take the checkout it judges from `pkg.candidates`', result.stderr)

    def test_the_library_call_of_4b2f42a565_is_read(self):
        self.write(ENGINE, self.library_engine())
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('matches the 19 siblings', result.stdout)

    def test_a_library_without_a_specs_entry_fails(self):
        self.write(ENGINE, self.library_engine(
            table=self.LIBRARY_TABLE.replace('"CLI_SPEC_SRC"]', '"CLI_SPEC_SRC", "LIB_SRC"]')))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('lists LIB_SRC, which has no `specs` entry', result.stderr)

    def test_a_library_spec_naming_a_new_sibling_fails(self):
        self.write(ENGINE, self.library_engine(
            table=self.LIBRARY_TABLE.replace('"CLI_SPEC_SRC"]', '"CLI_SPEC_SRC", "LIB_SRC"]'),
        ).replace('    ("GOSTI_SRC",',
                  '    ("LIB_SRC", anchored([".." / "nim-lib" / "src"]), "lib.nim"),\n    ("GOSTI_SRC",', 1))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('missing from the list: nim-lib', result.stderr)

    def test_a_library_whose_spec_names_no_sibling_fails(self):
        self.write(ENGINE, self.library_engine(
            table=self.LIBRARY_TABLE.replace('"CLI_SPEC_SRC"]', '"CLI_SPEC_SRC", "RESULTS_SRC"]')))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('lists RESULTS_SRC, whose `specs` entry names no sibling', result.stderr)

    def test_a_library_call_outside_the_table_loop_fails(self):
        self.write(ENGINE, self.library_engine(loop=self.LIBRARY_LOOP.replace(
            '  for (dependentName, libraryNames) in BootstrapPackageLibraries:',
            '  for (dependentName, libraryNames) in OtherPackageLibraries:', 1)))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('outside a loop over BootstrapPackageLibraries', result.stderr)

    def test_a_library_not_bound_to_a_resolved_spec_fails(self):
        self.write(ENGINE, self.library_engine(loop=self.LIBRARY_LOOP.replace(
            'var library = resolvedPackages[', 'var library = otherPackages[', 1)))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('does not bind `library`', result.stderr)

    def test_a_missing_library_table_fails(self):
        self.write(ENGINE, self.library_engine(table=''))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('no top-level `const BootstrapPackageLibraries`', result.stderr)

    # reprobuild c4b3f27b4 and later: to explain a refused mix, the
    # workspace checkout of a `BootstrapPackageLibraries` package is judged
    # in `engineCopyVerdict`, a routine nested in
    # `bootstrapSiblingPackagePathFlagsFor` over one resolved package.
    VERDICT_ROUTINE = '''  proc engineCopyVerdict(pkg: ResolvedBootstrapPackage): EngineCopyVerdict =
    # judged against the pin `siblingPinAuthority` names

    var everyCandidate = pkg.candidates
    var checkout = ""
    for candidate in everyCandidate:
      let marked = markedPackageRoot(candidate, pkg.marker)
      if marked.len > 0 and isWorkspaceSiblingCheckout(
          packageCheckoutOf(marked), reprobuildRoot,
          @workspaceRoots & configRoots):
        checkout = packageCheckoutOf(marked)
        break
    let authority = siblingPinAuthority(reprobuildRoot, recipeRoot,
      pkg.envName, checkout.extractFilename())
    let choice = chooseSiblingSource(
      parseSiblingPolicy(getEnv(SiblingPolicyEnvVar)),
      observeSiblingCheckout(checkout, authority.pin, siblingPresent = true,
        envPinPresent = false))
'''
    VERDICT_CALL = '''      refuse(mixedPackageClosureRefusal(dependent, library,
        engineCopyVerdict(if dependent.engineCopy: dependent else: library)))
'''

    def verdict_engine(self, routine=None, call=None, loop=None):
        routine = self.VERDICT_ROUTINE if routine is None else routine
        loop = self.LIBRARY_LOOP if loop is None else loop
        loop = loop.replace('  for (dependentName, libraryNames) in BootstrapPackageLibraries:\n',
                            routine + '  for (dependentName, libraryNames) in BootstrapPackageLibraries:\n'
                            '    let dependent = resolvedPackages[packageIndex(dependentName)]\n', 1)
        return self.library_engine(loop=loop + (self.VERDICT_CALL if call is None else call))

    def test_the_engine_copy_verdict_of_c4b3f27b4_is_read(self):
        text = self.verdict_engine()
        self.assertIn('  proc engineCopyVerdict(pkg: ResolvedBootstrapPackage)', text)
        self.write(ENGINE, text)
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn('matches the 19 siblings', result.stdout)

    def test_an_engine_copy_verdict_package_without_a_specs_entry_fails(self):
        # The verdict judges the table's packages as well as its libraries.
        self.write(ENGINE, self.verdict_engine().replace(
            '("IO_MON_SRC", @["STACKABLE_HOOKS_SRC"', '("NEW_PKG_SRC", @["STACKABLE_HOOKS_SRC"', 1))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('lists NEW_PKG_SRC, which has no `specs` entry', result.stderr)

    def test_a_judgement_directly_in_the_entry_routine_fails(self):
        self.write(ENGINE, self.verdict_engine() +
                    '  discard chooseSiblingSource(policy, observeSiblingCheckout(checkout, pin))\n')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('calls chooseSiblingSource in bootstrapSiblingPackagePathFlagsFor,'
                      ' a site this check does not read', result.stderr)

    def test_a_nested_judgement_over_something_else_fails(self):
        self.write(ENGINE, self.verdict_engine(routine=self.VERDICT_ROUTINE.replace(
            '(pkg: ResolvedBootstrapPackage)', '(checkout: string)', 1)))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('calls chooseSiblingSource in bootstrapSiblingPackagePathFlagsFor,'
                      ' a site this check does not read', result.stderr)

    def test_an_engine_copy_verdict_not_reading_the_candidates_fails(self):
        self.write(ENGINE, self.verdict_engine(routine=self.VERDICT_ROUTINE.replace(
            'pkg.candidates', 'extraCandidates', 1)))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('does not take the checkout it judges from `pkg.candidates`', result.stderr)

    def test_an_engine_copy_verdict_not_requiring_a_workspace_sibling_fails(self):
        self.write(ENGINE, self.verdict_engine(routine=self.VERDICT_ROUTINE.replace(
            'isWorkspaceSiblingCheckout(', 'dirExists(', 1)))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('does not take the checkout it judges from `pkg.candidates`', result.stderr)

    def test_an_engine_copy_verdict_called_outside_the_table_loop_fails(self):
        self.write(ENGINE, self.verdict_engine() +
                    '  discard engineCopyVerdict(resolvedPackages[0])\n')
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('calls engineCopyVerdict outside a loop over BootstrapPackageLibraries', result.stderr)

    def test_an_engine_copy_verdict_over_another_package_fails(self):
        self.write(ENGINE, self.verdict_engine(call=self.VERDICT_CALL.replace(
            'else: library)', 'else: otherPackage)', 1)))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('passes engineCopyVerdict a package not bound to a `resolvedPackages` entry',
                      result.stderr)

    def test_an_engine_copy_verdict_never_called_fails(self):
        self.write(ENGINE, self.verdict_engine(call=''))
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('engineCopyVerdict in bootstrapSiblingPackagePathFlagsFor is never called',
                      result.stderr)

    def test_a_missing_engine_file_fails(self):
        (self.source / ENGINE).unlink()
        result = self.check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('is missing from', result.stderr)

    def test_a_script_without_the_list_fails(self):
        script = self.source / 'step.sh'
        script.write_text('#!/usr/bin/env bash\nexit 0\n')
        result = self.check('--script', str(script))
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn('has no JUDGED_SIBLINGS', result.stderr)

    def test_rev_without_fetch_is_a_usage_error(self):
        result = self.check('--rev', 'a' * 40)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
