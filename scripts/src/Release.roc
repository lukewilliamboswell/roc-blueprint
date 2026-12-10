import cli.Path
import cli.Stdout
import Bundle
import Integrity
import Process
import Script

## Cross-build the `blueprint` CLI, the standalone SBOM tool and the program
## that smoke-tests the CLI, for every host the configuration platform
## supports, from one Linux machine.
##
## Roc links macOS programs against a minimal sysroot it expects beside its own
## executable. Only the macOS compiler archive ships that sysroot, so the
## compiler is the flake's `roc-cross` package: the Linux archive with the
## macOS archive's sysroot beside it, for the nightly in `blueprint-cli/compiler-version`, each
## fetched by the official URL and hash recorded in the flake.
Release := [].{

	## A released system: Nix's name for it and Roc's target.
	System : { system : Str, target : Str }

	## Cross-built binaries, including the Windows MSVC host.
	systems : List(System)
	systems = [
		{ system: "x86_64-linux", target: "x64musl" },
		{ system: "aarch64-linux", target: "arm64musl" },
		{ system: "aarch64-darwin", target: "arm64mac" },
		{ system: "x86_64-darwin", target: "x64mac" },
		{ system: "x86_64-windows", target: "x64win" },
	]

	binary_name : Str, Str -> Str
	binary_name = |name, system| "${name}-${system}${if (system == "x86_64-windows") ".exe" else ""}"

	## The published filename of a released native executable: includes the
	## release tag, before `.exe` on Windows. When `version` is empty (as in
	## non-release CI builds), falls back to `binary_name`.
	versioned_binary_name : Str, Str, Str -> Str
	versioned_binary_name = |name, system, version|
		if version.is_empty() {
			binary_name(name, system)
		} else {
			"${name}-${system}-${version}${if (system == "x86_64-windows") ".exe" else ""}"
		}

	## The program each system's binary is built from, and its name in `dist/`.
	programs = [
		{ source: "blueprint-cli/main.roc", name: "blueprint" },
		{ source: "scripts/sbom.roc", name: "blueprint-sbom" },
		{ source: "scripts/smoke_binary.roc", name: "smoke" },
		{ source: "scripts/test_release.roc", name: "test-release" },
	]

	## The programs a release publishes, in the order `blueprint.sha256`
	## lists their binaries. The smoke program only tests the CLI.
	published = ["blueprint", "blueprint-sbom"]

	## The compiler's arguments for one released file.
	build_args : Str, Str, Str -> List(Str)
	build_args = |source, target, output| ["build", source, "--target=${target}", "--output=${output}"]

	## One file to compile: its source, Roc's target and where it goes.
	File : { source : Str, target : Str, output : Str }

	## One program for every released system, as `<directory>/<name>-<system>`.
	files : Str, Str -> List(File)
	files = |name, directory| files_for(name, directory, "")

	## One program for every released system, with `version` included in the
	## filename when non-empty.
	files_for : Str, Str, Str -> List(File)
	files_for = |name, directory, version|
		programs.keep_if(|program| program.name == name).fold(
			[],
			|listed, program| listed.concat(systems.map(|released| { source: if (program.name == "blueprint-sbom") ".cache/product-sbom/main.roc" else program.source, target: released.target, output: "${directory}/${versioned_binary_name(program.name, released.system, version)}" })),
		)

	## The flake package that is the compiler for every target: the x86_64
	## Linux archive, with the macOS sysroot of the Apple Silicon archive
	## beside it. `rocCross` in flake.nix names the same two systems.
	toolchain = "roc-cross"
	compiler_system = "x86_64-linux"
	sysroot_system = "aarch64-darwin"

	## The compiler archive the flake's locked roc-overlay names for a system:
	## its URL and the hash Nix checks it against. The release notes record
	## the hashes; the build itself takes the archives through `toolchain`.
	archive! : Str, Str => Try({ url : Str, hash : Str }, _)
	archive! = |root, system| {
		attribute = ".#packages.${system}.roc.src"
		url = Process.succeed!(Process.command("nix", ["eval", "--raw", "${attribute}.url"], root))?.stdout
		hash = Process.succeed!(Process.command("nix", ["eval", "--raw", "${attribute}.outputHash"], root))?.stdout
		Ok({ url, hash })
	}

	## A line `sha256sum -c` accepts for a file read in binary mode.
	checksum_line : Str, List(U8) -> Str
	checksum_line = |name, bytes| "${Integrity.digest(bytes)}  ${name}\n"

	## Build everything into `dist/`, from the repository root. When `version`
	## is non-empty, published binaries include it in their filenames and in
	## `dist/blueprint.sha256`.
	run! : Str, Str => Try({}, _)
	run! = |root, version| {
		built = Process.succeed!(Process.command("nix", ["build", "--no-link", "--print-out-paths", ".#${toolchain}"], root))?
		directory = built.stdout.trim()
		if !directory.starts_with("/nix/store/") or directory.contains("\n") {
			return Script.fail!("nix build .#${toolchain} did not name one store path: ${built.stdout}")
		}
		stable = Process.succeed!(Process.command("nix", ["build", "--no-link", "--print-out-paths", ".#roc-stable-cross"], root))?.stdout.trim()
		Process.check!(stable.starts_with("/nix/store/") and !stable.contains("\n"), "maintenance cross compiler did not name one store path")?
		build!(root, "${directory}/roc", "${stable}/roc", version)
	}
}

