app [parse, cover] { pf: platform "./platform/main.roc" }

import Tags

parse : List(U8) -> Str
parse = |bytes| Tags.parse(bytes)

cover : List(U8) -> List(U8)
cover = |bytes| Tags.cover(bytes)
