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
			tag: "nightly-2026-12-09-43f9ac8",
			system: "x86_64-linux",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-09-43f9ac8/roc_nightly-linux_x86_64-2026-12-09-43f9ac8.tar.gz"],
				sha256: "c48660824bd37b7c5486a802362c072e2c21c2d7afd33b2ae38bd3a9d0d758cf",
				size: 92503623,
				unpack: TarGz,
				path: "roc_nightly-linux_x86_64-2026-12-09-43f9ac8/roc",
			},
		},
		{
			tag: "nightly-2026-12-09-43f9ac8",
			system: "aarch64-linux",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-09-43f9ac8/roc_nightly-linux_arm64-2026-12-09-43f9ac8.tar.gz"],
				sha256: "82bd292c931b63a090e8967d4c54e2f449772d2dedc5a17a701b432af6d3dfea",
				size: 88681459,
				unpack: TarGz,
				path: "roc_nightly-linux_arm64-2026-12-09-43f9ac8/roc",
			},
		},
		{
			tag: "nightly-2026-12-09-43f9ac8",
			system: "aarch64-darwin",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-09-43f9ac8/roc_nightly-macos_apple_silicon-2026-12-09-43f9ac8.tar.gz"],
				sha256: "8c1ae83e6de5dd54099462bab35b072d0d5e53568178957b238cd890b47715db",
				size: 90260821,
				unpack: TarGz,
				path: "roc_nightly-macos_apple_silicon-2026-12-09-43f9ac8/roc",
			},
		},
		{
			tag: "nightly-2026-12-09-43f9ac8",
			system: "x86_64-darwin",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-09-43f9ac8/roc_nightly-macos_x86_64-2026-12-09-43f9ac8.tar.gz"],
				sha256: "f6ed889777613936cbfcbaaeeb4850b3c21beb22452e75efc7392320cf0f7da3",
				size: 95611903,
				unpack: TarGz,
				path: "roc_nightly-macos_x86_64-2026-12-09-43f9ac8/roc",
			},
		},
		{
			tag: "nightly-2026-12-09-43f9ac8",
			system: "x86_64-windows",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-09-43f9ac8/roc_nightly-windows_x86_64-2026-12-09-43f9ac8.zip"],
				sha256: "1b7ddb651715adf11275deb5f959e44d1636bae9df886d8c6defbb1c43f005dc",
				size: 90513959,
				unpack: Zip,
				path: "roc_nightly-windows_x86_64-2026-12-09-43f9ac8/roc.exe",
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

expect Bootstrap.compiler("nightly-2026-12-09-43f9ac8", "aarch64-darwin").map_ok(|program| program.path) == Ok("roc_nightly-macos_apple_silicon-2026-12-09-43f9ac8/roc")
expect Bootstrap.compiler("nightly-2026-12-09-43f9ac8", "riscv64-linux") == Err(NotRecorded) and Bootstrap.compiler("nightly-2026-10-03-c507926", "x86_64-linux") == Err(NotRecorded)

# A program whose first URL is a compiler's download is that download; a
# mirror first, another URL or no URL is not.
expect {
	url = "https://github.com/roc-lang/nightlies/releases/download/nightly-2026-12-09-43f9ac8/roc_nightly-linux_arm64-2026-12-09-43f9ac8.tar.gz"
	Bootstrap.serving([url, "https://mirror.example.org/roc.tar.gz"]).map_ok(|program| program.sha256) == Ok("82bd292c931b63a090e8967d4c54e2f449772d2dedc5a17a701b432af6d3dfea")
		and Bootstrap.serving(["https://mirror.example.org/roc.tar.gz", url]) == Err(NotRecorded)
		and Bootstrap.serving(["${url}.sig"]) == Err(NotRecorded)
		and Bootstrap.serving([]) == Err(NotRecorded)
}
