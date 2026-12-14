import core.Steps

## The compiler that reads a Blueprint.roc, as archives this executable
## embeds: a project has no Lock until it has been read, so the digests cannot
## come from one. They are data and nothing else: no rule here derives a URL
## or a name. Each entry is what the release of roc-lang/nightlies with that
## tag reports for the archive, and is the same download a project declares
## with `Recipes.roc_nightly` of the tag, so the store holds it once.
## scripts/test.roc requires an entry, for every System blueprint runs on, of
## the nightly in blueprint-cli/compiler-version.
Bootstrap := [].{
	Compiler : { tag : Str, system : Str, program : Steps.Program }

	compilers : List(Compiler)
	compilers = [
		{
			tag: "nightly-2026-12-14-4c927cf",
			system: "x86_64-linux",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-14-4c927cf/roc_nightly-linux_x86_64-2026-12-14-4c927cf.tar.gz"],
				sha256: "acce19cfba90ef5006ee3844acf28ecf04d670752ffcd8bd0385d5c61f8be43d",
				size: 92717213,
				unpack: TarGz,
				path: "roc_nightly-linux_x86_64-2026-12-14-4c927cf/roc",
			},
		},
		{
			tag: "nightly-2026-12-14-4c927cf",
			system: "aarch64-linux",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-14-4c927cf/roc_nightly-linux_arm64-2026-12-14-4c927cf.tar.gz"],
				sha256: "87f7685acf0519d902fb12837056e39153a793df0fdcc0ad63e3b14a932ea919",
				size: 88864568,
				unpack: TarGz,
				path: "roc_nightly-linux_arm64-2026-12-14-4c927cf/roc",
			},
		},
		{
			tag: "nightly-2026-12-14-4c927cf",
			system: "aarch64-darwin",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-14-4c927cf/roc_nightly-macos_apple_silicon-2026-12-14-4c927cf.tar.gz"],
				sha256: "93b76d7f790dbb8e79885de5fbd1d60da1760e86fa65ea6b558c760fb535edc8",
				size: 90443092,
				unpack: TarGz,
				path: "roc_nightly-macos_apple_silicon-2026-12-14-4c927cf/roc",
			},
		},
		{
			tag: "nightly-2026-12-14-4c927cf",
			system: "x86_64-darwin",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-14-4c927cf/roc_nightly-macos_x86_64-2026-12-14-4c927cf.tar.gz"],
				sha256: "afa26df74b9f733f7c8f9a0c041c51b079640f370313e5b77616d9688a9a9065",
				size: 95810228,
				unpack: TarGz,
				path: "roc_nightly-macos_x86_64-2026-12-14-4c927cf/roc",
			},
		},
		{
			tag: "nightly-2026-12-14-4c927cf",
			system: "x86_64-windows",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-14-4c927cf/roc_nightly-windows_x86_64-2026-12-14-4c927cf.zip"],
				sha256: "08ed9d70719d196a4a225687e6bc488d8102acd5c22b501000f91e3bfd002d5f",
				size: 90696755,
				unpack: Zip,
				path: "roc_nightly-windows_x86_64-2026-12-14-4c927cf/roc.exe",
			},
		},
	]

	## The download of one release for one System.
	compiler : Str, Str -> Try(Steps.Program, [NotRecorded])
	compiler = |tag, system|
		compilers.find_first(|entry| entry.tag == tag and entry.system == system)
			.map_ok(|entry| entry.program)
			.map_err(|_| NotRecorded)

	## The compiler download that is served from the first of `urls`: what a
	## project's program is when it is the same download as a compiler here.
	## An update that finds its bytes in the store, with the digest recorded
	## here, hashes those and does not fetch them a second time.
	serving : List(Str) -> Try(Steps.Program, [NotRecorded])
	serving = |urls|
		match urls.first() {
			Ok(url) =>
				compilers.find_first(|entry| entry.program.urls.first() == Ok(url))
					.map_ok(|entry| entry.program)
					.map_err(|_| NotRecorded)

			Err(_) => Err(NotRecorded)
		}
}

# One entry for each System of a release, each a whole digest and a length.
expect Bootstrap.compilers.all(|entry| Bootstrap.compilers.keep_if(|other| other.tag == entry.tag and other.system == entry.system).len() == 1)
expect Bootstrap.compilers.all(|entry| entry.program.sha256.to_utf8().len() == 64 and entry.program.sha256.to_utf8().all(|b| (b >= '0' and b <= '9') or (b >= 'a' and b <= 'f')) and entry.program.size > 0)
expect Bootstrap.compilers.all(|entry| entry.program.urls.all(|url| url.starts_with("https://github.com/roc-lang/nightlies/releases/download/${entry.tag}/")))

expect Bootstrap.compiler("nightly-2026-12-14-4c927cf", "aarch64-darwin").map_ok(|program| program.path) == Ok("roc_nightly-macos_apple_silicon-2026-12-14-4c927cf/roc")
expect Bootstrap.compiler("nightly-2026-12-14-4c927cf", "riscv64-linux") == Err(NotRecorded) and Bootstrap.compiler("nightly-2026-10-03-c507926", "x86_64-linux") == Err(NotRecorded)

# A program whose first URL is a compiler's download is that download; a
# mirror first, another URL or no URL is not.
expect {
	url = "https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-14-4c927cf/roc_nightly-linux_arm64-2026-12-14-4c927cf.tar.gz"
	Bootstrap.serving([url, "https://mirror.example.org/roc.tar.gz"]).map_ok(|program| program.sha256) == Ok("87f7685acf0519d902fb12837056e39153a793df0fdcc0ad63e3b14a932ea919")
		and Bootstrap.serving(["https://mirror.example.org/roc.tar.gz", url]) == Err(NotRecorded)
		and Bootstrap.serving(["${url}.sig"]) == Err(NotRecorded)
		and Bootstrap.serving([]) == Err(NotRecorded)
}
