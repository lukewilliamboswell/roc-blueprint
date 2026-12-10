import cli.Path
import Bundle
import Examples
import Integrity
import Process
import Release
import SbomFixtures
import Script

## The files a release publishes, gathered into one directory so the job that
## publishes them needs no script and no knowledge of where each was built.
##
## The names of the binaries and of their checksum file are a contract.
## Native executables include the release version before any `.exe` extension:
## `blueprint-<system>-<version>[.exe]` and `blueprint-sbom-<system>-<version>[.exe]`.
## Callers copy or check the SHA-256 values from `blueprint.sha256`, which lists
## the CLI binaries followed by the SBOM tool binaries.
Assets := [].{

	## The CLI binaries of `version`, in the order `blueprint.sha256` lists them.
	binaries : Str -> List(Str)
	binaries = |version| Release.systems.map(|released| Release.versioned_binary_name("blueprint", released.system, version))

	## The SBOM tool binaries of `version`, listed after the CLI's.
	tool_binaries : Str -> List(Str)
	tool_binaries = |version| Release.systems.map(|released| Release.versioned_binary_name("blueprint-sbom", released.system, version))

	## Every binary `blueprint.sha256` lists for `version`, in its order.
	summed : Str -> List(Str)
	summed = |version| binaries(version).concat(tool_binaries(version))

	checksums = "blueprint.sha256"

	## The user-level installers attached to every release and published on the
	## documentation site.
	installers = ["install.sh", "install.ps1"]

	## Where the assets are gathered, and the list of their names beside it.
	directory = "dist/release"
	list_file = "dist/release-assets.txt"

	docs_archive : Str -> Str
	docs_archive = |version| "roc-blueprint-docs-${version}.zip"

	manual : Str -> Str
	manual = |version| "roc-blueprint-${version}.pdf"

	## Every asset of a release, by name, in byte order.
	inventory : { version : Str, platform_bundle : Str, core_bundle : Str, tool_bundle : Str } -> List(Str)
	inventory = |release| {
		all_binaries = summed(release.version)
		Process.sorted(
			all_binaries.concat(sidecars_of(all_binaries)).concat(sidecars_of([release.platform_bundle, release.core_bundle, release.tool_bundle])).concat(installers).concat([
				checksums,
				release.platform_bundle,
				release.core_bundle,
				release.tool_bundle,
				"${Examples.archive_name(release.version)}.zip",
				"${SbomFixtures.archive_name(release.version)}.zip",
				docs_archive(release.version),
				manual(release.version),
			]),
		)
	}

	## What breaks the contract in a list of asset names and the text of the
	## checksum file for `version`, or "" when nothing does.
	contract_problem : Str, List(Str), Str -> Str
	contract_problem = |version, names, sums| {
		all_binaries = summed(version)
		required = all_binaries.concat([checksums]).concat(installers)
		missing = required.keep_if(|name| !names.contains(name))
		others = names.keep_if(|name| name.starts_with("blueprint") and !all_binaries.contains(name) and name != checksums and !sidecars_of(all_binaries).contains(name))
		listed = Process.lines(sums).map(|line| line.split_on("  ").last() ?? "")
		malformed = Process.lines(sums).keep_if(|line| !checksum_line(line))
		if !missing.is_empty() {
			"the release must hold ${Str.join_with(missing, ", ")}"
		} else if !others.is_empty() {
			"the release must hold no other blueprint binary or checksum file: ${Str.join_with(others, ", ")}"
		} else if listed != all_binaries or !malformed.is_empty() {
			"${checksums} must hold one `<sha256>  <name>` line for each of ${Str.join_with(all_binaries, ", ")}, in that order"
		} else {
			""
		}
	}

	## Archive the rendered site, the manual and API reference a release was
	## built with, as `dist/roc-blueprint-docs-<version>.zip`.
	package_docs! : Str, Str, Str => Try({}, _)
	package_docs! = |root, version, site| {
		Process.check!(Path.is_file!(Path.utf8("${site}/index.html")) ?? False, "${site} holds no index.html: render the manual first")?
		archive = "${root}/dist/${docs_archive(version)}"
		Path.create_all!(Path.utf8("${root}/dist"))?
		if Path.exists!(Path.utf8(archive))? {
			Path.delete!(Path.utf8(archive))?
		}
		_ = Process.succeed!(Process.command("zip", ["-q", "-r", "-X", archive, "."], site))?
		Script.pass!("wrote dist/${docs_archive(version)}")
	}

	## Gather the assets of the release of `version` into `dist/release/`,
	## with the manual `pdf` under its released name, and list them.
	collect! : Str, Str, Str => Try({}, _)
	collect! = |root, version, pdf| {
		list = Path.read_utf8!(Path.utf8("${root}/dist/bundles.txt"))?
		(platform_bundle, core_bundle) = match (Bundle.archive(list, "roc-blueprint"), Bundle.archive(list, "roc-blueprint-core")) {
			(Ok(first), Ok(second)) => (first, second)
			_ => return Script.fail!("dist/bundles.txt does not list both bundles: run scripts/bundle.roc ${version}")
		}
		tool_bundle = Bundle.archive(list, "roc-blueprint-sbom").map_err(|_| ScriptFailed)?
		names = inventory({ version, platform_bundle, core_bundle, tool_bundle })
		gathered = "${root}/${directory}"
		if Path.exists!(Path.utf8(gathered))? {
			Path.delete_all!(Path.utf8(gathered))?
		}
		Path.create_all!(Path.utf8(gathered))?
		for name in names {
			source = if (name == manual(version)) pdf else if (installers.contains(name)) "${root}/${name}" else "${root}/dist/${name}"
			if !(Path.is_file!(Path.utf8(source)) ?? False) {
				return Script.fail!("${source} does not exist, so the release would lack ${name}")
			}
			Path.copy!(Path.utf8(source), Path.utf8("${gathered}/${name}"))?
		}

		sums = Path.read_utf8!(Path.utf8("${gathered}/${checksums}"))?
		reason = contract_problem(version, names, sums)
		Process.check!(reason.is_empty(), reason)?
		for name in summed(version) {
			line = Release.checksum_line(name, Path.read_bytes!(Path.utf8("${gathered}/${name}"))?)
			Process.check!(sums.contains(line), "${checksums} does not hold the SHA-256 of the ${name} being released")?
		}

		Path.write_utf8!(Path.utf8("${root}/${list_file}"), "${Str.join_with(names, "\n")}\n")?
		Script.pass!("gathered ${names.len().to_str()} assets in ${directory}:\n${Str.join_with(names, "\n")}")
	}
}

