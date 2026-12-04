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
			tag: "nightly-2026-11-30-67e986d",
			system: "x86_64-linux",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-11-30-67e986d/roc_nightly-linux_x86_64-2026-11-30-67e986d.tar.gz"],
				sha256: "ff7f389c0875ad9bea66547f98036c2953f980f67e5ec0d456184a8d1cdfad28",
				size: 92502668,
				unpack: TarGz,
				path: "roc_nightly-linux_x86_64-2026-11-30-67e986d/roc",
			},
		},
		{
			tag: "nightly-2026-11-30-67e986d",
			system: "aarch64-linux",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-11-30-67e986d/roc_nightly-linux_arm64-2026-11-30-67e986d.tar.gz"],
				sha256: "80607edecfb811a6953ac7c40ebcdbd3c46f69e86d465e8462ca88da1df74136",
				size: 88683292,
				unpack: TarGz,
				path: "roc_nightly-linux_arm64-2026-11-30-67e986d/roc",
			},
		},
		{
			tag: "nightly-2026-11-30-67e986d",
			system: "aarch64-darwin",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-11-30-67e986d/roc_nightly-macos_apple_silicon-2026-11-30-67e986d.tar.gz"],
				sha256: "6f9501097a70f11ff89408e3d4e1e0fa804899979f528d532469873bd41d3bce",
				size: 90262755,
				unpack: TarGz,
				path: "roc_nightly-macos_apple_silicon-2026-11-30-67e986d/roc",
			},
		},
		{
			tag: "nightly-2026-11-30-67e986d",
			system: "x86_64-darwin",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-11-30-67e986d/roc_nightly-macos_x86_64-2026-11-30-67e986d.tar.gz"],
				sha256: "59fbb3f2f738810f59a9c36170084c6a09483d15d7512ac9834d78f5ce36ddd2",
				size: 95617449,
				unpack: TarGz,
				path: "roc_nightly-macos_x86_64-2026-11-30-67e986d/roc",
			},
		},
		{
			tag: "nightly-2026-11-30-67e986d",
			system: "x86_64-windows",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-11-30-67e986d/roc_nightly-windows_x86_64-2026-11-30-67e986d.zip"],
				sha256: "c9ccd699bca9c1019bfb0aa51bc2241a2005520f1c4c5dfda0b56bf6311d1dfd",
				size: 90503474,
				unpack: Zip,
				path: "roc_nightly-windows_x86_64-2026-11-30-67e986d/roc.exe",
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

expect Bootstrap.compiler("nightly-2026-11-30-67e986d", "aarch64-darwin").map_ok(|program| program.path) == Ok("roc_nightly-macos_apple_silicon-2026-11-30-67e986d/roc")
expect Bootstrap.compiler("nightly-2026-11-30-67e986d", "riscv64-linux") == Err(NotRecorded) and Bootstrap.compiler("nightly-2026-10-03-c507926", "x86_64-linux") == Err(NotRecorded)

# A program whose first URL is a compiler's download is that download; a
# mirror first, another URL or no URL is not.
expect {
	url = "https://github.com/roc-lang/nightlies/releases/download/nightly-2026-11-30-67e986d/roc_nightly-linux_arm64-2026-11-30-67e986d.tar.gz"
	Bootstrap.serving([url, "https://mirror.example.org/roc.tar.gz"]).map_ok(|program| program.sha256) == Ok("80607edecfb811a6953ac7c40ebcdbd3c46f69e86d465e8462ca88da1df74136")
		and Bootstrap.serving(["https://mirror.example.org/roc.tar.gz", url]) == Err(NotRecorded)
		and Bootstrap.serving(["${url}.sig"]) == Err(NotRecorded)
		and Bootstrap.serving([]) == Err(NotRecorded)
}
