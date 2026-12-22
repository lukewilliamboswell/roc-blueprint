# Generate Specs from declaration-like words and arbitrary text, and probe the Nix grammars.
app [target] {
	core: "../../main.roc",
	entropy: "../entropy.roc",
	nix: "../../../blueprint-nix/main.roc",
	pf: platform "https://github.com/lukewilliamboswell/roc-star/releases/download/0.11.0/CYVGuRE8tBu5sCEK7mb8oXMksFtoehJiGtaqVx4FagCc.tar.zst",
}

import pf.Fuzz
import entropy.EntropyTarget
import core.Project
import core.Spec
import core.Value
import nix.Native

## A Spec, and a string and an executor for the Nix grammars.
Case : { spec : Spec, probe : Str, executor : Spec.Executor }

## `Project.validate` must return a result for any Spec, never crash or hang,
## and is idempotent: what it returns as `Ok(validated)` validates to
## `Ok(validated)`. `Native.check_ref`, `check_tool(Nix, _)`,
## `check_tool(Guix, _)`, `nix_path` and `check_executor` must return a result
## for any string or executor.
test : Case -> Fuzz.Outcome
test = |case| {
	match Project.validate(case.spec) {
		Ok(validated) =>
			if Project.validate(validated) != Ok(validated) {
				crash "validation is not idempotent"
			}
		Err(_) => {}
	}
	strings = [case.probe]
		.concat(case.spec.sources.map(|source| source.provider.ref))
		.concat(case.spec.inputs.map(|input| input.url))
		.concat(case.spec.environments.fold([], |names, environment| names.concat(environment.tools.map(|tool| tool.name))))
	for text in strings {
		_ = Native.check_ref(text)
		_ = Native.check_tool(Nix, text)
		_ = Native.check_tool(Guix, text)
		_ = Native.nix_path(text)
	}
	for executor in case.spec.executors.append(case.executor) {
		_ = Native.check_executor(executor)
	}
	Fuzz.keep
}

## A word a declaration would use, or any text. The words let validation get
## past its first checks; the text finds what the words do not.
text_gen : Fuzz.Generator(Str)
text_gen = |state| {
	words = ["", "a", "b", "dev", "default", "nix", "x86_64-linux", "aarch64-darwin", "sources", "builds", "workflows", "programs", "path:assets", "github:NixOS/nixpkgs", "https://example.test/a.tar.gz", "python3", "zigpkgs.\"0.16.0\"", "git@2:out", "true", "out"]
	choice = Fuzz.u8_in(0, U64.to_u8_wrap(words.len() + 3))(state)
	match words.get(choice.value.to_u64()) {
		Ok(word) => Fuzz.constant(word)(choice.state)
		Err(_) => Fuzz.str(choice.state)
	}
}

# The generators below are those of spec-round-trip, drawing from `text`
# and with shorter lists, plus the ownership records it leaves empty.

## A `Value` nested at most `depth` levels deep.
value : U64 -> Fuzz.Generator(Value)
value = |depth| |state| {
	choice = Fuzz.u8_in(0, if (depth == 0) 2 else 4)(state)
	match choice.value {
		0 => Fuzz.map(text_gen, |s| Value.Str(s))(choice.state)
		1 => Fuzz.map(Fuzz.u64, |n| Value.Int(U64.to_i64_wrap(n)))(choice.state)
		2 => Fuzz.map(Fuzz.u8_in(0, 1), |b| Value.Bool(b == 1))(choice.state)
		3 => Fuzz.map(
			Fuzz.list(value(depth - 1), 2),
			|items| Value.List(items),
		)(choice.state)
		_ => Fuzz.map(
			Fuzz.list({ name: text_gen, value: value(depth - 1) }.Fuzz, 2),
			|attrs| Value.Attrs(attrs),
		)(choice.state)
	}
}

source_gen : Fuzz.Generator(Spec.Source)
source_gen = {
	name: text_gen,
	provider: Fuzz.map(
		{ kind: Fuzz.u8_in(0, 2), ref: text_gen }.Fuzz,
		|r|
			match r.kind {
				0 => { name: "fixture", version: 1, ref: r.ref }
				1 => { name: "nix", version: 1, ref: r.ref }
				_ => { name: "guix", version: 1, ref: r.ref }
			},
	),
}.Fuzz

input_gen : Fuzz.Generator(Spec.Input)
input_gen = {
	name: text_gen,
	url: text_gen,
}.Fuzz

tool_gen : Fuzz.Generator(Spec.Tool)
tool_gen = { source: text_gen, name: text_gen }.Fuzz

environment_gen : Fuzz.Generator(Spec.Environment)
environment_gen = {
	name: text_gen,
	parents: Fuzz.list(text_gen, 2),
	tools: Fuzz.list(tool_gen, 2),
	overlays: Fuzz.list(text_gen, 2),
}.Fuzz

shell : Fuzz.Generator(Spec.Shell)
shell = { name: text_gen, environment: text_gen }.Fuzz

task : Fuzz.Generator(Spec.Task)
task = {
	name: text_gen,
	environment: text_gen,
	run: Fuzz.list(text_gen, 2),
}.Fuzz

build_source : Fuzz.Generator(Spec.BuildSource)
build_source = { name: text_gen, ref: text_gen }.Fuzz

