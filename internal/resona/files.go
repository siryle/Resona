package resona

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path/filepath"
	"sort"
	"strings"
	"syscall"
	"time"
)

type managedRoot struct {
	ID, Name, Path string
}

func (s *Server) managedRoots() []managedRoot {
	return []managedRoot{{"filesystem", "服务器文件系统", "/"}, {"library", "音乐库", s.config.LibraryDir},
		{"inbox", "导入目录", s.config.InboxDir}, {"plugins", "插件收件目录", s.store.pluginInbox(s.config)},
		{"strm", "STRM 目录", filepath.Join(s.config.DataDir, "cloud115", "strm")}}
}

func (s *Server) fileRoot(id string) (*os.Root, string, error) {
	for _, item := range s.managedRoots() {
		if item.ID == id {
			if id == "plugins" || id == "strm" {
				if _, err := musicDirectory(item.Path, item.Path); err != nil {
					return nil, "", err
				}
			}
			root, err := os.OpenRoot("/")
			return root, "/", err
		}
	}
	return nil, "", errors.New("未知的管理目录")
}

func managedPath(value string) (string, error) {
	if strings.ContainsRune(value, 0) {
		return "", errors.New("文件路径包含无效字符")
	}
	return strings.TrimPrefix(filepath.Clean("/"+value), "/"), nil
}

func (s *Server) managedLocation(id, value string) (string, error) {
	for _, item := range s.managedRoots() {
		if item.ID != id {
			continue
		}
		if !filepath.IsAbs(value) {
			value = filepath.Join(item.Path, value)
		}
		path, err := managedPath(value)
		if err != nil {
			return "", err
		}
		// Resolve parent links for normal Unix filesystem navigation; the final link remains an entry.
		parent, err := filepath.EvalSymlinks(filepath.Dir("/" + path))
		if err != nil {
			return "", err
		}
		return managedPath(filepath.Join(parent, filepath.Base(path)))
	}
	return "", errors.New("未知的管理目录")
}

func checkManagedPath(root *os.Root, path string) (fs.FileInfo, error) {
	if path == "" {
		path = "."
	}
	info, err := root.Lstat(path)
	if err != nil {
		return nil, err
	}
	if !info.IsDir() && !info.Mode().IsRegular() && info.Mode()&os.ModeSymlink == 0 {
		return nil, errors.New("不支持操作设备、套接字或其他特殊文件")
	}
	return info, nil
}

type fileEntry struct {
	Name     string    `json:"name"`
	Path     string    `json:"path"`
	Type     string    `json:"type"`
	Size     int64     `json:"size"`
	Modified time.Time `json:"modified"`
	Blocked  bool      `json:"blocked"`
}

