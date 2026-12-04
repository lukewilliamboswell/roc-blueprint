# Locked sources and dependent artifacts

From the repository's development shell (`nix develop`), build the local platform host and CLI
as described in [Contribute](../../docs/contributing.adoc), then:

```sh
cd examples/artifacts
roc check Blueprint.roc
../../blueprint update
../../blueprint build app
../../blueprint workflow ci
```

`update` explicitly initializes `Blueprint.lock` (or deliberately updates it).
Normal builds/workflows preserve that authority. The `nix` package source
is declared in `Blueprint.roc`, and each tool names it.

The task and both builds are Roc scripts in `scripts/`, run as
`roc-stable scripts/<name>.roc`. The `dev` environment declares that one
pinned compiler with `Command`, and with `RocPackages` the bundles the scripts
name: basic-cli, and `http`, which basic-cli depends on. A build has no
network, so a bundle that is not listed there cannot be resolved in one.
`roc deps scripts/check.roc` prints what a script depends on.

`build app` builds `library` first. Its stdout is the artifact path resolved by
the planned Nix command, not `dist/app.txt` in your checkout. Read that printed
path; its exact initial bytes are:

```text
Artifact example
HELLO FROM THE WORKING TREE
```

`workflow ci` runs the ordinary `check` task, then builds `app`. It prints
`source checked` followed by the resolved artifact path. Tasks do **not**
automatically receive artifact paths; declared dependency access is build-only.

The library selects `scripts/build_library.roc` and `src/message.txt` for its
fresh working-tree snapshot. The app selects `scripts/build_app.roc`.
The app reads locked `assets/heading.txt` through `BLUEPRINT_INPUTS/assets` and
exactly the library's declared file through `BLUEPRINT_ARTIFACTS/library`.
Those are separate read-only locations, not files merged into the writable
build directory. Editing `src/message.txt` affects the next explicit build,
including untracked/task-generated changes. Editing `assets` instead requires
another explicit `update`; a dirty locked source fails rather than falling
back to its current working-tree bytes.

## Limits

- Source-only local platform reference; no compatible platform release is
  claimed. Loading configuration still invokes the pinned runtime Roc compiler.
- Verified builds require local x86_64 Linux and a sandbox-enabled Nix daemon.
  Fetching pinned tools/sources is separate from sandboxed build execution;
  initial update/tool provisioning may need network access.
- Compilation and tasks are not sandboxed. Only builds use the isolated runner.
- Each build snapshots its `Files` selection, including selected untracked
  files. Unselected project edits leave its derivation unchanged. Snapshots,
  source inputs and outputs reject symlinks and special files. VCS metadata,
  authority, generated workspace and declared local source trees are excluded.
- Serialize shared-workspace use and avoid concurrent source mutation, and run
  one `blueprint update` per project at a time: an update that sees the
  authority change fails, but no lock excludes two that publish together.
  There is no cross-step artifact-name cache, automatic update, or rollback.

The workflow suite (`scripts/test_workflows.roc`) runs a **temporary copy** of
this complete example. It adjusts the local platform path and uses the
fixture's pinned Nix package source. The example's declared Roc overlay,
compiler and bundles must already match the fixture. The suite checks the
built bytes, workflow order and locked authority without editing the example.
