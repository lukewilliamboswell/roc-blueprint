import cli.Utc
import cli.Cmd
import cli.Env
import cli.OsStr
import cli.Path
import cli.Stdout
import Process
import Script
import FlakeLock
import StandaloneRunner
import BuildHarness
import "../../fixtures/roc-inputs.lock.json" as roc_inputs : Str

## An end-to-end test of the `RocPackages` setting against the real
## `./blueprint` and real Nix. A task or a shell has its bundles downloaded by
## `blueprint` itself, from the release each URL names, and unpacked by the
## compiler; only a sandboxed build takes them from Nix, which then locks them.
##
## Every command runs with `XDG_CACHE_HOME` set to a directory this test
## creates, so the Roc package cache it publishes into, breaks and repairs is
## never the user's.
RocPackagesTest := [].{
	basic_cli = "https://github.com/roc-lang/basic-cli/releases/download/0.29.0/9WyaGWRAjfxQYBS6Q1BkXR3F1mauDvLUzQDaQmLVAWWC.tar.zst"

	## basic-cli depends on this; a project must list it too.
	http = "https://github.com/roc-lang/http/releases/download/1.0.0/6ZUwqYhCS8PU9Mo6MF7oV82ET2o7KYb57CLKDq4cq4sS.tar.zst"

	## A prefixed bundle name (roc-blueprint-core-<hash>.tar.zst): Blueprint
	## must save it under `<hash>.tar.zst` before calling `roc unbundle`.
	prefixed = "https://github.com/lukewilliamboswell/roc-blueprint/releases/download/0.14.1/roc-blueprint-core-DrVNWdAxrs7tHAAAhW8WzsaKLNVjYrwzN6NjU2p8MhWT.tar.zst"

	## Exercise the fixture compiler available in the reviewed overlay pin.
	roc_tag = FlakeLock.compiler_pin(roc_inputs) ?? ""

	## The version a compiler reports, from its attribute in the overlay:
	## release 0.1.0 is `roc_0_1_0`, and a nightly is its own tag.
	reported_version : Str -> Str
	reported_version = |attribute|
		if (attribute.starts_with("roc_")) attribute.drop_prefix("roc_").replace_each("_", ".") else attribute

	greeting = "Hello from locked packages"

	## The directory Roc looks for: the bundle's hash, after any `-`-separated
	## prefix and without `.tar.zst`.
	hash : Str -> Str
	hash = |url| ((url.split_on("/").last() ?? "").drop_suffix(".tar.zst")).split_on("-").last() ?? ""

	## `to` as seen from the directory `from`; both absolute. Roc refuses an
	## absolute platform path.
	relative : Str, Str -> Str
	relative = |from, to| {
		parts = |text| text.split_on("/").keep_if(|part| !part.is_empty())
		start = parts(from)
		end = parts(to)
		var $shared = 0
		while $shared < start.len() and $shared < end.len() and start.get($shared) == end.get($shared) {
			$shared = $shared + 1
		}
		Str.join_with(start.drop_first($shared).map(|_| "..").concat(end.drop_first($shared)), "/")
	}

	## Whether `inner` is `outer` or lies beneath it; both absolute.
	within : Str, Str -> Bool
	within = |inner, outer| inner == outer or inner.starts_with("${outer.drop_suffix("/")}/")

	## A project whose `dev` environment inherits the listed bundles and runs
	## Roc as `roc-stable`; `plain` has no Roc packages at all. With `build`,
	## a sandboxed build runs in `dev` too.
	blueprint_roc : Str, Str, List(Str), [WithBuild, TasksOnly] -> Str
	blueprint_roc = |platform_path, overlay, bundles, builds| {
		urls = Str.join_with(bundles.map(|url| "\"${url}\""), ", ")
		build = match builds {
			WithBuild => ["	Executor(\"native\", Nix(\"nix\")),", "	Build(\"offline\", [Execute(\"native\"), Use(\"dev\"), Run([\"roc-stable\", \"main.roc\", \"greeting.txt\"]), Output(\"greeting.txt\")]),"]
			TasksOnly => []
		}
		Str.join_with(
			[
				"app [config] { pf: platform \"${platform_path}\" }",
				"",
				"config = [",
				"	Name(\"roc-packages\"),",
				"	Systems([\"x86_64-linux\"]),",
				"	Packages(\"nix\", From(NixPackages(\"github:NixOS/nixpkgs/nixos-unstable\"))),",
				"	Input(\"roc\", \"${overlay}\"),",
				"	Environment(\"packages\", [RocPackages([${urls}])]),",
				"	Environment(\"dev\", [Extend(\"packages\"), Overlays([\"roc\"]), Command(\"roc-stable\", \"nix#rocpkgs.${roc_tag}\")]),",
				"	Environment(\"plain\", [Tools([\"nix#hello\"])]),",
				"	Shell(\"default\", [Use(\"dev\")]),",
				"	Task(\"version\", [Use(\"dev\"), Run([\"roc-stable\", \"version\"])]),",
				"	Task(\"hello\", [Use(\"dev\"), Run([\"roc-stable\", \"main.roc\"])]),",
				"	Task(\"plain\", [Use(\"plain\"), Run([\"hello\"])]),",
			]
				.concat(build)
				.concat(["]", ""]),
			"\n",
		)
	}

	## A basic-cli program: it prints the greeting, or writes it to the file it
	## is given. A build has no shell to redirect its output.
	app_roc : Str
	app_roc = Str.join_with(
		[
			"app [main!] { cli: platform \"${basic_cli}\" }",
			"",
			"import cli.Path",
			"import cli.Stdout",
			"",
			"main! = |args|",
			"	match args {",
			"		[file] => Path.from_os_str(file).write_utf8!(\"${greeting}\\n\").map_err(|_| Exit(1))",
			"		_ => Stdout.line!(\"${greeting}\").map_err(|_| Exit(1))",
			"	}",
			"",
		],
		"\n",
	)

	## Run every scenario from the repository root, in a temporary directory
	## that is removed afterwards.
	run! : Path => Try({}, _)
	run! = |root| {
		blueprint = Path.join(root, "blueprint")
		if !(Path.is_file!(blueprint) ?? False) {
			return Script.fail!("./blueprint is missing; build it with `roc build blueprint-cli/main.roc --output=./blueprint`")
		}
		work = Path.canonicalize!(Env.create_temp_dir_with_prefix!("blueprint-roc-packages-")?)?
		overlay = match FlakeLock.locked(Path.read_utf8!(Path.join(root, "flake.lock"))?, "roc-overlay") {
			Ok(pin) => FlakeLock.ref(pin)
			Err(_) => return Script.fail!("flake.lock has no roc-overlay pin")
		}
		result = scenarios!({ overlay, root: Path.to_str(Path.canonicalize!(root)?)?, blueprint, work: Path.to_str(work)? })
		# A failed scenario may have left a directory read-only.
		_ = Cmd.new(OsStr.from_str("chmod")).args(["-R", "u+w", "--"].map(OsStr.from_str)).arg(Path.to_os_str(work)).call!()
		_ = Path.delete_all!(work)
		result
	}
}

