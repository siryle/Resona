package resona

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode/utf8"
)

func TestMoveManifestRejectsConcurrentChanges(t *testing.T) {
	for _, change := range []string{"add", "replace", "modify", "late-add"} {
		t.Run(change, func(t *testing.T) {
			dir := t.TempDir()
			root, err := os.OpenRoot(dir)
			if err != nil {
				t.Fatal(err)
			}
			defer root.Close()
			if err := root.Mkdir("source", 0750); err != nil {
				t.Fatal(err)
			}
			write := func(name, data string) {
				t.Helper()
				if err := root.WriteFile(name, []byte(data), 0600); err != nil {
					t.Fatal(err)
				}
			}
			write("source/song", "original")
			var copied copyManifest
			if err := copied.copy(t.Context(), root, "source", root, "dest", "."); err != nil {
				t.Fatal(err)
			}
			if err := root.Rename("source", "hidden"); err != nil {
				t.Fatal(err)
			}
			if err := copied.verify(root, "hidden"); err != nil {
				t.Fatal(err)
			}
			switch change {
			case "add":
				write("hidden/new", "new")
			case "replace":
				write("other", "replaced")
				if err := root.Rename("other", "hidden/song"); err != nil {
					t.Fatal(err)
				}
			case "modify":
				write("hidden/song", "changed")
			case "late-add":
				write("hidden/new", "new")
				if err := copied.remove(root, "hidden"); err == nil {
					t.Fatal("removed an unknown entry")
				}
				if data, err := root.ReadFile("hidden/new"); err != nil || string(data) != "new" {
					t.Fatal("lost new upload", err)
				}
				return
			}
			if err := copied.verify(root, "hidden"); err == nil {
				t.Fatal("accepted changed source")
			}
		})
	}
}

func TestTrackMovePreservesReplacedFiles(t *testing.T) {
	s := testServer(t)
	track := addTestTrack(t, s)
	track.Title = "Retitled"
	move, err := s.scanner.stageTrackMove(t.Context(), track.Path, track)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(track.Path); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(track.Path, []byte("new upload"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := move.finish(t.Context()); !errors.Is(err, errTrackChanged) {
		t.Fatal(err)
	}
	if got := string(mustReadFile(t, track.Path)); got != "new upload" {
		t.Fatal(got)
	}
	move.rollback()
	if _, err := os.Stat(move.destination); !os.IsNotExist(err) {
		t.Fatal("staged file remains", err)
	}
	if _, err := s.scanner.cacheEmbeddedLyrics(t.Context(), track); !errors.Is(err, errTrackChanged) {
		t.Fatal(err)
	}
	if s.store.state.Tracks[track.ID].EmbeddedChecked {
		t.Fatal("cached lyrics from a different recording")
	}
	body, _ := json.Marshal(metadataOf(track))
	if w := request(s.Handler(), "PUT", "/api/v1/tracks/"+track.ID+"/metadata", string(body), loginToken(t, s)); w.Code != 409 {
		t.Fatal(w.Code, w.Body.String())
	}
}

func TestRescrapeRollsBackStagedFilesAndRescanReplacesOldID(t *testing.T) {
	for _, tool := range []string{"ffmpeg", "ffprobe"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skip("requires " + tool)
		}
	}
	s := testServer(t)
	track := taggedAudioFixture(t, s, "mp3", "", false)
	sidecar := strings.TrimSuffix(track.Path, ".mp3") + ".lrc"
	if err := os.WriteFile(sidecar, []byte("original"), 0600); err != nil {
		t.Fatal(err)
	}
	index := s.store.path
	s.store.path = filepath.Join(s.config.DataDir, "missing", "index.sqlite")
	s.scanner.run(t.Context(), Job{ID: "rollback", Rescrape: true})
	s.store.path = index
	for _, path := range []string{track.Path, sidecar} {
		if _, err := os.Stat(path); err != nil {
			t.Fatal(err)
		}
		dest := filepath.Join(s.config.LibraryDir, "Artist", "Album", filepath.Base(path))
		if _, err := os.Stat(dest); !os.IsNotExist(err) {
			t.Fatal("staged file retained", dest, err)
		}
	}
	cmd := exec.Command("ffmpeg", "-v", "error", "-y", "-f", "lavfi", "-i", "sine=frequency=880:duration=0.3", "-metadata", "title=Replacement", track.Path)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatal(err, string(out))
	}
	if _, err := s.scanner.StartLibrary(t.Context()); err != nil {
		t.Fatal(err)
	}
	s.scanner.Wait()
	tracks := s.store.Tracks()
	if len(tracks) != 1 || tracks[0].Title != "Replacement" || tracks[0].ID == track.ID {
		t.Fatal(tracks, s.store.Jobs())
	}
}