func (s *Server) files(w http.ResponseWriter, r *http.Request) {
	root, _, err := s.fileRoot(r.URL.Query().Get("root"))
	if err != nil {
		apiError(w, 400, "管理目录不可用")
		return
	}
	defer root.Close()
	path, err := s.managedLocation(r.URL.Query().Get("root"), r.URL.Query().Get("path"))
	if err == nil {
		real, resolveErr := filepath.EvalSymlinks("/" + path)
		err = resolveErr
		if err == nil {
			path, _ = managedPath(real)
		}
	}
	if err != nil {
		apiError(w, 400, err.Error())
		return
	}
	info, err := checkManagedPath(root, path)
	if err != nil || !info.IsDir() {
		apiError(w, 404, "目录不存在或无法访问")
		return
	}
	if path == "" {
		path = "."
	}
	dir, err := root.Open(path)
	if err != nil {
		apiError(w, 403, "无法读取目录")
		return
	}
	defer dir.Close()
	const maxFileList = 5000
	var entries []fs.DirEntry
	truncated := false
	for {
		batch, readErr := dir.ReadDir(256)
		if len(entries)+len(batch) > maxFileList {
			entries = append(entries, batch[:maxFileList-len(entries)]...)
			truncated = true
			break
		}
		entries = append(entries, batch...)
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			apiError(w, 500, "读取目录失败")
			return
		}
		if len(batch) == 0 {
			break
		}
	}
	items := []fileEntry{}
	for _, entry := range entries {
		info, err := entry.Info()
		if err != nil {
			continue
		}
		kind := strings.TrimPrefix(strings.ToUpper(filepath.Ext(entry.Name())), ".")
		blocked := !info.IsDir() && !info.Mode().IsRegular() && info.Mode()&os.ModeSymlink == 0
		if info.Mode()&os.ModeSymlink != 0 {
			if followed, err := os.Stat(filepath.Join("/", path, entry.Name())); err == nil && followed.IsDir() {
				info = followed
			} else {
				kind = "符号链接"
			}
		}
		if info.IsDir() {
			kind = "文件夹"
		} else if blocked {
			kind = "链接或特殊文件"
		} else if kind == "" {
			kind = "文件"
		}
		items = append(items, fileEntry{entry.Name(), filepath.ToSlash(filepath.Join("/", path, entry.Name())), kind, info.Size(), info.ModTime(), blocked})
	}
	sort.Slice(items, func(i, j int) bool {
		if (items[i].Type == "文件夹") != (items[j].Type == "文件夹") {
			return items[i].Type == "文件夹"
		}
		return items[i].Name < items[j].Name
	})
	jsonResponse(w, 200, map[string]any{"items": items, "path": filepath.ToSlash(filepath.Join("/", path)), "truncated": truncated})
}

type fileOperation struct {
	Action     string   `json:"action"`
	Root       string   `json:"root"`
	Paths      []string `json:"paths"`
	TargetRoot string   `json:"target_root"`
	Target     string   `json:"target"`
}

type pendingFileOperation struct {
	Action, Root, Path, TargetRoot, Destination, Hidden string
	CopyStage                                           string `json:",omitempty"`
	Tracks                                              map[string]DiskTrack
	CloudItems                                          map[string]CloudItem
	ProbeQueue                                          []string
}

func (s *Server) fileJournal() string { return filepath.Join(s.config.DataDir, "file-operation.json") }

// An interrupted mutation is rolled back before serving the library again.
func (s *Server) recoverFileOperation() error {
	data, err := os.ReadFile(s.fileJournal())
	if errors.Is(err, os.ErrNotExist) {
		return nil
	}
	if err != nil {
		return err
	}
	var pending pendingFileOperation
	if err := json.Unmarshal(data, &pending); err != nil {
		return fmt.Errorf("read file operation recovery: %w", err)
	}
	source, _, err := s.fileRoot(pending.Root)
	if err != nil {
		return err
	}
	defer source.Close()
	next := pending.Hidden
	_, originalErr := source.Lstat(pending.Path)
	_, stagedErr := source.Lstat(next)
	if originalErr == nil && stagedErr == nil {
		return errors.New("file operation recovery conflict; both original and staged entries exist")
	}
	if errors.Is(originalErr, os.ErrNotExist) && stagedErr == nil {
		if err := source.Rename(next, pending.Path); err != nil {
			return err
		}
	} else if originalErr != nil {
		return errors.New("file operation recovery: original entry unavailable")
	}
	publishDone := true
	if pending.CopyStage != "" {
		target, _, err := s.fileRoot(pending.TargetRoot)
		if err != nil {
			return err
		}
		_, stageErr := target.Lstat(pending.CopyStage)
		publishDone = errors.Is(stageErr, os.ErrNotExist)
		err = target.RemoveAll(pending.CopyStage)
		target.Close()
		if err != nil {
			return err
		}
	}
	if pending.Action != "delete" && pending.Destination != "" && pending.Hidden != pending.Destination && publishDone {
		target, _, err := s.fileRoot(pending.TargetRoot)
		if err != nil {
			return err
		}
		err = target.RemoveAll(pending.Destination)
		target.Close()
		if err != nil {
			return err
		}
	}
	if err := s.store.update(func(st *libraryState) error {
		for id, disk := range pending.Tracks {
			st.Tracks[id] = disk
		}
		for id, item := range pending.CloudItems {
			st.Cloud.Items[id] = item
		}
		queued := make(map[string]bool)
		var queue []string
		for _, id := range append(pending.ProbeQueue, st.Cloud.ProbeQueue...) {
			if _, ok := st.Cloud.Items[id]; ok && !queued[id] {
				queued[id] = true
				queue = append(queue, id)
			}
		}
		st.Cloud.ProbeQueue = queue
		return nil
	}); err != nil {
		return err
	}
	s.logger.Warn("已恢复服务中断前未完成的文件操作", "action", pending.Action)
	return os.Remove(s.fileJournal())
}