Context : { root : Str, blueprint : Path, work : Str, overlay : Str }

Outcome : { code : I32, stdout : Str, stderr : Str }

## Run `./blueprint` in a project with the given private cache. Its exit code
## and output are data: several scenarios expect a failure.
blueprint! : Context, Str, Str, List(Str) => Try(Outcome, _)
blueprint! = |context, cache, project, args| {
	Stdout.line!("RUN  blueprint ${Str.join_with(args, " ")}")?
	ran = Cmd.new(Path.to_os_str(context.blueprint)).args(args.map(OsStr.from_str))
		.cwd(Path.utf8(project))
		.env(OsStr.from_str("XDG_CACHE_HOME"), OsStr.from_str(cache))
		.run!()
	match ran {
		Ok(output) => {
			code = match output.status {
				Exited(exit_code) => exit_code
				Signaled(signal) => 128 + signal
			}
			Ok({ code, stdout: Str.from_utf8_lossy(output.stdout_bytes), stderr: Str.from_utf8_lossy(output.stderr_bytes) })
		}
		Err(_) => Script.fail!("could not run ./blueprint ${Str.join_with(args, " ")}")
	}
}

## The command must succeed; its captured stderr explains a failure.
succeed! : Context, Str, Str, List(Str) => Try(Outcome, _)
succeed! = |context, cache, project, args| {
	outcome = blueprint!(context, cache, project, args)?
	if outcome.code != 0 {
		return Script.fail!("blueprint ${Str.join_with(args, " ")} exited with code ${outcome.code.to_str()}:\n${outcome.stderr}")
	}
	Ok(outcome)
}

