package resona

import (
	"context"
	"database/sql"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/url"
	"strings"
	"time"
)

func (s *Store) findTrack(query string, args ...any) (Track, bool, error) {
	var data []byte
	if err := s.db.QueryRow(query, args...).Scan(&data); err != nil {
		if errors.Is(err, sql.ErrNoRows) {
			return Track{}, false, nil
		}
		return Track{}, false, err
	}
	var disk DiskTrack
	if err := json.Unmarshal(data, &disk); err != nil {
		return Track{}, false, err
	}
	t := disk.Track
	t.Path = disk.File
	return t, true, nil
}

func trackFilter(query url.Values) (string, []any) {
	where, args := "visible=1", []any{}
	if library := query.Get("library"); library != "" && library != "all" {
		where += " AND library=?"
		args = append(args, library)
	}
	if search := strings.ToLower(strings.TrimSpace(query.Get("search"))); search != "" {
		// Preserve Unicode substring matching, including one-character Chinese searches.
		where += " AND instr(search,?)>0"
		args = append(args, search)
	}
	if query.Get("favorite") == "true" {
		where += " AND favorite=1"
	}
	if album := query.Get("album"); album != "" {
		where += " AND album_id=?"
		args = append(args, album)
	}
	if artist := query.Get("artist"); artist != "" {
		where += " AND (artist=? OR album_artist=?)"
		args = append(args, artist, artist)
	}
	return where, args
}

// The cursor carries every sort key so deleting the last row of a page
// cannot move the starting point of the next page.
type trackCursor struct {
	AddedAt      time.Time
	ID           string
	Disc, Number int
}

var errInvalidCursor = errors.New("无效的歌曲分页游标")

func nextTrackCursor(t Track) string {
	data, _ := json.Marshal(trackCursor{t.AddedAt, t.ID, t.Disc, t.Number})
	return base64.RawURLEncoding.EncodeToString(data)
}

func (s *Store) queryTracks(ctx context.Context, query url.Values) ([]Track, int, int, int, error) {
	where, args := trackFilter(query)
	offset := parsePositive(query.Get("offset"), 0)
	limit := min(parsePositive(query.Get("limit"), 100), 500)
	tx, err := s.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, 0, 0, 0, err
	}
	defer tx.Rollback()
	var total int
	if err := tx.QueryRowContext(ctx, "SELECT count(*) FROM tracks WHERE "+where, args...).Scan(&total); err != nil {
		return nil, 0, 0, 0, err
	}
	offset = min(offset, total)
	order := "added_at DESC,id"
	if query.Get("album") != "" {
		order = "disc,number," + order
	}
	fetch := limit
	if query.Has("cursor") {
		offset, fetch = 0, limit+1
		if value := query.Get("cursor"); value != "" {
			var cursor trackCursor
			raw, err := base64.RawURLEncoding.DecodeString(value)
			if err != nil || json.Unmarshal(raw, &cursor) != nil || cursor.ID == "" {
				return nil, 0, 0, 0, errInvalidCursor
			}
			after := "(added_at < ? OR (added_at = ? AND id > ?))"
			if query.Get("album") != "" {
				after = "((disc,number) > (?,?) OR ((disc,number) = (?,?) AND " + after + "))"
				args = append(args, cursor.Disc, cursor.Number, cursor.Disc, cursor.Number)
			}
			stamp := cursor.AddedAt.UTC().Format(trackTimeFormat)
			where += " AND " + after
			args = append(args, stamp, stamp, cursor.ID)
		}
	}
	rows, err := tx.QueryContext(ctx, "SELECT data FROM tracks WHERE "+where+" ORDER BY "+order+" LIMIT ? OFFSET ?",
		append(args, fetch, offset)...)
	if err != nil {
		return nil, 0, 0, 0, err
	}
	defer rows.Close()
	out := []Track{}
	for rows.Next() {
		var data []byte
		if err := rows.Scan(&data); err != nil {
			return nil, 0, 0, 0, err
		}
		var disk DiskTrack
		if err := json.Unmarshal(data, &disk); err != nil {
			return nil, 0, 0, 0, err
		}
		out = append(out, disk.Track)
	}
	return out, total, offset, limit, rows.Err()
}

