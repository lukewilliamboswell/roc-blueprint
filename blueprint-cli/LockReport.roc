## CLI presentation over the official pure operational report protocol.
import core.Lock
import core.Provider
import core.LockSnapshot

LockReport := [].{
	format : U64
	format = LockSnapshot.format

	render : Lock, List(Str), Bool, List(Provider) -> Try(Str, Str)
	render = |lock, names, json, providers| {
		snapshot = LockSnapshot.project(lock, names, providers).map_err(LockSnapshot.describe)?
		if json {
			return LockSnapshot.to_json(snapshot).map_err(LockSnapshot.describe)
		}
		releases = lock.releases.keep_if(|entry| names.is_empty() or names.contains(entry.name))
		lines = snapshot.sources.map(|entry| "source ${entry.name} [${entry.provider}] ${entry.rev} ${entry.content_identity}")
			.concat(releases.map(|entry| "release ${entry.name} [${entry.repository}] ${entry.tag}"))
			.concat(snapshot.fetched.map(|entry| "program ${entry.name} [${entry.system}] ${entry.content_identity}"))
			.concat(snapshot.blueprint.map(|entry| "executable ${entry.name} [${entry.system}] ${entry.content_identity} ${entry.urls.first() ?? ""}"))
		Ok(Str.join_with(lines, "\n").concat("\n"))
	}
}

# Fetched entries round-trip the caller-facing names, escaping and provenance,
# with every system selected by one program name, including old unstated pins.
expect {
	entry = { name: "roc-stable", system: "x86_64-linux", urls: ["https://example.test/a?quote=\"&slash=\\"], sha256: "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", size: 4, obtained: Published, served: [], witness: "https://api.example.test/repos/o/roc/releases/tags/1.0" }
	lock = Lock.{ format: Lock.current_format, intent: Lock.empty_intent, sources: [], hints: [], fetched: [entry, { ..entry, system: "aarch64-darwin", obtained: Unstated }] }
	match LockReport.render(lock, ["roc-stable"], True, []) {
		Ok(text) => {
			decoded : Try({ format : U64, fetched : List({ name : Str, system : Str, urls : List(Str), sha256 : Str, content_identity : Str, size : U64, obtained : Str }) }, _)
			decoded = Json.parse(text)
			match decoded {
				Ok(read) => read.format == 2 and read.fetched.map(|item| (item.system, item.obtained)) == [("x86_64-linux", "published"), ("aarch64-darwin", "unstated")] and read.fetched.all(|item| item.urls == entry.urls and item.name == entry.name and item.content_identity == "sha256:${entry.sha256}" and item.sha256 == entry.sha256 and item.size == 4)
				Err(_) => False
			}
		}
		Err(_) => False
	}
}

expect {
	lock = Lock.{ format: Lock.current_format, intent: Lock.empty_intent, sources: [{ name: "missing", provider: "other", ref: "source", rev: "", digest: "" }], hints: [], fetched: [] }
	LockReport.render(lock, [], True, []) == Err("locked source missing has no content identity")
}

# The blueprint executable is shown with the release its URL names, and is
# selected by its name.
expect {
	entry = { name: "blueprint", system: "x86_64-linux", urls: ["https://example.test/0.17.0/blueprint-x86_64-linux-0.17.0"], sha256: "a".repeat(64), size: 4, obtained: Published, served: [], witness: "https://api.example.test/0.17.0" }
	lock = Lock.{ format: { major: 2, minor: 2 }, intent: Lock.empty_intent, sources: [], hints: [], fetched: [{ ..entry, name: "tool" }], blueprint: [entry] }
	LockReport.render(lock, ["blueprint"], False, []) == Ok("executable blueprint [x86_64-linux] sha256:${entry.sha256} https://example.test/0.17.0/blueprint-x86_64-linux-0.17.0\n")
		and LockReport.render(lock, ["tool"], False, []) == Ok("program tool [x86_64-linux] sha256:${entry.sha256}\n")
}
