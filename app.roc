app [parse, cover, audio] { pf: platform "./platform/main.roc" }

import Audio
import Tags

parse : List(U8) -> Str
parse = |bytes| Tags.parse(bytes)

cover : List(U8) -> List(U8)
cover = |bytes| Tags.cover(bytes)

audio : List(U8) -> Str
audio = |bytes| Audio.parse(bytes)