check! : Bool, Str => Try({}, _)
check! = |holds, message| if (holds) Ok({}) else Script.fail!(message)

## The entry names of a directory, or none when it does not exist.
names! : Str => Try(List(Str), _)
names! = |directory| {
	if !(Path.is_dir!(Path.utf8(directory)) ?? False) {
		return Ok([])
	}
	var $names = []
	for entry in Path.list!(Path.utf8(directory))? {
		$names = $names.append(Path.to_str(entry)?.split_on("/").last() ?? "")
	}
	Ok($names)
}

same_names : List(Str), List(Str) -> Bool
same_names = |left, right| left.len() == right.len() and left.all(|name| right.contains(name))

## Read entries other than those written by evaluating Blueprint.roc itself.
environment_entries! : Str, List(Str) => Try(List(Str), _)
environment_entries! = |directory, config_entries| Ok(names!(directory)?.keep_if(|name| !config_entries.contains(name)))

## A staging directory Blueprint or Roc left behind.
leftover : Str -> Bool
leftover = |name| name.starts_with("blueprint-") or name.ends_with(".tmp") or name.ends_with(".incomplete")

## Besides the configuration dependencies, the cache may hold only the
## environment's packages and the sidecars Roc writes beside them.
check_clean! : Str, List(Str), List(Str), Str => Try({}, _)
check_clean! = |package_dir, config_entries, hashes, when| {
	entries = environment_entries!(package_dir, config_entries)?
	check!(
		entries.all(|name| cache_entry(hashes, name)) and !entries.any(leftover),
		"${when}, the package cache holds something unexpected: ${Str.join_with(entries, " ")}",
	)
}

## A published package is a real directory holding `main.roc`.
check_published! : Str, Str => Try({}, _)
check_published! = |package_dir, name| {
	directory = Path.utf8("${package_dir}/${name}")
	check!(Path.type!(directory)? == IsDir, "${name} is not a real directory in ${package_dir}")?
	check!(Path.type!(Path.join(directory, "main.roc"))? == IsFile, "${name} has no main.roc in ${package_dir}")
}

## When a package directory and its entry point were last changed. Publishing
## again would replace the directory, so equal stamps mean nothing was written.
stamp! : Str, Str => Try((Utc, Utc), _)
stamp! = |package_dir, name| {
	directory = Path.utf8("${package_dir}/${name}")
	Ok((Path.time_modified!(directory)?, Path.time_modified!(Path.join(directory, "main.roc"))?))
}

chmod! : Str, Str => Try({}, _)
chmod! = |mode, target|
	Cmd.new(OsStr.from_str("chmod")).args([mode, "--", target].map(OsStr.from_str)).call!().map_err(|_| ChmodFailed(target))

## Whether a package is complete in this cache: Roc reads its `main.roc`.
## Blueprint's publication and Roc's own download leave the same files, so
## which of them it was is known from what ran: a task that resolves no
## package makes Roc download none.
published! : Str, Str => Bool
published! = |package_dir, name| Path.is_file!(Path.utf8("${package_dir}/${name}/main.roc")) ?? False

published_among! : Str, List(Str) => List(Str)
published_among! = |package_dir, names| {
	var $found = []
	for name in names {
		if published!(package_dir, name) {
			$found = $found.append(name)
		}
	}
	$found
}

## The exact standalone runner receives a private namespace and supplied spec.
runner! : Context, Str, Str => Try({ outcome : Outcome, top : Str, recorded : Str }, _)
runner! = |context, directory, extra| {
	Path.create_all!(Path.utf8("${directory}/project"))?
	Path.create_all!(Path.utf8("${directory}/empty"))?
	Path.write_utf8!(Path.utf8("${directory}/project/file"), "file")?
	# Cache behavior does not depend on a shell or inherited host PATH.
	payload = StandaloneRunner.payload!({ root: context.root, work: context.work })?
	base = Json.to_str({ schema_version: 1.U64, env: [{ name: "TEST_RUNNER", value: "yes" }], project: "${directory}/project", argv: [payload, "cache"], output: "recorded.txt", readlink: BuildHarness.which!("readlink")?, chmod: BuildHarness.which!("chmod")?, path: "", inputs: "${directory}/empty", artifacts: "${directory}/empty", tools: "${directory}/empty" })
	spec = base.drop_suffix("}").concat(extra).concat("}")
	result = StandaloneRunner.run!({ root: context.root, work: context.work }, spec, Observed)?
	recorded = Path.read_utf8!(Path.utf8("${result.top}/out")) ?? ""
	Ok({ outcome: { code: result.code, stdout: result.stdout, stderr: result.stderr }, top: "${result.top}/build", recorded })
}

