import Spec
import ArtifactName
import Lock
import Project
import CycloneDx
import JsonData
import SbomJson
import Lookup
import SbomLicenses
import Spdx2
import Spdx3

## Provider-neutral, pure SPDX inventory. No filesystem, Store or provider effects.
## Composition is reviewed data; locked references resolve identities from Lock.
##
## An inventory is independent of SPDX versions. `render` writes it as SPDX
## 3.0.1, `render_spdx2` as SPDX 2.3, for consumers that have not moved, and
## `render_cyclonedx` as CycloneDX 1.7; `read` takes SPDX 3.0.1, 2.3 or 2.2
## back, and `read_cyclonedx` Blueprint's own CycloneDX, to the same
## `Document`. Component
## and relationship identifiers are local names: `name` becomes `SPDXRef-name`
## in SPDX 2 and `NAMESPACE#name` in SPDX 3. Relationships use the SPDX 3.0.1
## vocabulary; a lifecycle `scope` on `dependsOn` is how SPDX 3 says what SPDX
## 2 said with `BUILD_DEPENDENCY_OF` and its siblings.
Sbom := [].{
	SourceRef : { type : Str, url : Str }
	Component : { kind : Str, copyright : Str, attribution : Str, package_url : Str, source_refs : List(SourceRef), id : Str, name : Str, producer : Str, version : Str, identity : Str, download : Str, sha256 : Str, license : Str, license_url : Str, modified : Str, target : Str, origin : Str }
	Edge : { from : Str, to : Str, relation : Str, scope : Str, basis : Str }
	Coverage : { scope : Str, component : Str, aspect : Str, status : Str, reason : Str, contact : Str }
	Disposition : { input : Str, component : Str, reason : Str }
	Imported : { subject : { component : Str, filename : Str, version : Str, sha256 : Str }, id : Str, url : Str, sha256 : Str, namespace : Str, target : Str, document : Str, relation : Str, basis : Str, contact : Str }

	## A locked dependency whose supplier publishes no SBOM, and why. Every
	## other locked dependency needs one, imported and bound to it.
	Unavailable : { component : Str, reason : Str, contact : Str }
	Composition : { profile : Str, imported_documents : List(Imported), unavailable_sboms : List(Unavailable), components : List(Component), relationships : List(Edge), coverage : List(Coverage), inputs : List(Disposition) }
	Context : { namespace : Str, revision : Str, created : Str, author : Str, generator : Str }
	Subject : { kind : Str, producer : Str, license : Str, license_url : Str, copyright : Str, attribution : Str, filename : Str, version : Str, target : Str, sha256 : Str, url : Str }
	Inventory : { target : Str, components : List(Component), relationships : List(Edge), coverage : List(Coverage), inputs : List(Disposition), inspected : List(Str) }

	## A package as an SPDX document states it, whichever version wrote it.
	## Unstated supplier, download and license read as `NOASSERTION`; an
	## unstated SHA-256, package URL or comment reads as "".
	Package : { kind : Str, copyright : Str, attribution : Str, source_refs : List(SourceRef), id : Str, name : Str, version : Str, supplier : Str, download : Str, license : Str, license_url : Str, sha256 : Str, identity : Str, comment : Str }

	## The package graph of an SPDX document. `roots` are the packages it
	## describes. Identifiers are local, as in a Composition. `evidence` holds
	## the text of each `other` annotation on the document itself, where
	## `render` records the profile's coverage and input dispositions. `gaps`
	## counts what the reader left out of the artifact graph, and why:
	## snippets, relationships to them or into other documents, relationship
	## types with no composition meaning, and the sections of a CycloneDX BOM
	## that are not composition. Blueprint's own documents have none.
	Document : { version : Str, namespace : Str, name : Str, roots : List(Str), packages_ : List(Package), relationships : List(Edge), evidence : List(Str), gaps : List(Str) }

	## Explicit v1 migration: library/file defaults are compatibility defaults,
	## never reviewed declarations. Opaque legacy identities remain opaque.
	normalize_input : Str -> Try(Str, Str)
	normalize_input = |input| {
		if !json_within_bounds(input) {
			return Err("SBOM input exceeds 16MiB or depth 64")
		}
		tree = SbomJson.decode(input).map_err(JsonData.message)?
		SbomJson.encode(migrate_input(tree)).map_err(JsonData.message)
	}

	## Existing optional Spec extension seam: Custom("sbom-v1", SUBJECT, Str(JSON)).
	## No resolver pins live in this metadata; `origin` references the Lock.
	from_spec : Spec, Str -> Try(Composition, Str)
	from_spec = |spec, name| {
		matches = spec.extensions.keep_if(|extension| extension.kind == "sbom-v1" and extension.name == name)
		match matches {
			[extension] => match extension.value {
				Str(text) => if (!json_within_bounds(text)) Err("SBOM composition exceeds 16MiB") else Json.parse(normalize_input(text)?).map_err(|_| "invalid SBOM composition JSON")
				_ => Err("sbom-v1 extension must hold JSON in Str")
			}
			_ => Err("expected exactly one sbom-v1 extension for subject")
		}
	}

	## Inclusive UTF-8 wire budget, including an emitted terminating newline.
	max_json_bytes : U64
	max_json_bytes = SbomJson.max_bytes

	json_within_bounds : Str -> Bool
	json_within_bounds = SbomJson.within_bounds

	profile = "blueprint-spdx-3.0-v2"

	## The SPDX 3.0.1 relationship types a composition may state. Each has an
	## SPDX 2.3 spelling, so both renderings say the same thing.
	relations : List(Str)
	relations = ["contains", "dependsOn", "generates", "patchedBy", "hasVariant", "copiedTo", "other"]

	## The lifecycle scopes a `dependsOn` may carry.
	scopes : List(Str)
	scopes = ["build", "test", "development", "runtime"]

	## Whether a component or import of `target` belongs in an inventory for
	## `subject`. An unstated target claims nothing. `source` is
	## architecture-independent: a source archive, such as a Roc package
	## bundle, is built by each consumer for the consumer's target, so it keeps
	## that identity in a native inventory rather than being relabelled as
	## native code. A native target must be the subject's. A `source` subject
	## carries anything, as a platform source bundle carries members for each
	## of its targets.
	admits_target : Str, Str -> Bool
	admits_target = |subject, target| subject == "source" or target.is_empty() or target == "source" or target == subject

	## Stable names for authoritative inputs; every known input needs a reviewed
	## disposition, even when it is excluded from this particular deliverable.
	known_inputs : Spec, Lock, Str -> List(Str)
	known_inputs = |spec, lock, target| {
		sources = lock.sources.map(|source| "source:${source.name}")
		programs = lock.fetched.keep_if(|program| program.system == target or target == "source").map(|program| "program:${program.name}:${program.system}")
		tools = spec.environments.fold([], |all, environment| all.concat(environment.tools.map(|tool| "tool:${tool.source}#${tool.name}")))
			.concat(spec.configured_tools.map(|entry| "tool:${entry.tool.source}#${entry.tool.name}"))
			.concat(spec.system_tools.keep_if(|entry| entry.system == target or target == "source").fold([], |all, entry| all.concat(entry.tools.map(|tool| "tool:${tool.source}#${tool.name}"))))
		entries = spec.roc_packages.map(|bundle| "roc-package:${bundle.name}")
		builds = spec.build_sources.map(|source| "build-source:${source.name}")
		files = spec.build_files.fold([], |all, entry| all.concat(entry.paths.map(|path| "build-file:${entry.build}:${path}")))
		unique(sources.concat(programs).concat(tools).concat(entries).concat(builds).concat(files).concat(spec.tasks.map(|task| "task:${task.name}")).concat(spec.builds.map(|build| "build:${build.name}")))
	}

	## Resolve only reviewed source/program references. A component never chooses
	## a new pin; conflicting supplemental metadata is rejected.
	inspect : Spec, Lock, Str, Composition -> Try(Inventory, Str)
	inspect = |spec, lock, target, composition| inspect_with(spec, lock, target, composition, [])

	## `inspect` for a `source` subject whose produced archive is at hand: the
	## composition must account for every member of `members`, the archive's
	## listing (see `members_accounted`). A member no component states by
	## digest is a known input, so its disposition is required and exported
	## like any other input's. The explicit arguments to the bundler choose
	## what to bundle; the archive is the proof of what was bundled.
	inspect_archive : Spec, Lock, Str, Composition, List(Member) -> Try(Inventory, Str)
	inspect_archive = |spec, lock, target, composition, members| {
		if target != "source" {
			return Err("an archive member listing describes a source archive; the inventory target is ${target}")
		}
		members_accounted(members, composition)?
		inspect_with(spec, lock, target, composition, members)
	}

	inspect_with : Spec, Lock, Str, Composition, List(Member) -> Try(Inventory, Str)
	inspect_with = |spec, lock, target, composition, members| {
		if target != "source" and !spec.systems.contains(target) {
			return Err("inventory target is not declared by Spec")
		}
		if unique(lock.sources.map(|entry| entry.name)).len() != lock.sources.len() or unique(lock.fetched.map(|entry| "${entry.name}:${entry.system}")).len() != lock.fetched.len() {
			return Err("duplicate authoritative locked identity")
		}
		unsupported = spec.unsupported_features(["explicit-sources", "sources", "programs", "expects", "builds", "workflows", "system-tools", "commands", "roc-packages", "configured-tools", "raw", "source-files", "build-files"])
		if !unsupported.is_empty() {
			return Err("unsupported required inventory feature: ${Str.join_with(unsupported, ", ")}")
		}
		_ = Lock.stale(lock, spec)?
		for source in spec.sources {
			if !lock.sources.any(|pin| pin.name == source.name) {
				return Err("declared source absent from Lock")
			}
		}
		for program in spec.programs.keep_if(|entry| entry.system == target or target == "source") {
			_ = Lock.fetched_for(lock, program).map_err(|_| "declared program absent/stale in Lock")?
		}
		if composition.imported_documents.len() > 16 {
			return Err("too many imported SBOMs")
		}
		# A dependency you consume from someone else comes with their SBOM,
		# bound to the bytes you locked, unless the composition says why not.
		consumed = composition.components.keep_if(|entry| entry.origin.starts_with("source:") or entry.origin.starts_with("program:"))
		bound = composition.imported_documents.map(|imported| imported.subject.component).keep_if(|id| !id.is_empty())
		exempt = composition.unavailable_sboms.map(|entry| entry.component)
		for entry in composition.unavailable_sboms {
			if !consumed.any(|component| component.id == entry.component) {
				return Err("unavailable_sboms names ${entry.component}, which is not a locked dependency")
			}
			if entry.reason.is_empty() or entry.contact.is_empty() {
				return Err("unavailable_sboms entry for ${entry.component} needs a reason and a contact")
			}
			if bound.contains(entry.component) {
				return Err("${entry.component} has a bound supplier SBOM and an unavailable_sboms entry")
			}
		}
		if unique(exempt).len() != exempt.len() {
			return Err("unavailable_sboms names a dependency twice")
		}
		for entry in consumed {
			if !bound.contains(entry.id) and !exempt.contains(entry.id) {
				tree = match entry.origin.split_on(":") {
					["source", name] => lock.sources.any(|source| source.name == name and source.provider != "file")
					_ => False
				}
				hint = if (tree) " Its Lock pin is a tree digest, which no supplier SBOM can bind to; pin the file by its published SHA-256 to bind one." else ""
				return Err("dependency ${entry.id} (${entry.origin}) has no supplier SBOM. Import one in imported_documents with subject.component ${Json.to_str(entry.id)}, or list it in unavailable_sboms with the reason none is available.${hint}")
			}
		}
		# Missing supplier documentation is an evidence gap, not a reviewed
		# assembly/dependency completeness claim. Explicit coverage owns those facts.
		gaps = composition.unavailable_sboms.map(|entry| { scope: "sbom:${entry.component}", component: "", aspect: "", status: "incomplete", reason: "No supplier SBOM: ${entry.reason}", contact: entry.contact })
		var $combined = { ..composition, imported_documents: [], unavailable_sboms: [], coverage: composition.coverage.concat(gaps) }
		for imported in composition.imported_documents {
			binding = if imported.subject.component.is_empty() {
				Err(Unbound)
			} else {
				declared = composition.components.find_first(|entry| entry.id == imported.subject.component).map_err(|_| "import subject binding references missing component")?
				Ok(resolve(declared, lock)?)
			}
			expanded = expand_import(imported, target, binding)?
			$combined = { ..$combined, components: $combined.components.concat(expanded.components), relationships: $combined.relationships.concat(expanded.relationships), coverage: $combined.coverage.concat(expanded.coverage) }
		}
		unstated = members.keep_if(|member| !states_member(composition.components, member)).map(member_input)
		inspect_composition(lock, target, $combined, known_inputs(spec, lock, target).concat(unstated))
	}

	## Recipes outside a Blueprint project supply their observed authoritative
	## input identities explicitly. This is still pure inspection, not discovery.
	inspect_declared : Str, Composition, List(Str) -> Try(Inventory, Str)
	inspect_declared = |target, composition, known| {
		if !composition.imported_documents.is_empty() or composition.components.any(|entry| entry.origin != "reviewed") {
			return Err("declared inventory expects expanded reviewed components; use inspect for Lock/import binding")
		}
		if unique(known).len() != known.len() {
			return Err("duplicate known input")
		}
		inspect_composition(Lock.{ format: Lock.current_format, intent: Lock.empty_intent, sources: [], fetched: [], hints: [] }, target, composition, known)
	}

	## A member of a produced archive: its name in the archive, its size and
	## the SHA-256 of its bytes, as `tar` lists it and hashing gives it. The
	## standalone tool's `members` writes a `Listing` of them.
	Member : { name : Str, size : U64, sha256 : Str }

	## What `members` writes: the archive's file name and SHA-256, and its
	## members in archive order.
	Listing : { archive : Str, sha256 : Str, members : List(Member) }

	## The identity of a member component: the member's name and bytes.
	member_identity : Member -> Str
	member_identity = |member| "urn:blueprint:archive-member:${member.name}:${member.sha256}"

	## The input disposition that accounts for a member no component states.
	member_input : Member -> Str
	member_input = |member| "archive-member:${member.name}:${member.sha256}"

	## One reviewed component per member of the archive that `subject`, a
	## component of the composition, delivers, and a `contains` edge from
	## `subject` to each. A bundler packs what a module imports as well as
	## what it is given, so the archive, not the argument list, says what a
	## source bundle holds. Each member's bytes are its identity: version
	## `sha256-DIGEST` and identity `urn:blueprint:archive-member:NAME:DIGEST`.
	## The archive says nothing of a member's supplier, download or license,
	## so each is `NOASSERTION` until reviewed; a reviewer replaces a member's
	## component with a fuller one that states the same SHA-256. A listing
	## with a repeated name, a name with an empty, `.` or `..` part or a
	## leading `/`, or a digest that is not 64 lowercase hex digits is
	## refused.
	archive_members : Str, List(Member) -> Try({ components : List(Component), relationships : List(Edge) }, Str)
	archive_members = |subject, members| {
		valid_members(members)?
		ids = members.map(member_id)
		if unique(ids).len() != ids.len() {
			return Err("two archive members map to one component identifier")
		}
		components = members.map(
			|member| {
				kind: "file",
				copyright: "NOASSERTION",
				attribution: "NOASSERTION",
				package_url: "",
				source_refs: [],
				id: member_id(member),
				name: member.name,
				producer: "NOASSERTION",
				version: "sha256-${member.sha256}",
				identity: member_identity(member),
				download: "NOASSERTION",
				sha256: member.sha256,
				license: "NOASSERTION",
				license_url: "",
				modified: "",
				target: "source",
				origin: "reviewed",
			},
		)
		relationships = members.map(|member| { from: subject, to: member_id(member), relation: "contains", scope: "", basis: "Member ${member.name} of the produced archive, ${member.size.to_str()} bytes; the SHA-256 is the member's bytes, not the archive's" })
		Ok({ components, relationships })
	}

	## Whether `composition` accounts for every member of an archive listing:
	## a component states the member's bytes by SHA-256, or an input
	## disposition named `archive-member:NAME:DIGEST` says what became of it.
	## The refusal names each member that neither does.
	members_accounted : List(Member), Composition -> Try({}, Str)
	members_accounted = |members, composition| {
		valid_members(members)?
		declared = composition.inputs.map(|disposition| disposition.input)
		missing = members.keep_if(|member| !states_member(composition.components, member) and !declared.contains(member_input(member)))
		match missing {
			[] => Ok({})
			_ => Err("the archive holds ${Str.join_with(missing.map(|member| "${member.name} (sha256 ${member.sha256})"), ", ")}, which no component states by SHA-256 and no input disposition accounts for; add the members with archive_members, or an input disposition ${Str.join_with(missing.map(member_input), ", ")} with the reason")
		}
	}

	## Shared validation path for provider-neutral supplemental/imported graphs.
	inspect_composition : Lock, Str, Composition, List(Str) -> Try(Inventory, Str)
	inspect_composition = |lock, target, composition, known| {
		if composition.profile != profile {
			return Err("unsupported SBOM composition profile")
		}
		if composition.components.len() > 4096 or composition.relationships.len() > 16384 or composition.coverage.len() > 1024 {
			return Err("SBOM input exceeds profile bounds")
		}
		ids = composition.components.map(|component| component.id)
		if unique(ids).len() != ids.len() or ids.any(|id| !valid_id(id)) {
			return Err("duplicate or invalid component identifier")
		}
		var $components = []
		for component in composition.components {
			resolved = resolve(component, lock)?
			if component.id.to_utf8().len() > 256 or Json.to_str(component).to_utf8().len() > 16384 {
				return Err("component metadata exceeds profile bounds")
			}
			if !admits_target(target, resolved.target) {
				return Err("component target differs from subject target")
			}
			if !kind_valid(component.kind) or component.copyright.is_empty() or component.attribution.is_empty() or !refs_valid(component.source_refs) {
				return Err("invalid reviewed kind, copyright, attribution or source reference")
			}
			if (!component.package_url.is_empty() and (!component.package_url.starts_with("pkg:") or !identity(component.package_url))) or (component.identity.starts_with("pkg:") and !component.package_url.is_empty() and component.identity != component.package_url) {
				return Err("invalid or conflicting package URL")
			}
			if !component.license.contains("LicenseRef-") and !component.license_url.is_empty() {
				return Err("license_url is only supported for LicenseRef terms; omit it for standard licenses")
			}
			if !supplier(component.producer) or !license(component.license) {
				return Err("invalid SPDX supplier or license expression")
			}
			if !uri(resolved.download) or (!resolved.license_url.is_empty() and !uri(resolved.license_url)) or !identity(resolved.identity) {
				return Err("invalid or credential-bearing component URI/identity")
			}
			if resolved.name.is_empty() or resolved.producer.is_empty() or resolved.version.is_empty() or resolved.identity.is_empty() or resolved.download.is_empty() or resolved.license.is_empty() {
				return Err("component identity/license must be explicit, use NOASSERTION for unknown license")
			}
			if !component.sha256.is_empty() and !hex(component.sha256) {
				return Err("invalid component SHA-256")
			}
			if component.license.contains("LicenseRef-") and component.license_url.is_empty() {
				return Err("restricted license needs terms location")
			}
			$components = $components.append(resolved)
		}
		# SPDX 2 declares each LicenseRef- once per document, with one location.
		terms = $components.fold([], |all, entry| all.concat(SbomLicenses.custom_ids(entry.license).map(|id| "${id} ${entry.license_url}")))
		if unique(terms.map(|entry| entry.split_on(" ").first() ?? "")).len() != unique(terms).len() {
			return Err("one LicenseRef- identifier names different terms locations")
		}
		identities = $components.map(|entry| "${entry.identity}:${entry.target}")
		if unique(identities).len() != identities.len() {
			return Err("duplicate/conflicting resolved component identity; variants need distinct identities")
		}
		allowed = ids.append(subject_id)
		for edge in composition.relationships {
			if !allowed.contains(edge.from) or !allowed.contains(edge.to) or edge.from == edge.to or edge.basis.is_empty() {
				return Err("dangling relationship or missing relationship basis")
			}
			if !relations.contains(edge.relation) {
				return Err("unsupported relationship type")
			}
			if !edge.scope.is_empty() and (edge.relation != "dependsOn" or !scopes.contains(edge.scope)) {
				return Err("a lifecycle scope is one of ${Str.join_with(scopes, ", ")} on dependsOn")
			}
		}
		if unique(composition.relationships.map(edge_key)).len() != composition.relationships.len() {
			return Err("duplicate relationship")
		}
		reached = connected([subject_id], composition.relationships)
		if ids.any(|id| !reached.contains(id)) {
			return Err("component graph disconnected from subject")
		}
		if unique(composition.coverage.map(|scope| scope.scope)).len() != composition.coverage.len() {
			return Err("duplicate coverage scope")
		}
		for id in ids {
			if !composition.relationships.any(|edge| edge.from == id or edge.to == id) {
				return Err("unexplained disconnected component")
			}
		}
		if composition.coverage.is_empty() {
			return Err("coverage must distinguish verified empty from unknown inventory")
		}
		_ = Sbom.validate_coverage(composition.coverage, ids.prepend(subject_id), composition.relationships)?

		declared = composition.inputs.map(|input| input.input)
		if unique(declared).len() != declared.len() or declared.len() != known.len() or known.any(|input| !declared.contains(input)) {
			missing = known.keep_if(|input| !declared.contains(input))
			unknown = unique(declared.keep_if(|input| !known.contains(input)))
			repeated = unique(declared.keep_if(|input| declared.keep_if(|other| other == input).len() > 1))
			return Err("known input omitted or unknown/duplicate input disposition; missing: [${Str.join_with(missing, ", ")}]; unknown: [${Str.join_with(unknown, ", ")}]; duplicate: [${Str.join_with(repeated, ", ")}]")
		}
		for disposition in composition.inputs {
			if disposition.reason.is_empty() or (!disposition.component.is_empty() and !ids.contains(disposition.component)) {
				return Err("input needs component or explained exclusion")
			}
		}
		Ok({ target, components: $components.sort_with(|a, b| Project.bytewise(a.id, b.id)), relationships: composition.relationships.sort_with(|a, b| Project.bytewise(edge_key(a), edge_key(b))), coverage: composition.coverage.sort_with(|a, b| Project.bytewise(a.scope, b.scope)), inputs: composition.inputs.sort_with(|a, b| Project.bytewise(a.input, b.input)), inspected: known.sort_with(Project.bytewise) })
	}

	## Empty addresses preserve legacy evidence without making completeness claims.
	## Migration is explicit: name a component (including Subject) and an aspect.
	validate_coverage : List(Coverage), List(Str), List(Edge) -> Try({}, Str)
	validate_coverage = |coverage, ids, edges| {
		if unique(coverage.map(|claim| claim.scope)).len() != coverage.len() {
			return Err("duplicate coverage scope")
		}
		for claim in coverage {
			if claim.scope.is_empty() or claim.reason.is_empty() or claim.contact.is_empty() or !["complete", "incomplete", "unknown", "excluded", "verified-empty"].contains(claim.status) {
				return Err("invalid or unexplained coverage")
			}
			if !claim.component.is_empty() or !claim.aspect.is_empty() {
				if !ids.contains(claim.component) or !["assembly", "dependencies"].contains(claim.aspect) {
					return Err("coverage ${claim.scope}: set component to a declared component or Subject and aspect to assembly or dependencies; leave both empty only for legacy evidence")
				}
				if coverage.any(|other| other.component == claim.component and other.aspect == claim.aspect and other.status != claim.status) {
					return Err("conflicting coverage completeness for ${claim.component}/${claim.aspect}")
				}
				relation = if claim.aspect == "assembly" {
					"contains"
				} else {
					"dependsOn"
				}
				if claim.status == "verified-empty" and edges.any(|edge| edge.from == claim.component and edge.relation == relation) {
					return Err("verified-empty coverage contradicts known ${relation} relationships")
				}
			}
		}
		Ok({})
	}

	validate_metadata : Package -> Try({}, Str)
	validate_metadata = |entry| {
		if !kind_valid(entry.kind) or !refs_valid(entry.source_refs) {
			return Err("invalid kind or source references")
		}
		metadata : Try({ kind : Str, copyright : Str, attribution : Str }, _)
		metadata = Json.parse(entry.comment)
		match metadata {
			Ok(reviewed) => if reviewed.kind != entry.kind or reviewed.copyright != entry.copyright or reviewed.attribution != entry.attribution {
				return Err("standard metadata differs from reviewed declaration")
			}
			Err(_) => {}
		}
		identity_meta : Try({ package_url : Str, source_refs : List(SourceRef) }, _)
		identity_meta = Json.parse(entry.comment)
		match identity_meta {
			Ok(reviewed) => if reviewed.package_url != entry.identity or reviewed.source_refs != entry.source_refs {
				return Err("standard package/source references differ from reviewed declaration")
			}
			Err(_) => {}
		}
		Ok({})
	}

	package_of : Component -> Package
	package_of = |component| component_package(component)

	package_graph : Inventory, Subject -> List(Package)
	package_graph = |inventory, subject| packages_of(inventory, subject)

	## A short document identity derived from all the facts and generation
	## context that distinguish a revision. The full subject digest stays in
	## every format. Caller-supplied legacy HTTPS namespaces remain supported.
	document_namespace : Inventory, Subject, { revision : Str, created : Str, author : Str, generator : Str } -> Str
	document_namespace = |inventory, subject, context| serial_number(Json.to_str({ inventory, subject, context }))

	## Bind caller-supplied digest of final bytes as SPDX 3.0.1 JSON-LD. Effects
	## live in scripts/sbom.roc. A revised document gets a distinct namespace
	## while the subject stays fixed. The text is checked against the 3.0.1
	## model before it is returned.
	render : Inventory, Subject, Context -> Try(Str, Str)
	render = |inventory, subject, context| {
		bindable(inventory, subject, context)?
		text = "${SbomJson.encode(spdx3(inventory, subject, context)).map_err(JsonData.message)?}\n"
		_ = Spdx3.validate(text).map_err(|problem| "rendered SPDX 3.0.1 is invalid: ${problem}")?
		no_leaks(text)
	}

	## `render` as SPDX 2.3 JSON, for consumers that read only SPDX 2.
	render_spdx2 : Inventory, Subject, Context -> Try(Str, Str)
	render_spdx2 = |inventory, subject, context| {
		bindable(inventory, subject, context)?
		text = spdx2(inventory, subject, context)
		_ = Spdx2.validate(SbomJson.decode(text).map_err(JsonData.message)?).map_err(|problem| "rendered SPDX 2.3 is invalid: ${problem}")?
		no_leaks(text)
	}

	## `render` as CycloneDX 1.7 JSON. The subject is the metadata component
	## and each inventory component a component with its hashes, purl,
	## license expression, supplier or authors, download and license terms
	## locations. `contains` nests components as assemblies; only `dependsOn`
	## relationships appear in the dependency graph. Containment must be a
	## forest: shared children, cycles and containing the subject are rejected.
	## A component's scope is `required` when the subject reaches it through
	## `contains` or a `dependsOn` without a lifecycle scope or with `runtime`,
	## `excluded` for its proved build, test or development closure. Records
	## without a proved runtime role stay in explicit unresolved-component
	## evidence, with a portable incomplete/unknown composition claim; they
	## never acquire an invented optional runtime role. CycloneDX has no
	## relationship types, so every relationship, the evidence and each
	## component's identity also travel as `blueprint:` properties, which
	## `read_cyclonedx` reads back without loss.
	render_cyclonedx : Inventory, Subject, Context -> Try(Str, Str)
	render_cyclonedx = |inventory, subject, context| {
		bindable(inventory, subject, context)?
		containment(inventory.relationships)?
		text = "${SbomJson.encode(cyclonedx(inventory, subject, context)).map_err(JsonData.message)?}\n"
		_ = CycloneDx.validate(text).map_err(|problem| "rendered CycloneDX ${CycloneDx.version} is invalid: ${problem}")?
		no_leaks(text)
	}

	## The package graph of a CycloneDX BOM that `render_cyclonedx` wrote,
	## after checking it against CycloneDX 1.7 and checking that its
	## dependencies and scopes are what its relationships state. A BOM without the
	## `blueprint:` properties is not one of these and is refused.
	read_cyclonedx : Str -> Try(Document, Str)
	read_cyclonedx = |text| {
		if !json_within_bounds(text) {
			return Err("CycloneDX document exceeds 16MiB or nests deeper than 64 levels")
		}
		document = read_bom(CycloneDx.validate(text)?)?
		for entry in document.packages_ {
			validate_metadata(entry)?
		}
		Ok(document)
	}

	## The package graph of an SPDX 3.0.1, 2.3 or 2.2 JSON document, or of a
	## CycloneDX 1.4 to 1.7 JSON BOM, after checking it against that format.
	## A BOM Blueprint wrote is read through its `blueprint:` properties. Package and file graphs are read: other
	## element kinds, and relationships without a Composition spelling, are
	## outside this profile and rejected.
	read : Str -> Try(Document, Str)
	read = |text| {
		if !json_within_bounds(text) {
			return Err("SPDX document exceeds 16MiB or nests deeper than 64 levels")
		}
		tree = SbomJson.decode(text).map_err(JsonData.message)?
		decoded = if tree.field("@context").is_ok() {
			read_spdx3(Spdx3.check(tree)?)
		} else if tree.field("spdxVersion").is_ok() {
			Spdx2.validate(tree)?
			read_spdx2(tree)
		} else if tree.field("bomFormat").is_ok() {
			metadata = tree.field("metadata") ?? JsonData.Null
			properties = (metadata.field("properties") ?? JsonData.Array([])).array() ?? []
			blueprint = properties.any(|property| property.field("name") == Ok(JsonData.String("blueprint:namespace")))
			if blueprint {
				CycloneDx.check(tree)?
				read_bom(tree)
			} else {
				read_foreign_bom(tree, CycloneDx.check_import(tree)?)
			}
		} else {
			Err("not an SPDX 3 JSON-LD, SPDX 2 JSON or CycloneDX JSON document")
		}
		decoded_document = decoded?
		var $packages = []
		for entry in decoded_document.packages_ {
			$packages = $packages.append(normalize_comment(entry)?)
		}
		document = { ..decoded_document, packages_: $packages }
		for entry in document.packages_ {
			validate_metadata(entry)?
		}
		Ok(document)
	}
}

