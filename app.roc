app [parse, cover] { pf: platform "./platform/main.roc" }

import Id3

parse : List(U8) -> Str
parse = |bytes| Id3.parse(bytes)

cover : List(U8) -> List(U8)
cover = |bytes| Id3.cover(bytes)
