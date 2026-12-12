package engine

import (
	"context"
	"encoding/base64"
	"fmt"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"strings"
	"time"

	"kmessage/core/api"
	"kmessage/core/db"
	"kmessage/core/gm"
)

// Files the engine keeps: downloaded attachments in <data>/media, and
// content waiting to be sent in <data>/drafts.

// maxAttachment is the largest file accepted (Google Messages rejects
// larger uploads).
const maxAttachment = 100 << 20

// fullMediaGap is the pause between requests for full-size files, so
// scrolling an old chat doesn't flood the phone.
const fullMediaGap = 200 * time.Millisecond

// ---- names ----

var (
	notExtChar = regexp.MustCompile(`[^a-z0-9]`)
	notIDChar  = regexp.MustCompile(`[^A-Za-z0-9_-]`)
)

// extensionForMime is the file extension for the types kMessage names
// itself; "bin" for the rest.
func extensionForMime(mime string) string {
	switch strings.ToLower(strings.TrimSpace(strings.Split(mime, ";")[0])) {
	case "image/jpeg", "image/jpg":
		return "jpg"
	case "image/png":
		return "png"
	case "image/gif":
		return "gif"
	case "image/webp":
		return "webp"
	case "image/heic":
		return "heic"
	case "image/bmp":
		return "bmp"
	case "video/mp4":
		return "mp4"
	case "video/quicktime":
		return "mov"
	case "video/webm":
		return "webm"
	case "video/3gpp":
		return "3gp"
	case "application/pdf":
		return "pdf"
	case "audio/mpeg", "audio/mp3", "audio/mpg":
		return "mp3"
	case "audio/mp4", "audio/m4a", "audio/x-m4a", "audio/mp4-latm":
		return "m4a"
	case "audio/aac":
		return "aac"
	case "audio/ogg", "audio/opus":
		return "ogg"
	case "audio/amr":
		return "amr"
	case "audio/3gpp":
		return "3ga"
	case "audio/wav", "audio/x-wav":
		return "wav"
	case "audio/flac":
		return "flac"
	}
	return "bin"
}

// mediaPath is where a downloaded attachment is kept. The naming is the
// previous version's, so files it downloaded are found, not fetched again.
func mediaPath(dir, id, mime string) string {
	sub := mime[strings.LastIndex(mime, "/")+1:]
	ext := notExtChar.ReplaceAllString(strings.Split(sub, ";")[0], "")
	// Audio is named for what it is: "audio/mp4" saved as .mp4 would be
	// taken for a video when it is played or sent on.
	if strings.HasPrefix(mime, "audio/") && extensionForMime(mime) != "bin" {
		ext = extensionForMime(mime)
	}
	if ext == "" {
		ext = "bin"
	}
	return filepath.Join(dir, "media", notIDChar.ReplaceAllString(id, "_")+"."+ext)
}

func exists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}

// ---- downloading ----

// download fetches an attachment into the media folder (once) and returns
// its path.
func (e *Engine) download(m gm.Media) (string, error) {
	path := mediaPath(e.dir, m.ID, m.MimeType)
	if exists(path) {
		return path, nil
	}
	err := e.once("media:"+m.ID, func() error {
		if exists(path) {
			return nil
		}
		if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
			return err
		}
		tmp, err := os.CreateTemp(filepath.Dir(path), ".download-*")
		if err != nil {
			return err
		}
		defer os.Remove(tmp.Name())
		ctx, cancel := context.WithTimeout(e.ctx, fileSendMax)
		defer cancel()
		err = e.phone.DownloadMedia(ctx, m, tmp)
		if cerr := tmp.Close(); err == nil {
			err = cerr
		}
		if err != nil {
			return err
		}
		return os.Rename(tmp.Name(), path)
	})
	if err != nil {
		return "", err
	}
	return path, nil
}

