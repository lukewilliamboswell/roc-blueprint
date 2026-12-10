import cli.Path
import SbomFiles
import cli.Stdout
import cli.Utc
import Process
import core.Manifest
import core.Sbom
import core.Sidecar
import core.JsonData
import compilers.Bootstrap
import Bundle
import Integrity
import Release
import "../../sbom/basic-cli-cargo.json" as cargo_json : Str
import "../../sbom/upstream/basic-cli-Cargo.lock" as cargo_lock_fixture : Str
import "../../blueprint-cli/compiler-version" as compiler_version : Str
import "../../blueprint-platform/main.roc" as platform_recipe : Str
import "../../flake.lock" as flake_lock_json : Str
import "../../link-inputs.lock.json" as native_json : Str

## Reviewed composition of this repository's actual release subjects. The
## upstream Cargo graph is supplemental metadata, never a resolver pin file.
ReleaseSbom := [].{
	Cargo : { components : List(Sbom.Component), relationships : List(Sbom.Edge) }

	## What a release subject is: the CLI executable, which embeds its
	## compiler; the standalone SBOM tool executable, which embeds none; or a
	## Roc source bundle, which ships no executable.
	Kind : [Cli, Tool, Source]

	FlakeNode : { locked : Try({ owner : Str, repo : Str, rev : Str, narHash : Str }, [Missing]) }
	Native : { source : { sha : Str }, release : Str, repository : Str, artifacts : { all : { sha256 : Str } } }

	## Default reproducible generation context comes from the selected commit,
	## never the wall clock. Four-argument command permits explicit corrections.
	from_git! : Str, Str => Try({}, _)
	from_git! = |root, version| {
		commit = Process.succeed!(Process.command("git", ["rev-parse", "HEAD"], root))?.stdout.trim()
		time = Process.succeed!(Process.command("git", ["show", "-s", "--format=%ct", commit], root))?.stdout.trim()
		epoch = I128.from_str(time).map_err(|_| Invalid("invalid source commit timestamp"))?
		created = Utc.from_millis_since_epoch(epoch * 1000).to_iso_8601()
		run!(root, version, created, commit, "1")
	}

	run! : Str, Str, Str, Str, Str => Try({}, _)
	run! = |root, version, created, commit, revision| {
		if !Integrity.is_hex(commit, 40) {
			return Err(Invalid("source commit must be exact 40-character revision"))
		}
		cargo : Cargo
		cargo = Json.parse(Sbom.normalize_input(cargo_json) ?? crash "invalid reviewed Cargo JSON").map_err(|_| Invalid("invalid reviewed Cargo graph"))?
		native : Native
		native = Json.parse(native_json.replace_each("\"targets\"", "\"artifacts\"")).map_err(|_| Invalid("invalid linker-input authority"))?
		actual_tag = Path.read_utf8!(Path.utf8("${root}/blueprint-cli/compiler-version"))?
		if actual_tag.trim() != "nightly-2026-12-09-43f9ac8" {
			return Err(Invalid("compiler changed: review full source revision and native closure declaration"))
		}
		if native.source.sha != "99649586217e36d251b6ebf7ee0a5d1593b19c20" {
			return Err(Invalid("native linker authority changed: review supplemental versions/relationships"))
		}
		_ = reviewed_imports!(root)?
		_ = review_cargo!(root, cargo)?
		for released in Release.systems {
			filename = Release.versioned_binary_name("blueprint", released.system, version)
			composition = binary_composition(version, commit, released.system, cargo)?
			write!(root, Cli, filename, version, released.system, composition, created, commit, revision)?
		}
		for released in Release.systems {
			filename = Release.versioned_binary_name("blueprint-sbom", released.system, version)
			composition = tool_binary_composition(version, commit, released.system, cargo)
			write!(root, Tool, filename, version, released.system, composition, created, commit, revision)?
		}
		bundles = Path.read_utf8!(Path.utf8("${root}/dist/bundles.txt"))?
		for name in ["roc-blueprint", "roc-blueprint-core", "roc-blueprint-sbom"] {
			filename = Bundle.archive(bundles, name).map_err(|_| Invalid("missing source bundle"))?
			composition = if (name == "roc-blueprint-sbom") tool_composition(version, commit, cargo) else source_composition(name, version, commit, native)
			write!(root, Source, filename, version, "source", composition, created, commit, revision)?
		}
		Ok({})
	}

	binary_composition : Str, Str, Str, Cargo -> Try(Sbom.Composition, [Invalid(Str)])
	binary_composition = |version, commit, target, cargo| {
		compiler = Bootstrap.compiler(compiler_version.trim(), target).map_err(|_| Invalid("missing embedded compiler target"))?
		base = { ..component("blueprint", "Blueprint CLI", version, "https://github.com/lukewilliamboswell/roc-blueprint/tree/${commit}", "UPL-1.0", target), kind: "application" }
		embedded = { ..component("roc-embedded", "Roc compiler distribution", compiler_version.trim(), compiler.urls.first() ?? "NOASSERTION", "UPL-1.0", target), kind: "file", sha256: compiler.sha256, modified: "Unmodified target archive embedded in executable; checksum describes archive bytes, not extracted roc executable" }
		builder = { ..component("roc-builder", "Roc build compiler", compiler_version.trim(), "https://github.com/roc-lang/roc/tree/43f9ac8ad41de5e4d0deef2460573f902dabf4af", "UPL-1.0", ""), kind: "application" }
		weaver = component("weaver", "weaver", "0.9.0", "https://github.com/lukewilliamboswell/weaver/releases/download/0.9.0/7j6KBFBEZ8pNMLQHkx9xiwyZ2PmwQPgKNDPUih6gKe77.tar.zst", "NOASSERTION", target)
		host = host_closure(base.id, target, cargo)
		components = [base, embedded, builder, weaver, json_parser(target), json_unicode(target)].concat(host.components)
		relationships = [
			edge("Subject", base.id, "contains", "Compiled application sources"),
			edge(base.id, embedded.id, "contains", "compiler-archive List(U8) import"),
			build_dependency("Subject", builder.id, "Release cross compiler, distinct from embedded target archive"),
			edge(base.id, "http", "contains", "Explicit Roc package import"),
			edge(base.id, weaver.id, "contains", "Explicit Roc package import"),
			edge(base.id, "roc-parser", "contains", "JsonValue codec imported through core.JsonData"),
			json_unicode_edge,
		].concat(host.relationships)
		coverage = [addressed_gap("native-and-compiler-closure", "Subject", "assembly", "Roc archive native/compiler dependencies and exact basic-cli Cargo feature/target linkage are not exposed by committed upstream release inventories; Cargo graph is available resolution metadata, not a claim every crate ships"), gap("licenses", "Cargo registry license expressions and compiler distribution constituent notices not fully inventoried; NOASSERTION retained explicitly")]
		Ok({ profile: Sbom.profile, imported_documents: [], unavailable_sboms: [], components, relationships, coverage, inputs: [] })
	}

	## The standalone SBOM tool as a native executable for `target`: its
	## wrapper, I/O module and the core modules they import, compiled in,
	## and the basic-cli host. It embeds no compiler archive and imports no
	## package of the CLI's own.
	tool_binary_composition : Str, Str, Str, Cargo -> Sbom.Composition
	tool_binary_composition = |version, commit, target, cargo| {
		base = { ..component("blueprint-sbom", "Blueprint SBOM tool", version, "https://github.com/lukewilliamboswell/roc-blueprint/tree/${commit}/scripts", "UPL-1.0", target), kind: "application" }
		builder = { ..component("roc-builder", "Roc build compiler", compiler_version.trim(), "https://github.com/roc-lang/roc/tree/43f9ac8ad41de5e4d0deef2460573f902dabf4af", "UPL-1.0", ""), kind: "application" }
		host = host_closure(base.id, target, cargo)
		components = [base, builder, json_parser(target), json_unicode(target)].concat(host.components)
		relationships = [
			edge("Subject", base.id, "contains", "Compiled scripts/sbom.roc, scripts/src/SbomFiles.roc and the core modules they import"),
			build_dependency("Subject", builder.id, "Release cross compiler; no compiler archive is embedded"),
			edge(base.id, "roc-parser", "contains", "JsonValue codec imported through core.JsonData"),
			json_unicode_edge,
		].concat(host.relationships)
		coverage = [addressed_gap("native-closure", "Subject", "assembly", "Exact basic-cli Cargo feature/target linkage is not exposed by committed upstream release inventories; Cargo graph is available resolution metadata, not a claim every crate ships"), gap("licenses", "Cargo registry license expressions not fully inventoried; NOASSERTION retained explicitly")]
		{ profile: Sbom.profile, imported_documents: [], unavailable_sboms: [], components, relationships, coverage, inputs: [] }
	}

	## The native basic-cli host every released executable links, contained
	## by `base_id`, with what it contains and depends on: the crates of its
	## Cargo graph, SQLite, the Rust standard library, the HTTP package its
	## platform module imports and the target's operating-system runtime.
	host_closure : Str, Str, Cargo -> { components : List(Sbom.Component), relationships : List(Sbom.Edge) }
	host_closure = |base_id, target, cargo| {
		host = component("basic-cli", "basic-cli", "0.28.1", "https://github.com/roc-lang/basic-cli/tree/4bc39663b90e5117e3fd5e4fbb740e7138df5965", "UPL-1.0", target)
		http = component("http", "roc-lang/http", "1.0.0", "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst", "UPL-1.0", target)
		crate_components = cargo.components.map(|entry| { ..entry, target })
		crate_edges = crate_components.map(|entry| edge("basic-cli", entry.id, "other", "Available Cargo.lock graph; conditional/build-only membership is not containment evidence"))
		std = component("rust-std", "Rust standard library", "1.97.1", "https://github.com/rust-lang/rust/tree/1.97.1", "MIT OR Apache-2.0", target)
		sqlite = component("sqlite", "SQLite", "3.49.1", "https://www.sqlite.org/2025/sqlite-amalgamation-3490100.zip", "LicenseRef-SQLite-Public-Domain", target)
		sqlite_declared = { ..sqlite, license_url: "https://www.sqlite.org/copyright.html" }
		runtime = if target.ends_with("linux") {
			component("os-runtime", "musl libc", "NOASSERTION", "https://github.com/roc-lang/basic-cli/tree/4bc39663b90e5117e3fd5e4fbb740e7138df5965/platform/targets/${if (target == "x86_64-linux") "x64musl" else "arm64musl"}", "MIT", target)
		} else if target.ends_with("windows") {
			{ ..component("os-runtime", "Windows UCRT and system DLLs", "NOASSERTION", "NOASSERTION", "LicenseRef-Windows-System-Terms", target), identity: "urn:blueprint:runtime:windows-system-dlls", license_url: "https://www.microsoft.com/licensing/terms/", producer: "Organization: Microsoft" }
		} else {
			{ ..component("os-runtime", "macOS libSystem", "NOASSERTION", "NOASSERTION", "LicenseRef-Apple-System-Terms", target), identity: "urn:blueprint:runtime:macos-libSystem", license_url: "https://www.apple.com/legal/sla/", producer: "Organization: Apple" }
		}
		{
			components: [host, http, std, sqlite_declared, runtime].concat(crate_components),
			relationships: [
				edge(base_id, host.id, "contains", "Pinned platform native host linked into the executable"),
				edge(host.id, http.id, "dependsOn", "Transitive import in pinned basic-cli main.roc"),
				edge(host.id, std.id, "contains", "Rust staticlib platform host"),
				edge(host.id, runtime.id, if (target.ends_with("linux")) "contains" else "dependsOn", if (target.ends_with("linux")) "Platform declares static musl libc inputs; exact libc source version not exposed in upstream asset inventory" else "Native platform invokes runtime libraries supplied by the target operating system; they are external dependencies"),
				edge("cargo-libsqlite3-sys-0.33.0", sqlite.id, "contains", "Bundled feature in pinned Cargo.toml; sqlite3.h in SHA256-verified crate declares 3.49.1"),
			].concat(crate_edges).concat(cargo.relationships),
		}
	}

	tool_composition : Str, Str, Cargo -> Sbom.Composition
	tool_composition = |version, commit, cargo| {
		own = component("sources", "roc-blueprint-sbom", version, "https://github.com/lukewilliamboswell/roc-blueprint/tree/${commit}/scripts", "UPL-1.0", "")
		core = component("core", "roc-blueprint-core", version, "https://github.com/lukewilliamboswell/roc-blueprint/tree/${commit}/blueprint-core", "UPL-1.0", "")
		compiler = { ..component("roc-builder", "Roc source-app compiler", compiler_version.trim(), "https://github.com/roc-lang/roc/tree/43f9ac8ad41de5e4d0deef2460573f902dabf4af", "UPL-1.0", ""), kind: "application" }
		host = component("basic-cli", "basic-cli", "0.28.1", "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst", "UPL-1.0", "")
		http = component("http", "roc-lang/http", "1.0.0", "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst", "UPL-1.0", "")
		sqlite = { ..component("sqlite", "SQLite", "3.49.1", "https://www.sqlite.org/2025/sqlite-amalgamation-3490100.zip", "LicenseRef-SQLite-Public-Domain", ""), license_url: "https://www.sqlite.org/copyright.html" }
		std = component("rust-std", "Rust standard library", "1.97.1", "https://github.com/rust-lang/rust/tree/1.97.1", "MIT OR Apache-2.0", "")
		{
			profile: Sbom.profile,
			imported_documents: [],
			unavailable_sboms: [],
			components: [own, core, compiler, host, http, sqlite, std, json_parser(""), json_unicode("")].concat(cargo.components),
			relationships: [json_unicode_edge, edge(core.id, "roc-parser", "dependsOn", "Released core imports the JsonValue codec"), edge("Subject", own.id, "contains", "Exactly scripts/sbom.roc and src/SbomFiles.roc; staged main filename and dependency/compiler pins only"), edge(own.id, core.id, "dependsOn", "Released core bundle, fetched separately by Roc"), edge(own.id, host.id, "dependsOn", "Pinned native CLI platform, fetched separately by Roc"), edge(host.id, http.id, "dependsOn", "Pinned platform imports the HTTP package"), build_dependency("Subject", compiler.id, "roc bundle produces the delivered source-app archive"), edge(own.id, compiler.id, "dependsOn", "App source requires the explicit matching compiler to run"), edge(host.id, std.id, "contains", "Platform bundle distributes Rust staticlib native hosts"), edge("cargo-libsqlite3-sys-0.33.0", sqlite.id, "contains", "Pinned bundled SQLite source in verified Rust crate")].concat(cargo.components.map(|entry| edge(host.id, entry.id, "other", "Upstream platform Cargo resolution candidate; native target/features/role unresolved"))).concat(cargo.relationships),
			coverage: [addressed_gap("upstream-platform-closure", "basic-cli", "assembly", "App ships only its wrapper/I/O source and fetches core/basic-cli later; available Cargo graph retained, exact native target/feature/license closure remains incomplete")],
			inputs: [],
		}
	}

	## Expand measured physical linker members separately from their shared
	## reviewed runtime sources. One source may produce many target objects;
	## each delivered occurrence has exactly one containment parent.
	linker_members : Sbom.Composition, List(Sbom.Member), Str -> Try(Sbom.Composition, Str)
	linker_members = |composition, members, release_url| {
		archive = Sbom.archive_members("sources", members)?
		var $components = composition.components
		var $edges = composition.relationships
		var $inputs = composition.inputs
		for declared in archive.components {
			member = declared.name
			member_id = declared.id
			member_target = match (member.split_on("/").get(1) ?? "") {
				"x64musl" => "x86_64-linux"
				"arm64musl" => "aarch64-linux"
				"x64mac" => "x86_64-darwin"
				"arm64mac" => "aarch64-darwin"
				"x64win" => "x86_64-windows"
				other => other
			}
			member_component = { ..declared, target: member_target, identity: "urn:blueprint:linker-member:${member}:${declared.sha256}", modified: "Member ${member} in ${release_url}; checksum names member bytes, not containing archive" }
			$components = $components.append(member_component)
			$edges = $edges.append(edge("sources", member_id, "contains", "Exact member named by Bundle.target_inputs and copied into platform source bundle; digest is member bytes"))
			runtime_id = if member.ends_with("/libc.a") or member.ends_with("/rcrt1.o") {
				"musl"
			} else if member.ends_with("/libzigc.a") or member.ends_with("/libcompiler_rt.a") {
				"zig-runtime"
			} else if member.ends_with("/msvc_runtime.lib") {
				"msvc-runtime"
			} else ""
			if !runtime_id.is_empty() {
				runtime = composition.components.find_first(|entry| entry.id == runtime_id).map_err(|_| "missing reviewed linker runtime ${runtime_id}")?
				occurrence_id = "${member_id}-runtime"
				occurrence = { ..runtime, id: occurrence_id, target: member_target, identity: "urn:blueprint:runtime-occurrence:${member}:${declared.sha256}:${runtime_id}", sha256: "", modified: "Runtime code occurrence inside ${member}; reviewed source identity ${runtime.identity}; the containing member digest does not identify runtime-only bytes" }
				$components = $components.append(occurrence)
				$edges = $edges.append(edge(member_id, occurrence_id, "contains", "Pinned runtime producer identifies ${runtime.name} ${runtime.version}; distinct code occurrence within this delivered linker member"))
				$edges = $edges.append(edge(runtime_id, occurrence_id, "hasVariant", "Target-specific runtime occurrence produced from the same reviewed runtime source; source and delivered member identities remain separate"))
				$edges = $edges.concat(composition.relationships.keep_if(|relation| relation.from == runtime_id and relation.relation == "dependsOn").map(|relation| { ..relation, from: occurrence_id }))
			}
			origin_id = if (member.ends_with("/libhost.a") or member.ends_with("/host.lib")) "sources" else "linker-inputs"
			$edges = $edges.append(edge(origin_id, member_id, "generates", "First-party host or verified extracted upstream archive member; different byte identities remain separate"))
			$inputs = $inputs.append({ input: "platform-member:${member}:${declared.sha256}", component: member_id, reason: "Actual recipe-declared delivered linker member; input archive hash is recorded separately" })
		}
		Ok({ ..composition, components: $components, relationships: $edges, inputs: $inputs })
	}

	source_composition : Str, Str, Str, Native -> Sbom.Composition
	source_composition = |name, version, commit, native| {
		own = component("sources", name, version, "https://github.com/lukewilliamboswell/roc-blueprint/tree/${commit}/${if (name == "roc-blueprint") "blueprint-platform" else "blueprint-core"}", "UPL-1.0", "")
		compiler = { ..component("roc-builder", "Roc bundle compiler", compiler_version.trim(), "https://github.com/roc-lang/roc/tree/43f9ac8ad41de5e4d0deef2460573f902dabf4af", "UPL-1.0", ""), kind: "application" }
		base = [own, compiler]
		edges = [edge("Subject", own.id, "contains", "Source files in content-addressed Roc bundle"), build_dependency("Subject", compiler.id, "roc bundle generates archive; compiler not shipped in source bundle")]
		if name == "roc-blueprint-core" {
			{ profile: Sbom.profile, imported_documents: [], unavailable_sboms: [], components: base.concat([json_parser(""), json_unicode("")]), relationships: edges.concat([edge(own.id, "roc-parser", "dependsOn", "JsonValue codec fetched separately by Roc"), json_unicode_edge]), coverage: [{ scope: "roc-import-closure", component: "sources", aspect: "dependencies", status: "complete", reason: "Core imports roc-parser JsonValue; its package header also fetches Unicode during dependency resolution, though no Unicode modules are used by JsonValue; compiler supplied separately", contact }], inputs: [] }
		} else {
			inputs_base = { ..component("linker-inputs", "Roc/Zig linker-input archive", native.source.sha, "https://github.com/${native.repository}/releases/download/${native.release}/link-inputs-all.tar", "NOASSERTION", ""), kind: "file" }
			inputs = { ..inputs_base, sha256: native.artifacts.all.sha256 }
			musl = component("musl", "musl libc", "1.2.5", "https://musl.libc.org/releases/musl-1.2.5.tar.gz", "MIT", "")
			zig = component("zig-runtime", "Zig compiler runtime", "0.17.0", "https://github.com/ziglang/zig/tree/0.17.0", "MIT", "")
			core = component("core", "roc-blueprint-core", version, "https://github.com/lukewilliamboswell/roc-blueprint/tree/${commit}/blueprint-core", "UPL-1.0", "")
			msvc = component("msvc-runtime", "Roc MSVC startup runtime", "7d256b954603e1170ee0d6df229c795aba6dc70d", "https://github.com/roc-lang/roc/tree/7d256b954603e1170ee0d6df229c795aba6dc70d/src/default_platform/msvc_runtime", "UPL-1.0", "")
			windows_os = { ..component("windows-os", "Windows system DLLs", "NOASSERTION", "NOASSERTION", "LicenseRef-Windows-System-Terms", ""), identity: "urn:blueprint:runtime:windows-system-dlls", license_url: "https://www.microsoft.com/licensing/terms/", producer: "Organization: Microsoft" }
			macos_os = { ..component("macos-os", "macOS libSystem", "NOASSERTION", "NOASSERTION", "LicenseRef-Apple-System-Terms", ""), identity: "urn:blueprint:runtime:macos-libSystem", license_url: "https://www.apple.com/legal/sla/", producer: "Organization: Apple" }
			{ profile: Sbom.profile, imported_documents: [], unavailable_sboms: [], components: base.concat([inputs, musl, zig, core, msvc, windows_os, macos_os]), relationships: edges.concat([edge(inputs.id, own.id, "generates", "Platform source bundle includes verified extracted members, not the original input archive bytes"), edge(inputs.id, musl.id, "contains", "Pinned producer runtime/sources.json musl_version"), edge(inputs.id, zig.id, "contains", "Pinned producer runtime/sources.json zig_version"), edge(inputs.id, msvc.id, "contains", "Pinned producer linker-inputs/msvc-runtime/UPSTREAM.json"), edge(own.id, core.id, "dependsOn", "Platform references sibling core bundle, fetched later by Roc"), edge(msvc.id, windows_os.id, "dependsOn", "Windows import libraries reference system-provided DLLs; OS bytes are not shipped"), edge(own.id, macos_os.id, "dependsOn", "Bundled macOS native hosts call system-provided libSystem; its version remains unknown")]), coverage: [addressed_gap("native-closure", "sources", "assembly", "Known Linux static runtimes and Windows startup included; Windows import library OS dependencies and compiler-generated host closure require deeper upstream metadata")], inputs: [] }
		}
	}
}

