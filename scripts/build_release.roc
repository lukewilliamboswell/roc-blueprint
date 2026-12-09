#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	roc: "nightly-2026-11-25-d5a4f1e",
}

import cli.Env
import cli.OsStr
import cli.Path
import cli.Stderr
import src/Release

## Cross-build the blueprint CLI for x86_64 Linux, arm64 Linux, Apple
## Silicon macOS, Intel macOS and x86_64 Windows into
## `dist/blueprint-<system>[-<version>][.exe]`, the standalone SBOM tool into
## `dist/blueprint-sbom-<system>[-<version>][.exe]`, with the SHA-256 sums of
## both in `dist/blueprint.sha256`, and the smoke-test program for each system
## as `dist/smoke-<system>[.exe]`. Run from the repository root on x86_64 Linux,
## after `scripts/link_inputs.roc fetch`. Needs Nix and Zig; the compiler is
## the flake's `roc-cross` package.
##
##   scripts/build_release.roc [VERSION]
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	version = match args.map(OsStr.display) {
		[] => ""
		[tag] => tag
		_ => {
			_ = Stderr.line!("usage: scripts/build_release.roc [VERSION]")
			return Err(Exit(2))
		}
	}
	match run!(version) {
		Ok({}) => Ok({})
		Err(ScriptFailed) => Err(Exit(1))
		Err(other) => {
			_ = Stderr.line!("error: ${Str.inspect(other)}")
			Err(Exit(1))
		}
	}
}

run! = |version| Release.run!(Path.to_str(Path.canonicalize!(Env.cwd!()?)?)?, version)
