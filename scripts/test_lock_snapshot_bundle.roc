#!/usr/bin/env roc-stable
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.29.0/9WyaGWRAjfxQYBS6Q1BkXR3F1mauDvLUzQDaQmLVAWWC.tar.zst",
	roc: "0.1.0",
}
import cli.Env
import cli.OsStr
import cli.Path
import cli.Stderr
import src/Bundle
main! : List(OsStr) => Try({}, [Exit(I32)])
main! = |_args| {
	root = Path.to_str(Path.canonicalize!(Env.cwd!().map_err(|_| Exit(1))?).map_err(|_| Exit(1))?).map_err(|_| Exit(1))?
	match Bundle.check_snapshot_bundle!(root, Bundle.dry_run_version) {
		Ok({}) => Ok({})
		Err(error) => {
			_ = Stderr.line!(Str.inspect(error))
			Err(Exit(1))
		}
	}
}
