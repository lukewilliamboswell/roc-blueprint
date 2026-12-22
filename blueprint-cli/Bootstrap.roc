import core.Steps

## The compiler that reads a Blueprint.roc, as archives this executable
## embeds: a project has no Lock until it has been read, so the digests cannot
## come from one. They are data and nothing else: no rule here derives a URL
## or a name. Each entry is what the release of roc-lang/roc with that
## tag reports for the archive, and is the same download a project declares
## with `Recipes.roc_release` of the version, so the store holds it once.
## scripts/test.roc requires an entry, for every System blueprint runs on, of
## the release in blueprint-cli/compiler-version.
Bootstrap := [].{
	Compiler : { tag : Str, system : Str, program : Steps.Program }

	compilers : List(Compiler)
	compilers = [
		{
			tag: "0.1.0",
			system: "x86_64-linux",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/roc/releases/download/0.1.0/roc-linux_x86_64-0.1.0.tar.gz"],
				sha256: "40f3e43f762dbf18597201739a6f645badcd05edbf9ea353805c5453a9336cfd",
				size: 95016159,
				unpack: TarGz,
				path: "roc-linux_x86_64-0.1.0/roc",
			},
		},
		{
			tag: "0.1.0",
			system: "aarch64-linux",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/roc/releases/download/0.1.0/roc-linux_arm64-0.1.0.tar.gz"],
				sha256: "635c38a0128fdc77cfe4f225ecd2e213e24f04fe65e3ccbafea5ca20e041d01f",
				size: 91136016,
				unpack: TarGz,
				path: "roc-linux_arm64-0.1.0/roc",
			},
		},
		{
			tag: "0.1.0",
			system: "aarch64-darwin",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/roc/releases/download/0.1.0/roc-macos_apple_silicon-0.1.0.tar.gz"],
				sha256: "6143ed7eb2b5bebaefa6c4b48f97dede0e97644d4fde076b6258076cbecfc504",
				size: 92613033,
				unpack: TarGz,
				path: "roc-macos_apple_silicon-0.1.0/roc",
			},
		},
		{
			tag: "0.1.0",
			system: "x86_64-darwin",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/roc/releases/download/0.1.0/roc-macos_x86_64-0.1.0.tar.gz"],
				sha256: "12ac24a0eea147134d74b060746388e7f1981db996c2fbeb47c21f2fafd9ca45",
				size: 98143815,
				unpack: TarGz,
				path: "roc-macos_x86_64-0.1.0/roc",
			},
		},
		{
			tag: "0.1.0",
			system: "x86_64-windows",
			program: {
				name: "roc",
				urls: ["https://github.com/roc-lang/roc/releases/download/0.1.0/roc-windows_x86_64-0.1.0.zip"],
				sha256: "32ec57fc3a22303877043b6e0a8a45d10700624abb8ff3ddee180cb176d259ae",
				size: 92938776,
				unpack: Zip,
				path: "roc-windows_x86_64-0.1.0/roc.exe",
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
expect Bootstrap.compilers.all(|entry| entry.program.urls.all(|url| url.starts_with("https://github.com/roc-lang/roc/releases/download/${entry.tag}/")))

expect Bootstrap.compiler("0.1.0", "aarch64-darwin").map_ok(|program| program.path) == Ok("roc-macos_apple_silicon-0.1.0/roc")
expect Bootstrap.compiler("0.1.0", "riscv64-linux") == Err(NotRecorded) and Bootstrap.compiler("nightly-2026-10-03-c507926", "x86_64-linux") == Err(NotRecorded)

# A program whose first URL is a compiler's download is that download; a
# mirror first, another URL or no URL is not.
expect {
	url = "https://github.com/roc-lang/roc/releases/download/0.1.0/roc-linux_arm64-0.1.0.tar.gz"
	Bootstrap.serving([url, "https://mirror.example.org/roc.tar.gz"]).map_ok(|program| program.sha256) == Ok("635c38a0128fdc77cfe4f225ecd2e213e24f04fe65e3ccbafea5ca20e041d01f")
		and Bootstrap.serving(["https://mirror.example.org/roc.tar.gz", url]) == Err(NotRecorded)
		and Bootstrap.serving(["${url}.sig"]) == Err(NotRecorded)
		and Bootstrap.serving([]) == Err(NotRecorded)
}