contact = "https://github.com/lukewilliamboswell/roc-blueprint/issues"

gap = |scope, reason| { scope, component: "", aspect: "", status: "incomplete", reason, contact }

addressed_gap = |scope, component_id, aspect, reason| { scope, component: component_id, aspect, status: "incomplete", reason, contact }

# Only JsonValue and its Parser/Utf8/Literal closure are reachable here. The
# package's Unicode-dependent format modules are not imported by this codec.
json_parser : Str -> Sbom.Component
json_parser = |target| component("roc-parser", "roc-parser", "4.0.0", "https://github.com/lukewilliamboswell/roc-parser/releases/download/4.0.0/FZVf39nPJLaMEmchcwTU5rWtMrcipBGbGsTk3nHzvjzk.tar.zst", "UPL-1.0", target)

json_unicode : Str -> Sbom.Component
json_unicode = |target| component("parser-unicode", "roc-lang/unicode", "4.3.0", "https://github.com/roc-lang/unicode/releases/download/4.3.0/7HGaK8HUHMs5judroSmUoS4TjPGZ1kAjPTyPDSCWiSKM.tar.zst", "UPL-1.0", target)

json_unicode_edge : Sbom.Edge
json_unicode_edge = build_dependency("roc-parser", "parser-unicode", "Compiler resolves roc-parser's Unicode package declaration; JsonValue imports no Unicode modules and does not ship their code")

