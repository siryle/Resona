# Server performance

## Album summaries

`GET /api/v1/albums` previously sorted full track rows through two window functions before grouping them. The query now groups counts, durations and latest timestamps first, then reads the representative track and the newest available artwork through the existing `tracks_album` index. The summary scan retains normal index selection so a library filter can use `tracks_library`.

Per-album lookups explicitly use `tracks_album`: letting SQLite choose a library-wide index for each lookup caused repeated library scans. `NOT MATERIALIZED` keeps those lookups on the indexed table. No schema migration, new index or additional cache is required.

The query preserves filtered track counts and durations, newest-track metadata, newest nonempty artwork, the ID tie breaker for equally recent tracks, and album ordering by latest track timestamp followed by album ID. Skipped cloud tracks remain hidden. All parts of the query execute in one SQLite statement and share its read snapshot.

### Reproduce

```sh
go test ./internal/resona -run 'TestAlbumQueryPreservesSummaries|TestDatabaseQueriesPreserveLibrarySemantics'
go test ./internal/resona -run '^$' -bench '^BenchmarkAlbumQuery$' -benchmem -benchtime=200ms -count=1
```

Local results on an Apple M5, macOS arm64, Go 1.27.3, with the vendored SQLite driver:

| Tracks | Distribution | Previous query | Optimized query | Speedup |
| --- | --- | ---: | ---: | ---: |
| 1,000 | 10 tracks per album, older cover | 8.37 ms | 3.22 ms | 2.60x |
| 1,000 | 10 tracks per album, no covers | 8.31 ms | 3.11 ms | 2.67x |
| 1,000 | One album, older cover | 8.61 ms | 2.50 ms | 3.44x |
| 10,000 | 10 tracks per album, older cover | 115.04 ms | 39.58 ms | 2.91x |
| 10,000 | 10 tracks per album, no covers | 115.21 ms | 37.48 ms | 3.07x |
| 10,000 | One album, older cover | 137.86 ms | 39.45 ms | 3.49x |

These are individual short benchmark runs against synthetic libraries, with fixture creation excluded from timing. They measure the store query and decoding, rather than HTTP latency, network time or client rendering. Absolute timings depend on hardware, filesystem cache and library distribution; the benchmarks also include one-track albums to exercise many independent index lookups. Go allocation counts are broadly unchanged because both queries return the same album objects, and `-benchmem` does not measure all SQLite temporary storage.
