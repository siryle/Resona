package resona

import (
	"fmt"
	"net/url"
	"testing"
	"time"
)

func BenchmarkAlbumQuery(b *testing.B) {
	for _, count := range []int{1000, 10000} {
		for _, scenario := range []struct {
			name           string
			tracksPerAlbum int
			artwork        bool
		}{{"albums", 10, true}, {"no_artwork", 10, false}, {"single_album", count, true}, {"one_track_albums", 1, true}} {
			b.Run(fmt.Sprintf("%d/%s", count, scenario.name), func(b *testing.B) {
				store, err := OpenStore(b.TempDir())
				if err != nil {
					b.Fatal(err)
				}
				defer store.Close()
				if err := store.update(func(st *libraryState) error {
					for i := range count {
						id := fmt.Sprint(i)
						track := Track{ID: id, Title: "Song " + id, Artist: "Artist", AlbumArtist: "Artist",
							Album: fmt.Sprint(i / scenario.tracksPerAlbum), Duration: 180, Number: i % 10,
							AddedAt: time.Date(2026, 1, 1, 0, 0, i%60, 0, time.UTC)}
						if scenario.artwork && i%scenario.tracksPerAlbum == 0 {
							track.Artwork = "/api/v1/tracks/" + id + "/artwork"
						}
						st.Tracks[id] = DiskTrack{Track: track}
					}
					return nil
				}); err != nil {
					b.Fatal(err)
				}
				query := url.Values{"library": {"local"}}
				b.ReportAllocs()
				b.ResetTimer()
				for range b.N {
					albums, err := store.queryAlbums(b.Context(), query)
					if err != nil {
						b.Fatal(err)
					}
					if len(albums) != count/scenario.tracksPerAlbum {
						b.Fatalf("unexpected album count: %d", len(albums))
					}
				}
			})
		}
	}
}