component : Str, Str, Str, Str, Str, Str -> Sbom.Component
component = |id, name, version, download, license, target| { kind: "library", copyright: "NOASSERTION", attribution: "NOASSERTION", package_url: reviewed_package_url(id, name, version), source_refs: reviewed_source_refs(id, download), id: "${id}", name, producer: if (download.contains("github.com/roc-lang/")) "Organization: Roc contributors" else if (download.contains("github.com/lukewilliamboswell/")) "Person: Luke Boswell" else "NOASSERTION", version, identity: "${download}#${version}", download, sha256: "", license, license_url: "", modified: "", target, origin: "reviewed" }

# These package identities are reviewed declarations for this producer, never
# inferred from an arbitrary download URL or a physical archive member.
reviewed_package_url : Str, Str, Str -> Str
reviewed_package_url = |id, name, version| {
	repository = match id {
		"blueprint" | "blueprint-sbom" => "lukewilliamboswell/roc-blueprint"
		"core" => "lukewilliamboswell/roc-blueprint"
		"sources" if ["roc-blueprint", "roc-blueprint-core", "roc-blueprint-sbom"].contains(name) => "lukewilliamboswell/roc-blueprint"
		"roc-parser" => "lukewilliamboswell/roc-parser"
		"parser-unicode" => "roc-lang/unicode"
		"weaver" => "lukewilliamboswell/weaver"
		"basic-cli" => "roc-lang/basic-cli"
		"http" => "roc-lang/http"
		_ => ""
	}
	if repository.is_empty() {
		return ""
	}
	subpath = if (id == "core" or (id == "sources" and name == "roc-blueprint-core")) "#blueprint-core"
	else if (id == "sources" and name == "roc-blueprint") "#blueprint-platform"
	else if (id == "sources" and name == "roc-blueprint-sbom") "#scripts"
	else ""
	"pkg:github/${repository}@${version}${subpath}"
}

