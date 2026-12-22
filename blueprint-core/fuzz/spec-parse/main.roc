# Mutate wire text without requiring a semantically valid project.
app [target] {
	core: "../../main.roc",
	entropy: "../entropy.roc",
	pf: platform "https://github.com/lukewilliamboswell/roc-star/releases/download/0.11.0/CYVGuRE8tBu5sCEK7mb8oXMksFtoehJiGtaqVx4FagCc.tar.zst",
}

import pf.Fuzz
import entropy.EntropyTarget
import core.Spec
import core.Project

## `Spec.parse` must return a result, never crash or hang, for any text; and
## whatever it accepts must re-encode to text that parses to the same Spec.
##
## The input is raw bytes read as UTF-8, so the seeds in `corpus/` are plain
## Spec text the fuzzer can mutate directly.
test : List(U8) -> Fuzz.Outcome
test = |bytes|
	match Str.from_utf8(bytes) {
		Err(_) => Fuzz.reject
		Ok(text) =>
			match Spec.parse(text) {
				Ok(spec) => {
					if Spec.parse(spec.to_str()) != Ok(spec) {
						crash "accepted Spec did not survive a re-encode"
					}
					match Project.validate(spec) {
						Ok(project) => {
							if Project.validate(project) != Ok(project) or Spec.parse(project.to_str()) != Ok(project) {
								crash "semantic normalization is not idempotent"
							}
							# Exercise one root without revalidating every root per input.
							for workflow in project.workflows.take_first(1) {
								match Project.workflow_steps(project, workflow.name) {
									Ok(steps) => if steps.len() > 4096 {
										crash "workflow expansion escaped its bound"
									}
									Err(_) => crash "validated workflow failed expansion"
								}
							}
						}
						Err(_) => {}
					}
					Fuzz.keep
				}
				Err(_) => Fuzz.keep
			}
	}

target = EntropyTarget.target_with({
	name: "spec-parse",
	generator: Fuzz.raw_bytes,
	test,
	show: |bytes| Str.inspect(Str.from_utf8_lossy(bytes)),
})