build : Fuzz.Generator(Spec.Build)
build = {
	name: text_gen,
	environment: text_gen,
	inputs: Fuzz.list(text_gen, 2),
	needs: Fuzz.list(text_gen, 2),
	run: Fuzz.list(text_gen, 2),
	output: text_gen,
}.Fuzz

workflow_step : Fuzz.Generator(Spec.WorkflowStep)
workflow_step = Fuzz.map(
	{ kind: Fuzz.u8_in(0, 2), name: text_gen, argv: Fuzz.list(text_gen, 2) }.Fuzz,
	|r| match r.kind {
		0 => RunTask(r.name, r.argv)
		1 => BuildArtifact(r.name)
		_ => RunWorkflow(r.name)
	},
)

workflow : Fuzz.Generator(Spec.Workflow)
workflow = { name: text_gen, steps: Fuzz.list(workflow_step, 3) }.Fuzz

extension : Fuzz.Generator(Spec.Extension)
extension = {
	kind: text_gen,
	name: text_gen,
	value: value(2),
}.Fuzz

raw : Fuzz.Generator(Spec.Raw)
raw = {
	backend: text_gen,
	target: text_gen,
	value: value(2),
}.Fuzz

program : Fuzz.Generator(Spec.Program)
program = Fuzz.map(
	{ kind: Fuzz.u8_in(0, 3), name: text_gen, system: text_gen, urls: Fuzz.list(text_gen, 2), path: text_gen }.Fuzz,
	|r| {
		name: r.name,
		system: r.system,
		urls: r.urls,
		unpack: match r.kind {
			0 => File
			1 => TarGz
			2 => TarXz
			_ => Zip
		},
		path: r.path,
	},
)

executor_gen : Fuzz.Generator(Spec.Executor)
executor_gen = { name: text_gen, provider: text_gen, source: text_gen }.Fuzz

spec_generator : Fuzz.Generator(Spec)
spec_generator = Fuzz.map(
	{
		resolvers: Fuzz.list({ provider: text_gen, inputs: Fuzz.list(text_gen, 2) }.Fuzz, 2),
		executors: Fuzz.list(executor_gen, 2),
		build_executors: Fuzz.list({ build: text_gen, executor: text_gen }.Fuzz, 2),
		source_files: Fuzz.list({ name: text_gen, url: text_gen, sha256: text_gen }.Fuzz, 1),
		build_files: Fuzz.list({ build: text_gen, paths: Fuzz.list(text_gen, 2) }.Fuzz, 1),
		minor: Fuzz.u64,
		name: text_gen,
		requires_: Fuzz.list(text_gen, 3),
		systems: Fuzz.list(text_gen, 2),
		sources: Fuzz.list(source_gen, 2),
		inputs: Fuzz.list(input_gen, 2),
		environments: Fuzz.list(environment_gen, 3),
		system_tools: Fuzz.list({ environment: text_gen, system: text_gen, tools: Fuzz.list(tool_gen, 2) }.Fuzz, 2),
		commands: Fuzz.list({ environment: text_gen, name: text_gen, tool: tool_gen }.Fuzz, 2),
		configured_tools: Fuzz.list({ environment: text_gen, tool: tool_gen, options: value(2) }.Fuzz, 2),
		roc_packages: Fuzz.list({ environment: text_gen, name: text_gen, source: text_gen }.Fuzz, 2),
		programs: Fuzz.list(program, 2),
		environment_programs: Fuzz.list({ environment: text_gen, programs: Fuzz.list(text_gen, 2) }.Fuzz, 2),
		expects: Fuzz.list({ environment: text_gen, programs: Fuzz.list(text_gen, 2) }.Fuzz, 2),
		shells: Fuzz.list(shell, 2),
		tasks: Fuzz.list(task, 2),
		build_sources: Fuzz.list(build_source, 2),
		builds: Fuzz.list(build, 3),
		workflows: Fuzz.list(workflow, 3),
		extensions: Fuzz.list(extension, 2),
		raw: Fuzz.list(raw, 2),
	}.Fuzz,
	|r| Spec.{
		resolvers: r.resolvers,
		executors: r.executors,
		build_executors: r.build_executors,
		source_files: r.source_files,
		build_files: r.build_files,
		format: { major: Spec.current_format.major, minor: r.minor },
		name: r.name,
		requires_: r.requires_,
		systems: r.systems,
		sources: r.sources,
		inputs: r.inputs,
		environments: r.environments,
		system_tools: r.system_tools,
		commands: r.commands,
		configured_tools: r.configured_tools,
		roc_packages: r.roc_packages,
		programs: r.programs,
		environment_programs: r.environment_programs,
		expects: r.expects,
		shells: r.shells,
		tasks: r.tasks,
		build_sources: r.build_sources,
		builds: r.builds,
		workflows: r.workflows,
		extensions: r.extensions,
		raw: r.raw,
	},
)

case_generator : Fuzz.Generator(Case)
case_generator = { spec: spec_generator, probe: Fuzz.str, executor: executor_gen }.Fuzz

target = EntropyTarget.target_with({
	name: "project-validate",
	generator: case_generator,
	test,
	show: |case| "${case.spec.to_str()}\nprobe: ${Str.inspect(case.probe)}\nexecutor: ${Str.inspect(case.executor)}",
})