# First-party and pinned compiler/host tree locators are explicit recipe
# declarations. Release downloads and arbitrary member locators are not VCS.
reviewed_source_refs : Str, Str -> List(Sbom.SourceRef)
reviewed_source_refs = |id, download| {
	if ["sources", "core", "blueprint", "blueprint-sbom", "roc-builder", "basic-cli"].contains(id)
		and download.starts_with("https://github.com/") and download.contains("/tree/") {
		[{ type: "vcs", url: download }]
	} else []
}

edge : Str, Str, Str, Str -> Sbom.Edge
edge = |from, to, relation, basis| { from, to, relation, scope: "", basis }

## `subject` needs `tool` to be built: SPDX 2.3 `BUILD_DEPENDENCY_OF`.
build_dependency : Str, Str, Str -> Sbom.Edge
build_dependency = |subject, tool, basis| { from: subject, to: tool, relation: "dependsOn", scope: "build", basis }

write! = |root, kind, filename, version, target, composition, created, commit, revision| {
	# The recipe observes release authorities directly; it has no Blueprint Lock.
	observed = reviewed_imports!(root)?
	var $inputs = []
	cargo : ReleaseSbom.Cargo
	cargo = Json.parse(Sbom.normalize_input(cargo_json) ?? crash "invalid reviewed Cargo JSON").map_err(|_| Invalid("invalid Cargo graph"))?
	for crate in cargo.components {
		$inputs = $inputs.append({ input: "cargo:${crate.name}@${crate.version}:${crate.sha256}", component: if (composition.components.any(|entry| entry.id == crate.id)) crate.id else "", reason: if (!composition.components.any(|entry| entry.id == crate.id)) "CLI/release-script runtime resolution candidate excluded from this source software's import closure" else "Pinned upstream Cargo resolution candidate; exact runtime/build/target role recorded separately or incomplete" })
	}
	own_id = match kind {
		Cli => "blueprint"
		Tool => "blueprint-sbom"
		Source => "sources"
	}
	# The tool's sources are a subject of their own twice: compiled into the
	# tool executable, and copied into the source app bundle.
	tool_sources = match kind {
		Cli => False
		Tool => True
		Source => composition.components.any(|entry| entry.name == "roc-blueprint-sbom")
	}
	if tool_sources {
		tool_imports = reviewed_tool_imports!(root)?
		for entry in tool_imports {
			(component_id, reason) = match kind {
				Tool => if (entry.component == "core") (own_id, "Observed standalone wrapper import; the core modules are compiled into the executable") else (entry.component, "Observed standalone wrapper import; the pinned platform host is linked into the executable")
				_ => (entry.component, "Observed standalone wrapper import; staged core URL uses the separately hashed released core bundle")
			}
			$inputs = $inputs.append({ input: "tool-import:${entry.url}", component: component_id, reason })
		}
		for source in ["scripts/sbom.roc", "scripts/src/SbomFiles.roc"] {
			sha = SbomFiles.digest!("${root}/${source}")?
			reason = match kind {
				Tool => "Exact wrapper/I/O source compiled into the executable"
				_ => "Exact copied wrapper/I/O source; only entry filename and core/compiler metadata are staged"
			}
			$inputs = $inputs.append({ input: "tool-source:${source}:${sha}", component: own_id, reason })
		}
	}
	for entry in observed {
		(component_id, reason) = match kind {
			Cli => (entry.component, "Observed CLI package declaration; reviewed composition identifies its role")
			Tool => ("", "CLI import excluded from this separate tool executable")
			Source => ("", "CLI import excluded from this separate source-bundle subject")
		}
		$inputs = $inputs.append({ input: "roc-import:${entry.url}", component: component_id, reason })
	}
	$inputs = $inputs.append({ input: "source-revision:${commit}", component: own_id, reason: "First-party source revision selected for this build" })
	$inputs = $inputs.append({ input: "build-compiler:${compiler_version.trim()}", component: "roc-builder", reason: "Exact compiler is a build input independent of embedded target archive" })
	if target != "source" {
		archive = Bootstrap.compiler(compiler_version.trim(), target).map_err(|_| Invalid("unknown compiler target"))?
		(component_id, reason) = match kind {
			Cli => ("roc-embedded", "Bootstrap table authorizes embedded target archive bytes; not extracted executable digest")
			_ => ("", "The SBOM tool embeds no compiler archive; the bootstrap table's bytes for this target do not ship in it")
		}
		$inputs = $inputs.append({ input: "embedded-archive:${target}:${archive.sha256}", component: component_id, reason })
	}
	native : ReleaseSbom.Native
	native = Json.parse(native_json.replace_each("\"targets\"", "\"artifacts\"")).map_err(|_| Invalid("invalid linker-input authority"))?
	native_id = if (composition.components.any(|entry| entry.id == "linker-inputs")) "linker-inputs" else ""
	$inputs = $inputs.append({ input: "linker-archive:${native.artifacts.all.sha256}", component: native_id, reason: if (native_id.is_empty()) "Separate Blueprint platform linker inputs do not ship in this subject" else "Verified archive selected by committed link-inputs.lock.json" })
	$inputs = $inputs.append({ input: "platform-core-dependency:../blueprint-core/main.roc", component: if (composition.components.any(|entry| entry.id == "core")) "core" else "", reason: "Platform uses sibling core source bundle; unrelated subjects exclude this dependency" })
	flake : { nodes : Dict(Str, ReleaseSbom.FlakeNode) }
	flake = Json.parse(flake_lock_json).map_err(|_| Invalid("invalid flake.lock"))?
	var $tool_components = []
	var $tool_edges = []
	for pair in flake.nodes.to_list() {
		match pair.1.locked {
			Ok(pin) => {
				id = "build-source-${pair.0}"
				input = "build-source:${pair.0}:${pin.rev}:${pin.narHash}"
				tool = { ..component("build-source-${pair.0}", "${pin.owner}/${pin.repo}", pin.rev, "https://github.com/${pin.owner}/${pin.repo}/tree/${pin.rev}", "NOASSERTION", ""), identity: "https://github.com/${pin.owner}/${pin.repo}/tree/${pin.rev}#${pin.narHash}" }
				$tool_components = $tool_components.append(tool)
				$tool_edges = $tool_edges.append(build_dependency("Subject", id, "Build environment source tree pin; NAR hash is not an archive SHA256"))
				$inputs = $inputs.append({ input, component: id, reason: "Committed flake.lock build input; does not establish containment" })
			}
			Err(Missing) => {}
		}
	}
	var $delivered_components = composition.components
	var $delivered_edges = composition.relationships
	if composition.components.any(|entry| entry.id == "core") {
		bundles = Path.read_utf8!(Path.utf8("${root}/dist/bundles.txt"))?
		core_filename = Bundle.archive(bundles, "roc-blueprint-core").map_err(|_| Invalid("missing core source bundle"))?
		core_sha = SbomFiles.digest!("${root}/dist/${core_filename}")?
		$delivered_components = $delivered_components.map(|entry| if (entry.id == "core") { ..entry, download: Bundle.release_url(Bundle.default_repository, version, core_filename), sha256: core_sha, identity: "urn:blueprint:source-bundle:${core_filename}:${core_sha}" } else entry)
	}
	if composition.components.any(|entry| entry.id == "linker-inputs") {
		platform_source = Path.read_utf8!(Path.utf8("${root}/blueprint-platform/main.roc"))?
		members = Bundle.target_inputs(platform_source).map_err(|_| Invalid("platform recipe has no declared linker members"))?
		var $measured_members = []
		for member in members {
			measured = SbomFiles.measure!("${root}/blueprint-platform/${member}")?
			$measured_members = $measured_members.append({ name: member, sha256: measured.sha256, size: measured.size })
		}
		expanded = ReleaseSbom.linker_members({ ..composition, components: $delivered_components, relationships: $delivered_edges, inputs: $inputs }, $measured_members, Bundle.release_url(Bundle.default_repository, version, filename)).map_err(|message| Invalid(message))?
		$delivered_components = expanded.components
		$delivered_edges = expanded.relationships
		$inputs = expanded.inputs
	}
	if target == "source" {
		# The produced archive, not the bundler's argument list, says what a
		# source bundle holds: `roc bundle` packs the files its modules import
		# too. Every member is stated by digest; a declared linker member is
		# an archive member as well, and stays one component.
		members = SbomFiles.archive_members!("${root}/dist/${filename}")?
		archive = Sbom.archive_members("sources", members).map_err(|message| Invalid(message))?
		for member_component in archive.components {
			match $delivered_components.find_first(|entry| entry.id == member_component.id) {
				Ok(declared) =>
					if declared.sha256 != member_component.sha256 {
						return Err(Invalid("archive member ${member_component.name} differs from the declared linker member"))
					}
				Err(_) => {
					$delivered_components = $delivered_components.append(member_component)
					$delivered_edges = $delivered_edges.concat(archive.relationships.keep_if(|relation| relation.to == member_component.id))
				}
			}
		}
		Sbom.members_accounted(members, { ..composition, components: $delivered_components, inputs: $inputs }).map_err(|message| Invalid(message))?
	}
	inventory = Sbom.inspect_declared(target, { ..composition, components: $delivered_components.concat($tool_components), relationships: $delivered_edges.concat($tool_edges), inputs: $inputs }, $inputs.map(|entry| entry.input)).map_err(|message| Invalid(message))?
	measured = SbomFiles.measure!("${root}/dist/${filename}")?
	digest = measured.sha256
	subject = { kind: if (kind == Source) "file" else "application", producer: "NOASSERTION", license: "NOASSERTION", license_url: "", copyright: "NOASSERTION", attribution: "NOASSERTION", filename, version, target, sha256: digest, url: Bundle.release_url(Bundle.default_repository, version, filename) }
	identity = { revision, created, author: "Organization: Roc Blueprint contributors", generator: "Tool: blueprint-sbom-${version}" }
	context = { namespace: Sbom.document_namespace(inventory, subject, identity), revision, created, author: identity.author, generator: identity.generator }
	var $outputs = []
	for rendering in Manifest.renderings {
		rendered : Try(Str, Str)
		rendered = match rendering.format {
			"spdx-3.0.1" => Sbom.render(inventory, subject, context)
			"spdx-2.3" => Sbom.render_spdx2(inventory, subject, context)
			"cyclonedx-1.7" => Sbom.render_cyclonedx(inventory, subject, context)
			_ => Err("unsupported release SBOM format")
		}
		contents = rendered.map_err(|message| Invalid(message))?
		$outputs = $outputs.append({ filename: "${filename}${rendering.suffix}", format: rendering.format, contents })
	}
	inventory_text = "${Json.to_str(inventory)}\n"
	if inventory_text.to_utf8().len() > Sbom.max_json_bytes {
		return Err(InputTooLarge)
	}
	inventory_name = "${filename}.inventory.json"
	manifest_name = "${filename}${Manifest.suffix}"
	manifest = Manifest.render({
		profile: Sbom.profile,
		subject: { filename, version, target, sha256: digest, size: measured.size },
		inventory_sha256: Integrity.digest(inventory_text.to_utf8()),
		context: { namespace: context.namespace, revision, created, generator: context.generator },
		sidecars: $outputs.map(|output| { filename: output.filename, format: output.format, sha256: Integrity.digest(output.contents.to_utf8()), size: output.contents.to_utf8().len() }),
	}).map_err(|message| Invalid(message))?
	# All renderings and the manifest are checked before the first write.
	SbomFiles.require_new_outputs!($outputs.map(|output| "${root}/dist/${output.filename}").concat(["${root}/dist/${inventory_name}", "${root}/dist/${manifest_name}"]))?
	for output in $outputs {
		SbomFiles.write_new!("${root}/dist/${output.filename}", output.contents)?
		Stdout.line!(output.filename)?
	}
	SbomFiles.write_new!("${root}/dist/${inventory_name}", inventory_text)?
	SbomFiles.write_new!("${root}/dist/${manifest_name}", manifest)?
	Stdout.line!(manifest_name)
}

