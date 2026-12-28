app [parse] { pf: platform "./platform/main.roc" }

import Id3

parse : List(U8) -> Str
parse = |bytes| Id3.parse(bytes)