func (s *Store) queryAlbums(ctx context.Context, query url.Values) ([]Album, error) {
	where, args := trackFilter(query)
	// Pin per-album lookups to the album index; a library scan for each album is quadratic.
	rows, err := s.db.QueryContext(ctx, `WITH filtered AS NOT MATERIALIZED (
 SELECT album_id,added_at,id,data FROM tracks INDEXED BY tracks_album WHERE `+where+`)
 SELECT album_id,
 (SELECT data FROM filtered WHERE album_id=summary.album_id ORDER BY added_at DESC,id LIMIT 1),
 tracks,duration,
 (SELECT json_extract(data,'$.artwork') FROM filtered WHERE album_id=summary.album_id
 AND coalesce(json_extract(data,'$.artwork'),'')<>'' ORDER BY added_at DESC,id LIMIT 1)
 FROM (SELECT album_id,count(*) AS tracks,sum(duration) AS duration,max(added_at) AS latest
 FROM tracks WHERE `+where+` GROUP BY album_id) AS summary ORDER BY latest DESC,album_id`, append(args, args...)...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Album{}
	for rows.Next() {
		var album Album
		var data []byte
		var cover sql.NullString
		if err := rows.Scan(&album.ID, &data, &album.Tracks, &album.Duration, &cover); err != nil {
			return nil, err
		}
		var disk DiskTrack
		if err := json.Unmarshal(data, &disk); err != nil {
			return nil, err
		}
		t := disk.Track
		album.Title, album.Artist, album.Year, album.Artwork = t.Album, t.AlbumArtist, t.Year, cover.String
		out = append(out, album)
	}
	return out, rows.Err()
}

type artistSummary struct {
	Name    string `json:"name"`
	Tracks  int    `json:"tracks"`
	Artwork string `json:"artwork,omitempty"`
}

func (s *Store) queryArtists(ctx context.Context, query url.Values) ([]artistSummary, error) {
	where, args := trackFilter(query)
	rows, err := s.db.QueryContext(ctx, "SELECT artist,count(*) FROM tracks WHERE "+where+" GROUP BY artist ORDER BY artist", args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []artistSummary{}
	for rows.Next() {
		var artist artistSummary
		if err := rows.Scan(&artist.Name, &artist.Tracks); err != nil {
			return nil, err
		}
		out = append(out, artist)
	}
	return out, rows.Err()
}

func (s *Store) queryCloudItems(ctx context.Context, account string, query url.Values) ([]CloudItem, map[string]int, int, int, int, error) {
	tx, err := s.db.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	if err != nil {
		return nil, nil, 0, 0, 0, err
	}
	defer tx.Rollback()
	counts := map[string]int{}
	rows, err := tx.QueryContext(ctx, "SELECT state,count(*) FROM cloud_items WHERE account=? GROUP BY state", account)
	if err != nil {
		return nil, nil, 0, 0, 0, err
	}
	total := 0
	for rows.Next() {
		var state string
		var count int
		if err := rows.Scan(&state, &count); err != nil {
			rows.Close()
			return nil, nil, 0, 0, 0, err
		}
		counts[state] = count
		total += count
	}
	if err := rows.Err(); err != nil {
		rows.Close()
		return nil, nil, 0, 0, 0, err
	}
	if err := rows.Close(); err != nil {
		return nil, nil, 0, 0, 0, err
	}
	where, args := "account=?", []any{account}
	if state := query.Get("state"); state != "" {
		where += " AND state=?"
		args = append(args, state)
		total = counts[state]
	}
	offset := min(parsePositive(query.Get("offset"), 0), total)
	limit := min(parsePositive(query.Get("limit"), 100), 500)
	rows, err = tx.QueryContext(ctx, `SELECT cloud_items.data,probe_queue.track_id IS NOT NULL
FROM cloud_items LEFT JOIN probe_queue ON cloud_items.id=probe_queue.track_id
WHERE `+where+" ORDER BY path,id LIMIT ? OFFSET ?", append(args, limit, offset)...)
	if err != nil {
		return nil, nil, 0, 0, 0, err
	}
	defer rows.Close()
	items := []CloudItem{}
	for rows.Next() {
		var data []byte
		var queued bool
		if err := rows.Scan(&data, &queued); err != nil {
			return nil, nil, 0, 0, 0, err
		}
		var item CloudItem
		if err := json.Unmarshal(data, &item); err != nil {
			return nil, nil, 0, 0, 0, err
		}
		item.Queued = queued
		items = append(items, item)
	}
	return items, counts, total, offset, limit, rows.Err()
}