## Each subject's SBOM sidecars of one inventory: SPDX 3.0.1, SPDX 2.3 and
## CycloneDX 1.7, and the evidence manifest that lists them by digest and size.
sidecars_of : List(Str) -> List(Str)
sidecars_of = |subjects| subjects.fold([], |all, name| all.concat(["${name}.spdx.json", "${name}.spdx-2.3.json", "${name}.cdx.json", "${name}.sbom-manifest.json"]))

## `<64 lowercase hex digits>  <name>`, as `sha256sum -c` reads it.
checksum_line : Str -> Bool
checksum_line = |line|
	match line.split_on("  ") {
		[digest, name] => !name.is_empty() and digest.to_utf8().len() == 64 and digest.to_utf8().all(|byte| (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))
		_ => False
	}

sums_sample = Str.join_with(Assets.summed("0.5.0").map(|name| Release.checksum_line(name, name.to_utf8())), "")

names_sample = Assets.inventory({ version: "0.5.0", platform_bundle: "Abc.tar.zst", core_bundle: "roc-blueprint-core-Def.tar.zst", tool_bundle: "roc-blueprint-sbom-Tool.tar.zst" })

expect names_sample == ["Abc.tar.zst", "Abc.tar.zst.cdx.json", "Abc.tar.zst.sbom-manifest.json", "Abc.tar.zst.spdx-2.3.json", "Abc.tar.zst.spdx.json", "blueprint-aarch64-darwin-0.5.0", "blueprint-aarch64-darwin-0.5.0.cdx.json", "blueprint-aarch64-darwin-0.5.0.sbom-manifest.json", "blueprint-aarch64-darwin-0.5.0.spdx-2.3.json", "blueprint-aarch64-darwin-0.5.0.spdx.json", "blueprint-aarch64-linux-0.5.0", "blueprint-aarch64-linux-0.5.0.cdx.json", "blueprint-aarch64-linux-0.5.0.sbom-manifest.json", "blueprint-aarch64-linux-0.5.0.spdx-2.3.json", "blueprint-aarch64-linux-0.5.0.spdx.json", "blueprint-sbom-aarch64-darwin-0.5.0", "blueprint-sbom-aarch64-darwin-0.5.0.cdx.json", "blueprint-sbom-aarch64-darwin-0.5.0.sbom-manifest.json", "blueprint-sbom-aarch64-darwin-0.5.0.spdx-2.3.json", "blueprint-sbom-aarch64-darwin-0.5.0.spdx.json", "blueprint-sbom-aarch64-linux-0.5.0", "blueprint-sbom-aarch64-linux-0.5.0.cdx.json", "blueprint-sbom-aarch64-linux-0.5.0.sbom-manifest.json", "blueprint-sbom-aarch64-linux-0.5.0.spdx-2.3.json", "blueprint-sbom-aarch64-linux-0.5.0.spdx.json", "blueprint-sbom-x86_64-darwin-0.5.0", "blueprint-sbom-x86_64-darwin-0.5.0.cdx.json", "blueprint-sbom-x86_64-darwin-0.5.0.sbom-manifest.json", "blueprint-sbom-x86_64-darwin-0.5.0.spdx-2.3.json", "blueprint-sbom-x86_64-darwin-0.5.0.spdx.json", "blueprint-sbom-x86_64-linux-0.5.0", "blueprint-sbom-x86_64-linux-0.5.0.cdx.json", "blueprint-sbom-x86_64-linux-0.5.0.sbom-manifest.json", "blueprint-sbom-x86_64-linux-0.5.0.spdx-2.3.json", "blueprint-sbom-x86_64-linux-0.5.0.spdx.json", "blueprint-sbom-x86_64-windows-0.5.0.exe", "blueprint-sbom-x86_64-windows-0.5.0.exe.cdx.json", "blueprint-sbom-x86_64-windows-0.5.0.exe.sbom-manifest.json", "blueprint-sbom-x86_64-windows-0.5.0.exe.spdx-2.3.json", "blueprint-sbom-x86_64-windows-0.5.0.exe.spdx.json", "blueprint-x86_64-darwin-0.5.0", "blueprint-x86_64-darwin-0.5.0.cdx.json", "blueprint-x86_64-darwin-0.5.0.sbom-manifest.json", "blueprint-x86_64-darwin-0.5.0.spdx-2.3.json", "blueprint-x86_64-darwin-0.5.0.spdx.json", "blueprint-x86_64-linux-0.5.0", "blueprint-x86_64-linux-0.5.0.cdx.json", "blueprint-x86_64-linux-0.5.0.sbom-manifest.json", "blueprint-x86_64-linux-0.5.0.spdx-2.3.json", "blueprint-x86_64-linux-0.5.0.spdx.json", "blueprint-x86_64-windows-0.5.0.exe", "blueprint-x86_64-windows-0.5.0.exe.cdx.json", "blueprint-x86_64-windows-0.5.0.exe.sbom-manifest.json", "blueprint-x86_64-windows-0.5.0.exe.spdx-2.3.json", "blueprint-x86_64-windows-0.5.0.exe.spdx.json", "blueprint.sha256", "install.ps1", "install.sh", "roc-blueprint-0.5.0.pdf", "roc-blueprint-core-Def.tar.zst", "roc-blueprint-core-Def.tar.zst.cdx.json", "roc-blueprint-core-Def.tar.zst.sbom-manifest.json", "roc-blueprint-core-Def.tar.zst.spdx-2.3.json", "roc-blueprint-core-Def.tar.zst.spdx.json", "roc-blueprint-docs-0.5.0.zip", "roc-blueprint-examples-0.5.0.zip", "roc-blueprint-sbom-Tool.tar.zst", "roc-blueprint-sbom-Tool.tar.zst.cdx.json", "roc-blueprint-sbom-Tool.tar.zst.sbom-manifest.json", "roc-blueprint-sbom-Tool.tar.zst.spdx-2.3.json", "roc-blueprint-sbom-Tool.tar.zst.spdx.json", "roc-blueprint-sbom-fixtures-0.5.0.zip"]