func (s *Server) operateFiles(w http.ResponseWriter, r *http.Request) {
	var body fileOperation
	if !decodeLimitedBody(w, r, &body, 512<<10) {
		return
	}
	if (body.Action != "copy" && body.Action != "move" && body.Action != "rename" && body.Action != "delete") || len(body.Paths) == 0 || len(body.Paths) > 100 ||
		(body.Action == "rename" && len(body.Paths) != 1) {
		apiError(w, 400, "请选择 1 到 100 项及有效的操作")
		return
	}
	s.scanner.mu.Lock()
	if s.scanner.active || s.scanner.editing {
		s.scanner.mu.Unlock()
		apiError(w, 409, errLibraryBusy.Error())
		return
	}
	s.scanner.editing = true
	s.scanner.mu.Unlock()
	defer func() { s.scanner.mu.Lock(); s.scanner.editing = false; s.scanner.mu.Unlock() }()
	if _, err := os.Stat(s.fileJournal()); err == nil {
		apiError(w, 409, "上次文件操作尚未恢复，请重启服务完成恢复后重试")
		return
	} else if !errors.Is(err, os.ErrNotExist) {
		apiError(w, 500, "无法读取文件恢复状态")
		return
	}
	source, sourceDir, err := s.fileRoot(body.Root)
	if err != nil {
		apiError(w, 400, "来源目录不可用")
		return
	}
	defer source.Close()
	var target *os.Root
	var targetDir, targetPath string
	if body.Action != "delete" {
		if body.TargetRoot == "" {
			body.TargetRoot = body.Root
		}
		target, targetDir, err = s.fileRoot(body.TargetRoot)
		if err != nil {
			apiError(w, 400, "目标目录不可用")
			return
		}
		defer target.Close()
		targetPath, err = s.managedLocation(body.TargetRoot, body.Target)
		parent := targetPath
		if body.Action != "rename" && err == nil {
			real, resolveErr := filepath.EvalSymlinks("/" + parent)
			err = resolveErr
			if err == nil {
				targetPath, _ = managedPath(real)
				parent = targetPath
			}
		}
		if parent == "" {
			parent = "."
		}
		if body.Action == "rename" {
			parent = filepath.Dir(targetPath)
		}
		if err == nil {
			info, checkErr := checkManagedPath(target, parent)
			err = checkErr
			if err == nil && !info.IsDir() {
				err = errors.New("目标必须是文件夹")
			}
		}
		if err != nil {
			apiError(w, 400, "目标目录不存在或无法访问")
			return
		}
	}
	paths := make([]string, len(body.Paths))
	for i, value := range body.Paths {
		paths[i], err = s.managedLocation(body.Root, value)
		if err != nil || paths[i] == "." || paths[i] == "" || (body.Action != "copy" && s.isProtectedFilePath(filepath.Join(sourceDir, paths[i]))) {
			apiError(w, 400, "不允许对文件系统根目录或系统保护目录执行批量修改或删除")
			return
		}
		for k := 0; k < i; k++ {
			if within(paths[k], paths[i]) || within(paths[i], paths[k]) {
				apiError(w, 400, "请选择互不包含且不重复的条目")
				return
			}
		}
	}
	completed := 0
	for _, path := range paths {
		dest := targetPath
		if body.Action != "rename" {
			dest = filepath.Join(targetPath, filepath.Base(path))
		}
		if err := s.operateFile(r.Context(), body, source, sourceDir, path, target, targetDir, dest); err != nil {
			s.logger.With("category", "system").Warn("文件操作未完成", "action", body.Action, "file", path, "error", err)
			jsonResponse(w, 409, map[string]any{"error": fmt.Sprintf("已完成 %d 项；%s：%s", completed, filepath.Base(path), err), "completed": completed})
			return
		}
		completed++
		s.logger.Info("文件操作已完成", "action", body.Action, "root", body.Root, "file", path)
	}
	jsonResponse(w, 200, map[string]int{"completed": completed})
}

