platform ""
	requires {
		parse : List(U8) -> Str
	}
	exposes []
	packages {}
	provides {
		"roc_parse": parse_for_host,
	}
	targets: {
		inputs_dir: "targets/",
		arm64mac: {
			inputs: [app],
			output: Archive,
		},
		x64mac: {
			inputs: [app],
			output: Archive,
		},
		arm64musl: {
			inputs: [app],
			output: Archive,
		},
		x64musl: {
			inputs: [app],
			output: Archive,
		},
		arm64glibc: {
			inputs: [app],
			output: Archive,
		},
	}

parse_for_host : List(U8) -> Str
parse_for_host = |bytes| parse(bytes)