## The delivered subject's local identifier.
subject_id = "Subject"

edge_key : Sbom.Edge -> Str
edge_key = |edge| "${edge.from}:${edge.relation}:${edge.scope}:${edge.to}"

## What the edges connect to `start`, in either direction, with `start`.
connected : List(Str), List(Sbom.Edge) -> List(Str)
connected = |start, edges| {
	var $reached = start
	var $changed = True
	while $changed {
		$changed = False
		for edge in edges {
			if $reached.contains(edge.from) and !$reached.contains(edge.to) {
				$reached = $reached.append(edge.to)
				$changed = True
			}
			if $reached.contains(edge.to) and !$reached.contains(edge.from) {
				$reached = $reached.append(edge.from)
				$changed = True
			}
		}
	}
	$reached
}

unique : List(Str) -> List(Str)
unique = |values| values.fold([], |all, value| if (all.contains(value)) all else all.append(value))

## A local identifier: the SPDX 2 `idstring` characters, so `SPDXRef-${id}` is
## an SPDX 2 identifier and `NAMESPACE#${id}` an IRI. Generated SPDX 3
## elements live under `spdx/`, which no local identifier can spell.
valid_id : Str -> Bool
valid_id = |id| !id.is_empty() and id != subject_id and id != "DOCUMENT" and id.to_utf8().all(|byte| (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or (byte >= '0' and byte <= '9') or byte == '-' or byte == '.')

hex : Str -> Bool
hex = |value| value.to_utf8().len() == 64 and value.to_utf8().all(|byte| (byte >= '0' and byte <= '9') or (byte >= 'a' and byte <= 'f'))

## Whether a component states the member's bytes: its SHA-256 is the
## member's, whatever else the reviewer knows of it.
states_member : List(Sbom.Component), Sbom.Member -> Bool
states_member = |components, member| components.any(|component| component.sha256 == member.sha256)

## A member name a `tar` would create only below the extraction directory,
## that an identity can carry: no empty, `.` or `..` part, so no leading
## `/`, and no control, space, backslash or `?` byte.
member_name : Str -> Bool
member_name = |name| {
	parts = name.split_on("/")
	!name.is_empty() and name.to_utf8().len() <= 512 and !parts.any(|part| part.is_empty() or part == "." or part == "..") and name.to_utf8().all(|byte| byte > 32 and byte != 127 and byte != '\\' and byte != '?')
}

valid_members : List(Sbom.Member) -> Try({}, Str)
valid_members = |members| {
	if members.len() > 4096 {
		return Err("more than 4096 archive members")
	}
	names = members.map(|member| member.name)
	if unique(names).len() != names.len() {
		return Err("an archive member is listed twice")
	}
	for member in members {
		if !member_name(member.name) {
			return Err("unsafe archive member name ${Json.to_str(member.name)}")
		}
		if !hex(member.sha256) {
			return Err("the SHA-256 of archive member ${member.name} is not 64 lowercase hex digits")
		}
	}
	Ok({})
}

## The component identifier of a member: `member-` and its path with `/`
## and `_` as `-`, as the platform's linker members are named, or, when the
## path has other characters an identifier cannot, a hashed form of it.
member_id : Sbom.Member -> Str
member_id = |member| {
	direct = "member-${member.name.replace_each("/", "-").replace_each("_", "-")}"
	if (valid_id(direct) and direct.to_utf8().len() <= 128) direct else "member-${local_ref(member.name)}"
}

expect member_id({ name: "targets/x64musl/libc.a", size: 0, sha256: "" }) == "member-targets-x64musl-libc.a"
expect member_id({ name: "fonts/a+b.ttf", size: 0, sha256: "" }).starts_with("member-fonts-a-b.ttf-")
expect member_name("src/Main.roc") and member_name("LICENSE") and !member_name("") and !member_name("/etc/passwd") and !member_name("../escape") and !member_name("a/../b") and !member_name("dir/") and !member_name("a b") and !member_name("a\\b")

leaks : Str -> Bool
leaks = |value| ["/Users/", "/home/", "/private/", "/tmp/", "/var/", "/nix/store/", "C:\\\\Users\\\\", "token=", "password=", "ghp_", "github_pat_", "BEGIN PRIVATE KEY"].any(|marker| value.contains(marker))

no_leaks : Str -> Try(Str, Str)
no_leaks = |text| if (leaks(text)) Err("SBOM contains credential or absolute developer path") else Ok(text)

## What both renderings require of their inputs.
bindable : Sbom.Inventory, Sbom.Subject, Sbom.Context -> Try({}, Str)
bindable = |inventory, subject, context| {
	if !kind_valid(subject.kind) or !supplier(subject.producer) or !license(subject.license) or subject.copyright.is_empty() or subject.attribution.is_empty() or (!subject.license_url.is_empty() and !uri(subject.license_url)) or (subject.license.contains("LicenseRef-") and subject.license_url.is_empty()) {
		return Err("invalid reviewed subject metadata")
	}
	if !uri(subject.url) or !namespace_identity(context.namespace) or context.namespace.contains("#") {
		return Err("invalid or credential-bearing subject/document URI")
	}
	terms = inventory.components.map(|entry| { license: entry.license, license_url: entry.license_url }).append({ license: subject.license, license_url: subject.license_url }).fold([], |all, entry| all.concat(SbomLicenses.custom_ids(entry.license).map(|id| { id, url: entry.license_url })))
	for term in terms {
		if terms.any(|other| other.id == term.id and other.url != term.url) {
			return Err("subject and component LicenseRef terms conflict")
		}
	}
	if inventory.target != subject.target {
		return Err("subject target differs from inspected target")
	}
	_ = Sbom.inspect_declared(subject.target, { profile: Sbom.profile, imported_documents: [], unavailable_sboms: [], components: inventory.components.map(|entry| { ..entry, origin: "reviewed" }), relationships: inventory.relationships, coverage: inventory.coverage, inputs: inventory.inputs }, inventory.inspected)?
	if unique(inventory.inspected).len() != inventory.inspected.len() or inventory.inspected.sort_with(Project.bytewise) != inventory.inputs.map(|entry| entry.input).sort_with(Project.bytewise) {
		return Err("inventory evidence does not account for inspected inputs")
	}
	if !subject.license.contains("LicenseRef-") and !subject.license_url.is_empty() {
		return Err("license_url is only supported for LicenseRef terms; omit it for standard licenses")
	}
	if !ArtifactName.valid(subject.filename) or subject.version.is_empty() or subject.target.is_empty() or !hex(subject.sha256) {
		return Err("invalid subject filename/version/target/SHA-256")
	}
	if (!CycloneDx.serial_number(context.namespace) and (!context.namespace.starts_with("https://") or !context.namespace.ends_with("revision-${context.revision}"))) or context.revision.is_empty() or !Spdx3.timestamp(context.created) or !agent(context.author) or !context.generator.starts_with("Tool: ") or context.generator == "Tool: " {
		return Err("explicit namespace/revision/time/author/generator required")
	}
	if inventory.components.any(|component| !Sbom.admits_target(subject.target, component.target)) {
		return Err("subject target differs from inspected inventory")
	}
	Ok({})
}

agent : Str -> Bool
agent = |value| (value.starts_with("Organization: ") and value != "Organization: ") or (value.starts_with("Person: ") and value != "Person: ")

evidence : Sbom.Inventory, Sbom.Subject, Sbom.Context -> Str
evidence = |inventory, subject, context| Json.to_str({ profile: Sbom.profile, revision: context.revision, target: subject.target, coverage: inventory.coverage, inspected: inventory.inspected, dispositions: inventory.inputs })

component_comment : Sbom.Component -> Str
component_comment = |component| Json.to_str({ kind: component.kind, copyright: component.copyright, attribution: component.attribution, package_url: package_url(component), source_refs: component.source_refs, identity: component.identity, origin: component.origin, target: component.target, modifications: component.modified })

subject_comment : Sbom.Subject -> Str
subject_comment = |subject| Json.to_str({ kind: subject.kind, copyright: subject.copyright, attribution: subject.attribution, target: subject.target, digest_kind: "final-deliverable-sha256" })

# Standard fields are authoritative. The wire comment carries only facts the
# standard does not carry; normalize it on read to keep the public Package
# value and old full-comment readers compatible with previously emitted files.
wire_comment : Sbom.Package -> Str
wire_comment = |entry| {
	if entry.id == subject_id {
		custom : { kind : Str, target : Str, digest_kind : Str }
		custom = Json.parse(entry.comment) ?? crash "constructed subject metadata"
		Json.to_str({ blueprint_metadata_format: "standard-fields-v1", kind: custom.kind, target: custom.target, digest_kind: custom.digest_kind })
	} else {
		custom : { kind : Str, identity : Str, origin : Str, target : Str, modifications : Str }
		custom = Json.parse(entry.comment) ?? crash "constructed component metadata"
		Json.to_str({ blueprint_metadata_format: "standard-fields-v1", kind: custom.kind, identity: custom.identity, origin: custom.origin, target: custom.target, modifications: custom.modifications })
	}
}

normalize_comment : Sbom.Package -> Try(Sbom.Package, Str)
normalize_comment = |entry| {
	tree = SbomJson.decode(entry.comment) ?? JsonData.Null
	match (tree.field("blueprint_metadata_format") ?? JsonData.Null).string() {
		Err(_) => Ok(entry)
		Ok("standard-fields-v1") => {
			# This explicitly versioned record is closed. Unknown keys may be
			# supplier notices and cannot be silently discarded on normalization.
			names = if (entry.id == subject_id) ["blueprint_metadata_format", "kind", "target", "digest_kind"] else ["blueprint_metadata_format", "kind", "identity", "origin", "target", "modifications"]
			if tree.keys().len() != names.len() or tree.keys().any(|name| !names.contains(name)) {
				return Err("unsupported keys in compact standard-fields-v1 metadata")
			}
			if entry.id == subject_id {
				custom : Try({ kind : Str, target : Str, digest_kind : Str }, _)
				custom = Json.parse(entry.comment)
				metadata = custom.map_err(|_| "invalid compact subject metadata")?
				if metadata.kind != entry.kind {
					return Err("standard kind differs from compact metadata")
				}
				Ok({ ..entry, comment: Json.to_str({ kind: metadata.kind, copyright: entry.copyright, attribution: entry.attribution, target: metadata.target, digest_kind: metadata.digest_kind }) })
			} else {
				custom : Try({ kind : Str, identity : Str, origin : Str, target : Str, modifications : Str }, _)
				custom = Json.parse(entry.comment)
				metadata = custom.map_err(|_| "invalid compact component metadata")?
				if metadata.kind != entry.kind {
					return Err("standard kind differs from compact metadata")
				}
				Ok({ ..entry, comment: Json.to_str({ kind: metadata.kind, copyright: entry.copyright, attribution: entry.attribution, package_url: entry.identity, source_refs: entry.source_refs, identity: metadata.identity, origin: metadata.origin, target: metadata.target, modifications: metadata.modifications }) })
			}
		}
		Ok(_) => Err("unsupported compact metadata format")
	}
}

# Keep actual modification/provenance notes, not an entire recursively escaped
# copy of the supplier's canonical JSON metadata. The immutable document digest
# and locator above identify the complete original evidence.
upstream_modifications : Sbom.Package -> Str
upstream_modifications = |entry| {
	if entry.comment.is_empty() {
		return "NOASSERTION"
	}
	# Typed JSON decoding alone ignores unknown fields. Recognize the entire
	# canonical shape first, so foreign JSON prose never loses extra facts.
	exact = |tree, names| tree.keys().len() == names.len() and names.all(|name| tree.keys().contains(name))
	tree = SbomJson.decode(entry.comment) ?? JsonData.Null
	if entry.id == subject_id and exact(tree, ["kind", "copyright", "attribution", "target", "digest_kind"]) {
		subject : Try({ kind : Str, copyright : Str, attribution : Str, target : Str, digest_kind : Str }, _)
		subject = Json.parse(entry.comment)
		match subject {
			Ok(found) if found.kind == entry.kind and found.copyright == entry.copyright and found.attribution == entry.attribution and !found.target.is_empty() and found.digest_kind == "final-deliverable-sha256" => return "NOASSERTION"
			_ => return entry.comment
		}
	}
	if entry.id == subject_id or !exact(tree, ["kind", "copyright", "attribution", "package_url", "source_refs", "identity", "origin", "target", "modifications"]) {
		return entry.comment
	}
	if !((tree.field("source_refs") ?? JsonData.Null).array() ?? [JsonData.Null]).all(|reference| exact(reference, ["type", "url"])) {
		return entry.comment
	}
	custom : Try({ kind : Str, copyright : Str, attribution : Str, package_url : Str, source_refs : List(Sbom.SourceRef), identity : Str, origin : Str, target : Str, modifications : Str }, _)
	custom = Json.parse(entry.comment)
	found = match custom {
		Ok(value) if value.kind == entry.kind and value.copyright == entry.copyright and value.attribution == entry.attribution and value.package_url == entry.identity and value.source_refs == entry.source_refs and !value.identity.is_empty() and !value.origin.is_empty() => value
		_ => return entry.comment
	}
	if found.modifications.is_empty() {
		return "NOASSERTION"
	}
	# Only our complete bounded provenance record is a wrapper. An original
	# note that happens to contain a format marker remains original prose.
	if found.modifications.count_utf8_bytes() > 16384 {
		return found.modifications
	}
	provenance_tree = SbomJson.decode(found.modifications) ?? JsonData.Null
	if !exact(provenance_tree, ["format", "document", "component", "modifications", "normalization"]) or !exact(provenance_tree.field("document") ?? JsonData.Null, ["namespace", "url", "sha256"]) {
		return found.modifications
	}
	provenance : Try({ format : Str, document : { namespace : Str, url : Str, sha256 : Str }, component : Str, modifications : Str, normalization : List(Str) }, _)
	provenance = Json.parse(found.modifications)
	match provenance {
		Ok(record) if record.format == "blueprint-import-v1" and namespace_identity(record.document.namespace) and uri(record.document.url) and hex(record.document.sha256) and (record.component == subject_id or valid_id(record.component)) and record.component.count_utf8_bytes() <= 256 and record.normalization.len() <= 4096 => record.modifications
		_ => found.modifications
	}
}

## The packages of a rendering, the subject first.
packages_of : Sbom.Inventory, Sbom.Subject -> List(Sbom.Package)
packages_of = |inventory, subject| inventory.components.map(component_package).prepend({ kind: subject.kind, copyright: subject.copyright, attribution: subject.attribution, source_refs: [], id: subject_id, name: subject.filename, version: subject.version, supplier: subject.producer, download: subject.url, license: subject.license, license_url: subject.license_url, sha256: subject.sha256, identity: "", comment: subject_comment(subject) })

package_url : Sbom.Component -> Str
package_url = |component| if (component.package_url.is_empty() and component.identity.starts_with("pkg:")) component.identity else component.package_url

kind_valid : Str -> Bool
kind_valid = |kind| ["library", "application", "file", "unknown"].contains(kind)

refs_valid : List(Sbom.SourceRef) -> Bool
refs_valid = |refs| refs.len() <= 16 and refs.all(|ref| ["vcs", "source-distribution"].contains(ref.type) and ref.url != "NOASSERTION" and uri(ref.url)) and unique(refs.map(|ref| "${ref.type} ${ref.url}")).len() == refs.len()

purpose : Str -> Str
purpose = |kind| if (kind == "unknown") "other" else kind

read_purpose : Str -> Str
read_purpose = |kind| if (kind_valid(kind)) kind else "unknown"

## SPDX 3.0.1

json_member : Str, JsonData -> { name : Str, value : JsonData }
json_member = |key, value| { name: key, value }

json_text : Str -> JsonData
json_text = |value| JsonData.String(value)

texts : List(Str) -> JsonData
texts = |values| JsonData.Array(values.map(json_text))

## The members present when `condition` holds.
when : Bool, List({ name : Str, value : JsonData }) -> List({ name : Str, value : JsonData })
when = |condition, members| if (condition) members else []

spdx3 : Sbom.Inventory, Sbom.Subject, Sbom.Context -> JsonData
spdx3 = |inventory, subject, context| {
	iri = |local| "${context.namespace}#${local}"
	creation = json_member("creationInfo", json_text("_:c"))
	element = |type, local, members| JsonData.Object([json_member("type", json_text(type)), json_member("spdxId", json_text(iri(local))), creation].concat(members))
	listed_packages = packages_of(inventory, subject)
	agents = unique(listed_packages.map(|entry| entry.supplier).keep_if(agent).prepend(context.author))
	agent_local = |name| "a/${(agents.find_first_index(|candidate| candidate == name) ?? 0).to_str()}"
	agent_nodes = agents.map(
		|name|
			if name.starts_with("Person: ") {
				element("Person", agent_local(name), [json_member("name", json_text(name.drop_prefix("Person: ")))])
			} else {
				element("Organization", agent_local(name), [json_member("name", json_text(name.drop_prefix("Organization: ")))])
			},
	)
	package_nodes = listed_packages.map(
		|entry| element(
			"software_Package",
			entry.id,
			[json_member("name", json_text(entry.name)), json_member("comment", json_text(wire_comment(entry))), json_member("software_primaryPurpose", json_text(purpose(entry.kind))), json_member("software_copyrightText", json_text(entry.copyright)), json_member("software_attributionText", texts(if (entry.attribution == "NOASSERTION") [] else [entry.attribution])), json_member("software_sourceInfo", json_text(Json.to_str(entry.source_refs))), json_member("software_packageVersion", json_text(entry.version))]
				.concat(when(entry.download != "NOASSERTION", [json_member("software_downloadLocation", json_text(entry.download))]))
				.concat(when(entry.supplier != "NOASSERTION", [json_member("suppliedBy", json_text(iri(agent_local(entry.supplier))))]))
				.concat(when(!entry.identity.is_empty(), [json_member("software_packageUrl", json_text(entry.identity))]))
				.concat(when(!entry.sha256.is_empty(), [json_member("verifiedUsing", JsonData.Array([JsonData.Object([json_member("type", json_text("Hash")), json_member("algorithm", json_text("sha256")), json_member("hashValue", json_text(entry.sha256))])]))])),
		),
	)
	# One license element for each distinct expression and terms location.
	terms = |entry| "${entry.license} ${entry.license_url}"
	expressed = listed_packages.keep_if(|entry| entry.license != "NOASSERTION" and entry.license != "NONE").fold([], |all, entry| if (all.any(|seen| terms(seen) == terms(entry))) all else all.append(entry))
	license_local = |entry| "l/${(expressed.find_first_index(|seen| terms(seen) == terms(entry)) ?? 0).to_str()}"
	license_nodes = expressed.map(
		|entry| element(
			"simplelicensing_LicenseExpression",
			license_local(entry),
			[json_member("simplelicensing_licenseExpression", json_text(entry.license)), json_member("simplelicensing_licenseListVersion", json_text("3.26.0"))]
				.concat(when(!SbomLicenses.custom_ids(entry.license).is_empty() and entry.license_url != "NOASSERTION", [json_member("simplelicensing_customIdToUri", JsonData.Array(SbomLicenses.custom_ids(entry.license).map(|id| JsonData.Object([json_member("type", json_text("DictionaryEntry")), json_member("key", json_text(id)), json_member("value", json_text(entry.license_url))]))))])),
		),
	)
	declared = listed_packages.map(
		|entry| {
			license_target = if (entry.license == "NOASSERTION") "expandedlicensing_NoAssertionLicense" else if (entry.license == "NONE") "expandedlicensing_NoneLicense" else iri(license_local(entry))
			{ from: iri(entry.id), relation: "hasDeclaredLicense", scope: "", to: license_target, basis: "" }
		},
	)
	stated = declared.concat(inventory.relationships.map(|edge| { from: iri(edge.from), relation: edge.relation, scope: edge.scope, to: iri(edge.to), basis: edge.basis }))
	var $relationship_nodes = []
	for edge in stated {
		local = "r/${$relationship_nodes.len().to_str()}"
		$relationship_nodes = $relationship_nodes.append(
			element(
				if (edge.scope.is_empty()) "Relationship" else "LifecycleScopedRelationship",
				local,
				[json_member("from", json_text(edge.from)), json_member("relationshipType", json_text(edge.relation)), json_member("to", texts([edge.to]))]
					.concat(when(!edge.scope.is_empty(), [json_member("scope", json_text(edge.scope))]))
					.concat(when(!edge.basis.is_empty(), [json_member("comment", json_text(edge.basis))])),
			),
		)
	}
	contents = package_nodes.concat(license_nodes).concat($relationship_nodes)
	ids_of = |nodes| nodes.map(|node| (node.field("spdxId") ?? JsonData.Null).string() ?? "")
	creation_info = JsonData.Object([json_member("type", json_text("CreationInfo")), json_member("@id", json_text("_:c")), json_member("specVersion", json_text(Spdx3.version)), json_member("created", json_text(context.created)), json_member("createdBy", texts([iri(agent_local(context.author))])), json_member("createdUsing", texts([iri("t/")]))])
	tool = element("Tool", "t/", [json_member("name", json_text(context.generator.drop_prefix("Tool: ")))])
	data_license = element("simplelicensing_LicenseExpression", "l/data", [json_member("simplelicensing_licenseExpression", json_text("CC0-1.0")), json_member("simplelicensing_licenseListVersion", json_text("3.26.0"))])
	bom = element("software_Sbom", "b/", [json_member("software_sbomType", texts(["build"])), json_member("rootElement", texts([iri(subject_id)])), json_member("element", texts(ids_of(contents)))])
	annotation = element("Annotation", "e/", [json_member("annotationType", json_text("other")), json_member("contentType", json_text("application/json")), json_member("subject", json_text(iri("d/"))), json_member("statement", json_text(evidence(inventory, subject, context)))])
	listed = agent_nodes.append(tool).append(bom).append(data_license).concat(contents).append(annotation)
	document = element("SpdxDocument", "d/", [json_member("name", json_text(subject.filename)), json_member("dataLicense", json_text(iri("l/data"))), json_member("profileConformance", texts(["core", "simpleLicensing", "software"])), json_member("rootElement", texts([iri("b/")])), json_member("element", texts(ids_of(listed)))])
	JsonData.Object([json_member("@context", json_text(Spdx3.context)), json_member("@graph", JsonData.Array(agent_nodes.prepend(creation_info).append(tool).append(document).append(bom).append(data_license).concat(contents).append(annotation)))])
}

read_spdx3 : List(Spdx3.Node) -> Try(Sbom.Document, Str)
read_spdx3 = |nodes| {
	documents = nodes.keep_if(|node| node.type == "SpdxDocument")
	document = match documents {
		[only] => only
		_ => return Err("an SPDX 3 document holds exactly one SpdxDocument")
	}
	namespace = match document.id.split_on("#") {
		[base, _] => base
		_ => return Err("SpdxDocument spdxId must be NAMESPACE#fragment")
	}
	local = |id| {
		fragment = id.drop_prefix("${namespace}#")
		if (id.starts_with("${namespace}#") and !fragment.is_empty() and !fragment.contains("#")) Ok(local_ref(fragment)) else Err("${id} is not NAMESPACE#name in the document namespace ${namespace}")
	}
	by_id = Lookup.index(nodes.keep_if(|node| !node.id.is_empty()).map(|node| { key: node.id, value: node }))
	field_text = |tree, key| (tree.field(key) ?? JsonData.Null).string() ?? ""
	field_texts = |tree, key| ((tree.field(key) ?? JsonData.Array([])).array() ?? []).map(|item| item.string() ?? "")
	declared = nodes.keep_if(|node| (node.type == "Relationship" or node.type == "LifecycleScopedRelationship") and field_text(node.tree, "relationshipType") == "hasDeclaredLicense")
	var $found = []
	for node in nodes.keep_if(|candidate| (candidate.type == "software_Package" or candidate.type == "software_File")) {
		id = local(node.id)?
		supplied = field_text(node.tree, "suppliedBy")
		supplied_by = match Lookup.find(by_id, supplied) {
			Ok(agent_node) => if (agent_node.type == "Person") "Person: ${field_text(agent_node.tree, "name")}" else "Organization: ${field_text(agent_node.tree, "name")}"
			Err(_) => if (supplied == "SpdxOrganization") "Organization: SPDX" else "NOASSERTION"
		}
		licenses = declared.keep_if(|relationship| field_text(relationship.tree, "from") == node.id).fold([], |all, relationship| all.concat(field_texts(relationship.tree, "to")))
		(license_text, license_url) = match licenses {
			[] | ["expandedlicensing_NoAssertionLicense"] => ("NOASSERTION", "")
			["expandedlicensing_NoneLicense"] => ("NONE", "")
			[expression_id] => {
				expression = (Lookup.find(by_id, expression_id) ?? { type: "", id: "", tree: JsonData.Null }).tree
				value = field_text(expression, "simplelicensing_licenseExpression")
				first = SbomLicenses.custom_ids(value).first() ?? ""
				entries = (expression.field("simplelicensing_customIdToUri") ?? JsonData.Array([])).array() ?? []
				(value, entries.find_first(|entry| field_text(entry, "key") == first).map_ok(|entry| field_text(entry, "value")) ?? (if (first.is_empty()) "" else "NOASSERTION"))
			}
			_ => return Err("package ${id} declares more than one license")
		}
		hashes = (node.tree.field("verifiedUsing") ?? JsonData.Array([])).array() ?? []
		sha256 = hashes.find_first(|hash| field_text(hash, "algorithm") == "sha256").map_ok(|hash| field_text(hash, "hashValue")) ?? ""
		purl = match node.tree.field("software_packageUrl") {
			Ok(String(value)) => value
			_ => ((node.tree.field("externalIdentifier") ?? JsonData.Array([])).array() ?? []).find_first(|entry| field_text(entry, "externalIdentifierType") == "packageUrl").map_ok(|entry| field_text(entry, "identifier")) ?? ""
		}
		$found = $found.append({
			kind: if (node.type == "software_File") "file" else read_purpose(field_text(node.tree, "software_primaryPurpose")),
			copyright: unknown_text(field_text(node.tree, "software_copyrightText")),
			attribution: unknown_text(Str.join_with(field_texts(node.tree, "software_attributionText"), "\n")),
			source_refs: read_refs(field_text(node.tree, "software_sourceInfo")),
			id,
			name: field_text(node.tree, "name"),
			version: unknown_text(field_text(node.tree, "software_packageVersion")),
			supplier: supplied_by,
			download: if (node.tree.field("software_downloadLocation").is_ok()) field_text(node.tree, "software_downloadLocation") else "NOASSERTION",
			license: license_text,
			license_url,
			sha256,
			identity: purl,
			comment: field_text(node.tree, "comment"),
		})
	}
	package_iris = nodes.keep_if(|node| (node.type == "software_Package" or node.type == "software_File")).map(|node| node.id)
	var $roots = []
	for root in field_texts(document.tree, "rootElement") {
		match Lookup.find(by_id, root) {
			Ok(node) if node.type == "software_Sbom" => {
				$roots = $roots.concat(field_texts(node.tree, "rootElement"))
			}
			_ => {
				$roots = $roots.append(root)
			}
		}
	}
	var $edges = []
	var $gaps = []
	for node in nodes.keep_if(|candidate| candidate.type == "Relationship" or candidate.type == "LifecycleScopedRelationship") {
		relation = field_text(node.tree, "relationshipType")
		from = field_text(node.tree, "from")
		destinations = field_texts(node.tree, "to")
		scope = field_text(node.tree, "scope")
		if relation == "describes" {
			$roots = $roots.concat(destinations)
		} else if relation == "hasDeclaredLicense" or relation == "hasConcludedLicense" {
			{}
		} else if !Sbom.relations.contains(relation) {
			$gaps = $gaps.concat(destinations.map(|_| "relationship of type ${relation}, which has no composition meaning"))
		} else if !scope.is_empty() and (relation != "dependsOn" or !Sbom.scopes.contains(scope)) {
			$gaps = $gaps.concat(destinations.map(|_| "${relation} relationship with lifecycle scope ${scope}"))
		} else {
			for destination in destinations {
				if !package_iris.contains(from) or !package_iris.contains(destination) {
					$gaps = $gaps.append("relationship to an element that is not a package")
				} else {
					$edges = $edges.append({ from: local(from)?, to: local(destination)?, relation, scope, basis: field_text(node.tree, "comment") })
				}
			}
		}
	}
	var $root_ids = []
	for root in unique($roots) {
		if package_iris.contains(root) {
			$root_ids = $root_ids.append(local(root)?)
		} else {
			$gaps = $gaps.append("described element that is not a package")
		}
	}
	statements = nodes.keep_if(|node| node.type == "Annotation" and field_text(node.tree, "annotationType") == "other" and field_text(node.tree, "subject") == document.id).map(|node| field_text(node.tree, "statement"))
	Ok({ version: "SPDX-${Spdx3.version}", namespace, name: field_text(document.tree, "name"), roots: $root_ids, packages_: $found, relationships: $edges, evidence: statements, gaps: tally($gaps) })
}

## SPDX 2.3

## An SPDX 2 relationship stating `edge`: `dependsOn` with a lifecycle scope,
## and the relationships SPDX 3 names from the other end, reverse.
spdx2_relationship : Sbom.Edge -> { from : Str, to : Str, type : Str }
spdx2_relationship = |edge| {
	forward = |type| { from: edge.from, to: edge.to, type }
	reverse = |type| { from: edge.to, to: edge.from, type }
	match (edge.relation, edge.scope) {
		("contains", _) => forward("CONTAINS")
		("dependsOn", "build") => reverse("BUILD_DEPENDENCY_OF")
		("dependsOn", "test") => reverse("TEST_DEPENDENCY_OF")
		("dependsOn", "development") => reverse("DEV_DEPENDENCY_OF")
		("dependsOn", "runtime") => reverse("RUNTIME_DEPENDENCY_OF")
		("dependsOn", _) => forward("DEPENDS_ON")
		("generates", _) => forward("GENERATES")
		("patchedBy", _) => reverse("PATCH_FOR")
		("hasVariant", _) => reverse("VARIANT_OF")
		("copiedTo", _) => reverse("COPY_OF")
		_ => forward("OTHER")
	}
}

## The Composition spelling of an SPDX 2 relationship, or Missing when it
## has none.
from_spdx2 : Str, Str, Str, Str -> Try(Sbom.Edge, [Missing])
from_spdx2 = |from, type, to, basis| {
	forward = |relation, scope| Ok({ from, to, relation, scope, basis })
	reverse = |relation, scope| Ok({ from: to, to: from, relation, scope, basis })
	match type {
		"CONTAINS" => forward("contains", "")
		"CONTAINED_BY" => reverse("contains", "")
		"DEPENDS_ON" => forward("dependsOn", "")
		"DEPENDENCY_OF" => reverse("dependsOn", "")
		"BUILD_DEPENDENCY_OF" => reverse("dependsOn", "build")
		"TEST_DEPENDENCY_OF" => reverse("dependsOn", "test")
		"DEV_DEPENDENCY_OF" => reverse("dependsOn", "development")
		"RUNTIME_DEPENDENCY_OF" => reverse("dependsOn", "runtime")
		"GENERATES" => forward("generates", "")
		"GENERATED_FROM" => reverse("generates", "")
		"PATCH_FOR" => reverse("patchedBy", "")
		"VARIANT_OF" => reverse("hasVariant", "")
		"COPY_OF" => reverse("copiedTo", "")
		"OTHER" => forward("other", "")
		_ => Err(Missing)
	}
}

spdx2 : Sbom.Inventory, Sbom.Subject, Sbom.Context -> Str
spdx2 = |inventory, subject, context| {
	entries = packages_of(inventory, subject).map(
		|entry| Json.to_str({
			spdxid: "SPDXRef-${entry.id}",
			name: entry.name,
			versionInfo: entry.version,
			supplier: entry.supplier,
			downloadLocation: entry.download,
			filesAnalyzed: not_analyzed,
			licenseConcluded: "NOASSERTION",
			licenseDeclared: entry.license,
			copyrightText: entry.copyright,
			attributionTexts: if (entry.attribution == "NOASSERTION") [] else [entry.attribution],
			primaryPackagePurpose: if (entry.kind == "file") "FILE" else if (entry.kind == "application") "APPLICATION" else if (entry.kind == "library") "LIBRARY" else "OTHER",
			sourceInfo: Json.to_str(entry.source_refs),
			checksums: if (entry.sha256.is_empty()) [] else [{ algorithm: "SHA256", checksumValue: entry.sha256 }],
			comment: wire_comment(entry),
			externalRefs: if (entry.identity.is_empty()) [] else [{ referenceCategory: "PACKAGE-MANAGER", referenceType: "purl", referenceLocator: entry.identity }],
		}).replace_each("\"spdxid\":", "\"SPDXID\":"),
	)
	relationships = inventory.relationships.map(
		|edge| {
			stated = spdx2_relationship(edge)
			Json.to_str({ spdxElementId: "SPDXRef-${stated.from}", relatedSpdxElement: "SPDXRef-${stated.to}", relationshipType: stated.type, comment: edge.basis })
		},
	).prepend(Json.to_str({ spdxElementId: "SPDXRef-DOCUMENT", relatedSpdxElement: "SPDXRef-${subject_id}", relationshipType: "DESCRIBES" }))
	annotation = Json.to_str({ annotationType: "OTHER", annotator: context.author, annotationDate: context.created, comment: evidence(inventory, subject, context) })
	var $licenses = []
	var $declared = []
	for component in packages_of(inventory, subject) {
		for id in SbomLicenses.custom_ids(component.license) {
			if !$declared.contains(id) {
				$declared = $declared.append(id)
				$licenses = $licenses.append(Json.to_str({ licenseId: id, extractedText: "NOASSERTION", name: id, seeAlsos: if (component.license_url == "NOASSERTION") [] else [component.license_url] }))
			}
		}
	}
	"{\"spdxVersion\":\"SPDX-2.3\",\"dataLicense\":\"CC0-1.0\",\"SPDXID\":\"SPDXRef-DOCUMENT\",\"name\":${Json.to_str(subject.filename)},\"documentNamespace\":${Json.to_str(context.namespace)},\"creationInfo\":${Json.to_str({ created: context.created, creators: [context.author, context.generator], licenseListVersion: "3.26" })},\"packages\":[${Str.join_with(entries, ",")}],\"relationships\":[${Str.join_with(relationships, ",")}],\"annotations\":[${annotation}],\"hasExtractedLicensingInfos\":[${Str.join_with($licenses, ",")}] }\n"
}

read_spdx2 : JsonData -> Try(Sbom.Document, Str)
read_spdx2 = |tree| {
	field_text = |object, key| (object.field(key) ?? JsonData.Null).string() ?? ""
	listed = |object, key| (object.field(key) ?? JsonData.Array([])).array() ?? []
	local = |id| id.drop_prefix("SPDXRef-")
	extracted = listed(tree, "hasExtractedLicensingInfos")
	listed_packages = listed(tree, "packages").map(
		|entry| {
			license_text = if (entry.field("licenseDeclared").is_ok()) field_text(entry, "licenseDeclared") else "NOASSERTION"
			first = SbomLicenses.custom_ids(license_text).first() ?? ""
			{
				kind: match field_text(entry, "primaryPackagePurpose") {
					"FILE" => "file"
					"APPLICATION" => "application"
					"LIBRARY" => "library"
					_ => "unknown"
				},
				copyright: unknown_text(field_text(entry, "copyrightText")),
				attribution: unknown_text(Str.join_with(listed(entry, "attributionTexts").map(|value| value.string() ?? ""), "\n")),
				source_refs: read_refs(field_text(entry, "sourceInfo")),
				id: local(field_text(entry, "SPDXID")),
				name: field_text(entry, "name"),
				version: field_text(entry, "versionInfo"),
				supplier: if (entry.field("supplier").is_ok()) field_text(entry, "supplier") else "NOASSERTION",
				download: field_text(entry, "downloadLocation"),
				license: license_text,
				license_url: match extracted.find_first(|info| field_text(info, "licenseId") == first).map_ok(|info| (listed(info, "seeAlsos").first() ?? JsonData.Null).string() ?? "") {
					Ok(url) if !url.is_empty() => url
					_ => if (first.is_empty()) "" else "NOASSERTION"
				},
				sha256: listed(entry, "checksums").find_first(|checksum| field_text(checksum, "algorithm") == "SHA256").map_ok(|checksum| field_text(checksum, "checksumValue")) ?? "",
				identity: listed(entry, "externalRefs").find_first(|reference| ["PACKAGE-MANAGER", "PACKAGE_MANAGER"].contains(field_text(reference, "referenceCategory")) and field_text(reference, "referenceType") == "purl").map_ok(|reference| field_text(reference, "referenceLocator")) ?? "",
				comment: field_text(entry, "comment"),
			}
		},
	)
	file_entries = listed(tree, "files").map(|entry| { kind: "file", copyright: unknown_text(field_text(entry, "copyrightText")), attribution: unknown_text(Str.join_with(listed(entry, "attributionTexts").map(|value| value.string() ?? ""), "\n")), source_refs: [], id: local(field_text(entry, "SPDXID")), name: field_text(entry, "fileName"), version: "NOASSERTION", supplier: "NOASSERTION", download: "NOASSERTION", license: "NOASSERTION", license_url: "", identity: "", comment: field_text(entry, "comment"), sha256: listed(entry, "checksums").find_first(|checksum| field_text(checksum, "algorithm") == "SHA256").map_ok(|checksum| field_text(checksum, "checksumValue")) ?? "" })
	package_ids = listed(tree, "packages").concat(listed(tree, "files")).map(|entry| field_text(entry, "SPDXID"))
	files = listed(tree, "snippets").map(|_| "snippet")

	## Why an endpoint is not a package of this document, if it is not.
	elsewhere : Str -> Try({}, Str)
	elsewhere = |id|
		if (package_ids.contains(id)) Ok({})
		else if (id == "SPDXRef-DOCUMENT") Err("relationship with the document itself")
		else if (id == "NONE" or id == "NOASSERTION") Err("relationship to ${id}")
		else if (id.starts_with("DocumentRef-")) Err("relationship into another SPDX document")
		else Err("relationship to a file or snippet")
	var $roots = []
	var $gaps = files.concat(listed(tree, "files").keep_if(|entry| !["", "NOASSERTION"].contains(field_text(entry, "licenseConcluded")) or listed(entry, "licenseInfoInFiles").any(|value| value.string() != Ok("NOASSERTION"))).map(|_| "file concluded/observed license facts have no declared-license meaning"))
	for described in listed(tree, "documentDescribes").map(|item| item.string() ?? "") {
		if package_ids.contains(described) {
			$roots = $roots.append(local(described))
		} else {
			$gaps = $gaps.append("described element that is not a package")
		}
	}
	var $edges = []
	for relationship in listed(tree, "relationships") {
		from = field_text(relationship, "spdxElementId")
		type = field_text(relationship, "relationshipType")
		to = field_text(relationship, "relatedSpdxElement")
		described = if (from == "SPDXRef-DOCUMENT" and type == "DESCRIBES") Ok(to) else if (to == "SPDXRef-DOCUMENT" and type == "DESCRIBED_BY") Ok(from) else Err(NotDescribes)
		match described {
			Ok(subject) =>
				if package_ids.contains(subject) {
					$roots = $roots.append(local(subject))
				} else {
					$gaps = $gaps.append("described element that is not a package")
				}
			Err(_) =>
				match (elsewhere(from), elsewhere(to)) {
					(Ok(_), Ok(_)) =>
						match from_spdx2(local(from), type, local(to), field_text(relationship, "comment")) {
							Ok(edge) => {
								$edges = $edges.append(edge)
							}
							Err(Missing) => {
								$gaps = $gaps.append("relationship of type ${type}, which has no composition meaning")
							}
						}
					(Err(reason), _) => {
						$gaps = $gaps.append(reason)
					}
					(_, Err(reason)) => {
						$gaps = $gaps.append(reason)
					}
				}
		}
	}
	statements = listed(tree, "annotations").keep_if(|annotation| field_text(annotation, "annotationType") == "OTHER").map(|annotation| field_text(annotation, "comment"))
	Ok({ version: field_text(tree, "spdxVersion"), namespace: field_text(tree, "documentNamespace"), name: field_text(tree, "name"), roots: unique($roots), packages_: listed_packages.concat(file_entries), relationships: $edges, evidence: statements, gaps: tally($gaps) })
}

resolve : Sbom.Component, Lock -> Try(Sbom.Component, Str)
resolve = |component, lock| {
	if component.origin == "reviewed" {
		return Ok(component)
	}
	if component.origin.starts_with("source:") {
		name = component.origin.drop_prefix("source:")
		source = lock.sources.find_first(|candidate| candidate.name == name).map_err(|_| "unresolved locked source")?
		locked_version = if (source.rev.is_empty()) source.digest else source.rev
		# A flat file's pin is its digest alone, so the release version a
		# reviewer states is supplemental, as it is for a fetched program; a
		# revision or tree pin states its own version.
		file = source.provider == "file"
		version = if (file and !component.version.is_empty()) component.version else locked_version
		stable_identity = "urn:blueprint:source:${source.name}:${source.rev}:${source.digest}"
		if (!file and !component.version.is_empty() and component.version != locked_version) or (!component.download.is_empty() and component.download != source.ref) or (!component.identity.is_empty() and component.identity != stable_identity and component.identity != "${source.ref}@${source.rev}#${source.digest}") {
			return Err("supplemental metadata conflicts with locked source")
		}
		var $digest = ""
		if source.provider == "file" {
			$digest = source.digest.drop_prefix("sha256:")
			if !source.digest.starts_with("sha256:") or !hex($digest) or (!component.sha256.is_empty() and component.sha256 != $digest) {
				return Err("supplemental file SHA-256 conflicts with authoritative flat file pin")
			}
		} else if !component.sha256.is_empty() {
			return Err("tree identity is not an archive SHA-256")
		}
		canonical = if source.ref.starts_with("github:") and !source.rev.is_empty() {
			parts = source.ref.drop_prefix("github:").split_on("/")
			"https://github.com/${Str.join_with(parts.take_first(2), "/")}/tree/${source.rev}"
		} else if (source.ref.starts_with("tarball+https://")) source.ref.drop_prefix("tarball+") else if (uri(source.ref)) source.ref else "NOASSERTION"
		return Ok({ ..component, version, sha256: $digest, download: canonical, identity: stable_identity })
	}
	if component.origin.starts_with("program:") {
		entry = lock.fetched.find_first(|candidate| component.origin == "program:${candidate.name}:${candidate.system}").map_err(|_| "unresolved locked program")?
		stable_identity = "urn:blueprint:fetched:${entry.name}:${entry.system}:${entry.sha256}"
		if (!component.sha256.is_empty() and component.sha256 != entry.sha256) or (!component.download.is_empty() and !entry.urls.contains(component.download)) or (!component.target.is_empty() and component.target != entry.system) or (!component.identity.is_empty() and component.identity != stable_identity) {
			return Err("supplemental metadata conflicts with locked program")
		}
		return Ok({ ..component, version: if (component.version.is_empty()) "sha256-${entry.sha256}" else component.version, sha256: entry.sha256, download: if (component.download.is_empty()) (entry.urls.first() ?? "NOASSERTION") else component.download, identity: stable_identity, target: entry.system })
	}
	Err("unknown component origin; use reviewed or an authoritative lock reference")
}

# Reviewed URI profile: HTTPS only, no userinfo, query, backslash or whitespace.
# Immutable versions/revisions belong in the path; explicit unknown is allowed.
uri : Str -> Bool
uri = |value| {
	if value == "NOASSERTION" {
		return True
	}
	if !value.starts_with("https://") or value.contains("?") or value.contains("\\") or value.to_utf8().any(|byte| byte <= 32 or byte == 127) {
		return False
	}
	host = value.drop_prefix("https://").split_on("/").first() ?? ""
	!host.is_empty() and !host.contains("@") and !host.contains("%") and host != "localhost" and !host.starts_with("127.") and host != "[::1]"
}

identity : Str -> Bool
identity = |value| {
	if value.starts_with("https://") {
		return uri(value)
	}
	# An identity names something and is never fetched, so it may be http.
	if value.starts_with("http://") {
		return uri("https://${value.drop_prefix("http://")}")
	}
	# A versioned package URL; qualifiers after `?` (such as `?arch=`) are allowed.
	if value.starts_with("pkg:") {
		return !value.contains("\\") and !value.contains(" ") and (value.split_on("?").first() ?? "").contains("@")
	}
	if value.starts_with("urn:") {
		return !value.contains(" ") and !value.contains("\\") and !value.contains("?")
	}
	# Source identity is the provider reference + immutable revision + tree digest.
	value.starts_with("github:") and !value.contains("?") and !value.contains(" ") and value.contains("#sha256-")
}

supplier : Str -> Bool
supplier = |value| value == "NOASSERTION" or agent(value)

license : Str -> Bool
license = |value| value == "NOASSERTION" or value == "NONE" or SbomLicenses.expression(value)

# Import inert, caller-supplied bytes only. Namespace and checksum are distinct
# identities; imports never download a URI or execute a document's contents.
expand_import : Sbom.Imported, Str, Try(Sbom.Component, [Unbound]) -> Try({ components : List(Sbom.Component), relationships : List(Sbom.Edge), coverage : List(Sbom.Coverage) }, Str)
expand_import = |imported, target, binding| {
	if !valid_id(imported.id) or !uri(imported.url) or !namespace_identity(imported.namespace) or !hex(imported.sha256) or !Sbom.json_within_bounds(imported.document) or imported.contact.is_empty() or imported.basis.is_empty() or !Sbom.relations.contains(imported.relation) {
		return Err("invalid or oversized imported reference")
	}
	# An import states its subject's target: `source` for an
	# architecture-independent archive, otherwise the inventory's own.
	if (imported.target.is_empty() and target != "source") or !Sbom.admits_target(target, imported.target) {
		return Err("import target differs from subject")
	}
	if Crypto.SHA256.hash(imported.document.to_utf8()).to_hex() != imported.sha256 {
		return Err("imported SBOM content digest mismatch")
	}
	decoded = Sbom.read(imported.document).map_err(|problem| "imported SBOM outside the supported profile: ${problem}")?
	if decoded.namespace != imported.namespace or decoded.packages_.is_empty() or decoded.packages_.len() > 4096 or decoded.relationships.len() > 16384 {
		return Err("invalid imported document identity or bounds")
	}
	ids = decoded.packages_.map(|entry| entry.id)
	if unique(ids).len() != ids.len() or ids.any(|id| id != subject_id and !valid_id(id)) {
		return Err("duplicate/invalid imported component identifier")
	}
	if decoded.roots.is_empty() {
		return Err("imported SBOM lacks a described subject")
	}
	map_id = |id| "${imported.id}-${id}"
	var $edges = []
	for root_id in decoded.roots {
		root = decoded.packages_.find_first(|entry| entry.id == root_id).map_err(|_| "missing imported subject")?
		# A subject bound to a resolved artifact needs its digest; an unbound
		# one, such as a source tree's, may state none.
		digest_ok = hex(root.sha256) or (binding.is_err() and root.sha256.is_empty())
		if root.name != imported.subject.filename or root.version != imported.subject.version or root.sha256 != imported.subject.sha256 or !digest_ok {
			return Err("import subject filename/version/SHA256 mismatch")
		}
		root_comment : Try({ target : Str }, _)
		root_comment = Json.parse(if (root.comment.is_empty()) "{}" else root.comment)
		match root_comment {
			Ok(metadata) => if metadata.target != imported.target {
				return Err("imported document subject target mismatch")
			}
			Err(_) => {}
		}
		match binding {
			Ok(component) => {
				if component.sha256.is_empty() or component.sha256 != root.sha256 or component.version != root.version or (!component.target.is_empty() and component.target != imported.target) {
					return Err("imported subject conflicts with authoritative component artifact")
				}
				$edges = $edges.append({ from: map_id(root.id), to: component.id, relation: "copiedTo", scope: "", basis: "Artifact identity, version and target match resolved input; ${imported.basis}" })
			}
			Err(Unbound) => {
				$edges = $edges.append({ from: subject_id, to: map_id(root.id), relation: imported.relation, scope: "", basis: "UNBOUND upstream artifact statement; ${imported.basis}" })
			}
		}
	}
	# A composition states each relationship once, between two components.
	var $gaps = []
	repeated = Lookup.repeated(Lookup.index(decoded.relationships.map(|edge| { key: edge_key(edge), value: {} })))
	var $stated = []
	for edge in decoded.relationships {
		if !ids.contains(edge.from) or !ids.contains(edge.to) {
			return Err("dangling/external imported relationship; provide referenced graph explicitly")
		}
		key = edge_key(edge)
		if edge.from == edge.to {
			$gaps = $gaps.append("relationship of a package with itself")
		} else if $stated.contains(key) {
			$gaps = $gaps.append("relationship stated more than once")
		} else {
			if repeated.contains(key) {
				$stated = $stated.append(key)
			}
			$edges = $edges.append({ ..edge, from: map_id(edge.from), to: map_id(edge.to), basis: if (edge.basis.is_empty()) "Verified imported ${decoded.version} relationship" else edge.basis })
		}
	}
	# Listing a package places it in the inventory the document describes,
	# without saying how: `other` claims no containment or dependency.
	described = decoded.roots.first() ?? ""
	reached = connected(decoded.roots, decoded.relationships)
	for id in ids.drop_if(|candidate| reached.contains(candidate)) {
		$edges = $edges.append({ from: map_id(described), to: map_id(id), relation: "other", scope: "", basis: "Listed in the imported ${decoded.version} document, which does not connect it to the package it describes" })
	}
	# A package URL two imported packages share stays with the first.
	var $claimed = []
	var $shared = []
	for entry in decoded.packages_ {
		purl = normalized(entry).kept.identity
		if !purl.is_empty() and $claimed.contains(purl) {
			$shared = $shared.append(entry.id)
		} else {
			$claimed = $claimed.append(purl)
		}
	}
	for entry in decoded.packages_ {
		if !refs_valid(entry.source_refs) {
			return Err("invalid imported source reference")
		}
		Sbom.validate_metadata(entry)?
	}
	shared = $shared
	components = decoded.packages_.map(
		|entry| {
			found = normalized(entry)
			kept = if (shared.contains(entry.id)) { kept: { ..found.kept, identity: "" }, notes: found.notes.append("package URL ${found.kept.identity} is shared with another imported package") } else found
			fallback = "${imported.namespace}#${entry.id}"
			{ kind: kept.kept.kind, copyright: kept.kept.copyright, attribution: kept.kept.attribution, package_url: kept.kept.identity, source_refs: kept.kept.source_refs, id: map_id(entry.id), name: kept.kept.name, version: kept.kept.version, producer: kept.kept.supplier, download: kept.kept.download, license: kept.kept.license, license_url: kept.kept.license_url, sha256: kept.kept.sha256, identity: if (kept.kept.identity.is_empty()) fallback else kept.kept.identity, origin: "reviewed", target: imported.target, modified: Json.to_str({ format: "blueprint-import-v1", document: { namespace: imported.namespace, url: imported.url, sha256: imported.sha256 }, component: entry.id, modifications: upstream_modifications(entry), normalization: kept.notes }) }
		},
	)
	# One LicenseRef- names one terms location in a document, so a later
	# package that gives another location for it keeps the first.
	var $terms = []
	var $unified = []
	for component in components {
		custom = SbomLicenses.custom_ids(component.license)
		earlier = $terms.find_first(|entry| custom.contains(entry.id) and entry.url != component.license_url)
		match earlier {
			Ok(first) => {
				$unified = $unified.append({ ..component, license_url: first.url, modified: "${component.modified}; terms location ${component.license_url} replaced by ${first.url}, which the document gave ${first.id} first" })
			}
			Err(_) => {
				known = $terms
				$terms = known.concat(custom.keep_if(|id| !known.any(|entry| entry.id == id)).map(|id| { id, url: component.license_url }))
				$unified = $unified.append(component)
			}
		}
	}
	match $unified.find_first(|component| leaks(Json.to_str(component))) {
		Ok(component) => return Err("imported component ${component.id} names an absolute developer path or a credential; it cannot be published")
		Err(_) => {}
	}
	# Coverage a document states against its own graph, or not in full, is no
	# evidence. A statement stands or falls whole: keeping the rest of one
	# could keep the stronger of two claims that conflict.
	var $claims = []
	for statement in decoded.evidence {
		upstream : Try({ coverage : List(Sbom.Coverage) }, _)
		upstream = Json.parse(Sbom.normalize_input(statement) ?? statement)
		match upstream {
			Ok(evidence_) => {
				claims = $claims.concat(evidence_.coverage)
				if Sbom.validate_coverage(claims, ids, decoded.relationships).is_ok() {
					$claims = claims
				} else {
					$gaps = $gaps.append("coverage statement that is incomplete, repeated or contradictory")
				}
			}
			Err(_) => {}
		}
	}
	verified = if (binding.is_ok()) "Document digest and upstream subject artifact identity match; completeness and undisclosed closure remain unverified" else "Document integrity verified; upstream subject not bound to a resolved artifact, so composition claims remain unverified"
	gaps = decoded.gaps.concat(tally($gaps))
	omitted = if (gaps.is_empty()) "" else ". Not imported from ${decoded.version}: ${Str.join_with(gaps, "; ")}"
	coverage = $claims.map(
		|claim| {
			..claim,
			scope: "import:${imported.id}:${claim.scope}",
			component: if claim.component.is_empty() {
				""
			} else {
				map_id(claim.component)
			},
		},
	).prepend({ scope: "import:${imported.id}", component: "", aspect: "", status: "incomplete", reason: "${verified}${omitted}", contact: imported.contact })
	Ok({ components: $unified, relationships: $edges, coverage })
}

# Keep JSON boolean nominal rather than an inferred single tag.
not_analyzed : Bool
not_analyzed = False

## CycloneDX 1.7

property_json : Str, Str -> JsonData
property_json = |name, value| JsonData.Object([json_member("name", json_text(name)), json_member("value", json_text(value))])

## An RFC 4122 URN for the document revision: the first 128 bits of the
## namespace's SHA-256, marked as a version 8 (custom) UUID.
serial_number : Str -> Str
serial_number = |namespace| {
	digits = Crypto.SHA256.hash(namespace.to_utf8()).to_hex().to_utf8().take_first(32)
	variant = when_digit(digits.get(16) ?? '0')
	marked = digits.take_first(12).append('8').concat(digits.sublist({ start: 13, len: 3 })).append(variant).concat(digits.drop_first(17))
	part = |start, len| Str.from_utf8_lossy(marked.sublist({ start, len }))
	"urn:uuid:${part(0, 8)}-${part(8, 4)}-${part(12, 4)}-${part(16, 4)}-${part(20, 12)}"
}

## The RFC 4122 variant digit (8, 9, a or b) for a hex digit.
when_digit : U8 -> U8
when_digit = |digit| {
	value = if (digit >= 'a') digit - 'a' + 10 else digit - '0'
	"89ab".to_utf8().get((value % 4).to_u64()) ?? '8'
}

## Components the subject reaches through contained or runtime edges.
shipped : List(Sbom.Edge) -> List(Str)
shipped = |relationships| {
	var $found = [subject_id]
	var $changed = True
	while $changed {
		$changed = False
		for edge in relationships {
			carries = edge.relation == "contains" or (edge.relation == "dependsOn" and (edge.scope.is_empty() or edge.scope == "runtime"))
			if carries and $found.contains(edge.from) and !$found.contains(edge.to) {
				$found = $found.append(edge.to)
				$changed = True
			}
		}
	}
	$found
}

legacy_cyclonedx_scope : List(Sbom.Edge), List(Str), Str -> Str
legacy_cyclonedx_scope = |relationships, required, id|
	if required.contains(id) {
		"required"
	} else if relationships.any(|edge| edge.to == id and edge.relation == "dependsOn" and ["build", "test", "development"].contains(edge.scope)) {
		"excluded"
	} else {
		"optional"
	}

# Follow lifecycle edges from proved runtime components, then retain their
# transitive dependency/containment closure. A runtime component wins when a
# library is used by both build tooling and the delivered application.
non_runtime : List(Sbom.Edge), List(Str) -> List(Str)
non_runtime = |relationships, runtime| {
	var $found = relationships.keep_if(|edge| runtime.contains(edge.from) and edge.relation == "dependsOn" and ["build", "test", "development"].contains(edge.scope)).map(|edge| edge.to)
	var $changed = True
	while $changed {
		$changed = False
		for edge in relationships {
			if $found.contains(edge.from) and ["contains", "dependsOn"].contains(edge.relation) and !$found.contains(edge.to) {
				$found = $found.append(edge.to)
				$changed = True
			}
		}
	}
	unique($found).drop_if(|id| runtime.contains(id))
}

# CycloneDX has no unknown runtime scope. Such records stay explicit candidate
# evidence rather than asserting optionality, exclusion or default-required.
component_scope : List(Str), List(Str), Str -> Str
component_scope = |runtime, build, id| if (runtime.contains(id)) "required" else if (build.contains(id)) "excluded" else ""

visible_compositions : List(Sbom.Coverage), List(Str), Bool -> List(JsonData)
visible_compositions = |coverage, visible, unresolved| {
	claims = coverage.keep_if(|claim| visible.contains(claim.component))
	compositions = coverage_compositions(claims)
	if unresolved and !claims.any(|claim| claim.component == subject_id and claim.aspect == "assembly") {
		compositions.append(JsonData.Object([json_member("aggregate", json_text("unknown")), json_member("assemblies", texts([subject_id]))]))
	} else {
		compositions
	}
}

## Who supplied something, in CycloneDX: an organization is a supplier, a
## person an author.
supplier_members : Str -> List({ name : Str, value : JsonData })
supplier_members = |producer|
	if producer.starts_with("Organization: ") {
		[json_member("supplier", JsonData.Object([json_member("name", json_text(producer.drop_prefix("Organization: ")))]))]
	} else if producer.starts_with("Person: ") {
		[json_member("authors", JsonData.Array([JsonData.Object([json_member("name", json_text(producer.drop_prefix("Person: ")))])]))]
	} else {
		[]
	}

sha256_hashes : Str -> List({ name : Str, value : JsonData })
sha256_hashes = |digest| when(!digest.is_empty(), [json_member("hashes", JsonData.Array([JsonData.Object([json_member("alg", json_text("SHA-256")), json_member("content", json_text(digest))])]))])

references : List({ type : Str, url : Str }) -> List({ name : Str, value : JsonData })
references = |listed| when(!listed.is_empty(), [json_member("externalReferences", JsonData.Array(listed.map(|reference| JsonData.Object([json_member("type", json_text(reference.type)), json_member("url", json_text(reference.url))]))))])

## A CycloneDX assembly has one parent and each bom-ref occurs once. The
## inventory may describe a DAG, but it cannot render a shared child as two
## assemblies without duplicating its identifier or silently losing an edge.
containment : List(Sbom.Edge) -> Try({}, Str)
containment = |edges| {
	contains = edges.keep_if(|edge| edge.relation == "contains")
	for edge in contains {
		if edge.to == subject_id {
			return Err("CycloneDX containment cannot contain the subject")
		}
		if unique(contains.keep_if(|other| other.to == edge.to).map(|other| other.from)).len() > 1 {
			return Err("CycloneDX containment requires one parent per component: ${edge.to}")
		}
		var $visited = [edge.to]
		var $parent = edge.from
		var $depth = 0.U64
		while !$parent.is_empty() {
			if $visited.contains($parent) {
				return Err("CycloneDX containment contains a cycle")
			}
			$visited = $visited.append($parent)
			$depth = $depth + 1
			if $depth > 24 {
				return Err("CycloneDX containment exceeds the supported nesting depth of 24")
			}
			child = $parent
			$parent = contains.find_first(|other| other.to == child).map_ok(|other| other.from) ?? ""
		}
	}
	Ok({})
}

## Nest the already rendered components without cloning bom-ref identifiers.
assemblies : List(JsonData), List(Sbom.Edge), Str -> List(JsonData)
assemblies = |components, edges, parent| {
	children = components.keep_if(
		|component| {
			id = (component.field("bom-ref") ?? JsonData.Null).string() ?? ""
			if parent.is_empty() {
				!edges.any(|edge| edge.relation == "contains" and edge.to == id)
			} else {
				edges.any(|edge| edge.relation == "contains" and edge.from == parent and edge.to == id)
			}
		},
	)
	children.map(
		|component| {
			id = (component.field("bom-ref") ?? JsonData.Null).string() ?? ""
			nested = assemblies(components, edges, id)
			match component {
				Object(fields) => JsonData.Object(fields.concat(when(!nested.is_empty(), [json_member("components", JsonData.Array(nested))])))
				_ => component
			}
		},
	)
}

## Dependency entries assert an examined graph. Unknown leaves stay absent.
dependency_ids : List(Sbom.Edge), List(Sbom.Coverage), List(Str) -> List(Str)
dependency_ids = |edges, coverage, ids| ids.keep_if(|id| edges.any(|edge| edge.from == id and edge.relation == "dependsOn") or coverage.any(|claim| claim.component == id and claim.aspect == "dependencies" and ["complete", "verified-empty"].contains(claim.status)))

coverage_compositions : List(Sbom.Coverage) -> List(JsonData)
coverage_compositions = |coverage| coverage.keep_if(|claim| !claim.component.is_empty()).map(
	|claim| {
		aggregate = if ["complete", "verified-empty"].contains(claim.status) {
			"complete"
		} else if claim.status == "incomplete" {
			"incomplete"
		} else {
			"unknown"
		}
		JsonData.Object([
			json_member("aggregate", json_text(aggregate)),
			json_member(
				if claim.aspect == "assembly" {
					"assemblies"
				} else {
					"dependencies"
				},
				texts([claim.component]),
			),
		])
	},
).fold([], |all, composition| if (all.contains(composition)) all else all.append(composition))

cyclonedx : Sbom.Inventory, Sbom.Subject, Sbom.Context -> JsonData
cyclonedx = |inventory, subject, context| {
	required = shipped(inventory.relationships)
	build = non_runtime(inventory.relationships, required)
	visible = inventory.components.keep_if(|component| !component_scope(required, build, component.id).is_empty()).map(|component| component.id).prepend(subject_id)
	candidates = inventory.components.drop_if(|component| visible.contains(component.id))
	expression = |license_text| license_text != "NOASSERTION" and license_text != "NONE"
	flat_components = inventory.components.keep_if(|component| visible.contains(component.id)).map(
		|component|
			JsonData.Object(
				[json_member("type", json_text(if (component.kind == "unknown") "library" else component.kind)), json_member("bom-ref", json_text(component.id)), json_member("name", json_text(component.name)), json_member("version", json_text(component.version))]
					.concat(supplier_members(component.producer))
					.append(json_member("scope", json_text(component_scope(required, build, component.id))))
					.concat(sha256_hashes(component.sha256))
					.concat(when(expression(component.license), [json_member("licenses", JsonData.Array([JsonData.Object([json_member("expression", json_text(component.license))])]))]))
					.concat(when(!package_url(component).is_empty(), [json_member("purl", json_text(package_url(component)))]))
					.concat(when(component.copyright != "NOASSERTION", [json_member("copyright", json_text(component.copyright))]))
					.concat(
						references(
							component.source_refs.concat(if (component.download == "NOASSERTION") [] else [{ type: "distribution", url: component.download }])
								.concat(if (component.license.contains("LicenseRef-") and !component.license_url.is_empty() and component.license_url != "NOASSERTION") [{ type: "license", url: component.license_url }] else []),
						),
					)
					.append(json_member("properties", JsonData.Array([property_json("blueprint:kind", component.kind), property_json("blueprint:attribution", component.attribution), property_json("blueprint:identity", component.identity), property_json("blueprint:origin", component.origin), property_json("blueprint:target", component.target), property_json("blueprint:modifications", component.modified)].concat(if (component.license == "NONE") [property_json("blueprint:license", "NONE")] else [])))),
			),
	)
	# A proved component can have a containment parent whose inclusion is
	# unresolved. Retain that canonical edge in evidence, but project only
	# visible endpoints into the standard tree so the child stays visible.
	visible_edges = inventory.relationships.keep_if(|edge| visible.contains(edge.from) and visible.contains(edge.to))
	components = assemblies(flat_components, visible_edges, "")
	contained = assemblies(flat_components, visible_edges, subject_id)
	metadata_component = JsonData.Object(
		[json_member("type", json_text(if (subject.kind == "unknown") "file" else subject.kind)), json_member("bom-ref", json_text(subject_id)), json_member("name", json_text(subject.filename)), json_member("version", json_text(subject.version))]
			.concat(supplier_members(subject.producer))
			.concat(when(expression(subject.license), [json_member("licenses", JsonData.Array([JsonData.Object([json_member("expression", json_text(subject.license))])]))]))
			.concat(when(subject.copyright != "NOASSERTION", [json_member("copyright", json_text(subject.copyright))]))
			.concat(sha256_hashes(subject.sha256))
			.concat(references((if (subject.url == "NOASSERTION") [] else [{ type: "distribution", url: subject.url }]).concat(if (subject.license_url.is_empty() or subject.license_url == "NOASSERTION") [] else [{ type: "license", url: subject.license_url }])))
			.append(json_member("properties", JsonData.Array([property_json("blueprint:kind", subject.kind), property_json("blueprint:attribution", subject.attribution), property_json("blueprint:license", subject.license), property_json("blueprint:license-url", subject.license_url), property_json("blueprint:target", subject.target), property_json("blueprint:digest-kind", "final-deliverable-sha256")])))
			.concat(when(!contained.is_empty(), [json_member("components", JsonData.Array(contained))])),
	)
	creator = if context.author.starts_with("Person: ") {
		json_member("authors", JsonData.Array([JsonData.Object([json_member("name", json_text(context.author.drop_prefix("Person: ")))])]))
	} else {
		json_member("manufacturer", JsonData.Object([json_member("name", json_text(context.author.drop_prefix("Organization: ")))]))
	}
	metadata = JsonData.Object([
		json_member("timestamp", json_text(context.created)),
		json_member("lifecycles", JsonData.Array([JsonData.Object([json_member("phase", json_text("build"))])])),
		json_member("tools", JsonData.Object([json_member("components", JsonData.Array([JsonData.Object([json_member("type", json_text("application")), json_member("name", json_text(context.generator.drop_prefix("Tool: ")))])]))])),
		creator,
		json_member("component", metadata_component),
		json_member("properties", JsonData.Array([property_json("blueprint:namespace", context.namespace), property_json("blueprint:evidence", evidence(inventory, subject, context)), property_json("blueprint:cyclonedx-profile", "standard-evidence-v2"), property_json("blueprint:unresolved-count", candidates.len().to_str())])),
	])
	dependencies = dependency_ids(visible_edges, inventory.coverage, visible).map(
		|ref| {
			depends = unique(inventory.relationships.keep_if(|edge| edge.from == ref and edge.relation == "dependsOn" and visible.contains(edge.to)).map(|edge| edge.to))
			JsonData.Object([json_member("ref", json_text(ref))].concat(when(!depends.is_empty(), [json_member("dependsOn", texts(depends))])))
		},
	)
	revision = U64.from_str(context.revision) ?? 1
	JsonData.Object([
		json_member("bomFormat", json_text(CycloneDx.format)),
		json_member("specVersion", json_text(CycloneDx.version)),
		json_member("serialNumber", json_text(serial_number(context.namespace))),
		json_member("version", JsonData.Number((if (revision == 0) 1 else revision).to_str())),
		json_member("metadata", metadata),
		json_member("components", JsonData.Array(components)),
		json_member("dependencies", JsonData.Array(dependencies)),
		json_member("compositions", JsonData.Array(visible_compositions(inventory.coverage, visible, !candidates.is_empty()))),
		json_member("properties", JsonData.Array(inventory.relationships.map(|edge| property_json("blueprint:relationship", Json.to_str(edge))).concat(candidates.map(|component| property_json("blueprint:unresolved-component", Json.to_str(component)))))),
	])
}

read_bom : JsonData -> Try(Sbom.Document, Str)
read_bom = |tree| {
	field_text = |object, key| (object.field(key) ?? JsonData.Null).string() ?? ""
	listed = |object, key| (object.field(key) ?? JsonData.Array([])).array() ?? []
	values = |object, name| listed(object, "properties").keep_if(|entry| field_text(entry, "name") == name).map(|entry| field_text(entry, "value"))
	only = |object, name|
		match values(object, name) {
			[value] => Ok(value)
			_ => Err("expected exactly one ${name} property; this is not a BOM Blueprint wrote")
		}
	metadata = tree.field("metadata") ?? JsonData.Null
	subject = metadata.field("component").map_err(|_| "the BOM describes no component")?
	if field_text(subject, "bom-ref") != subject_id {
		return Err("the described component must be ${subject_id}")
	}
	reference = |object, type| listed(object, "externalReferences").find_first(|entry| field_text(entry, "type") == type).map_ok(|entry| field_text(entry, "url"))
	digest = |object| listed(object, "hashes").find_first(|entry| field_text(entry, "alg") == "SHA-256").map_ok(|entry| field_text(entry, "content")) ?? ""
	supplier_of = |object|
		match object.field("supplier") {
			Ok(entity) => "Organization: ${field_text(entity, "name")}"
			Err(_) =>
				match listed(object, "authors") {
					[author, ..] => "Person: ${field_text(author, "name")}"
					[] => "NOASSERTION"
				}
		}
	profiles = values(metadata, "blueprint:cyclonedx-profile")
	legacy = profiles.is_empty()
	modern = profiles == ["standard-evidence-v2"]
	if !legacy and !modern and profiles != ["standard-containment-v1"] {
		return Err("unsupported Blueprint CycloneDX profile")
	}
	if !legacy {
		for name in ["blueprint:kind", "blueprint:attribution", "blueprint:license", "blueprint:license-url"] {
			_ = only(subject, name)?
		}
	}
	declared_subject_license = if (values(subject, "blueprint:kind").is_empty()) "NOASSERTION" else only(subject, "blueprint:license")?
	declared_subject_terms = if (values(subject, "blueprint:kind").is_empty()) "" else only(subject, "blueprint:license-url")?
	if (reference(subject, "license") ?? "") != (if (declared_subject_terms == "NOASSERTION") "" else declared_subject_terms) {
		return Err("subject standard license terms differ from reviewed declaration")
	}
	standard_subject_license = match listed(subject, "licenses") {
		[choice] => field_text(choice, "expression")
		[] => if (declared_subject_license == "NONE") "NONE" else "NOASSERTION"
		_ => "INVALID"
	}
	if declared_subject_license != standard_subject_license {
		return Err("subject standard license differs from reviewed declaration")
	}
	subject_kind = match values(subject, "blueprint:kind") {
		[] => "file"
		[_] => only(subject, "blueprint:kind")?
		_ => return Err("duplicate subject kind declaration")
	}
	if !kind_valid(subject_kind) or field_text(subject, "type") != (if (subject_kind == "unknown") "file" else subject_kind) {
		return Err("subject standard kind differs from reviewed declaration")
	}
	subject_package = {
		kind: only(subject, "blueprint:kind") ?? read_purpose(field_text(subject, "type")),
		copyright: unknown_text(field_text(subject, "copyright")),
		attribution: if (values(subject, "blueprint:kind").is_empty()) "NOASSERTION" else only(subject, "blueprint:attribution")?,
		source_refs: [],
		id: subject_id,
		name: field_text(subject, "name"),
		version: field_text(subject, "version"),
		supplier: supplier_of(subject),
		download: reference(subject, "distribution") ?? "NOASSERTION",
		license: only(subject, "blueprint:license") ?? "NOASSERTION",
		license_url: only(subject, "blueprint:license-url") ?? "",
		sha256: digest(subject),
		identity: "",
		comment: Json.to_str({ kind: only(subject, "blueprint:kind") ?? read_purpose(field_text(subject, "type")), copyright: unknown_text(field_text(subject, "copyright")), attribution: if (values(subject, "blueprint:kind").is_empty()) "NOASSERTION" else only(subject, "blueprint:attribution")?, target: only(subject, "blueprint:target")?, digest_kind: only(subject, "blueprint:digest-kind")? }),
	}
	entries = flatten(listed(subject, "components"), subject_id, "subject-").concat(flatten(listed(tree, "components"), "", ""))
	if legacy and entries.any(|entry| !entry.parent.is_empty()) {
		return Err("legacy Blueprint CycloneDX must use flat components")
	}
	components = entries.map(|entry| entry.tree).sort_with(|a, b| Project.bytewise(field_text(a, "bom-ref"), field_text(b, "bom-ref")))
	var $found = [subject_package]
	for component in components {
		if !legacy {
			_ = only(component, "blueprint:kind")?
			_ = only(component, "blueprint:attribution")?
		}
		component_kind = match values(component, "blueprint:kind") {
			[] => "library"
			[_] => only(component, "blueprint:kind")?
			_ => return Err("duplicate component kind declaration")
		}
		if !kind_valid(component_kind) or field_text(component, "type") != (if (component_kind == "unknown") "library" else component_kind) {
			return Err("component standard kind differs from reviewed declaration")
		}
		license_text = match listed(component, "licenses") {
			[choice] => field_text(choice, "expression")
			[] => if (values(component, "blueprint:license") == ["NONE"]) "NONE" else "NOASSERTION"
			_ => return Err("a component states more than one license choice")
		}
		$found = $found.append({
			kind: only(component, "blueprint:kind") ?? read_purpose(field_text(component, "type")),
			copyright: unknown_text(field_text(component, "copyright")),
			attribution: if (values(component, "blueprint:kind").is_empty()) "NOASSERTION" else only(component, "blueprint:attribution")?,
			source_refs: cdx_refs(component),
			id: field_text(component, "bom-ref"),
			name: field_text(component, "name"),
			version: field_text(component, "version"),
			supplier: supplier_of(component),
			download: reference(component, "distribution") ?? "NOASSERTION",
			license: license_text,
			license_url: reference(component, "license") ?? (if (license_text.contains("LicenseRef-")) "NOASSERTION" else ""),
			sha256: digest(component),
			identity: field_text(component, "purl"),
			comment: Json.to_str({ kind: only(component, "blueprint:kind") ?? read_purpose(field_text(component, "type")), copyright: unknown_text(field_text(component, "copyright")), attribution: if (values(component, "blueprint:kind").is_empty()) "NOASSERTION" else only(component, "blueprint:attribution")?, package_url: field_text(component, "purl"), source_refs: cdx_refs(component), identity: only(component, "blueprint:identity")?, origin: only(component, "blueprint:origin")?, target: only(component, "blueprint:target")?, modifications: only(component, "blueprint:modifications")? }),
		})
	}
	var $candidate_ids = []
	for value in values(tree, "blueprint:unresolved-component") {
		if !modern {
			return Err("unresolved component evidence requires standard-evidence-v2")
		}
		decoded : Try(Sbom.Component, _)
		decoded = Json.parse(value)
		component = decoded.map_err(|_| "invalid unresolved component evidence")?
		_ = SbomJson.decode(value).map_err(JsonData.message)?
		if value.to_utf8().len() > 16384 or !valid_id(component.id) or !kind_valid(component.kind) or !refs_valid(component.source_refs) or !supplier(component.producer) or !license(component.license) or !uri(component.download) or !identity(component.identity) or component.version.is_empty() or component.name.is_empty() or component.copyright.is_empty() or component.attribution.is_empty() or (!component.sha256.is_empty() and !hex(component.sha256)) or (!component.package_url.is_empty() and (!component.package_url.starts_with("pkg:") or !identity(component.package_url))) or (!component.license_url.is_empty() and !uri(component.license_url)) {
			return Err("invalid unresolved component identity or source metadata")
		}
		$candidate_ids = $candidate_ids.append(component.id)
		$found = $found.append(component_package(component))
	}

	if modern and values(metadata, "blueprint:unresolved-count") != [$candidate_ids.len().to_str()] {
		return Err("unresolved component count differs from evidence")
	}
	var $edges = []
	for value in values(tree, "blueprint:relationship") {
		decoded : Try(Sbom.Edge, _)
		decoded = Json.parse(value)
		$edges = $edges.append(decoded.map_err(|_| "a blueprint:relationship property is not a relationship")?)
	}
	candidate_ids = $candidate_ids
	ids = $found.map(|entry| entry.id)
	if ids.any(|id| id.is_empty()) or unique(ids).len() != ids.len() {
		return Err("every CycloneDX component needs a unique bom-ref")
	}
	if !legacy {
		containment($edges)?
		for entry in entries {
			ref = field_text(entry.tree, "bom-ref")
			# The standard tree projects only visible endpoints. A hidden
			# candidate parent still exists in canonical relationship evidence.
			parents = unique($edges.keep_if(|edge| edge.relation == "contains" and edge.to == ref and (!modern or !candidate_ids.contains(edge.from))).map(|edge| edge.from))
			stated = if (entry.parent.is_empty()) [] else [entry.parent]
			if parents != stated {
				return Err("the containment of ${ref} differs from its relationships")
			}
		}
	}
	if $edges.any(|edge| !ids.contains(edge.from) or !ids.contains(edge.to) or !Sbom.relations.contains(edge.relation)) {
		return Err("a blueprint:relationship names an unknown component or relation")
	}
	if $edges.any(|edge| !edge.scope.is_empty() and (edge.relation != "dependsOn" or !Sbom.scopes.contains(edge.scope))) {
		return Err("a blueprint:relationship has a lifecycle scope outside dependsOn")
	}
	if legacy {
		legacy_evidence = SbomJson.decode(only(metadata, "blueprint:evidence")?).map_err(JsonData.message)?
		if !listed(tree, "compositions").is_empty() or listed(legacy_evidence, "coverage").any(|claim| !field_text(claim, "component").is_empty() or !field_text(claim, "aspect").is_empty()) {
			return Err("legacy Blueprint CycloneDX cannot carry compositions or addressed coverage; use the standard-containment-v1 profile")
		}
		dependency_refs = listed(tree, "dependencies").map(|entry| field_text(entry, "ref"))
		if dependency_refs.len() != ids.len() or unique(dependency_refs).len() != dependency_refs.len() or ids.any(|id| !dependency_refs.contains(id)) {
			return Err("legacy dependency entries must name every component exactly once")
		}
	} else {
		evidence_ : { coverage : List(Sbom.Coverage) }
		evidence_ = Json.parse(only(metadata, "blueprint:evidence")?).map_err(|_| "coverage evidence needs component/aspect fields; migrate legacy records with empty strings for unaddressed evidence")?
		_ = Sbom.validate_coverage(evidence_.coverage, ids, $edges)?
		visible_ids = ids.drop_if(|id| candidate_ids.contains(id))
		expected_compositions = if (modern) visible_compositions(evidence_.coverage, visible_ids, !$candidate_ids.is_empty()) else coverage_compositions(evidence_.coverage)
		if listed(tree, "compositions") != expected_compositions {
			return Err("standard compositions differ from addressed coverage")
		}
		expected_refs = dependency_ids(if (modern) $edges.keep_if(|edge| visible_ids.contains(edge.from) and visible_ids.contains(edge.to)) else $edges, evidence_.coverage, if (modern) visible_ids else ids)
		actual_refs = listed(tree, "dependencies").map(|entry| field_text(entry, "ref"))
		if unique(actual_refs).len() != actual_refs.len() or actual_refs.len() != expected_refs.len() or expected_refs.any(|id| !actual_refs.contains(id)) {
			return Err("dependency entries differ from examined dependency coverage")
		}
	}
	for dependency in listed(tree, "dependencies") {
		ref = field_text(dependency, "ref")
		stated = listed(dependency, "dependsOn").map(|item| item.string() ?? "")
		implied = unique($edges.keep_if(|edge| edge.from == ref and (!modern or !candidate_ids.contains(edge.to)) and (edge.relation == "dependsOn" or (legacy and edge.relation == "contains"))).map(|edge| edge.to))
		if stated != implied {
			return Err("the dependencies of ${ref} differ from its relationships")
		}
	}

	# The standard fields must say what the relationships say, so a reader of
	# plain CycloneDX learns the same thing this reader does.
	required = shipped($edges)
	build = non_runtime($edges, required)
	if modern and $candidate_ids.any(|id| !component_scope(required, build, id).is_empty()) {
		return Err("unresolved component evidence contradicts a proved lifecycle relationship")
	}
	for component in components {
		ref = field_text(component, "bom-ref")
		if field_text(component, "scope") != (if (modern) component_scope(required, build, ref) else legacy_cyclonedx_scope($edges, required, ref)) or (modern and component_scope(required, build, ref).is_empty()) {
			return Err("the scope of ${ref} differs from its relationships")
		}
	}
	Ok({ version: "${CycloneDx.format}-${CycloneDx.version}", namespace: only(metadata, "blueprint:namespace")?, name: subject_package.name, roots: [subject_id], packages_: $found.take_first(1).concat($found.drop_first(1).sort_with(|a, b| Project.bytewise(a.id, b.id))), relationships: $edges, evidence: values(metadata, "blueprint:evidence"), gaps: [] })
}

## Each distinct reason once, with how many times it occurred, in byte order.
tally : List(Str) -> List(Str)
tally = |reasons| {
	sorted = reasons.sort_with(Project.bytewise)
	var $out = []
	var $current = ""
	var $count = 0.U64
	for reason in sorted {
		if reason == $current {
			$count = $count + 1
		} else {
			if $count > 0 {
				$out = $out.append("${$count.to_str()} × ${$current}")
			}
			$current = reason
			$count = 1
		}
	}
	if $count > 0 {
		$out = $out.append("${$count.to_str()} × ${$current}")
	}
	$out
}

expect tally(["b", "a", "b"]) == ["1 × a", "2 × b"] and tally([]) == []

## An imported package with every field the profile can carry, and a note
## for each value it had to replace: a missing version or name, a download
## location that is not an HTTPS URL the profile accepts, a license that is
## not an SPDX expression, a custom license with no terms location, or a
## package URL without a version.
normalized : Sbom.Package -> { kept : Sbom.Package, notes : List(Str) }
normalized = |entry| {
	var $notes = []
	var $package = entry
	if entry.name.trim().is_empty() {
		$package = { ..$package, name: "NOASSERTION" }
		$notes = $notes.append("no name stated")
	}
	if entry.version.trim().is_empty() {
		$package = { ..$package, version: "NOASSERTION" }
		$notes = $notes.append("no version stated")
	}
	if !uri(entry.download) {
		$package = { ..$package, download: "NOASSERTION" }
		$notes = $notes.append("download location ${Json.to_str(entry.download)} is not an HTTPS URL this profile accepts")
	}
	if !supplier(entry.supplier) {
		$package = { ..$package, supplier: "NOASSERTION" }
		$notes = $notes.append("supplier ${Json.to_str(entry.supplier)} is not an SPDX agent")
	}
	if !license(entry.license) {
		$package = { ..$package, license: "NOASSERTION", license_url: "" }
		$notes = $notes.append("license ${Json.to_str(entry.license)} is not an SPDX license expression")
	} else if entry.license.contains("LicenseRef-") and !(entry.license_url != "NOASSERTION" and uri(entry.license_url) and !entry.license_url.is_empty()) {
		$package = { ..$package, license_url: "NOASSERTION" }
		if entry.license_url != "NOASSERTION" {
			$notes = $notes.append("no usable terms location for ${entry.license}")
		}
	} else if !entry.license.contains("LicenseRef-") {
		$package = { ..$package, license_url: "" }
	}
	if !entry.identity.is_empty() and !identity(entry.identity) {
		$package = { ..$package, identity: "" }
		$notes = $notes.append("package URL ${Json.to_str(entry.identity)} is not a versioned purl")
	}
	if !entry.sha256.is_empty() {
		lowered = Str.from_utf8_lossy(entry.sha256.to_utf8().map(|byte| if (byte >= 'A' and byte <= 'F') byte + 32 else byte))
		if hex(lowered) {
			$package = { ..$package, sha256: lowered }
		} else {
			$package = { ..$package, sha256: "" }
			$notes = $notes.append("SHA-256 ${Json.to_str(entry.sha256)} is not 64 hex digits")
		}
	}
	{ kept: $package, notes: $notes }
}

## CycloneDX from elsewhere

## A local identifier for a `bom-ref`: its own characters where they are
## allowed, and a hash of it when any had to change, so distinct references
## stay distinct.
local_ref : Str -> Str
local_ref = |ref| {
	kept = Str.from_utf8_lossy(ref.to_utf8().map(|byte| if ((byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or (byte >= '0' and byte <= '9') or byte == '-' or byte == '.') byte else '-'))
	trimmed = Str.from_utf8_lossy(kept.to_utf8().take_first(64))
	if (kept == ref and !ref.is_empty() and kept.to_utf8().len() <= 256) ref else "${if (trimmed.is_empty()) "ref" else trimmed}-${Str.from_utf8_lossy(Crypto.SHA256.hash(ref.to_utf8()).to_hex().to_utf8().take_first(12))}"
}

Flat : { tree : JsonData, parent : Str, id : Str }

## Every component of a tree of components, with its parent's local id.
flatten : List(JsonData), Str, Str -> List(Flat)
flatten = |trees, parent, prefix| {
	var $out = []
	var $index = 0.U64
	for tree in trees {
		position = "${prefix}${$index.to_str()}"
		id = match tree.field("bom-ref") {
			Ok(String(ref)) => local_ref(ref)
			_ => "component-${position}"
		}
		$out = $out.append({ tree, parent, id }).concat(flatten((tree.field("components") ?? JsonData.Array([])).array() ?? [], id, "${position}."))
		$index = $index + 1
	}
	$out
}

read_foreign_bom : JsonData, List(Str) -> Try(Sbom.Document, Str)
read_foreign_bom = |tree, ignored| {
	field_text = |object, key| (object.field(key) ?? JsonData.Null).string() ?? ""
	listed = |object, key| (object.field(key) ?? JsonData.Array([])).array() ?? []
	serial = field_text(tree, "serialNumber")
	if serial.is_empty() {
		return Err("an imported CycloneDX BOM needs a serialNumber to identify it")
	}
	metadata = tree.field("metadata") ?? JsonData.Null
	described = match metadata.field("component") {
		Ok(component) => [component]
		Err(_) => []
	}
	roots = flatten(described, "", "root-")
	entries = roots.concat(flatten(listed(tree, "components"), "", ""))
	ids = entries.map(|entry| entry.id)
	if unique(ids).len() != ids.len() {
		return Err("two components map to one identifier")
	}
	refs = Lookup.index(entries.keep_if(|entry| (entry.tree.field("bom-ref") ?? JsonData.Null).string().is_ok()).map(|entry| { key: field_text(entry.tree, "bom-ref"), value: entry.id }))
	var $gaps = ignored
	var $packages = []
	for entry in entries {
		component = entry.tree
		choices = listed(component, "licenses")
		expressions = choices.keep_if(|choice| choice.field("expression").is_ok()).map(|choice| field_text(choice, "expression"))
		licensed = choices.keep_if(|choice| choice.field("license").is_ok()).map(|choice| component_license(choice.field("license") ?? JsonData.Null))
		license_text = match (expressions, licensed) {
			([], []) => "NOASSERTION"
			([expression], []) => expression
			([], _) if licensed.all(|id| !id.is_empty()) => Str.join_with(licensed, " AND ")
			_ => {
				$gaps = $gaps.append("license stated only by name")
				"NOASSERTION"
			}
		}
		supplier_name = field_text(component.field("supplier") ?? JsonData.Null, "name")
		maker = field_text(component.field("manufacturer") ?? JsonData.Null, "name")
		author = field_text(listed(component, "authors").first() ?? JsonData.Null, "name")
		$packages = $packages.append({
			kind: read_purpose(field_text(component, "type")),
			copyright: unknown_text(field_text(component, "copyright")),
			attribution: "NOASSERTION",
			source_refs: cdx_refs(component),
			id: entry.id,
			name: field_text(component, "name"),
			version: field_text(component, "version"),
			supplier: if (!supplier_name.is_empty()) "Organization: ${supplier_name}" else if (!maker.is_empty()) "Organization: ${maker}" else if (!author.is_empty()) "Person: ${author}" else "NOASSERTION",
			download: listed(component, "externalReferences").find_first(|reference| field_text(reference, "type") == "distribution").map_ok(|reference| field_text(reference, "url")) ?? "NOASSERTION",
			license: license_text,
			license_url: listed(component, "externalReferences").find_first(|reference| field_text(reference, "type") == "license").map_ok(|reference| field_text(reference, "url")) ?? "",
			sha256: listed(component, "hashes").find_first(|hash| field_text(hash, "alg") == "SHA-256").map_ok(|hash| field_text(hash, "content")) ?? "",
			identity: field_text(component, "purl"),
			comment: Json.to_str({ type: field_text(component, "type"), scope: field_text(component, "scope") }),
		})
	}
	var $edges = []
	for entry in entries {
		if !entry.parent.is_empty() {
			$edges = $edges.append({ from: entry.parent, to: entry.id, relation: "contains", scope: "", basis: "Nested in the CycloneDX component tree" })
		}
	}
	for dependency in listed(tree, "dependencies") {
		from = Lookup.find(refs, field_text(dependency, "ref"))
		for target in listed(dependency, "dependsOn").map(|item| item.string() ?? "") {
			match (from, Lookup.find(refs, target)) {
				(Ok(source), Ok(destination)) => {
					$edges = $edges.append({ from: source, to: destination, relation: "dependsOn", scope: "", basis: "CycloneDX dependency; CycloneDX states no lifecycle scope for it" })
				}
				_ => {
					$gaps = $gaps.append("dependency of or on a service")
				}
			}
		}
	}
	# Listing a component in a BOM places it in the inventory the BOM
	# describes, without saying how. One nothing connects to the described
	# component is related to it as `other`, which claims no containment.
	root_ids = roots.keep_if(|root| root.parent.is_empty()).map(|root| root.id)
	reached = connected(root_ids, $edges)
	for root in root_ids {
		for entry in entries.keep_if(|candidate| candidate.parent.is_empty() and !root_ids.contains(candidate.id) and !reached.contains(candidate.id)) {
			$edges = $edges.append({ from: root, to: entry.id, relation: "other", scope: "", basis: "Listed in the CycloneDX BOM's components; the BOM states no relationship to the described component" })
		}
	}
	var $coverage = []
	var $composition_index = 0.U64
	for composition in listed(tree, "compositions") {
		aggregate = field_text(composition, "aggregate")
		status = if aggregate == "complete" {
			"complete"
		} else if aggregate.starts_with("incomplete") {
			"incomplete"
		} else {
			"unknown"
		}
		for aspect in ["assemblies", "dependencies"] {
			for ref in listed(composition, aspect).map(|item| item.string() ?? "") {
				component_ = Lookup.find(refs, ref).map_err(|_| "composition references unsupported service")?
				$coverage = $coverage.append({
					scope: "cyclonedx:${$composition_index.to_str()}:${aspect}:${component_}",
					component: component_,
					aspect: if aspect == "assemblies" {
						"assembly"
					} else {
						"dependencies"
					},
					status,
					reason: "Upstream CycloneDX composition aggregate ${aggregate}; supplier assertion",
					contact: "NOASSERTION",
				})
			}
		}
		$composition_index = $composition_index + 1
	}
	_ = Sbom.validate_coverage($coverage, ids, $edges)?
	Ok({
		version: "${CycloneDx.format}-${field_text(tree, "specVersion")}",
		namespace: serial,
		name: roots.first().map_ok(|root| field_text(root.tree, "name")) ?? "",
		roots: roots.keep_if(|root| root.parent.is_empty()).map(|root| root.id),
		packages_: $packages,
		relationships: $edges,
		evidence: if $coverage.is_empty() {
			[]
		} else {
			[Json.to_str({ coverage: $coverage })]
		},
		gaps: tally($gaps),
	})
}

## An SPDX identifier for a CycloneDX license object, or "" when it names its
## license only in text.
component_license : JsonData -> Str
component_license = |license_object|
	match license_object.field("id") {
		Ok(String(id)) if SbomLicenses.licenses.contains(id) => id
		_ => ""
	}

expect local_ref("c0") == "c0" and local_ref("Subject") == "Subject" and local_ref("pkg:cargo/a@1?x=y").starts_with("pkg-cargo-a-1-x-y-") and local_ref("pkg:cargo/a@1?x=y") != local_ref("pkg:cargo/a@1?x=z")

## A document's identity: an SPDX namespace URI or a CycloneDX serial number.
## It names the document and is never fetched, so `http` is allowed, but
## credentials, queries and whitespace are not.
namespace_identity : Str -> Bool
namespace_identity = |value| CycloneDx.serial_number(value) or (value != "NOASSERTION" and (uri(value) or (value.starts_with("http://") and uri("https://${value.drop_prefix("http://")}"))))

expect namespace_identity("http://trivy.dev/filesystem/src-1") and namespace_identity("urn:uuid:3e671687-395b-41f5-a30f-a58921a69b79") and !namespace_identity("http://user:pw@example.org/x") and !namespace_identity("NOASSERTION")

unknown_text : Str -> Str
unknown_text = |value| if (value.is_empty()) "NOASSERTION" else value

read_refs : Str -> List(Sbom.SourceRef)
read_refs = |value| Json.parse(value) ?? []

cdx_refs : JsonData -> List(Sbom.SourceRef)
cdx_refs = |object| ((object.field("externalReferences") ?? JsonData.Array([])).array() ?? []).keep_if(|ref| ["vcs", "source-distribution"].contains((ref.field("type") ?? JsonData.Null).string() ?? "")).map(|ref| { type: (ref.field("type") ?? JsonData.Null).string() ?? "", url: (ref.field("url") ?? JsonData.Null).string() ?? "" })

component_package : Sbom.Component -> Sbom.Package
component_package = |component| { kind: component.kind, copyright: component.copyright, attribution: component.attribution, source_refs: component.source_refs, id: component.id, name: component.name, version: component.version, supplier: component.producer, download: component.download, license: component.license, license_url: component.license_url, sha256: component.sha256, identity: package_url(component), comment: component_comment(component) }

migrate_input : JsonData -> JsonData
migrate_input = |tree| match tree {
	Array(values) => JsonData.Array(values.map(migrate_input))
	Object(members) => {
		keys = members.map(|entry| entry.name)
		component = keys.contains("origin") and keys.contains("producer") and keys.contains("identity")
		subject = keys.contains("filename") and keys.contains("url") and keys.contains("target")
		coverage = keys.contains("scope") and keys.contains("status") and keys.contains("reason")
		defaults = if (component) [json_member("kind", json_text("unknown")), json_member("copyright", json_text("NOASSERTION")), json_member("attribution", json_text("NOASSERTION")), json_member("package_url", json_text("")), json_member("source_refs", JsonData.Array([]))] else if (subject) [json_member("kind", json_text("file")), json_member("producer", json_text("NOASSERTION")), json_member("license", json_text("NOASSERTION")), json_member("license_url", json_text("")), json_member("copyright", json_text("NOASSERTION")), json_member("attribution", json_text("NOASSERTION"))] else if (coverage) [json_member("component", json_text("")), json_member("aspect", json_text(""))] else []
		JsonData.Object(members.map(|entry| { name: entry.name, value: if (entry.name == "profile" and entry.value == json_text("blueprint-spdx-3.0-v1")) json_text(Sbom.profile) else migrate_input(entry.value) }).concat(defaults.keep_if(|entry| !keys.contains(entry.name))))
	}
	_ => tree
}