var errCrossDeviceRename = errors.New("cross-device rename")

func (s *Server) isProtectedFilePath(fullPath string) bool {
	fullPath = filepath.Clean(fullPath)
	resolvedPath := fullPath
	if resolved, err := filepath.EvalSymlinks(fullPath); err == nil {
		resolvedPath = resolved
	}
	pluginInbox := s.store.pluginInbox(s.config)
	strmDir := filepath.Join(s.config.DataDir, "cloud115", "strm")
	protectedRoots := []string{
		s.config.LibraryDir,
		s.config.InboxDir,
		s.config.DataDir,
		pluginInbox,
		strmDir,
	}
	for _, root := range protectedRoots {
		if root == "" {
			continue
		}
		cleanRoot := filepath.Clean(root)
		resolvedRoot := cleanRoot
		if resolved, err := filepath.EvalSymlinks(cleanRoot); err == nil {
			resolvedRoot = resolved
		}
		if within(fullPath, cleanRoot) || within(resolvedPath, resolvedRoot) {
			return true
		}
	}
	if s.config.DataDir != "" {
		cleanData := filepath.Clean(s.config.DataDir)
		resolvedData := cleanData
		if resolved, err := filepath.EvalSymlinks(cleanData); err == nil {
			resolvedData = resolved
		}
		inManagedDataSubdir := false
		for _, allowed := range []string{pluginInbox, strmDir} {
			cleanAllowed := filepath.Clean(allowed)
			resolvedAllowed := cleanAllowed
			if resolved, err := filepath.EvalSymlinks(cleanAllowed); err == nil {
				resolvedAllowed = resolved
			}
			if within(cleanAllowed, fullPath) || within(resolvedAllowed, resolvedPath) {
				inManagedDataSubdir = true
				break
			}
		}
		inData := within(cleanData, fullPath) || within(resolvedData, resolvedPath)
		if inData && !inManagedDataSubdir {
			return true
		}
	}
	return false
}

func (s *Server) operateFile(ctx context.Context, body fileOperation, source *os.Root, sourceDir, path string, target *os.Root, targetDir, dest string) error {
	if !s.cloud.dataMu.TryLock() {
		return errLibraryBusy
	}
	defer s.cloud.dataMu.Unlock()
	err := s.operateFileWithCopyOption(ctx, body, source, sourceDir, path, target, targetDir, dest, false)
	if errors.Is(err, errCrossDeviceRename) {
		return s.operateFileWithCopyOption(ctx, body, source, sourceDir, path, target, targetDir, dest, true)
	}
	return err
}

