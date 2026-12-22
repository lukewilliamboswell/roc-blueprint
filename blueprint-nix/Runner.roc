# Immutable execution engine/toolchain pins, deliberately independent of CLI
# patch releases. Changing any of these is a runner-protocol upgrade.
import core.Spec
import "Runner.nix" as expression : Str

Runner :: [].{
	compiler : Spec.SourceFile
	compiler = {
		name: "blueprint-runner-compiler-v1",
		url: "https://github.com/roc-lang/roc/releases/download/0.1.0/roc-linux_x86_64-0.1.0.tar.gz",
		sha256: "40f3e43f762dbf18597201739a6f645badcd05edbf9ea353805c5453a9336cfd",
	}

	# Signed roc-automation source commit, fetched and checked as original bytes.
	source : { url : Str, sha256 : Str }
	source = { url: "https://raw.githubusercontent.com/lukewilliamboswell/roc-automation/c554614bc0fe370558c10845ba94e9ef355fe11e/tools/roc-build-runner/main.roc", sha256: "f81e14651f169e702ae2c07a2063d357658f39310c74e1b4b2eee8923519ec90" }

	compiler_tag : Str
	compiler_tag = "0.1.0"

	nix : Str
	nix = expression
}