// mediaFile gives the path of an attachment (or its preview picture),
// downloading it if it isn't here.
func (e *Engine) mediaFile(ctx context.Context, p api.MediaParams) (api.PathResult, error) {
	d, o, err := e.local(ctx, p.MessageID)
	if err != nil {
		return api.PathResult{}, err
	}
	if o != nil {
		return api.PathResult{Path: o.FilePath}, nil // still on its way out: the file it is sent from
	}
	m, err := d.Message(ctx, p.MessageID)
	if err != nil {
		return api.PathResult{}, err
	}
	if m == nil || p.Index < 0 || p.Index >= len(m.Media) {
		return api.PathResult{}, api.Errorf(api.ErrNotFound, "That attachment is no longer here.")
	}
	a := m.Media[p.Index]
	if p.Thumbnail {
		if a.ThumbnailID == "" || len(a.ThumbnailKey) == 0 {
			return api.PathResult{}, nil
		}
		a = gm.Media{ID: a.ThumbnailID, Key: a.ThumbnailKey, MimeType: "image/jpeg"}
	} else if path, _ := e.sentFrom(ctx, d, m, p.Index); path != "" {
		return api.PathResult{Path: path}, nil
	}
	if a.ID == "" || len(a.Key) == 0 {
		return api.PathResult{}, nil // the phone hasn't uploaded it: see requestFullMedia
	}
	path, err := e.download(a)
	if err != nil {
		return api.PathResult{}, api.Errorf(api.ErrRefused, "The attachment couldn’t be downloaded. (%s)", e.explain(err))
	}
	e.q.MarkDirty("media:"+m.ID, "thread:"+m.ConversationID)
	return api.PathResult{Path: path}, nil
}

// sentFrom returns the file on this device an attachment was sent from, if
// it is still there.
func (e *Engine) sentFrom(ctx context.Context, d *db.DB, m *db.Row, idx int) (string, error) {
	files, err := d.LocalFiles(ctx, m.ConversationID)
	if err != nil {
		return "", err
	}
	if path := files[m.ID][idx]; path != "" && exists(path) {
		return path, nil
	}
	return "", nil
}

// fileOf returns a file on this device holding an attachment's content,
// fetching it from the phone if need be ("" if it can't be had).
func (e *Engine) fileOf(ctx context.Context, d *db.DB, m *db.Row, idx int) (string, error) {
	if path, err := e.sentFrom(ctx, d, m, idx); err != nil || path != "" {
		return path, err
	}
	a := m.Media[idx]
	if a.ID == "" || len(a.Key) == 0 {
		return "", nil
	}
	return e.download(a)
}

// requestFullMedia asks the phone to upload the full file of an attachment
// it only sent a preview (or nothing) for. The answer arrives as a change
// to the message. Asked once per run unless Retry is set, one at a time.
func (e *Engine) requestFullMedia(ctx context.Context, p api.MediaParams) (api.None, error) {
	d, err := e.opened()
	if err != nil {
		return api.None{}, err
	}
	m, err := d.Message(ctx, p.MessageID)
	if err != nil || m == nil || p.Index < 0 || p.Index >= len(m.Media) {
		return api.None{}, err
	}
	a := m.Media[p.Index]
	if (a.ID != "" && len(a.Key) > 0) || a.ActionMessageID == "" || e.guest {
		return api.None{}, nil // it is here already, or can't be asked for
	}
	key := m.ID + "/" + a.ActionMessageID
	e.mu.Lock()
	asked := e.fullAsked[key]
	skip := (asked && !p.Retry) || e.conn != api.ConnConnected
	if !skip {
		e.fullAsked[key] = true
		e.fullQueue = append(e.fullQueue, [2]string{m.ID, a.ActionMessageID})
	}
	start := !skip && !e.fullRunning
	if start {
		e.fullRunning = true
	}
	e.mu.Unlock()
	if start {
		e.goSafely(e.runFullMedia)
	}
	return api.None{}, nil
}

func (e *Engine) runFullMedia() {
	for {
		e.mu.Lock()
		if len(e.fullQueue) == 0 {
			e.fullRunning = false
			e.mu.Unlock()
			return
		}
		next := e.fullQueue[0]
		e.fullQueue = e.fullQueue[1:]
		e.mu.Unlock()
		ctx, cancel := e.req()
		err := e.phone.RequestFullMedia(ctx, next[0], next[1])
		cancel()
		if err != nil {
			e.mu.Lock()
			delete(e.fullAsked, next[0]+"/"+next[1]) // may be asked again
			e.mu.Unlock()
		}
		select {
		case <-e.ctx.Done():
			return
		case <-time.After(fullMediaGap):
		}
	}
}

// ---- drafts ----

func (e *Engine) draftsDir() string { return filepath.Join(e.dir, "drafts") }

// newDraftDir makes a folder of its own for one piece of content, so the
// content keeps its name and two "image.png" don't collide.
func (e *Engine) newDraftDir() (string, error) {
	e.mu.Lock()
	e.draftSeq++
	seq := e.draftSeq
	e.mu.Unlock()
	dir := filepath.Join(e.draftsDir(), fmt.Sprintf("%d-%d", time.Now().UnixMicro(), seq))
	return dir, os.MkdirAll(dir, 0o700)
}

