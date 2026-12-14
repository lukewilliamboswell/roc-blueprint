import Config
import NightlyTag
import RocReleaseVersion
import System
import Url
import UrlTemplate

## Recipes for programs many projects fetch. A recipe is what `Fetch` takes: a
## function from a System, such as "x86_64-linux", to where the program is
## downloaded from there. It only answers; nothing is fetched until
## `blueprint` runs, and `Blueprint.lock` holds the digest of each download.
##
## ```roc
## Programs([
## 	Fetch("roc-stable", Recipes.roc_nightly("nightly-2026-10-04-130536d")),
## 	Fetch("tool", Recipes.file("https://example.org/releases/1.0/tool-{system}")),
## ]),
## ```
##
## A project writes its own as a function, best with its type, so that a
## mistake in it is reported where it is:
##
## ```roc
## tool : System -> Config.Download
## tool = |system|
## 	match system {
## 		"x86_64-linux" => File("https://example.org/releases/1.0/tool-linux")
## 		"aarch64-darwin" => File("https://example.org/releases/1.0/tool-macos")
## 		_ => Unavailable
## 	}
## ```
Recipes :: [].{

	## A program that is one file at a URL which names the System: "{system}",
	## "{arch}" and "{os}" in the template stand for the System asked about
	## and its two parts. The program exists for every System; a recipe of
	## the project's own says otherwise with `Unavailable`.
	file : UrlTemplate -> (System -> Config.Download)
	file = |template|
		|system| File(Url.assembled(template.for_system(system)))

	## The Roc compiler of one release of
	## [roc-lang/nightlies](https://github.com/roc-lang/nightlies/releases),
	## named by its tag, as in `nightly-2026-10-04-130536d`. The archive is
	## kept whole: on macOS `roc` links with the `darwin` directory beside it.
	## A System the nightlies are not built for is `Unavailable`.
	roc_nightly : NightlyTag -> (System -> Config.Download)
	roc_nightly = |nightly| |system| roc_archive(Nightly(nightly.to_str()), system)

	## The latest Roc nightly, as `FetchLatest("roc", Recipes.roc_latest_nightly)`:
	## `blueprint update roc` pins the newest release of
	## [roc-lang/nightlies](https://github.com/roc-lang/nightlies/releases)
	## in Blueprint.lock, and `roc_nightly` gives its downloads. A tag that is
	## not a nightly's gives none.
	roc_latest_nightly : Config.Release
	roc_latest_nightly = {
		repository: Url.assembled("https://github.com/roc-lang/nightlies"),
		recipe: |tag| |system| if (NightlyTag.valid(tag)) roc_archive(Nightly(tag), system) else Unavailable,
	}

	## A numbered Roc compiler release from roc-lang/roc, such as "0.1.0".
	## Keep the complete archive beside the compiler, including the macOS
	## linker inputs. Systems without a Roc release asset are unavailable.
	roc_release : RocReleaseVersion -> (System -> Config.Download)
	roc_release = |version| |system| roc_archive(Release(version.to_str()), system)
}

roc_archive : [Nightly(Str), Release(Str)], System -> Config.Download
roc_archive = |distribution, system| {
	build = match system {
		"x86_64-linux" => "linux_x86_64"
		"aarch64-linux" => "linux_arm64"
		"aarch64-darwin" => "macos_apple_silicon"
		"x86_64-darwin" => "macos_x86_64"
		"x86_64-windows" => "windows_x86_64"
		_ => return Unavailable
	}
	{ repository, tag, top } = match distribution {
		Nightly(nightly_tag) => { repository: "nightlies", tag: nightly_tag, top: "roc_nightly-${build}-${nightly_tag.drop_prefix("nightly-")}" }
		Release(version) => { repository: "roc", tag: version, top: "roc-${build}-${version}" }
	}
	url = "https://github.com/roc-lang/${repository}/releases/download/${tag}/${top}"
	if system == "x86_64-windows" {
		Archive("${url}.zip", Zip, "${top}/roc.exe")
	} else {
		Archive("${url}.tar.gz", TarGz, "${top}/roc")
	}
}

october : System -> Config.Download
october = Recipes.roc_nightly("nightly-2026-10-04-130536d")

## A download as text, for comparing: the checked types have no literal of
## an assembled URL.
shown : Config.Download -> Str
shown = |download|
	match download {
		File(url) => "File ${url.to_str()}"
		Archive(url, TarGz, member) => "TarGz ${url.to_str()} ${member.to_str()}"
		Archive(url, TarXz, member) => "TarXz ${url.to_str()} ${member.to_str()}"
		Archive(url, Zip, member) => "Zip ${url.to_str()} ${member.to_str()}"
		Mirrored(_, _) => "Mirrored"
		Unavailable => "Unavailable"
	}

