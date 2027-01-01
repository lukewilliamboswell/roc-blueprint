import core.Spec
import core.Lock
import Published

## The `blueprint` executable of the release a `Blueprint.roc` uses, as the
## lock records it: one download for each system the project declares that
## the release has an executable for. A machine with no `blueprint` yet, such
## as a CI runner, can then install the release Blueprint.roc names and check
## it against a digest reviewed in the same repository.
##
## Blueprint.roc names its release by its platform's URL, which no Spec
## carries, so it is read from the source.
Executable := [].{

	## The name of every entry, and what `blueprint update` and `lock show`
	## are given to select them.
	name : Str
	name = "blueprint"

	## The release of roc-blueprint a platform URL is an asset of: its tag,
	## and the address its assets are below.
	Release : { tag : Str, assets : Str }

	## The release whose platform Blueprint.roc uses. A local platform, and
	## one from any other repository, is no release. As for every release
	## asset, a URL of the same shape on the loopback address is one.
	release : Str -> Try(Release, [NotReleasePlatform])
	release = |source| {
		header = source.split_on("\n}\n").first() ?? source
		for line in header.split_on("\n") {
			trimmed = line.trim()
			if !trimmed.starts_with("#") {
				match trimmed.split_on("platform \"") {
					[_, rest, ..] => {
						url = rest.split_on("\"").first() ?? ""
						match Published.release(url) {
							Ok(found) if found.repository == "lukewilliamboswell/roc-blueprint" =>
								return Ok({ tag: found.tag, assets: url.drop_suffix("/${found.asset}") })
							_ => {}
						}
					}
					_ => {}
				}
			}
		}
		Err(NotReleasePlatform)
	}

	## The systems a release has an executable for.
	systems : List(Str)
	systems = ["x86_64-linux", "aarch64-linux", "aarch64-darwin", "x86_64-darwin", "x86_64-windows"]

	## The executables the lock must hold for a Blueprint.roc and the systems
	## it declares, in their order. None for a system no executable runs on,
	## and none for a release from before executables had their version in
	## their names, or for the version of a dry run, which is never published.
	programs : Str, List(Str) -> List(Spec.Program)
	programs = |source, declared|
		match release(source) {
			Ok(found) if versioned(found.tag) =>
				declared.keep_if(|system| systems.contains(system)).map(
					|system| {
						name,
						system,
						urls: ["${found.assets}/blueprint-${system}-${found.tag}${if (system == "x86_64-windows") ".exe" else ""}"],
						unpack: File,
						path: "",
					},
				)
			_ => []
		}

	## Whether a release names its executables with its version, as every one
	## since 0.15.0 does.
	versioned : Str -> Bool
	versioned = |tag|
		match tag.split_on(".") {
			[major, minor, ..] =>
				match (U64.from_str(major), U64.from_str(minor)) {
					(Ok(first), Ok(second)) => (first > 0 or second >= 15) and !tag.starts_with("0.15.0-")
					_ => False
				}
			_ => False
		}

	## Fail unless the lock holds exactly the executables `wanted` names.
	current : Lock, List(Spec.Program) -> Try({}, Str)
	current = |lock, wanted| {
		missing = wanted.keep_if(|program| !lock.blueprint.any(|entry| entry.system == program.system and entry.urls == program.urls)).map(|program| program.system)
		extra = lock.blueprint.keep_if(|entry| !wanted.any(|program| program.system == entry.system)).map(|entry| entry.system)
		if !missing.is_empty() {
			Err("Blueprint.lock does not hold the blueprint executable of the release Blueprint.roc uses for ${Str.join_with(missing, ", ")}; run blueprint update blueprint")
		} else if !extra.is_empty() {
			Err("Blueprint.lock holds a blueprint executable Blueprint.roc no longer needs for ${Str.join_with(extra, ", ")}; run blueprint update blueprint")
		} else {
			Ok({})
		}
	}
}

pinned : Str -> Str
pinned = |tag| "app [config] { pf: platform \"https://github.com/lukewilliamboswell/roc-blueprint/releases/download/${tag}/G2ve.tar.zst\" }\n"

expect Executable.release(pinned("0.13.0")) == Ok({ tag: "0.13.0", assets: "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.13.0" })
expect Executable.release("app [config] {\n\tpf: platform \"https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.17.0/G2ve.tar.zst\",\n}\n").map_ok(|found| found.tag) == Ok("0.17.0")
expect Executable.release("app [config] { pf: platform \"http://127.0.0.1:4000/lukewilliamboswell/roc-blueprint/releases/download/0.17.0/G2ve.tar.zst\" }\n") == Ok({ tag: "0.17.0", assets: "http://127.0.0.1:4000/lukewilliamboswell/roc-blueprint/releases/download/0.17.0" })

# A local platform, another repository's, a commented header and a URL in the
# body of the file name no release.
expect
	[
		"app [config] { pf: platform \"../../blueprint-platform/main.roc\" }\n",
		"app [config] { pf: platform \"https://github.com/example/fork/releases/download/0.17.0/G2ve.tar.zst\" }\n",
		"# ${pinned("0.13.0")}app [config] { pf: platform \"../../blueprint-platform/main.roc\" }\n",
		"app [config] {\n\tpf: platform \"../p/main.roc\",\n}\n${pinned("0.17.0")}",
		"",
	].all(|source| Executable.release(source) == Err(NotReleasePlatform))

# One executable for each declared system that has one, named as released.
expect
	Executable.programs(pinned("0.17.0"), ["x86_64-windows", "riscv64-linux", "aarch64-darwin"]).map(|program| (program.name, program.system, program.urls))
		== [
			("blueprint", "x86_64-windows", ["https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.17.0/blueprint-x86_64-windows-0.17.0.exe"]),
			("blueprint", "aarch64-darwin", ["https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.17.0/blueprint-aarch64-darwin-0.17.0"]),
		]
expect ["0.14.1", "0.0.1-dry-run", "0.15.0-rc.2", "latest"].all(|tag| Executable.programs(pinned(tag), ["x86_64-linux"]).is_empty())
expect ["0.15.0", "0.16.0-rc.1", "0.17.0", "1.0.0"].all(Executable.versioned)

# The lock is current for the release and systems it was written for alone.
expect {
	wanted = |tag, systems| Executable.programs(pinned(tag), systems)
	held = wanted("0.17.0", ["x86_64-linux", "aarch64-darwin"]).map(|program| { name: program.name, system: program.system, urls: program.urls, sha256: "aa", size: 3, obtained: Published, served: [], witness: "https://api.github.com/x" })
	lock = Lock.{ format: Lock.current_format, intent: Lock.empty_intent, sources: [], hints: [], fetched: [], blueprint: held }
	Executable.current(lock, wanted("0.17.0", ["aarch64-darwin", "x86_64-linux"])) == Ok({})
		and Executable.current(lock, wanted("0.18.0", ["x86_64-linux"])).is_err()
		and Executable.current(lock, wanted("0.17.0", ["x86_64-linux", "aarch64-darwin", "x86_64-windows"])) == Err("Blueprint.lock does not hold the blueprint executable of the release Blueprint.roc uses for x86_64-windows; run blueprint update blueprint")
		and Executable.current(lock, wanted("0.17.0", ["x86_64-linux"])) == Err("Blueprint.lock holds a blueprint executable Blueprint.roc no longer needs for aarch64-darwin; run blueprint update blueprint")
		and Executable.current(lock, []).is_err()
		and Executable.current({ ..lock, blueprint: [] }, []) == Ok({})
}