func (e *Engine) draftChanged(ctx context.Context, convID string) (api.Draft, error) {
	e.q.MarkDirty("draft:"+convID, "chats")
	return e.draft(ctx, api.ConvParams{ConvID: convID})
}

// addDraftFiles attaches files by path. What can't be sent is left out and
// said why.
func (e *Engine) addDraftFiles(ctx context.Context, p api.DraftFilesParams) (api.Draft, error) {
	d, err := e.opened()
	if err != nil {
		return api.Draft{}, err
	}
	draft, err := d.Draft(ctx, p.ConvID)
	if err != nil {
		return api.Draft{}, err
	}
	files := draft.Files
	for _, path := range p.Paths {
		name := filepath.Base(path)
		st, err := os.Stat(path)
		switch {
		case err != nil:
			e.fail(fmt.Sprintf("Couldn’t read %s.", name))
		case st.IsDir():
			e.fail("Folders can’t be attached.")
		case st.Size() == 0:
			e.fail(fmt.Sprintf("%s is empty.", name))
		case st.Size() > maxAttachment:
			e.fail(fmt.Sprintf("%s is too large to send (over 100 MB).", name))
		case !slices.Contains(files, path):
			files = append(files, path)
		}
	}
	if len(files) != len(draft.Files) {
		if err := d.SetDraftFiles(ctx, p.ConvID, files); err != nil {
			return api.Draft{}, err
		}
	}
	return e.draftChanged(ctx, p.ConvID)
}

// sniffImage says which kind of picture some bytes are, from their first
// few ("" if none kMessage knows).
func sniffImage(b []byte) string {
	if t := http.DetectContentType(b); strings.HasPrefix(t, "image/") && extensionForMime(t) != "bin" {
		return t
	}
	return ""
}