# Fail closed on new or changed imports: availability/composition changes must
# be reviewed alongside this recipe. This evidence is exported in annotations.
reviewed_imports! : Str => Try(List({ url : Str, component : Str }), _)
reviewed_imports! = |root| {
	cli_source = Path.read_utf8!(Path.utf8("${root}/blueprint-cli/main.roc"))?
	platform_source = Path.read_utf8!(Path.utf8("${root}/blueprint-platform/main.roc"))?
	core_source = Path.read_utf8!(Path.utf8("${root}/blueprint-core/main.roc"))?
	header = cli_source.split_on("\n}\n").first() ?? ""
	observed = header.split_on("\n").keep_if(|line| !line.trim().starts_with("#") and line.contains(": ")).map(|line| line.split_on("\"").get(1) ?? "")
	expected = [
		{ url: "../blueprint-core/main.roc", component: "blueprint" },
		{ url: "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst", component: "http" },
		{ url: "../blueprint-nix/main.roc", component: "blueprint" },
		{ url: "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst", component: "basic-cli" },
		{ url: "https://github.com/lukewilliamboswell/weaver/releases/download/0.9.0/7j6KBFBEZ8pNMLQHkx9xiwyZ2PmwQPgKNDPUih6gKe77.tar.zst", component: "weaver" },
	]
	if observed != expected.map(|entry| entry.url) {
		return Err(Invalid("CLI imports changed: review SBOM composition, do not silently omit new inputs"))
	}
	core_imports = core_source.split_on("\n").keep_if(|line| !line.trim().starts_with("#") and line.contains(": \""))
		.map(|line| line.split_on("\"").get(1) ?? "")
	if !platform_source.contains("core: \"../blueprint-core/main.roc\"") or core_imports != [json_parser("").download] {
		return Err(Invalid("source bundle dependencies changed: review SBOM composition"))
	}
	Ok(expected)
}