# Each System's asset and the compiler inside it, as the release names them.
expect shown(october("x86_64-linux")) == "TarGz https://github.com/roc-lang/nightlies/releases/download/nightly-2026-10-04-130536d/roc_nightly-linux_x86_64-2026-10-04-130536d.tar.gz roc_nightly-linux_x86_64-2026-10-04-130536d/roc"
expect shown(october("aarch64-linux")) == "TarGz https://github.com/roc-lang/nightlies/releases/download/nightly-2026-10-04-130536d/roc_nightly-linux_arm64-2026-10-04-130536d.tar.gz roc_nightly-linux_arm64-2026-10-04-130536d/roc"
expect shown(october("aarch64-darwin")) == "TarGz https://github.com/roc-lang/nightlies/releases/download/nightly-2026-10-04-130536d/roc_nightly-macos_apple_silicon-2026-10-04-130536d.tar.gz roc_nightly-macos_apple_silicon-2026-10-04-130536d/roc"
expect shown(october("x86_64-darwin")) == "TarGz https://github.com/roc-lang/nightlies/releases/download/nightly-2026-10-04-130536d/roc_nightly-macos_x86_64-2026-10-04-130536d.tar.gz roc_nightly-macos_x86_64-2026-10-04-130536d/roc"
expect shown(october("x86_64-windows")) == "Zip https://github.com/roc-lang/nightlies/releases/download/nightly-2026-10-04-130536d/roc_nightly-windows_x86_64-2026-10-04-130536d.zip roc_nightly-windows_x86_64-2026-10-04-130536d/roc.exe"

# No nightly is built for any other System, and nothing is guessed for one.
expect ["aarch64-windows", "riscv64-linux", "x86_64-freebsd", "i686-linux"].all(|system| shown(october(system)) == "Unavailable")

numbered : System -> Config.Download
numbered = Recipes.roc_release("0.1.0")

## Each numbered release asset and its compiler path match Roc's published naming.
expect ["x86_64-linux", "aarch64-linux", "aarch64-darwin", "x86_64-darwin", "x86_64-windows"].map(|system| shown(numbered(system))) == [
	"TarGz https://github.com/roc-lang/roc/releases/download/0.1.0/roc-linux_x86_64-0.1.0.tar.gz roc-linux_x86_64-0.1.0/roc",
	"TarGz https://github.com/roc-lang/roc/releases/download/0.1.0/roc-linux_arm64-0.1.0.tar.gz roc-linux_arm64-0.1.0/roc",
	"TarGz https://github.com/roc-lang/roc/releases/download/0.1.0/roc-macos_apple_silicon-0.1.0.tar.gz roc-macos_apple_silicon-0.1.0/roc",
	"TarGz https://github.com/roc-lang/roc/releases/download/0.1.0/roc-macos_x86_64-0.1.0.tar.gz roc-macos_x86_64-0.1.0/roc",
	"Zip https://github.com/roc-lang/roc/releases/download/0.1.0/roc-windows_x86_64-0.1.0.zip roc-windows_x86_64-0.1.0/roc.exe",
]

## Keep stable versions distinct from nightly tags and leave unsupported systems unavailable.
expect {
	next = Recipes.roc_release("0.2.1")
	{ version: shown(next("aarch64-darwin")), unsupported: shown(numbered("aarch64-windows")) } == {
		version: "TarGz https://github.com/roc-lang/roc/releases/download/0.2.1/roc-macos_apple_silicon-0.2.1.tar.gz roc-macos_apple_silicon-0.2.1/roc",
		unsupported: "Unavailable",
	}
}

# What it answers is a download URL and a path, though both are assembled.
expect
	["x86_64-linux", "aarch64-linux", "aarch64-darwin", "x86_64-darwin", "x86_64-windows"].all(
		|system|
			match october(system) {
				Archive(url, _, member) => Url.from_quote(url.to_str()) == Ok(url) and member.to_str().ends_with("/roc") or member.to_str().ends_with("/roc.exe")
				_ => False
			},
	)

# A file recipe writes the System, or a part of it, into its template.
expect shown(Recipes.file("https://example.org/releases/1.0/tool-{system}")("aarch64-darwin")) == "File https://example.org/releases/1.0/tool-aarch64-darwin"
expect shown(Recipes.file("https://example.org/{os}/tool-{arch}")("x86_64-windows")) == "File https://example.org/windows/tool-x86_64"
expect shown(Recipes.file("https://example.org/tool")("riscv64-freebsd")) == "File https://example.org/tool"

# The latest nightly's recipe is roc_nightly's for a nightly's tag, and answers
# nothing for any other tag.
expect shown((Recipes.roc_latest_nightly.recipe)("nightly-2026-10-04-130536d")("x86_64-linux")) == shown(october("x86_64-linux"))
expect shown((Recipes.roc_latest_nightly.recipe)("v1.0")("x86_64-linux")) == "Unavailable"
expect Recipes.roc_latest_nightly.repository.to_str() == "https://github.com/roc-lang/nightlies"
