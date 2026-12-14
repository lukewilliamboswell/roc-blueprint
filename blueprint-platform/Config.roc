# Typed authoring values lower into the shared semantic project model.
import EnvName
import FlakeRef
import InputName
import Member
import ProgramName
import ProviderSource
import System
import TaskName
import Tool
import Url
import Val
import WorkflowName

## Pure settings that compose through ordinary Roc lists and functions.
Config :: [].{

	## Named sources describe provider intent, not host discovery. Every
	## source is declared with `Packages`: none is implied, and a project
	## whose environments have no tool of a package source declares none.
	## Overlay inputs apply only where an environment selects them.
	## `Custom` and `Raw` retain consumer-specific extension data.
	Setting : [
		Name(Str),
		Systems(List(System)),
		Packages(InputName, PackageSource),
		Resolver(Str, List(InputName)),
		Executor(InputName, ExecutorProvider),
		Input(InputName, FlakeRef),
		Environment(EnvName, List(EnvironmentSetting)),
		Shell(EnvName, List(ShellSetting)),
		Task(TaskName, List(TaskSetting)),
		Source(InputName, FlakeRef),
		SourceFile(InputName, Url, Str),
		Build(InputName, List(BuildSetting)),
		Workflow(WorkflowName, List(WorkflowStep)),
		Custom(Str, Str, Val),
		Raw(Str, Str, Val),
	]

	## A program that is downloaded rather than installed by a package
	## source: its command name and a recipe, a function from a System to
	## where the program is downloaded from there (see `Download`). The
	## recipe is asked once for each declared System while the configuration
	## is checked, and only its answers reach the Spec. An environment has
	## the programs its `Programs` lists. One that several environments share
	## is an ordinary binding, `roc_stable = Fetch(...)`, or is inherited
	## with `Extend`; the same name always means the same downloads.
	##
	## `FetchLatest(name, release)` is a program whose release `blueprint
	## update` chooses: the latest release of `release.repository`, which
	## Blueprint.lock then pins. The configuration is evaluated with the
	## pinned tag, and `release.recipe` turns it into the recipe of a `Fetch`.
	## Until the Lock pins a release the program has no downloads, and an
	## environment that lists it says to run `blueprint update`.
	Program : [Fetch(ProgramName, (System -> Download)), FetchLatest(ProgramName, Release)]

	## Where a `FetchLatest` program's releases are published, and the recipe
	## of each: a function from a release's tag to a `Fetch` recipe. The tag
	## comes from the release repository, so a recipe checks it and answers
	## `Unavailable` for one it does not recognise.
	Release : { repository : Url, recipe : (Str -> (System -> Download)) }

	## What a recipe answers for one System. `File(url)` is the program
	## itself. `Archive(url, format, member)` is an archive that is unpacked
	## whole, with the program at the path `member` inside it.
	## `Mirrored(download, urls)` is one of those two with alternate URLs for
	## the same bytes, tried in order after its own, as in
	## `Mirrored(File("https://example.org/tool"), ["https://mirror.example.net/tool"])`.
	## `Unavailable` says the program does not exist for that System, which is
	## an error only where a task needs it. A recipe that cannot answer at
	## all, for a version it does not know, says so with `crash`: the compiler
	## reports the message with the recipe's file and line.
	##
	## Each text is checked as what it is where it is written: a `Url` is
	## `https://<host>/<path>` with no credentials, query or fragment, and a
	## `Member` is a relative path, so the two cannot change places.
	## `Blueprint.lock` records the one SHA-256 of what a download's URLs
	## serve, so an alternate need not be trusted.
	Download : [File(Url), Archive(Url, ArchiveFormat, Member), Mirrored(Primary, List(Url)), Unavailable]

	## A download that has a URL, and so can have alternates.
	Primary : [File(Url), Archive(Url, ArchiveFormat, Member)]

	ArchiveFormat : [TarGz, TarXz, Zip]

	## Workflows reference declarations; argv contains literal extra arguments.
	WorkflowStep : [
		RunTask(TaskName, List(Str)),
		BuildArtifact(InputName),
		RunWorkflow(WorkflowName),
	]

	## The declared package source and its provider.
	PackageSource : [From(Provider)]
	Provider : [NixPackages(FlakeRef), GuixPackages(Str), Adapter(ProviderSource)]

	## A build executor carries its provider's own settings, as a package
	## source does. `Nix` bootstraps the runner and sandbox from the named
	## Nix package source; `Adapter(provider, source)` declares another
	## provider's executor, whose bootstrap source may be "".
	ExecutorProvider : [Nix(InputName), Adapter(Str, Str)]

	## A tool is written `<source>#<name>` for a declared source, in Tools,
	## ToolsFor, Command and ToolWith alike. Tools and Overlays occur at most
	## once. ToolsFor occurs at most once per System. Extend inherits tools and overlays parent first; an omitted or
	## empty list does not clear inherited values. Command exposes one tool's
	## main program under another name and may repeat with distinct names; the
	## tool's own executables are not added. A child replaces an inherited
	## Command of the same name. ToolWith adds a tool built with options its
	## package takes, as names and values: data, never an expression. It may
	## repeat with distinct tools, a child replaces an inherited tool's
	## options, and a tool is either plain or configured, not both.
	## RocPackages occurs at most once and lists
	## released Roc bundle URLs to lock, so Roc programs in the environment
	## resolve them without downloading; an extending environment inherits them.
	## Programs occurs at most once and lists the fetched programs the
	## environment has. Expect occurs at most once and names programs the machine must
	## already have on PATH: they are checked for, never installed, and no
	## version is asked of them. Both inherit parent first, and one name is
	## only one of a program, an expected tool and a Command.
	EnvironmentSetting : [Tools(List(Tool)), ToolsFor(System, List(Tool)), Command(Str, Tool), ToolWith(Tool, List((Str, Val))), RocPackages(List(Str)), Overlays(List(InputName)), Extend(EnvName), Programs(List(Program)), Expect(List(ProgramName))]

	## A shell is an alias for exactly one environment.
	ShellSetting : [Use(EnvName)]

	## Tasks require exactly one Use and one nonempty argv Run.
	TaskSetting : [Use(EnvName), Run(List(Str))]

	## Builds require Use, Run and one relative Output. Optional Inputs select
	## locked non-flake Sources; Needs selects build artifacts, not task names.
	## Sources and artifacts remain separate read-only inputs, never merged.
	BuildSetting : [Execute(InputName), Files(List(Str)), Use(EnvName), Inputs(List(InputName)), Needs(List(InputName)), Run(List(Str)), Output(Str)]
}
