import core.Sexpr

## What one project has used from the store (see Store), so that `blueprint
## store prune` can tell one project's downloads from another's. The store
## names a download by its digest alone and is shared by every project of a
## user; this record, kept under `<store>/v1/projects/sha256/<hex>` with the
## SHA-256 of the project's lock path as `<hex>`, says which digests that
## project used, under which program's name, least recently used first.
##
## A record is bookkeeping, not authority: nothing is trusted because a record
## names it, and a record that is lost or wrong costs a download, never a
## wrong program. A record whose lock no longer exists is another project's
## no longer.
StoreUses := [].{

	Use : { name : Str, sha256 : Str }

	Record : { format : U64, lock : Str, uses : List(Use) }

	format : U64
	format = 1

	empty : Str -> Record
	empty = |lock| { format, lock, uses: [] }

	text : Record -> Str
	text = |record| Str.concat(Sexpr.to_str(record), "\n")

	read : Str -> Try(Record, [InvalidSexpr(Str), MissingRequiredField(Str), UnsupportedFormat(U64)])
	read = |source| {
		record : Record
		record = Sexpr.parse(source)?
		if (record.format == format) Ok(record) else Err(UnsupportedFormat(record.format))
	}

	## The record after these uses, in order: each digest once, at the end,
	## under the name it was last used by.
	used : Record, List(Use) -> Record
	used = |record, uses|
		uses.fold(
			record,
			|current, use| { ..current, uses: current.uses.keep_if(|old| old.sha256 != use.sha256).append(use) },
		)

	## What a prune of one project keeps and removes.
	##
	## Kept: every digest its lock or Blueprint.roc pins, and for each program
	## name it has used, the `keep` most recently used of that name's other
	## digests. Removed: what else it used, unless another project's record
	## names it or it is a compiler this executable records; with `unclaimed`,
	## also every download that no record names, such as one an earlier
	## Blueprint kept before projects recorded their uses. Only what the store
	## `held` is removed. The project's record keeps only what is kept.
	Plan : { remove : List(Use), record : Record }

	plan : { record : Record, others : List(Record), pinned : List(Str), keep : U64, held : List(Str), compilers : List(Str), unclaimed : Bool } -> Plan
	plan = |given| {
		names = given.record.uses.fold([], |seen, use| if (seen.contains(use.name)) seen else seen.append(use.name))
		recent = names.fold(
			[],
			|kept, name| {
				earlier = given.record.uses.keep_if(|use| use.name == name and !given.pinned.contains(use.sha256))
				recent_count = if (given.keep < earlier.len()) given.keep else earlier.len()
				kept.concat(earlier.drop_first(earlier.len() - recent_count).map(|use| use.sha256))
			},
		)
		kept = |sha256| given.pinned.contains(sha256) or recent.contains(sha256)
		claimed = given.others.fold([], |all, other| all.concat(other.uses.map(|use| use.sha256)))
		spared = |sha256| kept(sha256) or claimed.contains(sha256) or given.compilers.contains(sha256)
		mine = given.record.uses.keep_if(|use| !spared(use.sha256))
		known = given.record.uses.map(|use| use.sha256).concat(claimed)
		strays = if given.unclaimed {
			given.held.keep_if(|sha256| !known.contains(sha256) and !spared(sha256)).map(|sha256| { name: "", sha256 })
		} else {
			[]
		}
		{
			remove: mine.concat(strays).keep_if(|use| given.held.contains(use.sha256)),
			record: { ..given.record, uses: given.record.uses.keep_if(|use| kept(use.sha256)) },
		}
	}
}

a : Str
a = "a".repeat(64)

b : Str
b = "b".repeat(64)

c : Str
c = "c".repeat(64)

d : Str
d = "d".repeat(64)

e : Str
e = "e".repeat(64)

history : StoreUses.Record
history = StoreUses.used(StoreUses.empty("/p/Blueprint.lock"), [{ name: "roc", sha256: a }, { name: "zig", sha256: e }, { name: "roc", sha256: b }, { name: "roc", sha256: c }])

base = { record: history, others: [], pinned: [c, e], keep: 0, held: [a, b, c, d, e], compilers: [], unclaimed: False }

expect StoreUses.read(StoreUses.text(history)) == Ok(history)
expect StoreUses.read("((format 2) (lock \"/p\") (uses ()))") == Err(UnsupportedFormat(2))

# Using a digest again moves it to the end, under the name it was used by.
expect StoreUses.used(history, [{ name: "roc", sha256: a }]).uses.map(|use| use.sha256) == [e, b, c, a]

# Only what is pinned survives by default; another project's download stays.
expect {
	planned = StoreUses.plan(base)
	planned.remove.map(|use| use.sha256) == [a, b] and planned.record.uses.map(|use| use.sha256) == [e, c]
}

# --keep 1 keeps the most recently used earlier download of each program.
expect {
	planned = StoreUses.plan({ ..base, keep: 1 })
	planned.remove.map(|use| use.sha256) == [a] and planned.record.uses.map(|use| use.sha256) == [e, b, c]
}

# A keep larger than the history keeps all of it.
expect StoreUses.plan({ ..base, keep: 9 }).remove == []

# Another project's use, or a compiler this executable records, spares a download.
expect StoreUses.plan({ ..base, others: [{ ..StoreUses.empty("/q/Blueprint.lock"), uses: [{ name: "roc", sha256: a }] }], compilers: [b] }).remove == []

# A download nobody recorded is left unless unclaimed downloads are asked for.
expect {
	planned = StoreUses.plan({ ..base, unclaimed: True })
	planned.remove.map(|use| use.sha256) == [a, b, d]
}

# What the store no longer holds is not removed again.
expect StoreUses.plan({ ..base, held: [c, e] }).remove == []
