## The version of a numbered Roc compiler release, checked at compile time.
## A version has three decimal components with no prefix or suffix.
RocReleaseVersion :: { version : Str }.{
	is_eq : _

	from_quote : Str -> Try(RocReleaseVersion, [BadQuotedBytes(Str)])
	from_quote = |raw|
		if valid(raw) {
			Ok(RocReleaseVersion.{ version: raw })
		} else {
			Err(BadQuotedBytes("\"${raw}\" is not a numbered Roc release version. Use MAJOR.MINOR.PATCH"))
		}

	valid : Str -> Bool
	valid = |version| match version.split_on(".") {
		[major, minor, patch] => [major, minor, patch].all(component)
		_ => False
	}

	to_str : RocReleaseVersion -> Str
	to_str = |value| value.version
}

component : Str -> Bool
component = |part| {
	bytes = part.to_utf8()
	part == "0" or (!bytes.is_empty() and !part.starts_with("0") and bytes.all(|byte| byte >= '0' and byte <= '9'))
}

## Preserve each component of an admitted compiler release.
expect RocReleaseVersion.from_quote("0.1.0").map_ok(RocReleaseVersion.to_str) == Ok("0.1.0")
expect RocReleaseVersion.valid("123.45.6")

## Refuse aliases, prereleases and anything that could add a URL segment.
expect ["", "v0.1.0", "0.1", "0.1.0.0", ".1.0", "0.01.0", "0.1.0-beta", "0.1.0+build", "0.1.0/..", "0.1.０", " 0.1.0"].all(|value| !RocReleaseVersion.valid(value))
expect RocReleaseVersion.from_quote("v0.1.0").map_ok(RocReleaseVersion.to_str) == Err(BadQuotedBytes("\"v0.1.0\" is not a numbered Roc release version. Use MAJOR.MINOR.PATCH"))