func (s *Server) operateFileWithCopyOption(ctx context.Context, body fileOperation, source *os.Root, sourceDir, path string, target *os.Root, targetDir, dest string, forceCopy bool) error {
	action := body.Action
	if err := ctx.Err(); err != nil {
		return err
	}
	if _, err := checkManagedPath(source, path); err != nil {
		return err
	}
	from, to := filepath.Join(sourceDir, path), filepath.Join(targetDir, dest)
	if action != "delete" {
		if within(from, to) {
			return errors.New("不能复制或移动到自身及子目录")
		}
		if _, err := target.Lstat(dest); !errors.Is(err, os.ErrNotExist) {
			return errors.New("目标已存在，已保留原文件，请使用其他名称")
		}
	}
	// Try a native rename first. A mount boundary reports EXDEV and retries via copy.
	sameRoot := action != "copy" && sourceDir == targetDir && !forceCopy
	var copied copyManifest
	// Journal the hidden copy before writing any bytes; publish only complete entries.
	hidden := filepath.Join(filepath.Dir(path), ".resona-files-"+randomID(12))
	copyStage := ""
	if action == "copy" || (!sameRoot && (action == "move" || action == "rename")) {
		copyStage = filepath.Join(filepath.Dir(dest), ".resona-copy-"+randomID(12))
		pending := pendingFileOperation{Action: action, Root: "filesystem", Path: path,
			TargetRoot: "filesystem", Hidden: hidden, CopyStage: copyStage}
		if err := atomicJSON(s.fileJournal(), pending); err != nil {
			return err
		}
		if err := copied.copy(ctx, source, path, target, copyStage, "."); err != nil {
			return errors.Join(err, s.recoverFileOperation())
		}
		if err := s.destinationPermissions(filepath.Join(targetDir, copyStage)); err != nil {
			return errors.Join(err, s.recoverFileOperation())
		}
	}
	moved, published := false, false
	err := s.store.updateWithRollback(func(st *libraryState) error {
		next := hidden
		if sameRoot && action != "delete" && action != "copy" {
			next = dest
		}
		if err := ctx.Err(); err != nil {
			return err
		}
		if copyStage != "" {
			if _, err := target.Lstat(dest); !errors.Is(err, os.ErrNotExist) {
				return errors.New("目标已存在，已保留原文件，请使用其他名称")
			}
		}
		pending := pendingFileOperation{Action: action, Root: "filesystem", Path: path,
			TargetRoot: "filesystem", Destination: dest, Hidden: next, CopyStage: copyStage,
			Tracks: map[string]DiskTrack{}, CloudItems: map[string]CloudItem{}}
		for id, disk := range st.Tracks {
			if action != "copy" && within(from, disk.File) {
				pending.Tracks[id] = disk
				if item, ok := st.Cloud.Items[id]; ok {
					pending.CloudItems[id] = item
				}
			}
		}
		if len(pending.CloudItems) > 0 {
			pending.ProbeQueue = append([]string(nil), st.Cloud.ProbeQueue...)
		}
		if err := atomicJSON(s.fileJournal(), pending); err != nil {
			return err
		}
		if copyStage != "" {
			if err := target.Rename(copyStage, dest); err != nil {
				return err
			}
			published = true
		}
		if action == "copy" {
			return nil
		}
		if err := source.Rename(path, next); err != nil {
			if sameRoot && errors.Is(err, syscall.EXDEV) && !forceCopy {
				return errCrossDeviceRename
			}
			return err
		}
		moved = true
		if copyStage != "" {
			if err := copied.verify(source, hidden); err != nil {
				return err
			}
		}
		removed := make(map[string]bool)
		for id, disk := range st.Tracks {
			if !within(from, disk.File) {
				continue
			}
			library := s.config.LibraryDir
			if disk.Remote != nil {
				library = filepath.Join(s.config.DataDir, "cloud115", "strm")
			}
			if action == "delete" || !within(library, to) {
				delete(st.Tracks, id)
				if disk.Remote != nil {
					removed[id] = true
				}
				continue
			}
			relative, err := filepath.Rel(from, disk.File)
			if err != nil {
				return err
			}
			disk.File = filepath.Join(to, relative)
			st.Tracks[id] = disk
		}
		removeCloudTracks(st, removed)
		return nil
	}, func() error {
		var restore error
		if moved {
			next := hidden
			if sameRoot && action != "delete" {
				next = dest
			}
			restore = source.Rename(next, path)
		}
		if published {
			restore = errors.Join(restore, target.RemoveAll(dest))
		}
		if copyStage != "" {
			restore = errors.Join(restore, target.RemoveAll(copyStage))
		}
		if restore == nil {
			if err := os.Remove(s.fileJournal()); err != nil && !errors.Is(err, os.ErrNotExist) {
				return err
			}
		}
		return restore
	})
	if err != nil {
		return err
	}
	if sameRoot && action != "delete" {
		if permErr := s.destinationPermissions(to); permErr != nil {
			s.logger.With("category", "system").Warn("目标权限更新未完全完成", "path", to, "error", permErr)
		}
	}
	if err := os.Remove(s.fileJournal()); err != nil {
		return errors.New("文件操作已保存，但恢复记录未能清理，请检查数据目录权限")
	}
	if action != "copy" && copyStage != "" {
		if err := copied.remove(source, hidden); err != nil {
			return fmt.Errorf("移动已保存，来源有变化或无法清理，请检查 %s: %w", hidden, err)
		}
	} else if action == "delete" {
		if err := source.RemoveAll(hidden); err != nil {
			return errors.New("索引已更新；旧文件清理未完成，请检查目录权限")
		}
	}
	return nil
}