scenarios! : Context => Try({}, _)
scenarios! = |context| {
	cache = "${context.work}/cache"
	package_dir = "${cache}/roc/packages"
	# The cache sits beside the projects: a build refuses a project holding links.
	project = "${context.work}/project"
	cli = RocPackagesTest.hash(RocPackagesTest.basic_cli)
	http = RocPackagesTest.hash(RocPackagesTest.http)
	hashes = [cli, http]

	# 7. Refuse to run if the private cache could be the user's own.
	home = Env.var_str!(OsStr.from_str("HOME")).map_err(|_| NoHome)?
	real_cache = "${home}/.cache"
	resolved_real = match Path.canonicalize!(Path.utf8(real_cache)) {
		Ok(resolved) => Path.to_str(resolved)?
		Err(_) => real_cache
	}
	if RocPackagesTest.within(cache, real_cache) or RocPackagesTest.within(cache, resolved_real) {
		return Script.fail!("refusing to run: the test cache ${cache} is inside ${real_cache}")
	}
	real_packages = "${real_cache}/roc/packages"
	ours_before = published_among!(real_packages, hashes)
	Script.info!("INFO", "private XDG_CACHE_HOME ${cache}; ${real_cache} must stay untouched")?

	Path.create_all!(Path.utf8(project))?
	platform_path = RocPackagesTest.relative(project, "${context.root}/blueprint-platform/main.roc")
	Path.write_utf8!(Path.utf8("${project}/Blueprint.roc"), RocPackagesTest.blueprint_roc(platform_path, context.overlay, [RocPackagesTest.basic_cli, RocPackagesTest.http], WithBuild))?
	Path.write_utf8!(Path.utf8("${project}/main.roc"), RocPackagesTest.app_roc)?
	# The compiler can fetch dependencies of the configuration platform while
	# evaluating it. Record those entries in a separate cache before running
	# Blueprint, which alone can publish the environment's declared bundles.
	config_cache = "${context.work}/config-cache"
	evaluation = Process.command(Process.roc!(), ["--no-cache", "Blueprint.roc"], project)
	_ = Process.succeed!(Process.with_env(evaluation, [("XDG_CACHE_HOME", config_cache)]))?
	config_entries = names!("${config_cache}/roc/packages")?
	check!(!config_entries.any(|name| cache_entry(hashes, name) or leftover(name)), "the configuration cache contains an environment bundle or staging files")?
	_ = succeed!(context, cache, project, ["update"])?
	lock = Path.read_utf8!(Path.utf8("${project}/Blueprint.lock"))?
	# A build runs in the environment, so Nix locks both bundles for it.
	check!(
		lock.contains("tarball+${RocPackagesTest.basic_cli}") and lock.contains("tarball+${RocPackagesTest.http}"),
		"Blueprint.lock does not pin both bundles for the build",
	)?
	updated = names!(package_dir)?
	check!(same_names(updated, config_entries), "`blueprint update` changed the configuration-only cache: ${Str.join_with(updated, " ")}")?

	# 1. Entering the environment publishes every listed bundle. This task
	# resolves no package, so only the configuration dependencies were downloaded by Roc.
	version = succeed!(context, cache, project, ["run", "version"])?
	expected = RocPackagesTest.reported_version(RocPackagesTest.roc_tag)
	check!(version.stdout.contains(expected), "roc-stable is not ${expected}: ${version.stdout}")?
	# The task's output is its own: nothing of the publication is in it.
	check!(version.stdout.split_on("\n").keep_if(|line| !line.trim().is_empty()).len() == 1 and version.stderr.contains("fetching Roc package ${cli}"), "publishing wrote to the task's standard output, or did not say what it fetched:\n${version.stdout}${version.stderr}")?
	first = environment_entries!(package_dir, config_entries)?
	check!(same_names(first, hashes), "expected exactly the two packages, found: ${Str.join_with(first, " ")}")?
	check_published!(package_dir, cli)?
	check_published!(package_dir, http)?
	hello = succeed!(context, cache, project, ["run", "hello"])?
	check!(hello.stdout.trim() == RocPackagesTest.greeting, "the basic-cli app printed: ${hello.stdout}")?
	Script.pass!("1. empty cache: published ${Str.join_with(first, " ")} as real directories; the app printed \"${hello.stdout.trim()}\"")?

	# 2. A second run finds them and publishes nothing.
	cli_stamp = stamp!(package_dir, cli)?
	http_stamp = stamp!(package_dir, http)?
	again = succeed!(context, cache, project, ["run", "hello"])?
	check!(again.stdout.trim() == RocPackagesTest.greeting, "the second run printed: ${again.stdout}")?
	check!(stamp!(package_dir, cli)? == cli_stamp and stamp!(package_dir, http)? == http_stamp, "the second run rewrote a published package")?
	check_clean!(package_dir, config_entries, hashes, "after the second run")?
	Script.pass!("2. second run: modification times unchanged (${Str.inspect(cli_stamp)}, ${Str.inspect(http_stamp)}); the app printed \"${again.stdout.trim()}\"")?

	# 3. A directory that already has a `main.roc` is left exactly as it is,
	# whatever it holds.
	placed = "# placed by the test; not the http package\n"
	Path.delete_all!(Path.utf8("${package_dir}/${http}"))?
	Path.create_dir!(Path.utf8("${package_dir}/${http}"))?
	Path.write_utf8!(Path.utf8("${package_dir}/${http}/main.roc"), placed)?
	Path.write_utf8!(Path.utf8("${package_dir}/${http}/other.txt"), "other")?
	placed_stamp = stamp!(package_dir, http)?
	_ = succeed!(context, cache, project, ["run", "version"])?
	kept = Path.read_utf8!(Path.utf8("${package_dir}/${http}/main.roc"))?
	kept_names = names!("${package_dir}/${http}")?
	check!(
		kept == placed and same_names(kept_names, ["main.roc", "other.txt"]) and stamp!(package_dir, http)? == placed_stamp
			and Path.read_utf8!(Path.utf8("${package_dir}/${http}/other.txt"))? == "other",
		"a directory that already had a main.roc was changed",
	)?
	check_clean!(package_dir, config_entries, hashes, "after leaving an existing package alone")?
	Script.pass!("3. existing directory with a main.roc: bytes, entries (${Str.join_with(kept_names, " ")}) and modification times unchanged")?

	# Roc's whole cache can vanish between runs; the next run publishes again.
	Path.delete_all!(Path.utf8("${cache}/roc"))?
	restored = succeed!(context, cache, project, ["run", "hello"])?
	check!(restored.stdout.trim() == RocPackagesTest.greeting, "after losing the cache the app printed: ${restored.stdout}")?
	check!(published!(package_dir, cli) and published!(package_dir, http), "a lost cache was not published again")?
	Script.pass!("   deleted cache: both packages published again; the app printed \"${restored.stdout.trim()}\"")?

	# 4. A directory without a `main.roc` is incomplete: it is replaced.
	Path.delete_all!(Path.utf8("${package_dir}/${http}"))?
	Path.create_dir!(Path.utf8("${package_dir}/${http}"))?
	Path.write_utf8!(Path.utf8("${package_dir}/${http}/partial.roc"), "partial")?
	_ = succeed!(context, cache, project, ["run", "version"])?
	check_published!(package_dir, http)?
	replaced_names = names!("${package_dir}/${http}")?
	check!(published!(package_dir, http) and !replaced_names.contains("partial.roc"), "an incomplete directory was not replaced: ${Str.join_with(replaced_names, " ")}")?
	check_clean!(package_dir, config_entries, hashes, "after replacing an incomplete directory")?
	repaired = succeed!(context, cache, project, ["run", "hello"])?
	check!(repaired.stdout.trim() == RocPackagesTest.greeting, "after the replacement the app printed: ${repaired.stdout}")?
	Script.pass!("4. directory without a main.roc: replaced by the package, nothing left over; the app printed \"${repaired.stdout.trim()}\"")?

	# 5. A failure leaves neither a staging directory nor a partial package.
	# An incomplete directory that cannot be moved fails after the copy was
	# staged, so this exercises the cleanup.
	Path.delete_all!(Path.utf8("${package_dir}/${http}"))?
	Path.create_dir!(Path.utf8("${package_dir}/${http}"))?
	Path.write_utf8!(Path.utf8("${package_dir}/${http}/partial.roc"), "partial")?
	chmod!("a-w", "${package_dir}/${http}")?
	stuck = blueprint!(context, cache, project, ["run", "version"])?
	stuck_names = names!("${package_dir}/${http}")?
	chmod!("u+w", "${package_dir}/${http}")?
	check!(stuck.code != 0 and stuck.stderr.contains("has no main.roc and cannot be replaced"), "an unreplaceable directory did not fail clearly (code ${stuck.code.to_str()}):\n${stuck.stderr}")?
	check!(same_names(stuck_names, ["partial.roc"]), "the failed publication changed the directory: ${Str.join_with(stuck_names, " ")}")?
	check_clean!(package_dir, config_entries, hashes, "after a failed replacement")?
	stuck_line = stuck.stderr.split_on("\n").keep_if(|line| line.starts_with("blueprint: ")).last() ?? ""
	Script.pass!("5. read-only incomplete directory: exit ${stuck.code.to_str()}, nothing staged left; ${stuck_line.replace_each(context.work, "<work>")}")?

	# An unwritable cache directory fails before anything is staged.
	Path.delete_all!(Path.utf8("${package_dir}/${http}"))?
	before_refusal = names!(package_dir)?
	chmod!("a-w", package_dir)?
	refused = blueprint!(context, cache, project, ["run", "version"])?
	chmod!("u+w", package_dir)?
	after_refusal = names!(package_dir)?
	check!(refused.code != 0 and refused.stderr.contains("cannot stage Roc package ${http}"), "an unwritable cache did not fail clearly (code ${refused.code.to_str()}):\n${refused.stderr}")?
	check!(same_names(after_refusal, before_refusal) and !after_refusal.contains(http), "the failed publication wrote into the cache: ${Str.join_with(after_refusal, " ")}")?
	refused_line = refused.stderr.split_on("\n").keep_if(|line| line.starts_with("blueprint: ")).last() ?? ""
	Script.pass!("   unwritable cache directory: exit ${refused.code.to_str()}, cache unchanged; ${refused_line.replace_each(context.work, "<work>")}")?
	recovered = succeed!(context, cache, project, ["run", "hello"])?
	check!(recovered.stdout.trim() == RocPackagesTest.greeting, "after the failures the app printed: ${recovered.stdout}")?
	check_clean!(package_dir, config_entries, hashes, "after recovering")?

	# An environment without Roc packages writes nothing, in a cache of its own.
	plain_cache = "${context.work}/plain-cache"
	plain = succeed!(context, plain_cache, project, ["run", "plain"])?
	plain_names = names!("${plain_cache}/roc/packages")?
	check!(plain.stdout.trim() == "Hello, world!" and same_names(plain_names, config_entries), "an environment without Roc packages published: ${Str.join_with(plain_names, " ")}")?
	Script.pass!("   environment without Roc packages: no environment bundles published")?

	# 6. A sandboxed build has no network, yet the app resolves both bundles
	# from the build's own cache and writes the artifact.
	host_before = (stamp!(package_dir, cli)?, stamp!(package_dir, http)?)
	built = succeed!(context, cache, project, ["build", "offline"])?
	artifact = Path.read_utf8!(Path.utf8(built.stdout.trim()))?
	check!(artifact == "${RocPackagesTest.greeting}\n", "the build produced: ${artifact}")?
	check!((stamp!(package_dir, cli)?, stamp!(package_dir, http)?) == host_before, "a build wrote into the host package cache")?
	Script.pass!("6. sandboxed build: ${built.stdout.trim()} holds \"${artifact.trim()}\"")?

	# The same build without the http bundle cannot resolve it: the list is
	# what makes the build work.
	partial = "${context.work}/without-http"
	Path.create_all!(Path.utf8(partial))?
	Path.write_utf8!(
		Path.utf8("${partial}/Blueprint.roc"),
		RocPackagesTest.blueprint_roc(RocPackagesTest.relative(partial, "${context.root}/blueprint-platform/main.roc"), context.overlay, [RocPackagesTest.basic_cli], WithBuild),
	)?
	Path.write_utf8!(Path.utf8("${partial}/main.roc"), RocPackagesTest.app_roc)?
	_ = succeed!(context, cache, partial, ["update"])?
	unresolved = blueprint!(context, cache, partial, ["build", "offline"])?
	check!(
		unresolved.code != 0 and unresolved.stderr.contains("package download failed"),
		"a build missing the http bundle did not fail to resolve it (code ${unresolved.code.to_str()}):\n${unresolved.stderr}",
	)?
	Script.pass!("   the same build without the http bundle: exit ${unresolved.code.to_str()}, \"package download failed\"")?

	# A project whose Roc packages only tasks use locks none of them: no
	# build needs one from Nix, and a task downloads its own. The lock names
	# no bundle, and the task still finds all three (including a prefixed
	# archive name) in a cache of its own.
	prefixed_hash = RocPackagesTest.hash(RocPackagesTest.prefixed)
	tasks_hashes = hashes.append(prefixed_hash)
	tasks_only = "${context.work}/tasks-only"
	Path.create_all!(Path.utf8(tasks_only))?
	Path.write_utf8!(
		Path.utf8("${tasks_only}/Blueprint.roc"),
		RocPackagesTest.blueprint_roc(RocPackagesTest.relative(tasks_only, "${context.root}/blueprint-platform/main.roc"), context.overlay, [RocPackagesTest.basic_cli, RocPackagesTest.http, RocPackagesTest.prefixed], TasksOnly),
	)?
	Path.write_utf8!(Path.utf8("${tasks_only}/main.roc"), RocPackagesTest.app_roc)?
	tasks_cache = "${context.work}/tasks-cache"
	_ = succeed!(context, tasks_cache, tasks_only, ["update"])?
	tasks_lock = Path.read_utf8!(Path.utf8("${tasks_only}/Blueprint.lock"))?
	check!(!tasks_lock.contains("tarball+") and !tasks_lock.contains(cli) and !tasks_lock.contains(http) and !tasks_lock.contains(prefixed_hash), "a project with no build locked a Roc bundle:\n${tasks_lock}")?
	fetched = succeed!(context, tasks_cache, tasks_only, ["run", "version"])?
	check!(
		fetched.stderr.contains("fetching Roc package ${cli} from ${RocPackagesTest.basic_cli}")
			and fetched.stderr.contains("fetching Roc package ${prefixed_hash} from ${RocPackagesTest.prefixed}")
			and same_names(environment_entries!("${tasks_cache}/roc/packages", config_entries)?, tasks_hashes),
		"a task did not download its own Roc packages:\n${fetched.stderr}",
	)?
	check_published!("${tasks_cache}/roc/packages", prefixed_hash)?
	unlocked = succeed!(context, tasks_cache, tasks_only, ["run", "hello"])?
	check!(unlocked.stdout.trim() == RocPackagesTest.greeting and !unlocked.stderr.contains("fetching Roc package"), "with no bundle locked the app printed: ${unlocked.stdout}${unlocked.stderr}")?
	Script.pass!("   no build: Blueprint.lock names no bundle; the task downloaded all three (including prefixed ${prefixed_hash}) and the app printed \"${unlocked.stdout.trim()}\"")?

	Path.write_utf8!(Path.utf8("${context.work}/standalone-runner-path"), StandaloneRunner.locate!("${project}/.blueprint", "offline")?)?
	# The build runner sets XDG_CACHE_HOME for a build with Roc packages, to a
	# cache inside the build directory holding exactly those, and leaves it
	# unset for any other build.
	bare = runner!(context, "${context.work}/runner-without", "")?
	check!(
		bare.outcome.code == 0 and bare.recorded == "unset" and !(Path.exists!(Path.utf8("${bare.top}/runner-cache")) ?? True),
		"a build without Roc packages was given a cache (code ${bare.outcome.code.to_str()}, XDG_CACHE_HOME ${bare.recorded}):\n${bare.outcome.stderr}",
	)?
	linker = Json.to_str(BuildHarness.which!("ln")?)
	bundle = "{\"name\":\"${cli}\",\"path\":\"${package_dir}/${cli}\"}"
	given = runner!(context, "${context.work}/runner-with", ",\"roc_packages\":[${bundle}],\"ln\":${linker}")?
	linked = "${given.top}/runner-cache/roc/packages"
	check!(
		given.outcome.code == 0 and given.recorded == "${given.top}/runner-cache" and same_names(names!(linked)?, [cli])
			and Path.type!(Path.utf8("${linked}/${cli}"))? == IsSymLink
			and (Path.is_file!(Path.utf8("${linked}/${cli}/main.roc")) ?? False),
		"a build with Roc packages did not get its own cache (code ${given.outcome.code.to_str()}, XDG_CACHE_HOME ${given.recorded}):\n${given.outcome.stderr}",
	)?
	escaping = runner!(context, "${context.work}/runner-escaping", ",\"roc_packages\":[{\"name\":\"../escape\",\"path\":\"${package_dir}/${cli}\"}],\"ln\":${linker}")?
	check!(
		escaping.outcome.code != 0 and escaping.outcome.stderr.contains("invalid or duplicate Roc package") and escaping.recorded == "",
		"the runner accepted a Roc package name that is not a plain name:\n${escaping.outcome.stderr}",
	)?
	Script.pass!("   build runner: XDG_CACHE_HOME ${bare.recorded} without Roc packages; <build>/runner-cache with them, holding a link to ${cli}")?

	# 7. Nothing was published into the user's own cache.
	ours_after = published_among!(real_packages, hashes)
	strays = names!(real_packages)?.keep_if(|name| name.starts_with("blueprint-"))
	check!(
		same_names(ours_after, ours_before) and strays.is_empty(),
		"the test wrote into ${real_packages}: ${Str.join_with(ours_after.concat(strays), " ")}",
	)?
	Script.pass!("7. ${real_packages}: nothing published or staged there")
}