# The contract is these names, whatever systems the build script lists.
expect Assets.binaries("0.5.0") == Release.systems.map(|released| Release.versioned_binary_name("blueprint", released.system, "0.5.0"))
expect Assets.binaries("0.5.0") == ["blueprint-x86_64-linux-0.5.0", "blueprint-aarch64-linux-0.5.0", "blueprint-aarch64-darwin-0.5.0", "blueprint-x86_64-darwin-0.5.0", "blueprint-x86_64-windows-0.5.0.exe"] and Assets.checksums == "blueprint.sha256"
expect Assets.tool_binaries("0.5.0") == Release.systems.map(|released| Release.versioned_binary_name("blueprint-sbom", released.system, "0.5.0"))
expect Assets.summed("0.5.0") == Release.published.fold([], |all, program| all.concat(Release.systems.map(|released| Release.versioned_binary_name(program, released.system, "0.5.0"))))

expect Assets.contract_problem("0.5.0", names_sample, sums_sample) == ""
expect Assets.contract_problem("0.5.0", names_sample.keep_if(|name| name != "blueprint-aarch64-linux-0.5.0"), sums_sample) == "the release must hold blueprint-aarch64-linux-0.5.0"
expect Assets.contract_problem("0.5.0", names_sample.keep_if(|name| name != "blueprint-sbom-x86_64-windows-0.5.0.exe"), sums_sample) == "the release must hold blueprint-sbom-x86_64-windows-0.5.0.exe"
expect Assets.contract_problem("0.5.0", names_sample.keep_if(|name| name != "install.ps1"), sums_sample) == "the release must hold install.ps1"
# The CLI's lines come first: a setup action that reads the file by name is unaffected, and nothing else may move.
expect Assets.contract_problem("0.5.0", names_sample, Str.join_with(Assets.tool_binaries("0.5.0").concat(Assets.binaries("0.5.0")).map(|name| Release.checksum_line(name, name.to_utf8())), "")) != ""
expect Assets.contract_problem("0.5.0", names_sample, Str.join_with(Assets.binaries("0.5.0").map(|name| Release.checksum_line(name, name.to_utf8())), "")) != ""
expect Assets.contract_problem("0.5.0", names_sample.keep_if(|name| name != "blueprint.sha256"), sums_sample) == "the release must hold blueprint.sha256"
expect Assets.contract_problem("0.5.0", names_sample.concat(["blueprint-x86_64-linux-0.5.0.tar.gz"]), sums_sample) == "the release must hold no other blueprint binary or checksum file: blueprint-x86_64-linux-0.5.0.tar.gz"
expect Assets.contract_problem("0.5.0", names_sample.concat(["blueprint.sha512"]), sums_sample) != ""

# A checksum file that lists other names, another order or another format is refused.
expect Assets.contract_problem("0.5.0", names_sample, "${sums_sample}${Release.checksum_line("blueprint-riscv64-linux-0.5.0", [])}") != ""
expect Assets.contract_problem("0.5.0", names_sample, sums_sample.replace_each("  blueprint-x86_64-linux-0.5.0", " *blueprint-x86_64-linux-0.5.0")) != ""
expect Assets.contract_problem("0.5.0", names_sample, "") != ""