# Independently check the reviewed supplemental graph against its original
# upstream lock. Dropping a package or edge is an error, not an empty closure.
review_cargo! : Str, ReleaseSbom.Cargo => Try({}, _)
review_cargo! = |root, cargo| {
	text = SbomFiles.read!("${root}/sbom/upstream/basic-cli-Cargo.lock")?
	verify_cargo(text, cargo)
}

verify_cargo : Str, ReleaseSbom.Cargo -> Try({}, [Invalid(Str)])
verify_cargo = |text, cargo| {
	if Integrity.digest(text.to_utf8()) != "0a17d35f62b707c780446e4a2f58e8e4add7bbda889df03e3e8af8e2329622b8" {
		return Err(Invalid("upstream Cargo lock changed: review composition provenance"))
	}
	blocks = text.split_on("[[package]]").drop_first(1)
	var $known = []
	var $edge_count = 0.U64
	for block in blocks {
		name = toml_field(block, "name")
		version = toml_field(block, "version")
		if name != "roc_host" {
			entry = cargo.components.find_first(|candidate| candidate.name == name and candidate.version == version).map_err(|_| Invalid("known Cargo component omitted: ${name}@${version}"))?
			if entry.sha256 != toml_field(block, "checksum") or entry.identity != "pkg:cargo/${name}@${version}" {
				return Err(Invalid("Cargo component identity conflicts with upstream pin"))
			}
			$known = $known.append(entry.id)
			dependencies = block.split_on("dependencies = [").get(1).map_ok(|tail| tail.split_on("]").first() ?? "") ?? ""
			for line in dependencies.split_on("\n").keep_if(|line| line.trim().starts_with("\"")) {
				ref = line.split_on("\"").get(1) ?? ""
				parts = ref.split_on(" ")
				dep_name = parts.first() ?? ""
				dep_version = parts.get(1) ?? ""
				candidates = cargo.components.keep_if(|candidate| candidate.name == dep_name and (dep_version.is_empty() or candidate.version == dep_version))
				if candidates.len() != 1 {
					return Err(Invalid("ambiguous/missing Cargo dependency"))
				}
				dependency = candidates.first().map_err(|_| Invalid("missing dependency"))?
				if !cargo.relationships.any(|relation| relation.from == entry.id and relation.to == dependency.id) {
					return Err(Invalid("known Cargo graph edge omitted"))
				}
				$edge_count = $edge_count + 1
			}
		}
	}
	if $known.len() != cargo.components.len() or $edge_count != cargo.relationships.len() {
		return Err(Invalid("Cargo graph has unexplained extra identities/edges"))
	}
	Ok({})
}

