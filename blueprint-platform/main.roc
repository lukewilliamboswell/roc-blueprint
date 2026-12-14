## A platform whose apps are pure configuration. A `Blueprint.roc` provides
## `config`, a list of settings; the platform validates it and prints the
## blueprint Spec as an S-expression, which the `blueprint` CLI turns into a
## working environment.
##
## ```roc
## app [config] { pf: platform "blueprint-platform/main.roc" }
##
## config = [
## 	Name("my-project"),
## 	Systems(["x86_64-linux", "aarch64-darwin"]),
## 	Packages("nix", From(NixPackages("github:NixOS/nixpkgs/nixos-unstable"))),
## 	Packages("stable", From(NixPackages("github:NixOS/nixpkgs/nixos-24.05"))),
## 	Environment("dev", [Tools(["nix#git", "nix#python3", "stable#nodejs"])]),
## 	Shell("default", [Use("dev")]),
## 	Task("test", [Use("dev"), Run(["python3", "-m", "pytest"])]),
## 	Raw("nix", "shell:default", Attrs([("shellHook", Str("echo hi"))])),
## ]
## ```
##
## A tool is "source#name" for a source declared with `Packages`; no source
## is implied, and a project with no such tool declares none.
## Environments own tools and scoped overlays; shells and tasks use them.
## `Custom` and `Raw` take a `Val`, written with bare tags: `Str`, `Int`,
## `Bool`, `List` and `Attrs` (a list of (name, value) pairs).
##
## An environment's `Programs` are downloaded rather than installed by a
## package provider: each is `Fetch` of a command name and a function from the
## System to its download, such as
## `Recipes.roc_nightly("nightly-2026-10-04-130536d")`. `Expect` names what
## the machine must already have.
##
## Every quoted value is checked as it compiles, through the `from_quote` of
## `Tool`, `System`, `FlakeRef`, `InputName`, `EnvName`, `TaskName`,
## `WorkflowName`, `ProgramName`, `Url`, `UrlTemplate`, `Member`,
## `NightlyTag`, or `RocReleaseVersion`.
## Whole-config rules, including missing names and duplicate shells, are
## also checked at compile time by lowering `config` to the rendered Spec.
platform ""
	requires {
		config : List(Config.Setting)
	}
	exposes [Config, EnvName, FlakeRef, InputName, Member, NightlyTag, ProgramName, ProviderSource, Recipes, RocReleaseVersion, System, TaskName, Tool, Url, UrlTemplate, Val, WorkflowName]
	packages {
		core: "../blueprint-core/main.roc",
		nix: "../blueprint-nix/main.roc",
	}
	provides { "roc_main": main_for_host! }
	hosted {
		"roc_stderr_line": Host.stderr_line!,
		"roc_stdout_line": Host.stdout_line!,
	}
	targets: {
		inputs_dir: "targets/",
		x64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a", "libzigc.a", "libcompiler_rt.a"] },
		arm64musl: { inputs: ["rcrt1.o", "libhost.a", app, "libc.a", "libzigc.a", "libcompiler_rt.a"] },
		arm64mac: { inputs: ["libhost.a", app] },
		x64win: { inputs: ["host.lib", app, "msvc_runtime.lib", "advapi32.lib", "api-ms-win-crt-conio-l1-1-0.lib", "api-ms-win-crt-convert-l1-1-0.lib", "api-ms-win-crt-environment-l1-1-0.lib", "api-ms-win-crt-filesystem-l1-1-0.lib", "api-ms-win-crt-heap-l1-1-0.lib", "api-ms-win-crt-locale-l1-1-0.lib", "api-ms-win-crt-math-l1-1-0.lib", "api-ms-win-crt-multibyte-l1-1-0.lib", "api-ms-win-crt-private-l1-1-0.lib", "api-ms-win-crt-process-l1-1-0.lib", "api-ms-win-crt-runtime-l1-1-0.lib", "api-ms-win-crt-stdio-l1-1-0.lib", "api-ms-win-crt-string-l1-1-0.lib", "api-ms-win-crt-time-l1-1-0.lib", "api-ms-win-crt-utility-l1-1-0.lib", "kernel32.lib", "ntdll.lib", "shell32.lib", "user32.lib"] },
		x64mac: { inputs: ["libhost.a", app] },
	}

import Config
import Host
import Lower
import Tool
import FlakeRef
import EnvName
import InputName
import Member
import NightlyTag
import ProviderSource
import ProgramName
import Recipes
import RocReleaseVersion
import System
import Url
import UrlTemplate
import TaskName
import Val
import WorkflowName
import core.Spec

# Keep lowering at the top level so `roc check` validates the whole config.
# scripts/test_config.roc exercises this platform, and scripts/bundle.roc its bundled form.
rendered : Str
rendered = or_crash(Lower.lower(config)).to_str()

or_crash : Try(Spec, Str) -> Spec
or_crash = |result|
	match result {
		Ok(spec) => spec
		Err(error) => crash "Invalid Blueprint.roc: ${error}"
	}

## The CLI passes the releases Blueprint.lock pins as `--release NAME
## REPOSITORY TAG`, each three arguments after the flag. With none, the Spec
## is the one checked as the configuration compiled.
main_for_host! : List(Str) => I32
main_for_host! = |args| {
	text = match Lower.release_pins(args.drop_first(1)) {
		Ok([]) => rendered
		Ok(pins) =>
			match Lower.lower_pinned(config, pins) {
				Ok(spec) => spec.to_str()
				Err(error) => {
					_ = Host.stderr_line!("Invalid Blueprint.roc with the releases Blueprint.lock pins: ${error}")
					return 1
				}
			}

		Err(BadArguments(message)) => {
			_ = Host.stderr_line!(message)
			return 2
		}
	}
	match Host.stdout_line!(Str.drop_suffix(text, "\n")) {
		Ok({}) => 0
		Err(_) => 1
	}
}
