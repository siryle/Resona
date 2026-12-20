package resona

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"os"
	"path/filepath"
	"strings"
)

type trackMove struct {
	source, destination      string
	original, target, lyrics os.FileInfo
	digest                   string
	created                  []copiedEntry
}

func checkFileVersion(path string, original os.FileInfo) error {
	info, err := os.Lstat(path)
	if err != nil || original == nil || !sameFileVersion(original, info) {
		return errTrackChanged
	}
	return nil
}

func verifyAudio(ctx context.Context, path, id string, original os.FileInfo) error {
	digest, _, err := hashFile(ctx, path)
	if err != nil {
		return err
	}
	if digest != id {
		return errTrackChanged
	}
	return checkFileVersion(path, original)
}

// Stage complete files before publishing their new paths in the index.
func (s *Scanner) stageTrackMove(ctx context.Context, source string, t Track) (trackMove, error) {
	move := trackMove{source: source, destination: source}
	root := s.config.LibraryDir
	if t.Library == "cloud" {
		root = filepath.Join(s.config.DataDir, "cloud115", "strm")
	}
	real, err := filepath.EvalSymlinks(source)
	info, statErr := os.Lstat(source)
	if err != nil || statErr != nil || !within(root, real) || !info.Mode().IsRegular() {
		return move, errors.New("source is unavailable or outside its library")
	}
	move.original, move.digest = info, t.ID
	if t.Library == "cloud" {
		// STRM IDs describe the remote file, not the bytes of its local pointer.
		if info.Size() > 8192 {
			return move, errTrackChanged
		}
		data, err := os.ReadFile(source)
		if err != nil || !strings.HasSuffix(strings.TrimSpace(string(data)), "/api/v1/tracks/"+t.ID+"/stream") {
			return move, errTrackChanged
		}
		sum := sha256.Sum256(data)
		move.digest = hex.EncodeToString(sum[:])
	} else if err := verifyAudio(ctx, source, t.ID, info); err != nil {
		return move, err
	}
	artist := t.AlbumArtist
	if artist == "" {
		artist = t.Artist
	}
	dir := filepath.Join(root, safeComponent(artist), safeComponent(t.Album))
	if t.Library == "cloud" {
		dir = filepath.Join(dir, t.ID)
		t.Format = "strm"
	}
	dir, err = musicDirectory(root, dir)
	if err != nil {
		return move, err
	}
	if filepath.Join(dir, safeComponent(t.Title+"-"+t.Artist)+"."+t.Format) == source {
		return move, musicPermissions(root, source)
	}
	destination, exists, err := s.trackDestination(ctx, dir, t)
	if err != nil {
		return move, err
	}
	if exists {
		target, err := os.Stat(destination)
		if err == nil && os.SameFile(info, target) {
			return move, musicPermissions(root, source)
		}
	} else {
		if err := os.Link(source, destination); err != nil {
			return move, err
		}
		move.created = append(move.created, copiedEntry{destination, info})
	}
	move.destination = destination
	move.target, err = os.Lstat(destination)
	if err != nil || (!exists && !os.SameFile(info, move.target)) {
		move.rollback()
		return trackMove{}, errTrackChanged
	}
	if err := os.Chmod(destination, 0777); err != nil {
		move.rollback()
		return trackMove{}, err
	}
	move.lyrics, _ = os.Lstat(strings.TrimSuffix(source, filepath.Ext(source)) + ".lrc")
	if err := s.copyLyrics(source, destination, root, &move); err != nil {
		move.rollback()
		return trackMove{}, err
	}
	return move, nil
}

func (m trackMove) rollback() {
	for _, entry := range m.created {
		if checkFileVersion(entry.rel, entry.info) == nil {
			_ = os.Remove(entry.rel)
		}
	}
}

func (m trackMove) finish(ctx context.Context) error {
	if m.source == m.destination {
		return nil
	}
	if err := verifyAudio(ctx, m.source, m.digest, m.original); err != nil {
		return err
	}
	if err := checkFileVersion(m.destination, m.target); err != nil {
		return err
	}
	if !os.SameFile(m.original, m.target) {
		if err := verifyAudio(ctx, m.destination, m.digest, m.target); err != nil {
			return err
		}
	}
	if err := checkFileVersion(m.source, m.original); err != nil {
		return err
	}
	if err := os.Remove(m.source); err != nil {
		return err
	}
	if m.lyrics == nil {
		return nil
	}
	if err := checkFileVersion(strings.TrimSuffix(m.source, filepath.Ext(m.source))+".lrc", m.lyrics); err != nil {
		return err
	}
	return removeUnusedLyrics(m.source, m.destination)
}