// addDraftBytes attaches content that isn't a file yet (pasted, dropped
// from a browser, inserted by the keyboard, shared from another app).
func (e *Engine) addDraftBytes(ctx context.Context, p api.DraftBytesParams) (api.Draft, error) {
	d, err := e.opened()
	if err != nil {
		return api.Draft{}, err
	}
	data, err := base64.StdEncoding.DecodeString(p.Base64)
	switch {
	case err != nil:
		return api.Draft{}, api.Errorf(api.ErrInvalid, "the content isn't valid base64")
	case len(data) == 0:
		return api.Draft{}, api.Errorf(api.ErrInvalid, "That item is empty, so there is nothing to attach.")
	case len(data) > maxAttachment:
		return api.Draft{}, api.Errorf(api.ErrLimit, "That file is too large to send (over 100 MB).")
	}
	mime := p.Mime
	if mime == "" {
		mime = sniffImage(data)
	}
	name := strings.TrimSpace(p.Name[strings.LastIndexAny(p.Name, `/\`)+1:])
	if name == "" {
		name = "Attachment"
		if strings.HasPrefix(mime, "image/") {
			name = "Pasted image"
		}
	}
	if !strings.Contains(name, ".") && mime != "" {
		name += "." + extensionForMime(mime)
	}
	dir, err := e.newDraftDir()
	if err != nil {
		return api.Draft{}, api.Errorf(api.ErrInternal, "Couldn’t save the attachment: %v", err)
	}
	path := filepath.Join(dir, name)
	if err := os.WriteFile(path, data, 0o600); err != nil {
		return api.Draft{}, api.Errorf(api.ErrInternal, "Couldn’t save the attachment: %v", err)
	}
	draft, err := d.Draft(ctx, p.ConvID)
	if err != nil {
		return api.Draft{}, err
	}
	if err := d.SetDraftFiles(ctx, p.ConvID, append(draft.Files, path)); err != nil {
		return api.Draft{}, err
	}
	return e.draftChanged(ctx, p.ConvID)
}

// removeDraftFiles takes attachments off a draft, and deletes those that
// only existed for it.
func (e *Engine) removeDraftFiles(ctx context.Context, p api.DraftFilesParams) (api.Draft, error) {
	d, err := e.opened()
	if err != nil {
		return api.Draft{}, err
	}
	draft, err := d.Draft(ctx, p.ConvID)
	if err != nil {
		return api.Draft{}, err
	}
	files := slices.DeleteFunc(slices.Clone(draft.Files), func(f string) bool { return slices.Contains(p.Paths, f) })
	if err := d.SetDraftFiles(ctx, p.ConvID, files); err != nil {
		return api.Draft{}, err
	}
	for _, path := range p.Paths {
		e.deleteDraftFile(ctx, d, path)
	}
	return e.draftChanged(ctx, p.ConvID)
}

// deleteDraftFile removes a file kMessage made in its drafts folder, unless
// a draft or an outgoing message still needs it. Files elsewhere (picked by
// the user) are never touched.
func (e *Engine) deleteDraftFile(ctx context.Context, d *db.DB, path string) {
	rel, err := filepath.Rel(e.draftsDir(), path)
	if err != nil || strings.HasPrefix(rel, "..") || rel == "." {
		return
	}
	used, err := d.FilesInUse(ctx)
	if err != nil || slices.Contains(used, path) {
		return
	}
	_ = os.RemoveAll(filepath.Join(e.draftsDir(), strings.Split(rel, string(filepath.Separator))[0]))
}

// newVoicePath is where the next voice message is recorded: its own folder
// under drafts, like other content that isn't a file yet.
func (e *Engine) newVoicePath(_ context.Context, _ api.ConvParams) (api.PathResult, error) {
	if _, err := e.opened(); err != nil {
		return api.PathResult{}, err
	}
	dir, err := e.newDraftDir()
	if err != nil {
		return api.PathResult{}, err
	}
	return api.PathResult{Path: filepath.Join(dir, "Voice message.m4a")}, nil
}

// cleanDrafts runs at startup: what earlier runs left in the drafts folder
// goes, except files a draft or an unsent message still needs.
func (e *Engine) cleanDrafts(ctx context.Context, d *db.DB) {
	entries, err := os.ReadDir(e.draftsDir())
	if err != nil {
		return
	}
	used, err := d.FilesInUse(ctx)
	if err != nil {
		return
	}
	for _, entry := range entries {
		dir := filepath.Join(e.draftsDir(), entry.Name())
		keep := slices.ContainsFunc(used, func(f string) bool {
			rel, err := filepath.Rel(dir, f)
			return err == nil && !strings.HasPrefix(rel, "..")
		})
		if !keep {
			_ = os.RemoveAll(dir)
		}
	}
}

// forward copies a message's text and attachments into another chat's
// draft, for the user to send from there.
func (e *Engine) forward(ctx context.Context, p api.ForwardParams) (api.Draft, error) {
	d, _, err := e.known(ctx, p.ToConvID)
	if err != nil {
		return api.Draft{}, err
	}
	m, err := d.Message(ctx, p.MessageID)
	if err != nil {
		return api.Draft{}, err
	}
	if m == nil {
		return api.Draft{}, api.Errorf(api.ErrNotFound, "That message is no longer here.")
	}
	draft, err := d.Draft(ctx, p.ToConvID)
	if err != nil {
		return api.Draft{}, err
	}
	files := draft.Files
	for i, a := range m.Media {
		cached, err := e.fileOf(ctx, d, m, i)
		if err != nil || cached == "" || !exists(cached) {
			return api.Draft{}, api.Errorf(api.ErrRefused, "Couldn’t download the attachment to forward it.")
		}
		files = append(files, e.namedCopy(a, cached))
	}
	if len(files) != len(draft.Files) {
		if err := d.SetDraftFiles(ctx, p.ToConvID, files); err != nil {
			return api.Draft{}, err
		}
	}
	if m.Text != "" {
		if err := d.SetDraft(ctx, p.ToConvID, afterDraft(draft.Text, m.Text), draft.ReplyToID); err != nil {
			return api.Draft{}, err
		}
	}
	return e.draftChanged(ctx, p.ToConvID)
}

// afterDraft adds text put into a chat after what is already in its
// composer, not over it.
func afterDraft(draft, text string) string {
	if strings.TrimSpace(draft) == "" {
		return text
	}
	return draft + "\n" + text
}

// namedCopy: the media folder names files by id; a forwarded file goes out
// under its own name, with an extension that says what it is.
func (e *Engine) namedCopy(a gm.Media, cached string) string {
	name := strings.TrimSpace(a.Name[strings.LastIndexAny(a.Name, `/\`)+1:])
	if name == "" {
		return cached
	}
	kind := strings.Split(a.MimeType, "/")[0]
	if byName := strings.Split(gm.MIMEOf(name), "/")[0]; byName != kind && extensionForMime(a.MimeType) != "bin" {
		name += "." + extensionForMime(a.MimeType)
	}
	dir, err := e.newDraftDir()
	if err != nil {
		return cached
	}
	data, err := os.ReadFile(cached)
	if err != nil {
		return cached
	}
	path := filepath.Join(dir, name)
	if os.WriteFile(path, data, 0o600) != nil {
		return cached
	}
	return path
}