toml_field : Str, Str -> Str
toml_field = |text, key| {
	line = text.split_on("\n").find_first(|candidate| candidate.starts_with("${key} = \"")) ?? ""
	line.split_on("\"").get(1) ?? ""
}

reviewed_cargo : ReleaseSbom.Cargo
reviewed_cargo = Json.parse(Sbom.normalize_input(cargo_json) ?? crash "invalid reviewed Cargo JSON") ?? crash "invalid reviewed graph"
expect verify_cargo(cargo_lock_fixture, reviewed_cargo).is_ok()
expect verify_cargo(cargo_lock_fixture, { ..reviewed_cargo, components: reviewed_cargo.components.drop_first(1) }).is_err()
expect verify_cargo(cargo_lock_fixture, { ..reviewed_cargo, relationships: reviewed_cargo.relationships.drop_first(1) }).is_err()
expect verify_cargo(cargo_lock_fixture, { ..reviewed_cargo, components: reviewed_cargo.components.map(|entry| { ..entry, sha256: "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" }) }).is_err()

reviewed_tool_imports! : Str => Try(List({ url : Str, component : Str }), _)
reviewed_tool_imports! = |root| {
	source = SbomFiles.read!("${root}/scripts/sbom.roc")?
	header = source.split_on("\n}\n").first() ?? ""
	observed = header.split_on("\n").keep_if(|line| !line.trim().starts_with("#") and !line.trim().starts_with("roc:") and line.contains(": ")).map(|line| line.split_on("\"").get(1) ?? "")
	expected = [{ url: "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst", component: "basic-cli" }, { url: "../blueprint-core/main.roc", component: "core" }]
	if observed != expected.map(|entry| entry.url) {
		return Err(Invalid("standalone SBOM wrapper imports changed: review composition"))
	}
	Ok(expected)
}

# Every reviewed composition is a valid inventory under the current profile,
# before the observed inputs that `write!` adds.
reviewed_native : ReleaseSbom.Native
reviewed_native = Json.parse(native_json.replace_each("\"targets\"", "\"artifacts\"")) ?? crash "invalid linker-input authority"

commit_fixture = "1111111111111111111111111111111111111111"

inspects = |target, composition| {
	inventory = Sbom.inspect_declared(target, composition, []) ?? return False
	subject : Sbom.Subject
	subject = { filename: "release-fixture", version: "0.9.0", target, sha256: Str.join_with(List.repeat("1", 64), ""), url: "NOASSERTION", kind: "file", producer: "NOASSERTION", license: "NOASSERTION", license_url: "", copyright: "NOASSERTION", attribution: "NOASSERTION" }
	context : Sbom.Context
	context = { namespace: "https://example.org/release/revision-1", revision: "1", created: "2026-10-24T00:00:00Z", author: "Organization: Release fixture", generator: "Tool: blueprint-sbom-0.9.0" }
	Sbom.render(inventory, subject, context).is_ok() and Sbom.render_spdx2(inventory, subject, context).is_ok() and Sbom.render_cyclonedx(inventory, subject, context).is_ok()
}
expect Release.systems.all(
	|released|
		match ReleaseSbom.binary_composition("0.7.0", commit_fixture, released.system, reviewed_cargo) {
			Ok(composition) => inspects(released.system, composition)
			Err(_) => False
		},
)
expect Release.systems.all(|released| inspects(released.system, ReleaseSbom.tool_binary_composition("0.7.0", commit_fixture, released.system, reviewed_cargo)))
# The tool executable ships the basic-cli host, no compiler archive and no package of the CLI's own.
expect Release.systems.all(
	|released| {
		ids = ReleaseSbom.tool_binary_composition("0.7.0", commit_fixture, released.system, reviewed_cargo).components.map(|entry| entry.id)
		["blueprint-sbom", "roc-builder", "basic-cli", "http", "rust-std", "sqlite", "os-runtime", "roc-parser"].all(|id| ids.contains(id)) and !ids.contains("roc-embedded") and !ids.contains("weaver") and !ids.contains("core")
	},
)
expect inspects("source", ReleaseSbom.tool_composition("0.7.0", commit_fixture, reviewed_cargo))
expect ["roc-blueprint", "roc-blueprint-core"].all(|name| inspects("source", ReleaseSbom.source_composition(name, "0.7.0", commit_fixture, reviewed_native)))

# These are reviewed roles in this producer, not guesses from file names/scopes.
expect Release.systems.all(
	|released| {
		cli = ReleaseSbom.binary_composition("0.9.0", commit_fixture, released.system, reviewed_cargo) ?? crash "CLI composition"
		tool = ReleaseSbom.tool_binary_composition("0.9.0", commit_fixture, released.system, reviewed_cargo)
		cli.components.any(|entry| entry.id == "blueprint" and entry.kind == "application")
			and cli.components.any(|entry| entry.id == "roc-builder" and entry.kind == "application")
			and cli.components.any(|entry| entry.id == "roc-embedded" and entry.kind == "file")
			and tool.components.any(|entry| entry.id == "blueprint-sbom" and entry.kind == "application")
			and tool.components.any(|entry| entry.id == "roc-builder" and entry.kind == "application")
	},
)

# Exercise the production expansion with every member of the real platform
# recipe, including both Linux architectures, macOS hosts and Windows startup.
platform_members_fixture : List(Sbom.Member)
platform_members_fixture = (Bundle.target_inputs(platform_recipe) ?? crash "platform has no linker inputs").map(|name| { name, size: 1, sha256: Crypto.SHA256.hash(name.to_utf8()).to_hex() })

expanded_platform_fixture : Sbom.Composition
expanded_platform_fixture = ReleaseSbom.linker_members(ReleaseSbom.source_composition("roc-blueprint", "0.9.0", commit_fixture, reviewed_native), platform_members_fixture, "https://example.org/releases/platform.tar.zst") ?? crash "cannot expand platform members"

platform_inventory_fixture : Sbom.Inventory
platform_inventory_fixture = Sbom.inspect_declared("source", expanded_platform_fixture, expanded_platform_fixture.inputs.map(|input| input.input)) ?? crash "invalid expanded platform inventory"

platform_subject_fixture : Sbom.Subject
platform_subject_fixture = { filename: "platform.tar.zst", version: "0.9.0", target: "source", sha256: Crypto.SHA256.hash("platform fixture bytes".to_utf8()).to_hex(), url: "https://example.org/releases/platform.tar.zst", kind: "file", producer: "NOASSERTION", license: "NOASSERTION", license_url: "", copyright: "NOASSERTION", attribution: "NOASSERTION" }

platform_context_fixture : Sbom.Context
platform_context_fixture = { namespace: "https://example.org/platform/revision-1", revision: "1", created: "2026-10-24T00:00:00Z", author: "Organization: Release fixture", generator: "Tool: blueprint-sbom-0.9.0" }

