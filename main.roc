## The parser modules as a package, for apps in other directories, which
## can't import modules above their own: the fuzz targets in fuzz/. tags'
## own app.roc imports them as modules and doesn't use this.
package [Ape, Audio, Bytes, Flac, Id3, JsonOut, Lyrics3, Model, Mp4, Mpeg, Names, Tags, Traktor] {}