build! : Str, Str, Str, Str => Try({}, _)
build! = |root, roc, stable, release_version| {
	tag = Path.read_utf8!(Path.utf8("${root}/blueprint-cli/compiler-version"))?.split_on("\n").first() ?? ""
	version = Process.succeed!(Process.command(roc, ["version"], root))?.stdout.trim()
	Process.check!(version == "Roc compiler version ${tag}", "the compiler of .#${Release.toolchain} is \"${version}\", not ${tag}")?

	Process.passthrough!(Process.command("zig", ["build"], "${root}/blueprint-platform"))?
	dist = "${root}/dist"
	Path.create_all!(Path.utf8(dist))?
	# A shared import path holds one target's payload at a time. Compile CLI
	# targets sequentially, and restore the developer's archive even on failure.
	archive = Path.utf8("${root}/blueprint-cli/compiler-archive")
	local_archive = Path.read_bytes!(archive)?
	compiled = compile_blueprints!(roc, root, dist, release_version)
	Path.write_bytes!(archive, local_archive)?
	compiled?
	# The SBOM tool embeds no compiler, so it compiles like the smoke
	# program: every target at once.
	Bundle.stage_product_tool!(root, "${root}/.cache/product-sbom", "${root}/blueprint-core/main.roc", tag)?
	compile_together!(roc, root, Release.files_for("blueprint-sbom", dist, release_version))?

	compile_together!(stable, root, Release.files("smoke", dist).concat(Release.files("test-release", dist)))?

	var $sums = ""
	for program in Release.published {
		for released in Release.systems {
			name = Release.versioned_binary_name(program, released.system, release_version)
			$sums = $sums.concat(Release.checksum_line(name, Path.read_bytes!(Path.utf8("${dist}/${name}"))?))
		}
	}
	Path.write_utf8!(Path.utf8("${dist}/blueprint.sha256"), $sums)?
	Stdout.write!($sums)
}

## Stage only the compiler for the binary about to be built. The bootstrap
## table is the authority for its URL, size and digest on every target.
compile_blueprints! : Str, Str, Str, Str => Try({}, _)
compile_blueprints! = |roc, root, dist, release_version| {
	for released in Release.systems {
		Process.passthrough!(Process.command("roc-stable", ["scripts/embed_compiler.roc", released.system], root))?
		extension = if (released.system == "x86_64-windows") "zip" else "tar.gz"
		Path.copy!(Path.utf8("${root}/blueprint-cli/compiler-archive"), Path.utf8("${dist}/roc-${released.system}.${extension}"))?
		files = Release.files_for("blueprint", dist, release_version).keep_if(|file| file.target == released.target)
		compile_together!(roc, root, files)?
	}
	Ok({})
}

## Compile independent files together. CLI callers pass one target at a time
## because their embedded archive shares one staging path; smoke programs
## can compile for every target together.
##
## The compiler occasionally fails with an unexplained internal error and
## succeeds unchanged when run again, so each failure is retried once, alone.
compile_together! : Str, Str, List(Release.File) => Try({}, _)
compile_together! = |roc, root, files| {
	jobs = files.map(
		|file| {
			args = Release.build_args(file.source, file.target, file.output)
			Process.command(roc, args, root)
		},
	)
	for job in jobs {
		Script.info!("RUN ", job.label)?
	}
	finish_each!(files, jobs, Process.together!(jobs)?)
}

