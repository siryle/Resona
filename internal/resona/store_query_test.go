package resona

import (
	"fmt"
	"net/url"
	"reflect"
	"sort"
	"strings"
	"testing"
	"time"
)

func TestAlbumQueryPreservesSummaries(t *testing.T) {
	store, err := OpenStore(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer store.Close()
	if err := store.update(func(st *libraryState) error {
		st.Cloud.Items = map[string]CloudItem{}
		for i := range 120 {
			id := fmt.Sprintf("%03d", i)
			track := DiskTrack{Track: Track{ID: id, Title: "Song " + id, Artist: fmt.Sprint(i % 4),
				AlbumArtist: "Artist", Album: fmt.Sprint(i % 8), Year: fmt.Sprint(2000 + i),
				Duration: float64(i), Disc: i % 3, Number: 120 - i, Favorite: i%3 == 0,
				AddedAt: time.Date(2026, 1, 1, 0, 0, i%5, 0, time.UTC)}}
			// Some albums have no covers; others have several older covers to choose from.
			if i%8 != 0 && i%5 == 0 {
				track.Artwork = "/artwork/" + id
			}
			if i/8%2 == 0 {
				track.Remote = &RemoteFile{Account: "42", FileID: id, SHA1: strings.Repeat("a", 40)}
				st.Cloud.Items[id] = CloudItem{State: "ready"}
			}
			st.Tracks[id] = track
		}
		st.Tracks["hidden"] = DiskTrack{Track: Track{ID: "hidden", Album: "Hidden", Artwork: "/hidden"}, Remote: &RemoteFile{}}
		st.Cloud.Items["hidden"] = CloudItem{State: "skipped"}
		return nil
	}); err != nil {
		t.Fatal(err)
	}

	for _, rawQuery := range []string{"", "library=local", "library=cloud", "library=all", "library=missing",
		"favorite=true", "library=cloud&favorite=true", "search=Song+01", "artist=2", "artist=Artist",
		"library=cloud&artist=2&favorite=true&search=Song",
		"album=" + albumID(publicTrack(store.state.Tracks["010"]))} {
		t.Run(rawQuery, func(t *testing.T) {
			query, _ := url.ParseQuery(rawQuery)
			// Build the expected summaries in API track order, independently of SQL aggregation.
			tracks, _, _, _, err := store.queryTracks(t.Context(), url.Values{
				"library": {query.Get("library")}, "favorite": {query.Get("favorite")},
				"search": {query.Get("search")}, "artist": {query.Get("artist")}, "limit": {"500"},
			})
			if err != nil {
				t.Fatal(err)
			}
			byID := map[string]Album{}
			latest := map[string]time.Time{}
			for _, track := range tracks {
				id := albumID(track)
				if query.Get("album") != "" && query.Get("album") != id {
					continue
				}
				album := byID[id]
				if album.Tracks == 0 {
					album = Album{ID: id, Title: track.Album, Artist: track.AlbumArtist, Year: track.Year}
					latest[id] = track.AddedAt
				}
				album.Tracks++
				album.Duration += track.Duration
				if album.Artwork == "" {
					album.Artwork = track.Artwork
				}
				byID[id] = album
			}
			want := []Album{}
			for _, album := range byID {
				want = append(want, album)
			}
			sort.Slice(want, func(i, j int) bool {
				if latest[want[i].ID].Equal(latest[want[j].ID]) {
					return want[i].ID < want[j].ID
				}
				return latest[want[i].ID].After(latest[want[j].ID])
			})
			got, err := store.queryAlbums(t.Context(), query)
			if err != nil {
				t.Fatal(err)
			}
			if !reflect.DeepEqual(got, want) {
				t.Fatalf("album summaries changed\ngot:  %+v\nwant: %+v", got, want)
			}
		})
	}
}