func TestScanRemovesStaleIDsAtSamePath(t *testing.T) {
	s := testServer(t)
	current := addTestTrack(t, s)
	if err := s.store.update(func(st *libraryState) error {
		d := st.Tracks[current.ID]
		d.PreviousIDs = []string{"import"}
		st.Tracks[current.ID] = d
		st.Tracks["stale"] = DiskTrack{Track: Track{ID: "stale"}, File: current.Path}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	if _, err := s.scanner.StartLibrary(t.Context()); err != nil {
		t.Fatal(err)
	}
	s.scanner.Wait()
	if _, ok := s.store.Track("stale"); ok {
		t.Fatal("old song still points at replacement")
	}
	if got, ok, err := s.store.importedTrack("import"); err != nil || !ok || !got.Favorite || got.ID != current.ID {
		t.Fatal(got, err)
	}
}

func TestTrackCursorSurvivesInsertDeleteAndTies(t *testing.T) {
	for _, albumOrder := range []bool{false, true} {
		t.Run(fmt.Sprint(albumOrder), func(t *testing.T) {
			s := testServer(t)
			token := loginToken(t, s)
			track := Track{Title: "Test", Album: "Album", Artist: "Artist", AddedAt: time.Unix(1000, 0).UTC(), Disc: 1, Number: 1}
			if err := s.store.update(func(st *libraryState) error {
				for i, id := range []string{"a", "b", "c", "d", "e"} {
					song := track
					song.ID = id
					if i == 3 {
						song.Number = 2
					}
					if i == 4 {
						song.Disc = 2
					}
					st.Tracks[id] = DiskTrack{Track: song, File: filepath.Join(s.config.LibraryDir, id+".mp3")}
				}
				return nil
			}); err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(s.config.LibraryDir, "a.lrc"), []byte("line"), 0600); err != nil {
				t.Fatal(err)
			}
			path := "/api/v1/tracks?include_lrc=false&limit=2&cursor="
			if albumOrder {
				path = "/api/v1/tracks?album=" + albumID(track) + "&limit=2&include_lrc=false&cursor="
			}
			read := func(cursor string) (string, string) {
				t.Helper()
				w := request(s.Handler(), "GET", path+cursor, "", token)
				var page struct {
					Items []Track
					Next  string `json:"next_cursor"`
				}
				if err := json.Unmarshal(w.Body.Bytes(), &page); err != nil || w.Code != 200 {
					t.Fatal(err, w.Code, w.Body.String())
				}
				var ids string
				for _, item := range page.Items {
					if item.HasLRCLyrics {
						t.Fatal("unrequested sidecar lookup")
					}
					ids += item.ID
				}
				return ids, page.Next
			}
			ids, cursor := read("")
			if ids != "ab" || cursor == "" {
				t.Fatal(ids, cursor)
			}
			if err := s.store.update(func(st *libraryState) error {
				delete(st.Tracks, "b")
				delete(st.Tracks, "a")
				track.ID = "new"
				track.AddedAt = track.AddedAt.Add(time.Hour)
				st.Tracks[track.ID] = DiskTrack{Track: track}
				return nil
			}); err != nil {
				t.Fatal(err)
			}
			ids, cursor = read(cursor)
			if ids != "cd" || cursor == "" {
				t.Fatal(ids, cursor)
			}
			if ids, cursor = read(cursor); ids != "e" || cursor != "" {
				t.Fatal(ids, cursor)
			}
			if w := request(s.Handler(), "GET", path+"!", "", token); w.Code != 400 {
				t.Fatal(w.Code)
			}
		})
	}
}

func TestSafeComponentUTF8Boundary(t *testing.T) {
	for _, n := range []int{116, 117, 118, 119, 120} {
		input := strings.Repeat("a", n) + "音" + strings.Repeat("乐", 10000)
		got := safeComponent(input)
		if !utf8.ValidString(got) || len(got) > 120 || len(got) < 118 || !strings.HasPrefix(input, got) {
			t.Fatal(got)
		}
	}
}