expect {
	members = platform_members_fixture.map(|member| member.name)
	["targets/x64musl/libc.a", "targets/arm64musl/libc.a", "targets/x64musl/rcrt1.o", "targets/arm64musl/rcrt1.o", "targets/x64musl/libcompiler_rt.a", "targets/x64win/msvc_runtime.lib"].all(|name| members.contains(name))
}
expect {
	composition = expanded_platform_fixture
	composition.components.all(|entry| composition.relationships.keep_if(|relation| relation.relation == "contains" and relation.to == entry.id).len() <= 1)
		and platform_members_fixture.all(|member| composition.components.any(|entry| entry.name == member.name and entry.kind == "file" and entry.sha256 == member.sha256))
		and composition.components.map(|entry| entry.id).len() == unique_strings(composition.components.map(|entry| entry.id)).len()
}
expect ["musl", "zig-runtime", "msvc-runtime"].all(
	|runtime_id| {
		composition = expanded_platform_fixture
		reviewed = composition.components.find_first(|entry| entry.id == runtime_id) ?? crash "missing reviewed runtime"
		variants = composition.relationships.keep_if(|relation| relation.from == runtime_id and relation.relation == "hasVariant").map(|relation| relation.to)
		!variants.is_empty() and variants.all(
			|id| {
				occurrence = composition.components.find_first(|entry| entry.id == id) ?? crash "missing runtime occurrence"
				occurrence.sha256.is_empty() and occurrence.identity != reviewed.identity and occurrence.name == reviewed.name and occurrence.version == reviewed.version and occurrence.license == reviewed.license and occurrence.producer == reviewed.producer and occurrence.package_url == reviewed.package_url and occurrence.source_refs == reviewed.source_refs
			},
		)
	},
)
expect {
	composition = expanded_platform_fixture
	occurrence = "member-targets-x64win-msvc-runtime.lib-runtime"
	composition.relationships.any(|relation| relation.from == occurrence and relation.to == "windows-os" and relation.relation == "dependsOn")
}
expect {
	inventory = platform_inventory_fixture
	three = Sidecar.check(Sbom.render(inventory, platform_subject_fixture, platform_context_fixture) ?? crash "SPDX 3 render") ?? crash "SPDX 3 check"
	two = Sidecar.check(Sbom.render_spdx2(inventory, platform_subject_fixture, platform_context_fixture) ?? crash "SPDX 2 render") ?? crash "SPDX 2 check"
	cdx = Sidecar.check(Sbom.render_cyclonedx(inventory, platform_subject_fixture, platform_context_fixture) ?? crash "CycloneDX render") ?? crash "CycloneDX check"
	Sidecar.same_graph(three, two) and Sidecar.same_graph(two, cdx) and [three, two, cdx].all(|checked| Sidecar.against_inventory(checked, inventory).is_ok())
}

# This walk reads only standard bom-ref/components fields. It independently
# proves the physical hierarchy instead of reconstructing extension edges.
standard_assemblies : JsonData, Str -> List({ ref : Str, parent : Str })
standard_assemblies = |tree, parent| {
	ref = (tree.field("bom-ref") ?? JsonData.Null).string() ?? ""
	children = (tree.field("components") ?? JsonData.Array([])).array() ?? []
	children.fold(if (ref.is_empty()) [] else [{ ref, parent }], |all, child| all.concat(standard_assemblies(child, ref)))
}
expect {
	bom = JsonData.decode_with(Sbom.render_cyclonedx(platform_inventory_fixture, platform_subject_fixture, platform_context_fixture) ?? crash "render", JsonData.documents) ?? crash "JSON"
	subject = (bom.field("metadata") ?? JsonData.Null).field("component") ?? JsonData.Null
	standard = standard_assemblies(subject, "").concat(standard_assemblies(bom, ""))
	refs = standard.map(|entry| entry.ref)
	refs.len() == unique_strings(refs).len()
		and !refs.contains("linker-inputs")
		and ["musl", "zig-runtime", "msvc-runtime"].all(|ref| !refs.contains(ref))
		and platform_members_fixture.all(
			|member| {
				ref = "member-${member.name.replace_each("/", "-").replace_each("_", "-")}"
				standard.contains({ ref, parent: "sources" }) and platform_inventory_fixture.relationships.keep_if(|relation| relation.from == ref and relation.relation == "contains").all(|relation| standard.contains({ ref: relation.to, parent: ref }))
			},
		)
}

unique_strings : List(Str) -> List(Str)
unique_strings = |strings| strings.fold([], |found, value| if (found.contains(value)) found else found.append(value))

expect {
	# Runtime source hashes identify the reviewed source, never the compiled
	# subset nested in an object. Independent package/source facts survive.
	base = ReleaseSbom.source_composition("roc-blueprint", "0.9.0", commit_fixture, reviewed_native)
	refs : List(Sbom.SourceRef)
	refs = [{ type: "vcs", url: "https://example.org/musl/tree/reviewed" }]
	reviewed = { ..base, components: base.components.map(|entry| if (entry.id == "musl") { ..entry, sha256: Crypto.SHA256.hash("source archive".to_utf8()).to_hex(), package_url: "pkg:generic/musl@1.2.5", source_refs: refs, copyright: "Copyright reviewed musl contributors", attribution: "Reviewed notice" } else entry) }
	expanded = ReleaseSbom.linker_members(reviewed, platform_members_fixture, "https://example.org/platform.tar.zst") ?? crash "expansion"
	occurrences = expanded.components.keep_if(|entry| entry.id.ends_with("-runtime") and entry.name == "musl libc")
	occurrences.len() == 4 and occurrences.all(|entry| entry.sha256.is_empty() and entry.package_url == "pkg:generic/musl@1.2.5" and entry.source_refs == refs and entry.copyright == "Copyright reviewed musl contributors" and entry.attribution == "Reviewed notice")
}
expect ReleaseSbom.linker_members(ReleaseSbom.source_composition("roc-blueprint", "0.9.0", commit_fixture, reviewed_native), platform_members_fixture.concat(platform_members_fixture), "https://example.org/platform.tar.zst").is_err()

# Dependency resolution fetches Unicode, but the JSON codec does not contain
# its code. Preserve that distinction in source and native inventories.
expect {
	compositions = [ReleaseSbom.source_composition("roc-blueprint-core", "0.11.0", commit_fixture, reviewed_native), ReleaseSbom.tool_composition("0.11.0", commit_fixture, reviewed_cargo)]
		.concat(Release.systems.map(|released| ReleaseSbom.tool_binary_composition("0.11.0", commit_fixture, released.system, reviewed_cargo)))
	compositions.all(
		|composition| composition.components.any(|entry| entry.id == "roc-parser" and entry.version == "4.0.0")
			and composition.components.any(|entry| entry.id == "parser-unicode" and entry.version == "4.3.0")
			and composition.relationships.any(|relation| relation.to == "parser-unicode" and relation.relation == "dependsOn" and relation.scope == "build")
			and !composition.relationships.any(|relation| relation.to == "parser-unicode" and relation.relation == "contains"),
	)
}
