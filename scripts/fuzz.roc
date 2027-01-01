#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.29.0/9WyaGWRAjfxQYBS6Q1BkXR3F1mauDvLUzQDaQmLVAWWC.tar.zst",
	roc: "0.1.0",
}

import cli.Env
import cli.OsStr
import cli.Path
import cli.Stderr
import src/Fuzz

## Build and run the roc-star targets in `blueprint-core/fuzz/`. Run from the
## repository root.
##
##   scripts/fuzz.roc --smoke          each target's committed corpus and a short
##                                     run from a fixed seed, as CI does
##   scripts/fuzz.roc 300              fuzz each target for 300 seconds
##   scripts/fuzz.roc 300 spec-parse   fuzz only the targets named
##
## A crashing input is written under `fuzz-artifacts/`, or the directory named
## by `FUZZ_ARTIFACTS`. When `FUZZ_CORPUS` names a directory, a timed run keeps
## the inputs each target finds in `<FUZZ_CORPUS>/<target>` and starts from
## those the next time.
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |args| {
	how = match Fuzz.request(args.map(OsStr.display)) {
		Ok(chosen) => chosen
		Err(BadArguments) => {
			_ = Stderr.line!("usage: scripts/fuzz.roc --smoke|SECONDS [TARGET...]")
			return Err(Exit(2))
		}
	}
	match run!(how) {
		Ok({}) => Ok({})
		Err(ScriptFailed) => Err(Exit(1))
		Err(other) => {
			_ = Stderr.line!("error: ${Str.inspect(other)}")
			Err(Exit(1))
		}
	}
}

run! = |how| Fuzz.run!(Path.to_str(Path.canonicalize!(Env.cwd!()?)?)?, how)