## Report each compilation in the order given, with its own output if it failed.
finish_each! : List(Release.File), List(Process.Job), List(Process.Outcome) => Try({}, _)
finish_each! = |files, jobs, outcomes|
	match (files, jobs, outcomes) {
		([], [], []) => Ok({})
		([file, .. as other_files], [job, .. as other_jobs], [outcome, .. as other_outcomes]) => {
			if outcome.code != 0 {
				Stdout.write!("${job.label} exited with code ${outcome.code.to_str()}:\n${outcome.stdout}${outcome.stderr}\nRetrying it once.\n")?
				_ = Process.succeed!(job)?
			}
			size = if (Path.is_file!(Path.utf8(file.output))?) Path.size_in_bytes!(Path.utf8(file.output))? else 0
			Process.check!(size > 0, "${file.output} was not built")?
			Script.info!("==>", file.output)?
			finish_each!(other_files, other_jobs, other_outcomes)
		}
		_ => Script.fail!("the compiler did not report every file")
	}

# The format of `sha256sum`: digest, two spaces, name.
expect Release.checksum_line("blueprint-x86_64-linux", "abc".to_utf8()) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  blueprint-x86_64-linux\n"
expect Release.systems.map(|released| released.system) == ["x86_64-linux", "aarch64-linux", "aarch64-darwin", "x86_64-darwin", "x86_64-windows"]

expect Release.build_args("blueprint-cli/main.roc", "x64musl", "dist/blueprint-x86_64-linux") == ["build", "blueprint-cli/main.roc", "--target=x64musl", "--output=dist/blueprint-x86_64-linux"]

# Each program is built for every released system, in the systems' order.
expect Release.files("blueprint", "dist").map(|file| file.output) == ["dist/blueprint-x86_64-linux", "dist/blueprint-aarch64-linux", "dist/blueprint-aarch64-darwin", "dist/blueprint-x86_64-darwin", "dist/blueprint-x86_64-windows.exe"]
expect Release.files("smoke", "/repo/dist") == [
	{ source: "scripts/smoke_binary.roc", target: "x64musl", output: "/repo/dist/smoke-x86_64-linux" },
	{ source: "scripts/smoke_binary.roc", target: "arm64musl", output: "/repo/dist/smoke-aarch64-linux" },
	{ source: "scripts/smoke_binary.roc", target: "arm64mac", output: "/repo/dist/smoke-aarch64-darwin" },
	{ source: "scripts/smoke_binary.roc", target: "x64mac", output: "/repo/dist/smoke-x86_64-darwin" },
	{ source: "scripts/smoke_binary.roc", target: "x64win", output: "/repo/dist/smoke-x86_64-windows.exe" },
]
expect Release.files("blueprint-sbom", "dist").map(|file| file.output) == ["dist/blueprint-sbom-x86_64-linux", "dist/blueprint-sbom-aarch64-linux", "dist/blueprint-sbom-aarch64-darwin", "dist/blueprint-sbom-x86_64-darwin", "dist/blueprint-sbom-x86_64-windows.exe"]
expect Release.files_for("blueprint", "dist", "0.15.0").map(|file| file.output) == ["dist/blueprint-x86_64-linux-0.15.0", "dist/blueprint-aarch64-linux-0.15.0", "dist/blueprint-aarch64-darwin-0.15.0", "dist/blueprint-x86_64-darwin-0.15.0", "dist/blueprint-x86_64-windows-0.15.0.exe"]
expect Release.files_for("blueprint-sbom", "dist", "0.15.0").map(|file| file.output) == ["dist/blueprint-sbom-x86_64-linux-0.15.0", "dist/blueprint-sbom-aarch64-linux-0.15.0", "dist/blueprint-sbom-aarch64-darwin-0.15.0", "dist/blueprint-sbom-x86_64-darwin-0.15.0", "dist/blueprint-sbom-x86_64-windows-0.15.0.exe"]
expect Release.files("blueprint-sbom", "dist").all(|file| file.source == ".cache/product-sbom/main.roc")
expect Release.programs.map(|program| program.name) == ["blueprint", "blueprint-sbom", "smoke", "test-release"] and Release.files("other", "dist").is_empty()

# The checksum file lists the CLI and then the SBOM tool, for every system;
# the smoke program is built but not released.
expect Release.published == ["blueprint", "blueprint-sbom"] and Release.published.all(|name| Release.programs.any(|program| program.name == name))