expect RocPackagesTest.hash(RocPackagesTest.basic_cli) == "9WyaGWRAjfxQYBS6Q1BkXR3F1mauDvLUzQDaQmLVAWWC"
expect RocPackagesTest.hash(RocPackagesTest.prefixed) == "DrVNWdAxrs7tHAAAhW8WzsaKLNVjYrwzN6NjU2p8MhWT"
expect RocPackagesTest.relative("/tmp/work/project", "/home/me/repo/blueprint-platform/main.roc") == "../../../home/me/repo/blueprint-platform/main.roc"
expect RocPackagesTest.relative("/repo/tests/project", "/repo/blueprint-platform/main.roc") == "../../blueprint-platform/main.roc"
expect RocPackagesTest.relative("/repo", "/repo/blueprint-platform/main.roc") == "blueprint-platform/main.roc"

# The guard against the user's own cache is lexical containment of whole names.
expect RocPackagesTest.within("/home/me/.cache/tmp/work/cache", "/home/me/.cache")
expect RocPackagesTest.within("/home/me/.cache", "/home/me/.cache")
expect !RocPackagesTest.within("/home/me/.cache-other/cache", "/home/me/.cache")
expect !RocPackagesTest.within("/tmp/work/cache", "/home/me/.cache")

expect leftover("blueprint-abc.x1y2z3.tmp") and leftover("abc.0123456789abcdef.tmp") and !leftover("abc") and !leftover("abc.deps.json")
expect same_names(["a", "b"], ["b", "a"]) and !same_names(["a"], ["a", "b"])
expect RocPackagesTest.blueprint_roc("../p/main.roc", "github:roc-lang/roc-overlay/pinned", ["https://e.test/a.tar.zst", "https://e.test/b.tar.zst"], WithBuild).contains("RocPackages([\"https://e.test/a.tar.zst\", \"https://e.test/b.tar.zst\"])")
expect RocPackagesTest.blueprint_roc("../p/main.roc", "github:roc-lang/roc-overlay/pinned", [], WithBuild).contains("Build(\"offline\"") and !RocPackagesTest.blueprint_roc("../p/main.roc", "github:roc-lang/roc-overlay/pinned", [], TasksOnly).contains("Build(")
expect RocPackagesTest.blueprint_roc("../p/main.roc", "github:roc-lang/roc-overlay/pinned", [], WithBuild).contains("Input(\"roc\", \"github:roc-lang/roc-overlay/pinned\")")

## Only sidecars of the declared packages are admitted; staging debris is not.
cache_entry : List(Str), Str -> Bool
cache_entry = |hashes, name| hashes.contains(name) or hashes.contains(name.drop_suffix(".deps.json")) or hashes.contains(name.drop_suffix(".deps"))
expect cache_entry(["known"], "known") and cache_entry(["known"], "known.deps.json") and cache_entry(["known"], "known.deps")
expect !cache_entry(["known"], "other.deps") and !cache_entry(["known"], "known.deps.tmp") and !cache_entry(["known"], "blueprint-incomplete")

expect RocPackagesTest.reported_version("roc_0_1_0") == "0.1.0"
expect RocPackagesTest.reported_version("nightly-2026-11-24-ff5e544") == "nightly-2026-11-24-ff5e544"