type copiedEntry struct {
	rel  string
	info os.FileInfo
}

type copyManifest []copiedEntry

func sameFileVersion(before, after os.FileInfo) bool {
	return os.SameFile(before, after) && before.Size() == after.Size() && before.ModTime().Equal(after.ModTime())
}

// Verify the detached source before committing the move. Walk in the same
// lexical order as ReadDir so additions and removals are both detected.
func (m copyManifest) verify(root *os.Root, hidden string) error {
	changed := errors.New("复制过程中来源发生变化，已取消移动")
	i := 0
	err := fs.WalkDir(root.FS(), filepath.ToSlash(hidden), func(name string, entry fs.DirEntry, err error) error {
		if err != nil {
			return err
		}
		if i >= len(m) || filepath.FromSlash(name) != filepath.Join(hidden, m[i].rel) {
			return changed
		}
		info, err := entry.Info()
		if err != nil {
			return err
		}
		if !sameFileVersion(m[i].info, info) {
			return changed
		}
		i++
		return nil
	})
	if err == nil && i != len(m) {
		return changed
	}
	return err
}

// Never recursively remove a moved source. An unexpected child must survive.
func (m copyManifest) remove(root *os.Root, hidden string) error {
	for i := len(m) - 1; i >= 0; i-- {
		name := filepath.Join(hidden, m[i].rel)
		info, err := root.Lstat(name)
		if err != nil {
			return err
		}
		before := m[i].info
		if !os.SameFile(before, info) || (!before.IsDir() && !sameFileVersion(before, info)) {
			return errors.New("来源文件已变化")
		}
		if err := root.Remove(name); err != nil {
			return err
		}
	}
	return nil
}

func (m *copyManifest) copy(ctx context.Context, source *os.Root, path string, target *os.Root, dest, rel string) (err error) {
	if len(*m) >= 10000 {
		return errors.New("单次复制超过 10000 个文件，请分批操作")
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	info, err := checkManagedPath(source, path)
	if err != nil {
		return err
	}
	*m = append(*m, copiedEntry{rel, info})
	if info.Mode()&os.ModeSymlink != 0 {
		link, err := source.Readlink(path)
		if err != nil {
			return err
		}
		return target.Symlink(link, dest)
	}
	created := false
	defer func() {
		if err != nil && created {
			_ = target.RemoveAll(dest)
		}
	}()
	if info.IsDir() {
		if err = target.Mkdir(dest, 0750); err != nil {
			return err
		}
		created = true
		entries, readErr := fs.ReadDir(source.FS(), path)
		if readErr != nil {
			return readErr
		}
		for _, entry := range entries {
			if err = m.copy(ctx, source, filepath.Join(path, entry.Name()), target, filepath.Join(dest, entry.Name()), filepath.Join(rel, entry.Name())); err != nil {
				return err
			}
		}
		return nil
	}
	in, err := source.Open(path)
	if err != nil {
		return err
	}
	defer in.Close()
	opened, err := in.Stat()
	if err != nil || !sameFileVersion(info, opened) {
		return errors.New("来源文件已变化")
	}
	out, err := target.OpenFile(dest, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0640)
	if err != nil {
		return err
	}
	created = true
	n, err := io.Copy(out, &contextReader{ctx, in})
	if err == nil && n != info.Size() {
		err = errors.New("来源文件大小已变化")
	}
	if err == nil {
		err = out.Sync()
	}
	return errors.Join(err, out.Close())
}
